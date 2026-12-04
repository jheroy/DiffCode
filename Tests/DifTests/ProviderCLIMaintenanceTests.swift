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
}
