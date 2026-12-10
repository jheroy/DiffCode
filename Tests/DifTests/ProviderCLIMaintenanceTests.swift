import Foundation
import XCTest
@testable import DifKit

final class ProviderCLIMaintenanceTests: XCTestCase {
    private actor UpdateInvocationRecorder {
        private var commands: [ProviderMaintenanceCommandAction] = []
        private var probeCount = 0

        func recordCommand(_ action: ProviderMaintenanceCommandAction) {
            commands.append(action)
        }

        func incrementProbe() -> Int {
            probeCount += 1
            return probeCount
        }

        func recordedCommands() -> [ProviderMaintenanceCommandAction] {
            commands
        }
    }

    private func makeTestEnvironment(
        files: Set<String> = [],
        symlinks: [String: String] = [:],
        fileContents: [String: String] = [:],
        probeHandler: @escaping @Sendable (_ exe: String, _ args: [String], _ env: [String: String]) async -> String?,
        httpHandler: @escaping @Sendable (_ url: URL) async -> String? = { _ in nil },
        updateHandler: @escaping @Sendable (_ action: ProviderMaintenanceCommandAction, _ onProgress: @Sendable (String) async -> Void) async -> ProviderMaintenanceCommandResult = { _, _ in
            ProviderMaintenanceCommandResult(stdout: "", stderr: "", exitCode: 0)
        }
    ) -> ProviderMaintenanceEnvironment {
        ProviderMaintenanceEnvironment(
            resolveCommand: { cmd, _ in
                if files.contains(cmd) { return cmd }
                let candidates = ["/opt/homebrew/bin/\(cmd)", "/usr/local/bin/\(cmd)", "/Users/tester/.bun/bin/\(cmd)", "/Users/tester/.local/share/pnpm/\(cmd)"]
                return candidates.first { files.contains($0) }
            },
            realPath: { path in
                symlinks[path] ?? path
            },
            fileExists: { path in
                files.contains(path) || symlinks[path] != nil
            },
            readFileString: { path in
                fileContents[path]
            },
            runProbe: { exe, args, env, _, _ in
                await probeHandler(exe, args, env)
            },
            fetchText: { url, _ in
                await httpHandler(url)
            },
            runUpdateCommand: updateHandler,
            baseEnvironment: {
                ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
            },
            npmCacheDir: nil,
            userHome: "/Users/tester"
        )
    }

    func testOwnershipResolutionAcrossPackageManagersAndReadOnlyStores() async throws {
        // 1. npm global (CodeBuddy at /opt/homebrew/bin/codebuddy -> /opt/homebrew/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy)
        let npmEnv = makeTestEnvironment(
            files: [
                "/opt/homebrew/bin/codebuddy",
                "/opt/homebrew/bin/npm",
                "/opt/homebrew/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy",
            ],
            symlinks: [
                "/opt/homebrew/bin/codebuddy": "/opt/homebrew/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy",
            ],
            probeHandler: { exe, args, _ in
                if exe == "/opt/homebrew/bin/npm" && args == ["--version"] {
                    return "11.12.1\n"
                }
                if exe == "/opt/homebrew/bin/npm" && args.first == "outdated" {
                    return #"{"@tencent-ai/codebuddy-code":{"current":"2.187.0","latest":"2.188.0"}}"#
                }
                return nil
            }
        )
        let codebuddyCaps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .codebuddy,
            executablePath: "codebuddy",
            env: npmEnv
        )
        XCTAssertEqual(codebuddyCaps.packageName, "@tencent-ai/codebuddy-code")
        XCTAssertEqual(codebuddyCaps.update?.lockKey, "npm-global:/opt/homebrew")
        XCTAssertEqual(
            codebuddyCaps.update?.args,
            ["install", "-g", "--prefix", "/opt/homebrew", "@tencent-ai/codebuddy-code@latest"]
        )
        let npmLatest = await codebuddyCaps.lookupLatestVersion?()
        XCTAssertEqual(npmLatest, "2.188.0")

        // 2. pnpm global pins exact version to bypass pnpm 11 minimumReleaseAge.
        let pnpmEnv = makeTestEnvironment(
            files: [
                "/Users/tester/.local/share/pnpm/claude",
                "/Users/tester/.local/share/pnpm/pnpm",
            ],
            probeHandler: { exe, args, _ in
                if exe.hasSuffix("/pnpm") && args == ["--version"] {
                    return "11.0.0\n"
                }
                return nil
            }
        )
        let claudePnpmCaps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .claude,
            executablePath: "/Users/tester/.local/share/pnpm/claude",
            env: pnpmEnv
        )
        XCTAssertEqual(claudePnpmCaps.update?.lockKey, "pnpm-global")
        XCTAssertTrue(claudePnpmCaps.update?.args.contains("--allow-build=@anthropic-ai/claude-code") ?? false)
        let pinnedAction = ProviderMaintenanceResolver.resolveLatestUpdateAction(
            capabilities: claudePnpmCaps,
            latestVersion: "2.1.50"
        )
        XCTAssertTrue(pinnedAction?.args.contains("@anthropic-ai/claude-code@2.1.50") ?? false)

        // 3. Nix store & MacPorts stay manual-only (`canUpdate == false`).
        let nixEnv = makeTestEnvironment(
            files: ["/nix/store/abc-codex/bin/codex"],
            probeHandler: { _, _, _ in nil }
        )
        let nixCaps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .codex,
            executablePath: "/nix/store/abc-codex/bin/codex",
            env: nixEnv
        )
        XCTAssertNil(nixCaps.update)

        let macPortsEnv = makeTestEnvironment(
            files: ["/opt/local/bin/codex", "/opt/local/bin/port"],
            probeHandler: { exe, args, _ in
                if exe == "/opt/local/bin/port" && args.first == "provides" {
                    return "/opt/local/bin/codex is provided by: codex-cli\n"
                }
                return nil
            }
        )
        let portsCaps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .codex,
            executablePath: "/opt/local/bin/codex",
            env: macPortsEnv
        )
        XCTAssertNil(portsCaps.update)
        XCTAssertEqual(portsCaps.manualCommand, "sudo port upgrade codex-cli")

        // 4. Homebrew formula & cask ownership.
        let brewEnv = makeTestEnvironment(
            files: ["/opt/homebrew/bin/fx", "/opt/homebrew/bin/brew", "/opt/homebrew/Cellar/fx-agent/0.0.13/bin/fx"],
            symlinks: ["/opt/homebrew/bin/fx": "/opt/homebrew/Cellar/fx-agent/0.0.13/bin/fx"],
            probeHandler: { exe, args, _ in
                if exe == "/opt/homebrew/bin/brew" && args == ["--prefix"] {
                    return "/opt/homebrew\n"
                }
                if exe == "/opt/homebrew/bin/brew" && args == ["info", "--json=v2", "fx-agent"] {
                    return #"{"formulae":[{"versions":{"stable":"0.0.15"}}]}"#
                }
                return nil
            }
        )
        let fxCaps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .fx,
            executablePath: "fx",
            env: brewEnv
        )
        XCTAssertEqual(fxCaps.update?.lockKey, "homebrew")
        XCTAssertEqual(fxCaps.update?.args, ["upgrade", "fx-agent"])
        let fxLatest = await fxCaps.lookupLatestVersion?()
        XCTAssertEqual(fxLatest, "0.0.15")
    }

    func testOutputParsersAndVersionAdvisoryFormatting() throws {
        let vtLine = "\u{001B}[32madded 1 package\u{001B}[0m   in 2s"
        XCTAssertEqual(ProviderCLIMaintenanceParser.toProgressLine(vtLine), "added 1 package in 2s")
        XCTAssertNil(ProviderCLIMaintenanceParser.toProgressLine("\u{001B}[3"))
        let split = ProviderCLIMaintenanceParser.splitOutputLines(partialLine: "start ", text: "one\u{001B}[1Gtwo\nthree")
        XCTAssertEqual(split.lines, ["start one", "two"])
        XCTAssertEqual(split.partialLine, "three")

        let bunTable = """
        |-------------------------------------------------------|
        | Package               | Current | Update | Latest   |
        |-----------------------|---------|--------|----------|
        | @openai/codex         | 0.1.0   | 0.1.0  | 0.2.0 *  |
        |-------------------------------------------------------|
        """
        XCTAssertEqual(
            ProviderCLIMaintenanceParser.parseBunOutdatedLatestVersion(output: bunTable, packageName: "@openai/codex"),
            "0.2.0"
        )
        XCTAssertEqual(
            ProviderCLIMaintenanceParser.parseNpmPackVersion(stdout: "tencent-ai-codebuddy-code-2.189.0.tgz\n", packageName: "@tencent-ai/codebuddy-code"),
            "2.189.0"
        )

        let failMsg = ProviderCLIMaintenanceParser.failureMessage(for: ProviderMaintenanceCommandResult(
            stdout: "Try running doctor",
            stderr: "npm error code EACCES\nnpm error permission denied",
            exitCode: 1
        ))
        XCTAssertTrue(failMsg.contains("code 1"))
        XCTAssertTrue(failMsg.contains("permission denied"))

        let manualCaps = ProviderMaintenanceResolver.makeManualOnlyCapabilities(
            provider: .codex,
            packageName: "@openai/codex",
            installPath: "/nix/store/codex/bin/codex",
            manualCommand: "nix profile upgrade"
        )
        let behind = ProviderMaintenanceResolver.createVersionAdvisory(
            currentVersion: "1.0.0",
            latestVersion: "1.2.0",
            capabilities: manualCaps
        )
        XCTAssertEqual(behind.status, .behindLatest)
        XCTAssertFalse(behind.canUpdate)
        XCTAssertEqual(behind.updateCommand, "nix profile upgrade")

        let current = ProviderMaintenanceResolver.createVersionAdvisory(
            currentVersion: "1.2.0",
            latestVersion: "1.2.0",
            capabilities: manualCaps
        )
        XCTAssertEqual(current.status, .current)
    }

    func testMaintenanceServiceEnrichUpdateVerificationAndCache() async throws {
        let recorder = UpdateInvocationRecorder()
        let env = makeTestEnvironment(
            files: [
                "/opt/homebrew/bin/codebuddy",
                "/opt/homebrew/bin/npm",
                "/opt/homebrew/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy",
            ],
            symlinks: [
                "/opt/homebrew/bin/codebuddy": "/opt/homebrew/lib/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy",
            ],
            probeHandler: { exe, args, _ in
                if exe == "/opt/homebrew/bin/codebuddy" && args == ["--version"] {
                    let count = await recorder.incrementProbe()
                    return count == 1 ? "2.187.0\n" : "2.188.0\n"
                }
                if exe == "/opt/homebrew/bin/npm" && args == ["--version"] {
                    return "11.12.1\n"
                }
                if exe == "/opt/homebrew/bin/npm" && args.first == "outdated" {
                    return #"{"@tencent-ai/codebuddy-code":{"current":"2.187.0","latest":"2.188.0"}}"#
                }
                return nil
            },
            updateHandler: { action, onProgress in
                await recorder.recordCommand(action)
                await onProgress("Downloading @tencent-ai/codebuddy-code@2.188.0...")
                return ProviderMaintenanceCommandResult(
                    stdout: "changed 1 package in 1.2s",
                    stderr: "",
                    exitCode: 0
                )
            }
        )

        let service = ProviderCLIMaintenanceService(environment: env)
        let config = ProviderInstanceConfig(id: "codebuddy-default", kind: .codebuddy, label: "CodeBuddy", authMethod: .cliLogin)
        let initialStatus = ProviderHealthStatus(
            provider: .codebuddy,
            instanceID: "codebuddy-default",
            isInstalled: true,
            isAuthenticated: true,
            executablePath: "/opt/homebrew/bin/codebuddy",
            transportKind: .acp
        )

        let enriched = await service.enrichHealthStatus(initialStatus, config: config, checkUpdates: true, forceRefresh: false)
        XCTAssertEqual(enriched.installedVersion, "2.187.0")
        XCTAssertEqual(enriched.versionAdvisory?.status, .behindLatest)
        XCTAssertEqual(enriched.versionAdvisory?.latestVersion, "2.188.0")
        XCTAssertEqual(enriched.versionAdvisory?.canUpdate, true)

        final class ProgressCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var states: [ProviderCLIUpdateState] = []
            func append(_ state: ProviderCLIUpdateState) {
                lock.lock()
                states.append(state)
                lock.unlock()
            }
            func snapshot() -> [ProviderCLIUpdateState] {
                lock.lock()
                defer { lock.unlock() }
                return states
            }
        }
        let collector = ProgressCollector()

        let finalState = await service.updateProvider(
            config: config,
            currentStatus: enriched,
            targetVersion: nil
        ) { state in
            collector.append(state)
        }
        XCTAssertEqual(finalState.status, .succeeded)
        XCTAssertTrue(finalState.message?.contains("2.188.0") ?? false)
        let cmds = await recorder.recordedCommands()
        XCTAssertEqual(cmds.count, 1)
        XCTAssertEqual(cmds.first?.lockKey, "npm-global:/opt/homebrew")
        XCTAssertTrue(collector.snapshot().contains(where: { $0.status == .running && ($0.message?.contains("Downloading") ?? false) }))
    }

    func testOpenCodeGenerationResolutionDisabledChecksAndNpmFallback() async throws {
        // 1. Native OpenCode v2.4.2 resolves @opencode/cli (2.x) instead of opencode-ai (1.x),
        //    and checks updates even when `isEnabled == false`.
        let openCodeEnv = makeTestEnvironment(
            files: ["/Users/tester/.opencode/bin/opencode"],
            probeHandler: { exe, args, _ in
                if exe == "/Users/tester/.opencode/bin/opencode" && args == ["--version"] {
                    return "opencode v2.4.2\n"
                }
                return nil
            },
            httpHandler: { url in
                if url.absoluteString == "https://registry.npmjs.org/%40opencode%2Fcli/latest"
                    || url.absoluteString == "https://registry.npmjs.org/@opencode/cli/latest" {
                    return #"{"version":"2.5.1"}"#
                }
                if url.absoluteString == "https://registry.npmjs.org/opencode-ai/latest" {
                    return #"{"version":"1.19.6"}"#
                }
                return nil
            }
        )
        let service = ProviderCLIMaintenanceService(environment: openCodeEnv)
        let disabledOpenCode = ProviderInstanceConfig(
            id: "opencode-default",
            kind: .opencode,
            label: "OpenCode",
            authMethod: .cliLogin,
            isEnabled: false
        )
        let initialOpenCode = ProviderHealthStatus(
            provider: .opencode,
            instanceID: "opencode-default",
            isInstalled: true,
            isAuthenticated: true,
            executablePath: "/Users/tester/.opencode/bin/opencode",
            transportKind: .httpSse
        )
        let enrichedOpenCode = await service.enrichHealthStatus(
            initialOpenCode,
            config: disabledOpenCode,
            checkUpdates: true,
            forceRefresh: true
        )
        XCTAssertEqual(enrichedOpenCode.installedVersion, "2.4.2")
        XCTAssertEqual(enrichedOpenCode.versionAdvisory?.status, .behindLatest)
        XCTAssertEqual(enrichedOpenCode.versionAdvisory?.latestVersion, "2.5.1")
        XCTAssertEqual(enrichedOpenCode.versionAdvisory?.canUpdate, true)

        // OpenCode v1 stays on the opencode-ai 1.x package line.
        let v1Caps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .opencode,
            executablePath: "/Users/tester/.opencode/bin/opencode",
            installedVersion: "1.14.19",
            env: openCodeEnv
        )
        XCTAssertEqual(v1Caps.packageName, "opencode-ai")
        let v1Latest = await v1Caps.lookupLatestVersion?()
        XCTAssertEqual(v1Latest, "1.19.6")

        // 2. When `npm outdated` fails/times out, lookup must NOT return `npm ls` local version,
        //    falling back instead to `npm view` / HTTP registry.
        let npmTimeoutEnv = makeTestEnvironment(
            files: [
                "/opt/homebrew/bin/codex",
                "/opt/homebrew/bin/npm",
                "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js",
            ],
            symlinks: [
                "/opt/homebrew/bin/codex": "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js",
            ],
            probeHandler: { exe, args, _ in
                if exe == "/opt/homebrew/bin/npm" && args == ["--version"] {
                    return "11.12.1\n"
                }
                if exe == "/opt/homebrew/bin/npm" && args.first == "outdated" {
                    return nil // simulated timeout
                }
                if exe == "/opt/homebrew/bin/npm" && args.first == "ls" {
                    return #"{"dependencies":{"@openai/codex":{"version":"0.175.0"}}}"#
                }
                if exe == "/opt/homebrew/bin/npm" && args.first == "view" {
                    return #""0.176.0""#
                }
                return nil
            }
        )
        let codexCaps = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: .codex,
            executablePath: "codex",
            installedVersion: "0.175.0",
            env: npmTimeoutEnv
        )
        let codexLatest = await codexCaps.lookupLatestVersion?()
        XCTAssertEqual(codexLatest, "0.176.0")

        // 3. Codex official JSON channel extracts `tag_name` rather than scanning assets.
        let codexJSON = #"{"assets":[{"name":"tool-1.2.3"}],"tag_name":"rust-v0.175.0"}"#
        XCTAssertEqual(ProviderCLIMaintenanceParser.parseCodexLatestVersion(codexJSON), "0.175.0")

        // 4. Native OpenCode updater succeeds even when `targetVersion` matches latest (as UI click passes).
        let nativeRecorder = UpdateInvocationRecorder()
        let nativeUpdateEnv = makeTestEnvironment(
            files: ["/Users/tester/.opencode/bin/opencode"],
            probeHandler: { exe, args, _ in
                if exe == "/Users/tester/.opencode/bin/opencode" && args == ["--version"] {
                    let cmds = await nativeRecorder.recordedCommands()
                    return cmds.isEmpty ? "opencode v2.4.2\n" : "opencode v2.5.1\n"
                }
                return nil
            },
            httpHandler: { url in
                if url.absoluteString.contains("opencode") && url.absoluteString.contains("cli") {
                    return #"{"version":"2.5.1"}"#
                }
                return nil
            },
            updateHandler: { action, _ in
                await nativeRecorder.recordCommand(action)
                return ProviderMaintenanceCommandResult(stdout: "Upgraded to v2.5.1", stderr: "", exitCode: 0)
            }
        )
        let nativeService = ProviderCLIMaintenanceService(environment: nativeUpdateEnv)
        let nativeState = await nativeService.updateProvider(
            config: disabledOpenCode,
            currentStatus: enrichedOpenCode,
            targetVersion: "2.5.1"
        )
        XCTAssertEqual(nativeState.status, .succeeded)
        let nativeCmds = await nativeRecorder.recordedCommands()
        XCTAssertEqual(nativeCmds.count, 1)
        XCTAssertEqual(nativeCmds.first?.args, ["upgrade", "--method", "curl"])
        XCTAssertEqual(nativeCmds.first?.env["HOME"], "/Users/tester")
    }
}
