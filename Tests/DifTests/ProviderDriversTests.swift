import Darwin
import XCTest
@testable import DifKit

final class ProviderDriversTests: XCTestCase {
    private let fm = FileManager.default
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs {
            try? fm.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("dif-providers-\(prefix)-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeExecutable(_ body: String, name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Antigravity Environment Stripping & Auth Overrides

    func testAntigravityEnvironmentStrippingAndAuthOverrides() throws {
        let support = try makeTempDir("agy-support")
        let profile = support.appendingPathComponent("profile-1")
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "GEMINI_API_KEY": "ambient-gemini-leak",
            "GOOGLE_API_KEY": "ambient-google-leak",
            "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/ambient-creds.json",
            "GOOGLE_CLOUD_PROJECT": "ambient-proj",
            "GOOGLE_CLOUD_LOCATION": "ambient-loc",
            "GEMINI_HOME": "/tmp/ambient-home",
            "AGY_ACP_FORCE_FILE_STORAGE": "0",
            "SAFE_VAR": "preserved",
        ]

        // 1. oauthPersonal strips ambient Google vars and sets SSH_CONNECTION + AGY_ACP_FORCE_FILE_STORAGE=1
        let personalCfg = ProviderInstanceConfig(id: "inst-personal", kind: .agy, authMethod: .oauthPersonal)
        let personalEnv = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: baseEnv,
            config: personalCfg,
            profileDirectory: profile
        )
        XCTAssertNil(personalEnv["GEMINI_API_KEY"])
        XCTAssertNil(personalEnv["GOOGLE_API_KEY"])
        XCTAssertNil(personalEnv["GOOGLE_APPLICATION_CREDENTIALS"])
        XCTAssertNil(personalEnv["GOOGLE_CLOUD_PROJECT"])
        XCTAssertNil(personalEnv["GOOGLE_CLOUD_LOCATION"])
        XCTAssertEqual(personalEnv["GEMINI_HOME"], profile.path)
        XCTAssertEqual(personalEnv["AGY_ACP_FORCE_FILE_STORAGE"], "1")
        XCTAssertEqual(personalEnv["SSH_CONNECTION"], "127.0.0.1 0 127.0.0.1 0")
        XCTAssertEqual(personalEnv["SAFE_VAR"], "preserved")

        // 2. geminiApiKey injects instance override key only
        let keyCfg = ProviderInstanceConfig(
            id: "inst-key",
            kind: .agy,
            authMethod: .geminiApiKey,
            environmentOverrides: ["GEMINI_API_KEY": "inst-secret-key"]
        )
        let keyEnv = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: baseEnv,
            config: keyCfg,
            profileDirectory: profile
        )
        XCTAssertEqual(keyEnv["GEMINI_API_KEY"], "inst-secret-key")
        XCTAssertNil(keyEnv["GOOGLE_API_KEY"])
        XCTAssertNil(keyEnv["SSH_CONNECTION"])

        // 3. oauthBusiness / agentPlatform inject GCP / GOOGLE_API_KEY overrides
        let bizCfg = ProviderInstanceConfig(
            id: "inst-biz",
            kind: .agy,
            authMethod: .oauthBusiness,
            environmentOverrides: [
                "GOOGLE_CLOUD_PROJECT": "my-enterprise-proj",
                "GOOGLE_CLOUD_LOCATION": "us-central1",
            ]
        )
        let bizEnv = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: baseEnv,
            config: bizCfg,
            profileDirectory: profile
        )
        XCTAssertEqual(bizEnv["GOOGLE_CLOUD_PROJECT"], "my-enterprise-proj")
        XCTAssertEqual(bizEnv["GOOGLE_CLOUD_LOCATION"], "us-central1")
        XCTAssertNil(bizEnv["GEMINI_API_KEY"])

        let platformCfg = ProviderInstanceConfig(
            id: "inst-platform",
            kind: .agy,
            authMethod: .agentPlatform,
            environmentOverrides: ["GOOGLE_API_KEY": "vertex-key"]
        )
        let platformEnv = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: baseEnv,
            config: platformCfg,
            profileDirectory: profile
        )
        XCTAssertEqual(platformEnv["GOOGLE_API_KEY"], "vertex-key")
        XCTAssertNil(platformEnv["GEMINI_API_KEY"])
    }

    // MARK: - Antigravity Isolated GEMINI_HOME & Symlinks

    func testAntigravityIsolatedGeminiHomeSymlinkLayout() throws {
        let root = try makeTempDir("agy-home")
        let fakeHome = root.appendingPathComponent("home")
        let userGemini = fakeHome.appendingPathComponent(".gemini")
        try fm.createDirectory(at: userGemini.appendingPathComponent("config/skills/my-skill"), withIntermediateDirectories: true)
        try fm.createDirectory(at: userGemini.appendingPathComponent("antigravity-cli/skills/cli-skill"), withIntermediateDirectories: true)
        try Data("# Agents".utf8).write(to: userGemini.appendingPathComponent("AGENTS.md"))
        try Data("# Gemini".utf8).write(to: userGemini.appendingPathComponent("GEMINI.md"))
        try Data("{}".utf8).write(to: userGemini.appendingPathComponent("config/skills.json"))

        let supportDir = root.appendingPathComponent("support")
        let driver = AntigravityDriver(baseSupportDirectory: supportDir, userHome: fakeHome.path)
        let cfg = ProviderInstanceConfig(id: "Instance-Alpha", kind: .agy, authMethod: .oauthPersonal)

        let profileDir = try driver.prepareProfile(for: cfg)
        let expectedHash = AntigravityDriver.instanceDirectoryKey(for: "Instance-Alpha")
        XCTAssertTrue(profileDir.path.hasSuffix("/providers/antigravity/\(expectedHash)"))
        XCTAssertNotEqual(
            AntigravityDriver.instanceDirectoryKey(for: "Instance-Alpha"),
            AntigravityDriver.instanceDirectoryKey(for: "instance-alpha")
        )

        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: profileDir.appendingPathComponent("AGENTS.md").path), userGemini.appendingPathComponent("AGENTS.md").path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: profileDir.appendingPathComponent("GEMINI.md").path), userGemini.appendingPathComponent("GEMINI.md").path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: profileDir.appendingPathComponent("config/skills.json").path), userGemini.appendingPathComponent("config/skills.json").path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: profileDir.appendingPathComponent("config/skills").path), userGemini.appendingPathComponent("config/skills").path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: profileDir.appendingPathComponent("antigravity-cli/skills").path), userGemini.appendingPathComponent("antigravity-cli/skills").path)

        let settingsData = try Data(contentsOf: profileDir.appendingPathComponent("antigravity-acp/settings.json"))
        let settingsJSON = try JSONSerialization.jsonObject(with: settingsData) as? [String: Any]
        let authDict = settingsJSON?["auth"] as? [String: Any]
        XCTAssertEqual(authDict?["type"] as? String, "oauth-personal")
    }

    // MARK: - Antigravity Version Gating (>= 1.5.1) & Non-Spawning Cache

    func testAntigravityVersionGatingAndNonSpawningProbeCache() async throws {
        let dir = try makeTempDir("agy-ver")
        let agyBin = try makeExecutable("#!/bin/sh\necho 1.5.18\n", name: "agy", in: dir)
        let cacheURL = dir.appendingPathComponent("version-cache.json")

        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let counter = Counter()

        let driver = AntigravityDriver(
            baseSupportDirectory: dir,
            userHome: dir.path,
            searchPaths: [dir.path],
            versionCacheURL: cacheURL,
            versionQuery: { _ in
                counter.count += 1
                return "1.5.18"
            }
        )

        let cfg = ProviderInstanceConfig(id: "agy-1", kind: .agy, executablePath: agyBin.path)
        let first = await driver.probeHealth(config: cfg)
        XCTAssertTrue(first.isInstalled)
        XCTAssertEqual(first.version, "1.5.18")
        XCTAssertEqual(counter.count, 1)

        // Second probe (and fresh driver instance loading persisted cache) must NOT re-spawn!
        let driver2 = AntigravityDriver(
            baseSupportDirectory: dir,
            userHome: dir.path,
            searchPaths: [dir.path],
            versionCacheURL: cacheURL,
            versionQuery: { _ in
                counter.count += 1
                return "1.5.18"
            }
        )
        let second = await driver2.probeHealth(config: cfg)
        XCTAssertEqual(second.version, "1.5.18")
        XCTAssertEqual(counter.count, 1)

        // Reject < 1.5.1
        XCTAssertThrowsError(try AntigravityDriver.validateVersion("1.5.0"))
        XCTAssertNoThrow(try AntigravityDriver.validateVersion("1.5.1"))
        XCTAssertNoThrow(try AntigravityDriver.validateVersion("agy_acp_server_1.5.18"))
    }

    // MARK: - Antigravity ACP Capabilities, Sentinel, Interaction & Browser Helper

    func testAntigravityCapabilitiesSentinelInteractionAndBrowserWrapper() throws {
        // writeTextFile MUST be false in initialize, and elicitation.form MUST be advertised for ask_question UI
        let initParams = AntigravityDriver.makeInitializeParams()
        XCTAssertEqual(initParams["clientCapabilities"]?["fs"]?["readTextFile"]?.boolValue, true)
        XCTAssertEqual(initParams["clientCapabilities"]?["fs"]?["writeTextFile"]?.boolValue, false)
        XCTAssertNotNil(initParams["clientCapabilities"]?["elicitation"]?["form"])

        // antigravity-default sentinel excluded
        XCTAssertNil(AntigravityDriver.normalizedACPModelID("antigravity-default"))
        XCTAssertNil(AntigravityDriver.normalizedACPModelID("  "))
        XCTAssertEqual(AntigravityDriver.normalizedACPModelID("gemini-2.5-pro"), "gemini-2.5-pro")

        // model & thought_level configOptions parsing
        let sessionResult: JSONValue = .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "currentValue": .string("gemini-2.5-pro"),
                    "options": .array([
                        .object(["value": .string("antigravity-default"), "name": .string("Default")]),
                        .object(["value": .string("gemini-2.5-pro"), "name": .string("Gemini 2.5 Pro")]),
                    ]),
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "name": .string("Thinking"),
                    "currentValue": .string("high"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("high"), "name": .string("High")]),
                    ]),
                ]),
            ]),
        ])
        let models = AntigravityDriver.parseModelDescriptors(from: sessionResult)
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models.first?.id, "gemini-2.5-pro")
        XCTAssertEqual(models.first?.supportedReasoningEfforts, ["low", "high"])
        XCTAssertEqual(models.first?.defaultReasoningEffort, "high")

        // interaction_* toolCallId -> userInputRequested
        let interactionParams: JSONValue = .object([
            "toolCall": .object([
                "toolCallId": .string("interaction_abc123"),
                "title": .string("Pick target environment"),
            ]),
            "options": .array([
                .object(["optionId": .string("staging"), "name": .string("Staging")]),
                .object(["optionId": .string("prod"), "name": .string("Production")]),
            ]),
        ])
        let extracted = try XCTUnwrap(AntigravityDriver.extractInteractionUserInput(from: interactionParams))
        XCTAssertEqual(extracted.requestID, "interaction_abc123")
        XCTAssertEqual(extracted.questions.first?.options.map(\.id), ["staging", "prod"])

        // ask_question elicitation -> userInputRequested
        let elicitParams: JSONValue = .object([
            "mode": .string("form"),
            "message": .string("1 question"),
            "requestedSchema": .object([
                "properties": .object([
                    "framework": .object([
                        "title": .string("Which framework?"),
                        "enum": .array([.string("SwiftUI"), .string("AppKit")]),
                    ]),
                ]),
            ]),
        ])
        let elicit = try XCTUnwrap(AntigravityDriver.extractAskQuestionElicitation(from: elicitParams))
        XCTAssertEqual(elicit.questions.first?.question, "Which framework?")
        XCTAssertEqual(elicit.questions.first?.options.map(\.id), ["SwiftUI", "AppKit"])

        // BROWSER wrapper path has no ':'
        let tmp = try makeTempDir("agy-browser")
        let driver = AntigravityDriver(baseSupportDirectory: tmp)
        let capture = tmp.appendingPathComponent("captured.txt")
        let script = try driver.makeBrowserWrapperScript(in: tmp, captureFile: capture)
        XCTAssertFalse(script.path.contains(":"))
        XCTAssertTrue(fm.isExecutableFile(atPath: script.path))
    }

    func testAntigravityAuthorizationURLCodeExtractionAndInteractiveLogin() async throws {
        let validURL = "https://accounts.google.com/o/oauth2/auth?access_type=offline&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback&response_type=code&state=state_abc_123"
        let parsed = try XCTUnwrap(AntigravityDriver.parseAuthorizationURL(validURL))
        XCTAssertEqual(parsed.redirectURI, AntigravityDriver.codeRedirectURI)
        XCTAssertEqual(parsed.state, "state_abc_123")

        XCTAssertNil(AntigravityDriver.parseAuthorizationURL("https://example.com/o/oauth2/auth?response_type=code&state=s&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback"))
        XCTAssertNil(AntigravityDriver.parseAuthorizationURL("https://accounts.google.com/o/oauth2/auth?response_type=code&state=s&redirect_uri=http%3A%2F%2F127.0.0.1%3A9999%2Fcallback"))

        // Raw code and full callback URL extraction
        XCTAssertEqual(try AntigravityDriver.extractAuthorizationCode(from: "  4/0AeanS0-test_code  ", pending: parsed), "4/0AeanS0-test_code")
        let fullCallback = "https://antigravity.google/oauth-callback?state=state_abc_123&code=4%2F0AeanS0-url_code"
        XCTAssertEqual(try AntigravityDriver.extractAuthorizationCode(from: fullCallback, pending: parsed), "4/0AeanS0-url_code")

        XCTAssertThrowsError(try AntigravityDriver.extractAuthorizationCode(from: "   ", pending: parsed))
        XCTAssertThrowsError(try AntigravityDriver.extractAuthorizationCode(from: "code with spaces", pending: parsed))
        XCTAssertThrowsError(try AntigravityDriver.extractAuthorizationCode(from: "https://antigravity.google/oauth-callback?state=wrong&code=abc", pending: parsed))
        XCTAssertThrowsError(try AntigravityDriver.extractAuthorizationCode(from: "https://evil.example/oauth-callback?state=state_abc_123&code=abc", pending: parsed))
        XCTAssertThrowsError(try AntigravityDriver.extractAuthorizationCode(from: "https://antigravity.google/oauth-callback?state=state_abc_123&error=access_denied", pending: parsed))

        // End-to-end runInteractiveLogin with mock `agy` binary
        let tmp = try makeTempDir("agy-login-e2e")
        let supportDir = tmp.appendingPathComponent("support", isDirectory: true)
        let fakeHome = tmp.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        let receivedCodeFile = tmp.appendingPathComponent("received-code.txt")
        let mockScript = """
        #!/bin/sh
        if [ "$1" = "acp" ]; then
          echo "Open this link in a browser to log in with Google:"
          echo "  \(validURL)"
          IFS= read -r CODE
          printf '%s' "$CODE" > '\(receivedCodeFile.path)'
          if [ "$CODE" = "4/0AeanS0-url_code" ]; then
            exit 0
          fi
          echo "invalid code" >&2
          exit 1
        fi
        exit 0
        """
        let mockExe = try makeExecutable(mockScript, name: "agy", in: tmp)
        let driver = AntigravityDriver(baseSupportDirectory: supportDir, userHome: fakeHome.path)
        let cfg = ProviderInstanceConfig(
            id: "agy-login-test",
            kind: .agy,
            executablePath: mockExe.path,
            authMethod: .oauthPersonal
        )

        final class CapturedURLBox: @unchecked Sendable {
            private let lock = NSLock()
            var value: String?
            func set(_ v: String) {
                lock.lock()
                value = v
                lock.unlock()
            }
            func get() -> String? {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let captured = CapturedURLBox()
        let result = try await driver.runInteractiveLogin(
            config: cfg,
            onAuthorizationURL: { url in
                captured.set(url)
            },
            provideAuthCode: {
                fullCallback
            }
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.authorizationURL, validURL)
        XCTAssertEqual(captured.get(), validURL)
        XCTAssertEqual(try String(contentsOf: receivedCodeFile, encoding: .utf8), "4/0AeanS0-url_code")

        // Verify antigravity-oauth-token marker detection
        XCTAssertFalse(driver.checkAuthTokenOrKeyPresent(config: cfg))
        let tokenURL = driver.profileDirectory(for: cfg).appendingPathComponent("antigravity-acp/antigravity-oauth-token")
        try Data("{}".utf8).write(to: tokenURL)
        XCTAssertTrue(driver.checkAuthTokenOrKeyPresent(config: cfg))
    }

    func testAntigravityConfiguredMCPDiscoveryAndWait() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("dif-agy-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let profile = tmp.appendingPathComponent("profile", isDirectory: true)
        let agentDir = workspace.appendingPathComponent(".agent", isDirectory: true)
        let agentsDir = workspace.appendingPathComponent(".agents", isDirectory: true)
        let pluginDir = agentDir.appendingPathComponent("plugins/broken-plugin", isDirectory: true)
        let symlinkTarget = tmp.appendingPathComponent("linked-plugin-target", isDirectory: true)
        let symlinkPlugin = agentDir.appendingPathComponent("plugins/linked-plugin", isDirectory: true)
        let profileConfigDir = profile.appendingPathComponent("config", isDirectory: true)
        for dir in [agentDir, agentsDir, pluginDir, symlinkTarget, profileConfigDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: symlinkPlugin, withDestinationURL: symlinkTarget)

        let validExe = try makeExecutable("#!/bin/sh\nexit 0\n", name: "servermcp", in: tmp)
        let missingExePath = tmp.appendingPathComponent("does-not-exist-servermcp").path

        let globalConfig = """
        {
          "mcpServers": {
            "global-http": { "url": "https://example.invalid/mcp" },
            "global-overridden-off": { "url": "https://example.invalid/off1" },
            "global-overridden-enabled-false": { "url": "https://example.invalid/off2" }
          }
        }
        """
        try Data(globalConfig.utf8).write(to: profileConfigDir.appendingPathComponent("mcp_config.json"))

        let agentConfig = """
        {
          "mcpServers": {
            "war-server": { "command": "\(validExe.path)", "args": [] },
            "disabled-server": { "command": "\(validExe.path)", "disabled": true },
            "enabled-false-server": { "command": "\(validExe.path)", "enabled": false },
            "global-overridden-off": { "command": "\(validExe.path)", "disabled": true },
            "global-overridden-enabled-false": { "command": "\(validExe.path)", "enabled": false },
            "../escape": { "command": "\(validExe.path)" },
            "bad/name": { "command": "\(validExe.path)" },
            "bad\\\\name": { "command": "\(validExe.path)" },
            ".": { "command": "\(validExe.path)" }
          }
        }
        """
        try Data(agentConfig.utf8).write(to: agentDir.appendingPathComponent("mcp_config.json"))

        let pluginConfig = """
        {
          "mcpServers": {
            "broken-plugin-bin": { "command": "\(missingExePath)" }
          }
        }
        """
        try Data(pluginConfig.utf8).write(to: pluginDir.appendingPathComponent("mcp_config.json"))

        let linkedPluginConfig = """
        {
          "mcpServers": {
            "symlink-plugin-server": { "command": "\(validExe.path)" }
          }
        }
        """
        try Data(linkedPluginConfig.utf8).write(to: symlinkTarget.appendingPathComponent("mcp_config.json"))

        let agentsConfig = """
        {
          "mcpServers": {
            "agents-server": { "command": "\(validExe.path)" }
          }
        }
        """
        try Data(agentsConfig.utf8).write(to: agentsDir.appendingPathComponent("mcp_config.json"))

        let discovered = AntigravityDriver.discoverConfiguredMCPServerNames(cwd: workspace, profileDirectory: profile)
        XCTAssertEqual(discovered, ["war-server", "symlink-plugin-server", "agents-server", "global-http"])
        XCTAssertFalse(discovered.contains("broken-plugin-bin"))
        XCTAssertFalse(discovered.contains("global-overridden-off"))
        XCTAssertFalse(discovered.contains("global-overridden-enabled-false"))

        // Invalid traversal server names must be rejected by mcpServerSchemaSnapshot as well.
        let mcpRoot = profile.appendingPathComponent("antigravity-acp/mcp", isDirectory: true)
        try fm.createDirectory(at: mcpRoot, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: mcpRoot.appendingPathComponent("sentinel.json"))
        for badName in ["..", "../escape", "bad/name", "bad\\name", "."] {
            XCTAssertNil(AntigravityDriver.mcpServerSchemaSnapshot(serverName: badName, profileDirectory: profile))
        }

        // Use a clean profile directory with no global MCP entries for wait assertions.
        let cleanProfile = tmp.appendingPathComponent("clean-profile", isDirectory: true)
        try fm.createDirectory(at: cleanProfile, withIntermediateDirectories: true)

        // When no MCP config exists, wait returns immediately without delay.
        let emptyWorkspace = tmp.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: emptyWorkspace, withIntermediateDirectories: true)
        let emptyStart = Date()
        await AntigravityDriver.waitForConfiguredMCPServers(
            cwd: emptyWorkspace,
            profileDirectory: cleanProfile,
            since: emptyStart,
            timeout: .seconds(2)
        )
        XCTAssertLessThan(Date().timeIntervalSince(emptyStart), 0.25)

        // When schema files appear asynchronously after `since`, wait blocks until all servers stabilize.
        let waitWorkspace = tmp.appendingPathComponent("wait-ws", isDirectory: true)
        let waitAgentDir = waitWorkspace.appendingPathComponent(".agent", isDirectory: true)
        try fm.createDirectory(at: waitAgentDir, withIntermediateDirectories: true)
        try Data("""
        { "mcpServers": { "war-server": { "command": "\(validExe.path)" } } }
        """.utf8).write(to: waitAgentDir.appendingPathComponent("mcp_config.json"))

        let serverSchemaDir = cleanProfile.appendingPathComponent("antigravity-acp/mcp/war-server", isDirectory: true)
        try fm.createDirectory(at: serverSchemaDir, withIntermediateDirectories: true)
        let staleSchema = serverSchemaDir.appendingPathComponent("server_list.json")
        try Data("{}".utf8).write(to: staleSchema)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: staleSchema.path)

        let baseline = Date()
        XCTAssertNil(AntigravityDriver.mcpServerSchemaSnapshot(
            serverName: "war-server",
            profileDirectory: cleanProfile,
            modifiedSince: baseline.addingTimeInterval(-0.05)
        ))

        let writer = Task.detached {
            try? await Task.sleep(for: .milliseconds(120))
            try? Data("{\"name\":\"server_list\"}".utf8).write(to: staleSchema)
        }
        await AntigravityDriver.waitForConfiguredMCPServers(
            cwd: waitWorkspace,
            profileDirectory: cleanProfile,
            since: baseline,
            timeout: .seconds(2),
            pollInterval: .milliseconds(25),
            settleInterval: .milliseconds(60)
        )
        await writer.value
        let elapsed = Date().timeIntervalSince(baseline)
        XCTAssertGreaterThanOrEqual(elapsed, 0.12)
        XCTAssertLessThan(elapsed, 1.5)
        XCTAssertEqual(
            AntigravityDriver.mcpServerSchemaSnapshot(
                serverName: "war-server",
                profileDirectory: cleanProfile,
                modifiedSince: baseline.addingTimeInterval(-0.05)
            )?.fileCount,
            1
        )

        // shouldAbort stops polling early when connection closes.
        let abortStart = Date()
        await AntigravityDriver.waitForConfiguredMCPServers(
            cwd: waitWorkspace,
            profileDirectory: cleanProfile,
            since: abortStart.addingTimeInterval(60),
            timeout: .seconds(2),
            pollInterval: .milliseconds(25),
            settleInterval: .milliseconds(60),
            shouldAbort: { true }
        )
        XCTAssertLessThan(Date().timeIntervalSince(abortStart), 0.25)
    }

    func testAntigravityDiscoverWorkspaceACPMCPServers() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("dif-agy-ws-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let agentDir = workspace.appendingPathComponent(".agent", isDirectory: true)
        let pluginDir = agentDir.appendingPathComponent("plugins/titan-server", isDirectory: true)
        let disabledPluginDir = agentDir.appendingPathComponent("plugins/disabled-plugin", isDirectory: true)
        let enabledFalsePluginDir = agentDir.appendingPathComponent("plugins/enabled-false-plugin", isDirectory: true)
        let rootMacroPluginDir = agentDir.appendingPathComponent("plugins/root-macro-plugin", isDirectory: true)
        let overridePluginDir = agentDir.appendingPathComponent("plugins/override-plugin", isDirectory: true)
        let agentsDir = workspace.appendingPathComponent(".agents", isDirectory: true)
        for dir in [
            agentDir,
            pluginDir,
            disabledPluginDir,
            enabledFalsePluginDir,
            rootMacroPluginDir,
            overridePluginDir,
            agentsDir,
        ] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let validExe = try makeExecutable("#!/bin/sh\nexit 0\n", name: "servermcp", in: tmp)
        let overrideExe = try makeExecutable("#!/bin/sh\nexit 0\n", name: "servermcp-top", in: tmp)
        let pluginRootBinDir = rootMacroPluginDir.appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: pluginRootBinDir, withIntermediateDirectories: true)
        let pluginRootExe = try makeExecutable("#!/bin/sh\nexit 0\n", name: "macro-mcp", in: pluginRootBinDir)
        let missingExePath = tmp.appendingPathComponent("missing-servermcp").path

        // Plugin has broken binary for titan-server; .agents has valid binary for same name.
        try Data("""
        {
          "mcpServers": {
            "titan-server": { "command": "\(missingExePath)", "args": ["-config", "/missing.ini"] },
            "broken-only": { "command": "\(missingExePath)" }
          }
        }
        """.utf8).write(to: pluginDir.appendingPathComponent("mcp_config.json"))

        // Plugins explicitly disabled via plugin.json must be skipped.
        try Data(#"{ "disabled": true }"#.utf8).write(to: disabledPluginDir.appendingPathComponent("plugin.json"))
        try Data("""
        { "mcpServers": { "from-disabled-plugin": { "command": "\(validExe.path)" } } }
        """.utf8).write(to: disabledPluginDir.appendingPathComponent("mcp_config.json"))

        try Data(#"{ "enabled": false }"#.utf8).write(to: enabledFalsePluginDir.appendingPathComponent("plugin.json"))
        try Data("""
        { "mcpServers": { "from-enabled-false-plugin": { "command": "\(validExe.path)" } } }
        """.utf8).write(to: enabledFalsePluginDir.appendingPathComponent("mcp_config.json"))

        // Plugin using ${PLUGIN_ROOT} in command, args, env (both valid and missing executables).
        try Data("""
        {
          "mcpServers": {
            "plugin-macro-valid": {
              "command": "${PLUGIN_ROOT}/bin/macro-mcp",
              "args": ["--root", "${PLUGIN_ROOT}/cfg.ini"],
              "env": [
                { "name": "CFG_DIR", "value": "${PLUGIN_ROOT}" },
                { "name": "PORT", "value": 8080 },
                { "name": "READONLY", "value": true }
              ]
            },
            "plugin-macro-missing": {
              "command": "${PLUGIN_ROOT}/bin/does-not-exist"
            }
          }
        }
        """.utf8).write(to: rootMacroPluginDir.appendingPathComponent("mcp_config.json"))

        // Plugin defines two valid servers that top-level .agent/mcp_config.json will override and disable.
        try Data("""
        {
          "mcpServers": {
            "plugin-overridden": { "command": "\(validExe.path)", "args": ["--from-plugin"] },
            "plugin-disabled-by-top": { "command": "\(validExe.path)", "args": ["--should-be-disabled"] }
          }
        }
        """.utf8).write(to: overridePluginDir.appendingPathComponent("mcp_config.json"))

        try Data("""
        {
          "mcpServers": {
            "plugin-overridden": { "command": "\(overrideExe.path)", "args": ["--from-top"] },
            "plugin-disabled-by-top": { "disabled": true },
            "disabled-later": { "command": "\(validExe.path)", "args": ["--v1"] },
            "http-srv": {
              "serverUrl": "https://example.invalid/mcp",
              "headers": { "X-Api-Key": "secret", "Accept": "application/json" }
            },
            "gemini-http-srv": {
              "httpUrl": "https://gemini.invalid/mcp",
              "headers": [{ "name": "X-Retry", "value": 3 }, { "name": "X-Flag", "value": false }]
            },
            "sse-srv": {
              "type": "sse",
              "url": "https://example.invalid/sse",
              "headers": [{ "name": "Authorization", "value": "Bearer tok" }]
            },
            "malformed-empty": {},
            "../bad": { "command": "\(validExe.path)" }
          }
        }
        """.utf8).write(to: agentDir.appendingPathComponent("mcp_config.json"))

        try Data("""
        {
          "mcpServers": {
            "titan-server": {
              "command": "\(validExe.path)",
              "args": ["-config", "/tmp/servermcp.ini"],
              "env": { "MODE": "readonly", "RETRY": 1 }
            },
            "disabled-later": { "disabled": true }
          }
        }
        """.utf8).write(to: agentsDir.appendingPathComponent("mcp_config.json"))

        let entries = AntigravityDriver.discoverWorkspaceACPMCPServers(cwd: workspace)
        let byName = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (String, JSONValue)? in
            guard let name = entry["name"]?.stringValue else { return nil }
            return (name, entry)
        })
        XCTAssertEqual(
            entries.compactMap { $0["name"]?.stringValue },
            ["gemini-http-srv", "http-srv", "plugin-macro-valid", "plugin-overridden", "sse-srv", "titan-server"]
        )
        XCTAssertEqual(
            AntigravityDriver.discoverConfiguredMCPServerNames(cwd: workspace, profileDirectory: nil),
            ["gemini-http-srv", "http-srv", "plugin-macro-valid", "plugin-overridden", "sse-srv", "titan-server"]
        )

        let geminiEntry = try XCTUnwrap(byName["gemini-http-srv"])
        XCTAssertEqual(geminiEntry["type"]?.stringValue, "http")
        XCTAssertEqual(geminiEntry["url"]?.stringValue, "https://gemini.invalid/mcp")
        XCTAssertEqual(geminiEntry["headers"], .array([
            .object(["name": .string("X-Retry"), "value": .string("3")]),
            .object(["name": .string("X-Flag"), "value": .string("false")]),
        ]))

        let httpEntry = try XCTUnwrap(byName["http-srv"])
        XCTAssertEqual(httpEntry["type"]?.stringValue, "http")
        XCTAssertEqual(httpEntry["url"]?.stringValue, "https://example.invalid/mcp")
        XCTAssertEqual(httpEntry["headers"], .array([
            .object(["name": .string("Accept"), "value": .string("application/json")]),
            .object(["name": .string("X-Api-Key"), "value": .string("secret")]),
        ]))

        let macroEntry = try XCTUnwrap(byName["plugin-macro-valid"])
        XCTAssertEqual(macroEntry["command"]?.stringValue, pluginRootExe.standardizedFileURL.path)
        XCTAssertEqual(macroEntry["args"], .array([
            .string("--root"),
            .string("\(rootMacroPluginDir.standardizedFileURL.path)/cfg.ini"),
        ]))
        XCTAssertEqual(macroEntry["env"], .array([
            .object(["name": .string("CFG_DIR"), "value": .string(rootMacroPluginDir.standardizedFileURL.path)]),
            .object(["name": .string("PORT"), "value": .string("8080")]),
            .object(["name": .string("READONLY"), "value": .string("true")]),
        ]))

        let overriddenEntry = try XCTUnwrap(byName["plugin-overridden"])
        XCTAssertEqual(overriddenEntry["command"]?.stringValue, overrideExe.path)
        XCTAssertEqual(overriddenEntry["args"], .array([.string("--from-top")]))

        let sseEntry = try XCTUnwrap(byName["sse-srv"])
        XCTAssertEqual(sseEntry["type"]?.stringValue, "sse")
        XCTAssertEqual(sseEntry["url"]?.stringValue, "https://example.invalid/sse")
        XCTAssertEqual(sseEntry["headers"], .array([
            .object(["name": .string("Authorization"), "value": .string("Bearer tok")]),
        ]))

        let titanEntry = try XCTUnwrap(byName["titan-server"])
        XCTAssertEqual(titanEntry["command"]?.stringValue, validExe.path)
        XCTAssertEqual(titanEntry["args"], .array([.string("-config"), .string("/tmp/servermcp.ini")]))
        XCTAssertEqual(titanEntry["env"], .array([
            .object(["name": .string("MODE"), "value": .string("readonly")]),
            .object(["name": .string("RETRY"), "value": .string("1")]),
        ]))
    }

    func testAntigravityConfigOptionSkipAndModelSwitchCacheReset() async throws {
        // 1. Config option extraction and skip helpers.
        let sampleSessionResult: JSONValue = .object([
            "sessionId": .string("sess-1"),
            "models": .object(["currentModelId": .string("gemini-4-neon-high")]),
            "configOptions": .array([
                .object(["id": .string("model"), "currentValue": .string("gemini-4-neon")]),
                .object(["id": .string("thought_level"), "currentValue": .string("high")]),
                .object(["id": .string("mode"), "currentValue": .string("default")]),
            ]),
        ])
        let currentValues = AntigravityDriver.extractCurrentConfigValues(from: sampleSessionResult)
        XCTAssertEqual(currentValues["model"], "gemini-4-neon")
        XCTAssertEqual(currentValues["thought_level"], "high")
        XCTAssertEqual(currentValues["mode"], "default")
        XCTAssertTrue(AntigravityDriver.shouldSkipConfigOptionUpdate(currentValue: "gemini-4-neon", targetValue: "GEMINI-4-NEON"))
        XCTAssertTrue(AntigravityDriver.shouldSkipConfigOptionUpdate(currentValue: "high", targetValue: "high"))
        XCTAssertFalse(AntigravityDriver.shouldSkipConfigOptionUpdate(currentValue: "high", targetValue: "low"))
        XCTAssertFalse(AntigravityDriver.shouldSkipConfigOptionUpdate(currentValue: nil, targetValue: "high"))

        // 2. End-to-end mock ACP check:
        //    - Matching default model + thought_level skips redundant set_config_option RPCs.
        //    - Switching models clears stale thought_level cache and still sends thought_level when model response omits it.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("dif-agy-cfgskip-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let supportDir = tmp.appendingPathComponent("support", isDirectory: true)
        let ws = tmp.appendingPathComponent("ws", isDirectory: true)
        for dir in [supportDir, ws] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let rpcLog = tmp.appendingPathComponent("rpc.log")
        let mockAgyScript = """
        #!/usr/bin/python3
        import sys, json, os
        log_path = \(String(reflecting: rpcLog.path))
        def log(msg):
            with open(log_path, "a") as f:
                f.write(f"pid={os.getpid()} {msg}\\n")
        for line in sys.stdin:
            line = line.strip()
            if not line: continue
            req = json.loads(line)
            rid = req.get("id")
            m = req.get("method")
            params = req.get("params") or {}
            if m == "session/set_config_option":
                log(f"RPC {m} {params.get('configId')}={params.get('value')}")
            else:
                log("RPC " + str(m))
            if m == "initialize":
                resp = {"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1,"agentInfo":{"name":"agy","version":"1.9.0"},"agentCapabilities":{"loadSession":True,"sessionCapabilities":{"fork":{}}}}}
            elif m == "session/new":
                resp = {"jsonrpc":"2.0","id":rid,"result":{"sessionId":"sid-1","models":{"currentModelId":"gemini-4-neon-high","availableModels":[{"modelId":"gemini-4-neon-high"},{"modelId":"gemini-helium-high"}]},"configOptions":[{"id":"model","currentValue":"gemini-4-neon","options":[{"value":"gemini-4-neon","name":"Gemini Neon"},{"value":"gemini-helium","name":"Gemini Helium"}]},{"id":"thought_level","currentValue":"high","options":[{"value":"high","name":"High"},{"value":"low","name":"Low"}]}]}}
            elif m == "session/set_config_option":
                resp = {"jsonrpc":"2.0","id":rid,"result":{"configOptions":[]}}
            else:
                resp = {"jsonrpc":"2.0","id":rid,"result":{}}
            sys.stdout.write(json.dumps(resp) + "\\n")
            sys.stdout.flush()
        """
        let mockAgy = try makeExecutable(mockAgyScript, name: "agy", in: tmp)

        let driver = AntigravityDriver(
            baseSupportDirectory: supportDir,
            userHome: tmp.path,
            searchPaths: [tmp.path],
            versionQuery: { _ in "1.9.0" }
        )
        let cfg = ProviderInstanceConfig(
            id: "agy-test",
            kind: .agy,
            label: "AGY Test",
            executablePath: mockAgy.path
        )

        // Matching defaults -> 0 set_config_option RPCs.
        let s1 = try await driver.startSession(
            config: cfg,
            cwd: ws,
            resumeSessionID: nil,
            runtimeMode: .fullAccess,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-neon", reasoningEffort: "high")
        )
        await s1.close()

        let logAfterFirst = (try String(contentsOf: rpcLog, encoding: .utf8)).split(separator: "\n").map(String.init)
        XCTAssertFalse(logAfterFirst.contains(where: { $0.contains("RPC session/set_config_option") }))

        // Switching to a different model with the same thought_level ("high") -> must send both model and thought_level.
        let s2 = try await driver.startSession(
            config: cfg,
            cwd: ws,
            resumeSessionID: nil,
            runtimeMode: .fullAccess,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-helium", reasoningEffort: "high")
        )
        await s2.close()

        let logAfterSecond = (try String(contentsOf: rpcLog, encoding: .utf8)).split(separator: "\n").map(String.init)
        XCTAssertTrue(logAfterSecond.contains(where: { $0.contains("RPC session/set_config_option model=gemini-helium") }))
        XCTAssertTrue(logAfterSecond.contains(where: { $0.contains("RPC session/set_config_option thought_level=high") }))
    }

    // MARK: - Codex, Claude, OpenCode v2, Pi, GenericACP Frame Codecs

    func testCodexAppServerFrameEncodingAndDecoding() throws {
        XCTAssertEqual(CodexDriver.appServerArguments(), ["app-server", "-c", "thread_unload_delay_secs=0"])

        let turnParams = CodexDriver.makeTurnStartParams(
            threadID: "thr_1",
            prompt: "Refactor",
            cwd: URL(fileURLWithPath: "/tmp/repo"),
            interactionMode: .plan,
            runtimeMode: .approvalRequired,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5", reasoningEffort: "xhigh")
        )
        XCTAssertEqual(turnParams["threadId"]?.stringValue, "thr_1")
        XCTAssertEqual(turnParams["effort"]?.stringValue, "xhigh")
        XCTAssertEqual(turnParams["collaborationMode"]?["mode"]?.stringValue, "plan")
        XCTAssertEqual(turnParams["approvalPolicy"]?.stringValue, "on-request")

        let msgDeltas = CodexDriver.parseNotification(method: "item/agentMessage/delta", params: .object(["delta": .string("Hello")]))
        XCTAssertEqual(msgDeltas, [.messageDelta("Hello")])

        let thinkDeltas = CodexDriver.parseNotification(method: "item/reasoning/textDelta", params: .object(["delta": .string("Hmm")]))
        XCTAssertEqual(thinkDeltas, [.thinkingDelta("Hmm")])

        let doneDeltas = CodexDriver.parseNotification(method: "turn/completed", params: .object(["turn": .object(["status": .string("completed")])]))
        XCTAssertEqual(doneDeltas, [.turnCompleted(stopReason: "completed")])
    }

    func testClaudeStreamJsonEncodingAndDecoding() throws {
        let args = ClaudeDriver.buildTurnArguments(
            resumeSessionID: "sess-42",
            interactionMode: .default,
            runtimeMode: .autoAcceptEdits,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet-4-5", reasoningEffort: "high")
        )
        XCTAssertTrue(args.contains("--output-format"))
        XCTAssertTrue(args.contains("stream-json"))
        XCTAssertTrue(args.contains("--verbose"))
        XCTAssertTrue(args.contains("--resume"))
        XCTAssertTrue(args.contains("sess-42"))
        XCTAssertTrue(args.contains("--effort"))
        XCTAssertTrue(args.contains("high"))
        XCTAssertTrue(args.contains("acceptEdits"))

        var sawText = false
        var sawThink = false
        let partialFrame: JSONValue = .object([
            "type": .string("stream_event"),
            "session_id": .string("sess-42"),
            "event": .object([
                "type": .string("content_block_delta"),
                "delta": .object(["type": .string("text_delta"), "text": .string("Hi")]),
            ]),
        ])
        let parsed = ClaudeDriver.parseStreamFrame(partialFrame, sawPartialText: &sawText, sawPartialThinking: &sawThink)
        XCTAssertEqual(parsed.sessionID, "sess-42")
        XCTAssertEqual(parsed.deltas, [.messageDelta("Hi")])
        XCTAssertTrue(sawText)

        let permResp = ClaudeDriver.makePermissionControlResponse(requestID: "req-1", allow: true)
        XCTAssertEqual(permResp["response"]?["response"]?["behavior"]?.stringValue, "allow")
    }

    func testOpenCodeV2AuthSSEAndModels() throws {
        XCTAssertEqual(OpenCodeDriver.makeServeArguments(port: 4321), ["serve", "--hostname=127.0.0.1", "--port=4321"])
        XCTAssertEqual(
            OpenCodeDriver.makeBasicAuthHeader(password: "secret"),
            "Basic " + Data("opencode:secret".utf8).base64EncodedString()
        )
        XCTAssertEqual(
            OpenCodeDriver.parseListeningURL(from: "opencode server listening on http://127.0.0.1:49152\n")?.absoluteString,
            "http://127.0.0.1:49152"
        )

        var sse = SSEFrameParser()
        let rawSSE = Data("data: {\"type\":\"message.part.delta\",\"data\":{\"sessionID\":\"s1\",\"delta\":\"World\"}}\n\n".utf8)
        let frames = sse.append(rawSSE)
        XCTAssertEqual(frames.count, 1)
        let eventJSON = try JSONValue.decode(from: Data(frames[0].data.utf8))
        let parsed = OpenCodeDriver.parseSSEEventPayload(eventJSON)
        XCTAssertEqual(parsed.sessionID, "s1")
        XCTAssertEqual(parsed.deltas, [.messageDelta("World")])
    }

    func testPiRPCAndGenericACPManifest() throws {
        let cmd = PiRPCDriver.makeCommandFrame(id: "r1", type: "set_thinking_level", payload: ["level": .string("high")])
        XCTAssertEqual(cmd["id"]?.stringValue, "r1")
        XCTAssertEqual(cmd["type"]?.stringValue, "set_thinking_level")
        XCTAssertEqual(cmd["level"]?.stringValue, "high")

        let piEvent: JSONValue = .object([
            "type": .string("message_update"),
            "assistantMessageEvent": .object(["type": .string("text_delta"), "delta": .string("Pi!")]),
        ])
        XCTAssertEqual(PiRPCDriver.parseEventDeltas(piEvent), [.messageDelta("Pi!")])

        XCTAssertEqual(GenericACPDriver.defaultArguments(for: .kiro), ["acp", "--agent-engine=v3", "--auth-method=cli"])
        XCTAssertEqual(GenericACPDriver.defaultArguments(for: .fx), ["acp"])
        XCTAssertEqual(GenericACPDriver.defaultArguments(for: .grok, runtimeMode: .fullAccess), ["agent", "--always-approve", "stdio"])

        let manifestJSON = """
        {
          "version": "1.0.0",
          "agents": [
            {
              "id": "test-acp",
              "name": "Test ACP",
              "version": "0.1.0",
              "description": "Test agent",
              "icon": "https://cdn.agentclientprotocol.com/registry/v1/latest/test.svg",
              "distribution": {
                "npx": { "package": "@test/acp@0.1.0", "args": ["--stdio"] }
              }
            }
          ]
        }
        """
        let decoded = try ACPRegistryClient.decodeIndex(from: Data(manifestJSON.utf8))
        XCTAssertEqual(decoded.agents.count, 1)
        XCTAssertEqual(decoded.agents.first?.distribution.npx?.package, "@test/acp@0.1.0")
    }

    // MARK: - ProviderRegistry Persistence & AppStore Gating

    func testProviderRegistryPersistenceAndAppStoreGating() async throws {
        let dir = try makeTempDir("registry")
        let storeFile = dir.appendingPathComponent("providers.json")
        let registry = ProviderRegistry(fileURL: storeFile)

        let custom = ProviderInstanceConfig(id: "custom-agy", kind: .agy, label: "Work Agy", authMethod: .oauthBusiness)
        try await registry.upsertConfig(custom)

        let reloaded = ProviderRegistry(fileURL: storeFile)
        let loaded = await reloaded.loadConfigs()
        XCTAssertTrue(loaded.contains(where: { $0.id == "custom-agy" && $0.authMethod == .oauthBusiness }))

        let previousEdition = AppEnvironment.edition
        AppEnvironment.edition = .appStore
        defer { AppEnvironment.edition = previousEdition }

        let statuses = await reloaded.probeAllHealth()
        XCTAssertTrue(statuses.allSatisfy { !$0.isInstalled && !$0.isAuthenticated })

        do {
            _ = try await reloaded.listModels(for: .agy)
            XCTFail("Expected unavailableInAppStore")
        } catch let error as ProviderDriverError {
            XCTAssertEqual(error, .unavailableInAppStore)
        }
    }

    // MARK: - Model Effort Stripping & Usage/Context Window Parsing

    func testAntigravityConfigOptionsPreferredAndEffortNormalization() async throws {
        // 1. When configOptions (`id == "model"`) is present, prefer it over cartesian `availableModels`
        let mixedResult: JSONValue = .object([
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "currentValue": .string("gemini-4-neon"),
                    "options": .array([
                        .object(["value": .string("antigravity-default"), "name": .string("Default")]),
                        .object(["value": .string("gemini-4-neon"), "name": .string("Gemini 4 Neon")]),
                        .object(["value": .string("claude-opus-5-5"), "name": .string("Claude Opus 5.5")]),
                    ]),
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("medium"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("medium"), "name": .string("Medium")]),
                        .object(["value": .string("high"), "name": .string("High")]),
                    ]),
                ]),
            ]),
            "models": .object([
                "currentModelId": .string("gemini-4-neon-high"),
                "availableModels": .array([
                    .object(["modelId": .string("gemini-4-neon-low"), "name": .string("Gemini 4 Neon (Low)")]),
                    .object(["modelId": .string("gemini-4-neon-high"), "name": .string("Gemini 4 Neon (High)"), "contextWindow": .int(1_048_576)]),
                    .object(["modelId": .string("claude-opus-5-5-xhigh"), "name": .string("Claude Opus 5.5 (XHigh)")]),
                ]),
            ]),
        ])
        let preferred = AntigravityDriver.parseModelDescriptors(from: mixedResult)
        XCTAssertEqual(preferred.map(\.id), ["gemini-4-neon", "claude-opus-5-5"])
        XCTAssertEqual(preferred.map(\.name), ["Gemini 4 Neon", "Claude Opus 5.5"])
        XCTAssertEqual(preferred.first?.supportedReasoningEfforts, ["low", "medium", "high"])
        XCTAssertEqual(preferred.first?.contextWindow, 1_048_576)

        // 2. Fallback to `availableModels` strips effort suffixes and preserves non-effort variants like `(Neon)`/`(Carbon)`
        let fallbackResult: JSONValue = .object([
            "models": .object([
                "currentModelId": .string("gemini-4-neon-high"),
                "availableModels": .array([
                    .object(["modelId": .string("gemini-4-neon-low"), "name": .string("Gemini 4 Neon (Low)")]),
                    .object(["modelId": .string("gemini-4-neon-medium"), "name": .string("Gemini 4 Neon (Medium)")]),
                    .object(["modelId": .string("gemini-4-neon-high"), "name": .string("Gemini 4 Neon (High)")]),
                    .object(["modelId": .string("orchestrator-neon"), "name": .string("Orchestrator (Neon)")]),
                    .object(["modelId": .string("orchestrator-carbon"), "name": .string("Orchestrator (Carbon)")]),
                    .object(["modelId": .string("orchestrator-argon"), "name": .string("Orchestrator (Argon)")]),
                ]),
            ]),
        ])
        let deduplicated = AntigravityDriver.parseModelDescriptors(from: fallbackResult)
        XCTAssertEqual(deduplicated.map(\.id), ["gemini-4-neon", "orchestrator-neon", "orchestrator-carbon", "orchestrator-argon"])
        XCTAssertEqual(deduplicated.first?.name, "Gemini 4 Neon")
        XCTAssertEqual(deduplicated.first?.supportedReasoningEfforts, ["low", "medium", "high"])
        XCTAssertEqual(deduplicated.first?.defaultReasoningEffort, "high")
        XCTAssertEqual(deduplicated[1].name, "Orchestrator (Neon)")
        XCTAssertEqual(deduplicated[2].name, "Orchestrator (Carbon)")
        XCTAssertEqual(deduplicated[3].name, "Orchestrator (Argon)")

        // 3. ProviderRegistry.listModels normalizes models across any provider
        let dir = try makeTempDir("norm-registry")
        let mockDriver = StaticModelsMockDriver(models: [
            ProviderModelDescriptor(id: "gpt-5-low", name: "GPT-5 (Low)", provider: .codex),
            ProviderModelDescriptor(id: "gpt-5-xhigh", name: "GPT-5 (XHigh)", provider: .codex, isDefault: true),
            ProviderModelDescriptor(id: "orchestrator-neon", name: "Orchestrator (Neon)", provider: .codex),
        ])
        let registry = ProviderRegistry(
            fileURL: dir.appendingPathComponent("providers.json"),
            drivers: [.codex: mockDriver]
        )
        let listed = try await registry.listModels(for: .codex)
        XCTAssertEqual(listed.map(\.id), ["gpt-5", "orchestrator-neon"])
        XCTAssertEqual(listed.first?.supportedReasoningEfforts, ["low", "xhigh"])
        XCTAssertEqual(listed.first?.defaultReasoningEffort, "xhigh")
        XCTAssertEqual(listed.first?.contextWindow, 200_000)
        XCTAssertEqual(listed.last?.name, "Orchestrator (Neon)")
    }

    func testAntigravityUsageUpdateAndPromptResultUsageParsing() throws {
        // Live `usage_update` with `used` and `size`
        let usageUpdateParams: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("usage_update"),
                "used": .int(9811),
                "size": .int(1_048_576),
            ]),
        ])
        let updateDeltas = AntigravityDriver.parseSessionUpdate(usageUpdateParams)
        XCTAssertEqual(updateDeltas.count, 1)
        if case .usageUpdated(let usage) = updateDeltas.first {
            XCTAssertEqual(usage.usedContextTokens, 9811)
            XCTAssertEqual(usage.contextWindowTokens, 1_048_576)
        } else {
            XCTFail("Expected usageUpdated delta")
        }

        // `session/prompt` response["usage"] payload
        let promptUsage = try XCTUnwrap(AntigravityDriver.parseUsage(from: .object([
            "inputTokens": .int(12_000),
            "outputTokens": .int(420),
            "cachedReadTokens": .int(8_000),
            "cachedWriteTokens": .int(250),
            "thoughtTokens": .int(180),
            "totalTokens": .int(12_420),
        ])))
        XCTAssertEqual(promptUsage.inputTokens, 12_000)
        XCTAssertEqual(promptUsage.outputTokens, 420)
        XCTAssertEqual(promptUsage.cachedInputTokens, 8_000)
        XCTAssertEqual(promptUsage.cacheWriteInputTokens, 250)
        XCTAssertEqual(promptUsage.reasoningTokens, 180)
        XCTAssertEqual(promptUsage.totalTokens, 12_420)

        // Pi native short-key usage payload (`input`, `output`, `cacheRead`, `cacheWrite`, `reasoning`, `totalTokens`)
        let piCacheDeltas = PiRPCDriver.parseEventDeltas(.object([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "usage": .object([
                    "input": .int(8_033),
                    "output": .int(140),
                    "cacheRead": .int(11_753),
                    "cacheWrite": .int(0),
                    "reasoning": .int(31),
                    "totalTokens": .int(19_926),
                ]),
            ]),
        ]))
        XCTAssertEqual(piCacheDeltas.count, 1)
        if case .usageUpdated(let piCacheUsage) = piCacheDeltas.first {
            XCTAssertEqual(piCacheUsage.inputTokens, 8_033)
            XCTAssertEqual(piCacheUsage.outputTokens, 140)
            XCTAssertEqual(piCacheUsage.cachedInputTokens, 11_753)
            XCTAssertNil(piCacheUsage.cacheWriteInputTokens)
            XCTAssertEqual(piCacheUsage.reasoningTokens, 31)
            XCTAssertEqual(piCacheUsage.totalTokens, 19_926)
            XCTAssertEqual(piCacheUsage.cacheHitRate ?? 0, 11_753.0 / 19_786.0, accuracy: 0.0001)
        } else {
            XCTFail("Expected Pi cache usageUpdated delta")
        }

        // Snake-case usage payload (e.g., Pi / ACP fallback)
        let piDeltas = PiRPCDriver.parseEventDeltas(.object([
            "type": .string("agent_end"),
            "usage": .object([
                "input_tokens": .int(500),
                "output_tokens": .int(120),
                "used": .int(620),
                "size": .int(200_000),
            ]),
        ]))
        XCTAssertEqual(piDeltas.count, 2)
        if case .usageUpdated(let piUsage) = piDeltas.first {
            XCTAssertEqual(piUsage.inputTokens, 500)
            XCTAssertEqual(piUsage.outputTokens, 120)
            XCTAssertEqual(piUsage.usedContextTokens, 620)
            XCTAssertEqual(piUsage.contextWindowTokens, 200_000)
        } else {
            XCTFail("Expected Pi usageUpdated delta")
        }
    }

    @MainActor
    func testCrossProviderSelectionDropsInstanceIDAndRegistryEnforcesKind() async throws {
        let supportDir = try makeTempDir("registry-kind-check")
        let registry = ProviderRegistry(fileURL: supportDir.appendingPathComponent("providers.json"))
        let agyCfg = ProviderInstanceConfig(id: "agy-inst", kind: .agy, label: "AGY")
        let claudeCfg = ProviderInstanceConfig(id: "claude-inst", kind: .claude, label: "Claude")
        try await registry.saveConfigs([agyCfg, claudeCfg])

        // Passing another provider's instanceID must NOT return that mismatched provider config.
        let resolvedClaude = await registry.config(for: .claude, instanceID: "agy-inst")
        XCTAssertEqual(resolvedClaude.kind, .claude)
        XCTAssertEqual(resolvedClaude.id, "claude-inst")

        let prevSelection = ModelSelection(
            provider: .agy,
            instanceID: "agy-inst",
            modelID: "gemini-2.5-pro",
            reasoningEffort: "high",
            options: [ProviderOptionSelection(optionID: "custom_agy_flag", value: "true")]
        )
        let prevDesc = ProviderModelDescriptor(
            id: "gemini-2.5-pro",
            name: "Gemini 2.5 Pro",
            provider: .agy,
            supportedReasoningEfforts: ["low", "high"]
        )
        let claudeDesc = ProviderModelDescriptor(
            id: "claude-sonnet-4",
            name: "Claude Sonnet 4",
            provider: .claude,
            supportedReasoningEfforts: ["medium", "high"]
        )
        let agySiblingDesc = ProviderModelDescriptor(
            id: "gemini-4-neon",
            name: "Gemini 4 Neon",
            provider: .agy,
            supportedReasoningEfforts: ["low", "high"]
        )

        // Switching to a different provider drops stale instanceID and foreign options.
        let crossProvider = AgentModelDisplayHelpers.selectionPreservingEffort(
            for: claudeDesc,
            provider: .claude,
            previous: prevSelection,
            previousDescriptor: prevDesc
        )
        XCTAssertEqual(crossProvider.provider, .claude)
        XCTAssertNil(crossProvider.instanceID)
        XCTAssertTrue(crossProvider.options.isEmpty)
        XCTAssertEqual(crossProvider.reasoningEffort, "high")

        // Switching within the same provider keeps instanceID and non-thinking options.
        let sameProvider = AgentModelDisplayHelpers.selectionPreservingEffort(
            for: agySiblingDesc,
            provider: .agy,
            previous: prevSelection,
            previousDescriptor: prevDesc
        )
        XCTAssertEqual(sameProvider.provider, .agy)
        XCTAssertEqual(sameProvider.instanceID, "agy-inst")
        XCTAssertEqual(sameProvider.options, [ProviderOptionSelection(optionID: "custom_agy_flag", value: "true")])
    }

    // MARK: - Antigravity ACP Mid-Turn Steer Continuation

    func testAntigravityACPSteerContinuationKeepsSingleTurnOpenAndStreamsFollowUp() async throws {
        let dir = try makeTempDir("agy-acp-steer")
        let pythonScript = #"""
#!/usr/bin/env python3
import json
import sys
import threading
import time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

turn_counter = 0
turn1_id = None

def handle_prompt_1(req_id, prompt_text):
    send({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "sess-steer-1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": f"Initial({prompt_text}) "}
            }
        }
    })

def handle_prompt_2(req_id, prompt_text, cancelled_id):
    time.sleep(0.08)
    send({"jsonrpc": "2.0", "id": cancelled_id, "result": {"stopReason": "cancelled"}})
    time.sleep(0.05)
    send({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "sess-steer-1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": f"Continued({prompt_text})"}
            }
        }
    })
    time.sleep(0.04)
    send({
        "jsonrpc": "2.0",
        "id": req_id,
        "result": {
            "stopReason": "end_turn",
            "usage": {"inputTokens": 42, "outputTokens": 19, "totalTokens": 61}
        }
    })

for raw_line in sys.stdin:
    line = raw_line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "antigravity-acp-mock", "version": "1.5.18"}
            }
        })
    elif method == "session/new":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"sessionId": "sess-steer-1"}
        })
    elif method == "session/prompt":
        turn_counter += 1
        blocks = params.get("prompt") or []
        text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
        if turn_counter == 1:
            turn1_id = req_id
            threading.Thread(target=handle_prompt_1, args=(req_id, text), daemon=True).start()
        else:
            threading.Thread(target=handle_prompt_2, args=(req_id, text, turn1_id), daemon=True).start()
"""#
        let scriptURL = try makeExecutable(pythonScript, name: "mock_agy_steer_acp.py", in: dir)

        let session = AntigravitySession(
            executable: "/usr/bin/python3",
            arguments: [scriptURL.path],
            environment: ["PYTHONUNBUFFERED": "1"],
            cwd: dir,
            initialRuntimeMode: .autoAcceptEdits,
            initialModelSelection: nil
        )
        let sid = try await AntigravitySessionConnectHelper.connect(session)
        XCTAssertEqual(sid, "sess-steer-1")

        let collector = ACPTestDeltaCollector()
        let sendTask = Task {
            try await session.sendPrompt(
                "First request",
                attachments: [],
                interactionMode: .default,
                runtimeMode: .autoAcceptEdits,
                modelSelection: nil
            ) { delta in
                Task { await collector.append(delta) }
            }
        }

        // Wait until Turn 1 has started streaming, before Turn 1 completes.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let chunks = await collector.messageText()
            if chunks.contains("Initial(First request)") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialChunks = await collector.messageText()
        XCTAssertTrue(initialChunks.contains("Initial(First request)"))
        let completedBeforeSteer = await collector.turnCompletedReasons()
        XCTAssertTrue(completedBeforeSteer.isEmpty, "Turn 1 must still be open before steer is sent")

        // Steer mid-turn: must return on wire dispatch without terminating Turn 1 early,
        // and sendPrompt must stay open across Turn 1 `cancelled` until Turn 2 `end_turn`.
        try await session.steer("Be brief")
        try await sendTask.value

        // Allow async delta collector tasks to drain.
        try await Task.sleep(nanoseconds: 50_000_000)

        let combined = await collector.messageText()
        XCTAssertTrue(combined.contains("Initial(First request)"))
        XCTAssertTrue(combined.contains("Continued(Be brief)"))
        let stopReasons = await collector.turnCompletedReasons()
        XCTAssertEqual(stopReasons, ["end_turn"])

        await session.close()
    }

    // MARK: - Generic ACP Native Steer (CodeBuddy)

    func testGenericACPNativeSteerParamsCarrySessionAndBlocks() {
        let params = GenericACPSession.makeSteerParams(
            sessionID: "cb-steer",
            blocks: [.object(["type": .string("text"), "text": .string("Be brief")])]
        )
        XCTAssertEqual(params["sessionId"]?.stringValue, "cb-steer")
        XCTAssertEqual(params["contentBlocks"]?.arrayValue?.count, 1)
        XCTAssertEqual(params["contentBlocks"]?.arrayValue?.first?["text"]?.stringValue, "Be brief")
    }

    func testCodeBuddyACPSteerUsesNativeRequestWithoutCancellingTurn() async throws {
        let dir = try makeTempDir("cb-acp-steer")
        let pythonScript = #"""
#!/usr/bin/env python3
import json
import sys
import threading
import time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

session_id = "cb-steer"
prompt_id = None
lock = threading.Lock()

def complete_turn(req_id, steer_text):
    time.sleep(0.08)
    send({"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": session_id,
        "update": {"sessionUpdate": "agent_message_chunk",
                   "content": {"type": "text", "text": "Steered(" + steer_text + ") "}}})
    time.sleep(0.05)
    send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})

for raw_line in sys.stdin:
    line = raw_line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "protocolVersion": 1,
            "agentInfo": {"name": "codebuddy-acp-mock", "version": "0.0.1"},
            "agentCapabilities": {"promptCapabilities": {"image": False}}}})
    elif method == "authenticate":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": session_id}})
    elif method == "session/prompt":
        with lock:
            prompt_id = req_id
        blocks = params.get("prompt") or []
        text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session_id,
            "update": {"sessionUpdate": "agent_message_chunk",
                       "content": {"type": "text", "text": "Initial(" + text + ") "}}}})
    elif method == "session/steer":
        blocks = params.get("contentBlocks") or []
        text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict))
        send({"jsonrpc": "2.0", "id": req_id, "result": {"steered": True, "ownerRequestId": "req-1"}})
        threading.Thread(target=complete_turn, args=(prompt_id, text), daemon=True).start()
    elif method == "session/cancel":
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session_id,
            "update": {"sessionUpdate": "agent_message_chunk",
                       "content": {"type": "text", "text": "CancelObserved "}}}})
"""#
        let scriptURL = try makeExecutable(pythonScript, name: "mock_codebuddy_steer_acp.py", in: dir)

        let session = GenericACPSession(
            provider: .codebuddy,
            executable: "/usr/bin/python3",
            arguments: [scriptURL.path],
            environment: ["PYTHONUNBUFFERED": "1"],
            cwd: dir,
            runtimeMode: .autoAcceptEdits,
            modelSelection: nil
        )
        try await session.connect(resumeSessionID: nil)

        let collector = ACPTestDeltaCollector()
        let sendTask = Task {
            try await session.sendPrompt(
                "First request",
                attachments: [],
                interactionMode: .default,
                runtimeMode: .autoAcceptEdits,
                modelSelection: nil
            ) { delta in
                Task { await collector.append(delta) }
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if await collector.messageText().contains("Initial(First request)") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialText = await collector.messageText()
        XCTAssertTrue(initialText.contains("Initial(First request)"))

        try await session.steer("Be brief")
        try await sendTask.value
        try await Task.sleep(nanoseconds: 50_000_000)

        let combined = await collector.messageText()
        XCTAssertTrue(combined.contains("Steered(Be brief)"), "steer text must reach the running turn: \(combined)")
        XCTAssertFalse(combined.contains("CancelObserved"), "native steer must not cancel the running turn")
        let stopReasons = await collector.turnCompletedReasons()
        XCTAssertEqual(stopReasons, ["end_turn"])

        await session.close()
    }

    func testCodeBuddyACPSteerRejectionLeavesRunningTurnAlive() async throws {
        let dir = try makeTempDir("cb-acp-steer-idle")
        let pythonScript = #"""
#!/usr/bin/env python3
import json
import sys
import threading
import time

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

session_id = "cb-steer-idle"
prompt_id = None

def complete_turn(req_id):
    time.sleep(0.25)
    send({"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": session_id,
        "update": {"sessionUpdate": "agent_message_chunk",
                   "content": {"type": "text", "text": "StillRunning "}}}})
    time.sleep(0.05)
    send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})

for raw_line in sys.stdin:
    line = raw_line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "protocolVersion": 1,
            "agentInfo": {"name": "codebuddy-acp-mock", "version": "0.0.1"},
            "agentCapabilities": {"promptCapabilities": {"image": False}}}})
    elif method == "authenticate":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": session_id}})
    elif method == "session/prompt":
        prompt_id = req_id
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session_id,
            "update": {"sessionUpdate": "agent_message_chunk",
                       "content": {"type": "text", "text": "Initial "}}}})
        threading.Thread(target=complete_turn, args=(prompt_id,), daemon=True).start()
    elif method == "session/steer":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"steered": False, "reason": "idle"}})
    elif method == "session/cancel":
        send({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session_id,
            "update": {"sessionUpdate": "agent_message_chunk",
                       "content": {"type": "text", "text": "CancelObserved "}}}})
"""#
        let scriptURL = try makeExecutable(pythonScript, name: "mock_codebuddy_steer_idle_acp.py", in: dir)

        let session = GenericACPSession(
            provider: .codebuddy,
            executable: "/usr/bin/python3",
            arguments: [scriptURL.path],
            environment: ["PYTHONUNBUFFERED": "1"],
            cwd: dir,
            runtimeMode: .autoAcceptEdits,
            modelSelection: nil
        )
        try await session.connect(resumeSessionID: nil)

        let collector = ACPTestDeltaCollector()
        let sendTask = Task {
            try await session.sendPrompt(
                "First request",
                attachments: [],
                interactionMode: .default,
                runtimeMode: .autoAcceptEdits,
                modelSelection: nil
            ) { delta in
                Task { await collector.append(delta) }
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if await collector.messageText().contains("Initial") { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        do {
            try await session.steer("Late message")
            XCTFail("a rejected steer must report that the message did not join the turn")
        } catch let error as ProviderDriverError {
            guard case .protocolError = error else {
                return XCTFail("unexpected steer error: \(error)")
            }
        }

        try await sendTask.value
        try await Task.sleep(nanoseconds: 50_000_000)

        let combined = await collector.messageText()
        XCTAssertTrue(combined.contains("StillRunning"))
        XCTAssertFalse(combined.contains("CancelObserved"), "a rejected steer must not cancel the running turn")
        let stopReasons = await collector.turnCompletedReasons()
        XCTAssertEqual(stopReasons, ["end_turn"])

        await session.close()
    }

    // MARK: - Antigravity / Generic ACP Elicitation + Companion Other + Multi/Single Choice

    func testAntigravityAndGenericACPElicitationAskQuestionOtherSingleAndMultiSelect() throws {
        // 1. Companion _other fields fold cleanly, natural key ordering (q0, q1, q10), and oneOf/anyOf titled options parse.
        let params: JSONValue = .object([
            "mode": .string("form"),
            "message": .string("Clarify implementation choices"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q10": .object([
                        "type": .string("string"),
                        "title": .string("Notes"),
                        "description": .string("Extra context?"),
                    ]),
                    "q0": .object([
                        "type": .string("string"),
                        "title": .string("Architecture"),
                        "description": .string("Which database architecture?"),
                        "oneOf": .array([
                            .object(["const": .string("pg"), "title": .string("PostgreSQL"), "description": .string("Relational")]),
                            .object(["const": .string("mongo"), "title": .string("MongoDB")]),
                        ]),
                    ]),
                    "q0_other": .object([
                        "type": .string("string"),
                        "title": .string("Other architecture"),
                    ]),
                    "q1": .object([
                        "type": .string("array"),
                        "title": .string("Targets"),
                        "description": .string("Which platforms to ship?"),
                        "items": .object([
                            "anyOf": .array([
                                .object(["const": .string("ios"), "title": .string("iOS")]),
                                .object(["const": .string("mac"), "title": .string("macOS")]),
                            ]),
                        ]),
                    ]),
                    "q1_other": .object([
                        "type": .string("string"),
                        "title": .string("Other target"),
                    ]),
                ]),
            ]),
        ])

        let form = try XCTUnwrap(AntigravityDriver.parseAskQuestionElicitationForm(from: params))
        XCTAssertEqual(form.questions.map(\.id), ["q0", "q1", "q10"])
        XCTAssertEqual(form.questions[0].header, "Architecture")
        XCTAssertEqual(form.questions[0].question, "Which database architecture?")
        XCTAssertFalse(form.questions[0].isMultiSelect)
        XCTAssertEqual(form.questions[0].companionOtherFieldID, "q0_other")
        XCTAssertEqual(form.questions[0].options.map(\.id), ["pg", "mongo"])
        XCTAssertEqual(form.questions[0].options.map(\.label), ["PostgreSQL", "MongoDB"])

        XCTAssertTrue(form.questions[1].isMultiSelect)
        XCTAssertEqual(form.questions[1].companionOtherFieldID, "q1_other")
        XCTAssertEqual(form.questions[1].options.map(\.id), ["ios", "mac"])
        XCTAssertTrue(form.questions[2].options.isEmpty)

        // Single-select none chosen + custom "Other", Multi-select none chosen + custom "Other":
        let customOnlyResp = AntigravityDriver.buildAskQuestionElicitationResponse(
            form: form,
            answers: [
                "q0": ["SQLite embedded"],
                "q1": ["visionOS"],
                "q10": ["Ship in v2"],
            ]
        )
        XCTAssertEqual(customOnlyResp["action"]?.stringValue, "accept")
        XCTAssertNil(customOnlyResp["content"]?["q0"])
        XCTAssertEqual(customOnlyResp["content"]?["q0_other"]?.stringValue, "SQLite embedded")
        XCTAssertEqual(customOnlyResp["content"]?["q1_other"]?.stringValue, "visionOS")
        XCTAssertEqual(customOnlyResp["content"]?["q10"]?.stringValue, "Ship in v2")

        // Multi-select preset + custom "Other" together:
        let combinedResp = AntigravityDriver.buildAskQuestionElicitationResponse(
            form: form,
            answers: [
                "q0": ["PostgreSQL"],
                "q1": ["ios", "Linux"],
            ]
        )
        XCTAssertEqual(combinedResp["content"]?["q0"]?.stringValue, "pg")
        XCTAssertEqual(combinedResp["content"]?["q1"]?.arrayValue?.compactMap(\.stringValue), ["ios"])
        XCTAssertEqual(combinedResp["content"]?["q1_other"]?.stringValue, "Linux")

        // 2. Plain enum without *_other companion still accepts custom text when user chooses none of the presets.
        let plainParams: JSONValue = .object([
            "mode": .string("form"),
            "requestedSchema": .object([
                "properties": .object([
                    "choice": .object(["type": .string("string"), "enum": .array([.string("A"), .string("B")])]),
                    "tags": .object(["type": .string("array"), "items": .object(["type": .string("string"), "enum": .array([.string("X"), .string("Y")])])]),
                ]),
            ]),
        ])
        let plainForm = try XCTUnwrap(AntigravityDriver.parseAskQuestionElicitationForm(from: plainParams))
        let plainResp = AntigravityDriver.buildAskQuestionElicitationResponse(
            form: plainForm,
            answers: ["choice": ["Custom C"], "tags": ["Custom Z"]]
        )
        XCTAssertEqual(plainResp["content"]?["choice"]?.stringValue, "Custom C")
        XCTAssertEqual(plainResp["content"]?["tags"]?.arrayValue?.compactMap(\.stringValue), ["Custom Z"])
    }

    // MARK: - OpenCode question.asked & Direct HTTP API Native ask_question Tool Loop

    func testOpenCodeQuestionAskedAndHTTPModelAPIAskQuestionToolLoop() async throws {
        // 1. OpenCode v2 SSE `question.asked` parses single & multi select questions cleanly.
        let ocPayload = JSONValue.object([
            "type": .string("question.asked"),
            "properties": .object([
                "id": .string("que_123"),
                "sessionID": .string("ses_1"),
                "questions": .array([
                    .object([
                        "header": .string("Scope"),
                        "question": .string("Which components?"),
                        "multiple": .bool(true),
                        "custom": .bool(true),
                        "options": .array([
                            .object(["label": .string("UI"), "description": .string("SwiftUI views")]),
                            .object(["label": .string("Backend")]),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let ocParsed = OpenCodeDriver.parseSSEEventPayload(ocPayload)
        XCTAssertEqual(ocParsed.sessionID, "ses_1")
        XCTAssertEqual(ocParsed.deltas.count, 1)
        if case let .userInputRequested(id, _, questions) = ocParsed.deltas[0] {
            XCTAssertEqual(id, "que_123")
            XCTAssertEqual(questions.count, 1)
            XCTAssertTrue(questions[0].isMultiSelect)
            XCTAssertTrue(questions[0].allowCustomAnswer)
            XCTAssertEqual(questions[0].options.map(\.label), ["UI", "Backend"])
        } else {
            XCTFail("Expected userInputRequested delta for question.asked")
        }

        // 2. Direct OpenAI-compatible HTTP driver exposes ask_question tool, suspends for user custom answer, and continues streaming.
        let dir = try makeTempDir("http-ask-question")
        let portFile = dir.appendingPathComponent("port.txt")
        let serverScript = #"""
import http.server
import json
import sys
import threading

port_file = sys.argv[1]
requests_seen = []

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        requests_seen.append(body)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        if len(requests_seen) == 1:
            args = json.dumps({
                "title": "Pick Stack",
                "questions": [{
                    "id": "stack",
                    "header": "Backend",
                    "question": "Which runtime?",
                    "is_multi_select": False,
                    "options": [{"label": "Go"}, {"label": "Rust"}]
                }]
            })
            frames = [
                {"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_q1", "type": "function", "function": {"name": "ask_question", "arguments": args[:25]}}]}}]},
                {"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": args[25:]}}]}}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]}
            ]
            for f in frames:
                self.wfile.write(("data: " + json.dumps(f) + "\n\n").encode("utf-8"))
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        else:
            tool_msgs = [m for m in body.get("messages", []) if m.get("role") == "tool"]
            reply = "Answered:" + (tool_msgs[-1].get("content", "") if tool_msgs else "missing")
            frames = [
                {"choices": [{"index": 0, "delta": {"content": reply}}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}
            ]
            for f in frames:
                self.wfile.write(("data: " + json.dumps(f) + "\n\n").encode("utf-8"))
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as pf:
    pf.write(str(server.server_address[1]))
server.serve_forever()
"""#
        let scriptURL = try makeExecutable(serverScript, name: "mock_openai_ask.py", in: dir)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptURL.path, portFile.path]
        try proc.run()
        defer { proc.terminate() }

        let deadline = Date().addingTimeInterval(3.0)
        var port: Int?
        while Date() < deadline {
            if let str = try? String(contentsOf: portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let p = Int(str) {
                port = p
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let resolvedPort = try XCTUnwrap(port)

        let cfg = ProviderInstanceConfig(
            id: "local-openai-ask",
            kind: .openAIAPI,
            label: "Local OpenAI",
            authMethod: .none,
            endpointURL: URL(string: "http://127.0.0.1:\(resolvedPort)/v1"),
            apiProtocol: .openAIChat
        )
        let driver = OpenAICompatibleAPIDriver()
        let session = try await driver.startSession(
            config: cfg,
            cwd: dir,
            resumeSessionID: nil,
            runtimeMode: .autoAcceptEdits,
            modelSelection: ModelSelection(provider: .openAIAPI, modelID: "gpt-5")
        )
        let collector = ACPTestDeltaCollector()
        let sendTask = Task {
            try await session.sendPrompt(
                "Help me configure",
                attachments: [],
                interactionMode: .default,
                runtimeMode: .autoAcceptEdits,
                modelSelection: nil
            ) { delta in
                Task { await collector.append(delta) }
            }
        }

        // Wait for ask_question userInputRequested delta, then submit a pure custom "Other" answer.
        var askedReq: (id: String, questions: [UserInputQuestion])?
        let reqDeadline = Date().addingTimeInterval(4.0)
        while Date() < reqDeadline {
            if let req = await collector.firstUserInputRequest() {
                askedReq = req
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let req = try XCTUnwrap(askedReq)
        XCTAssertEqual(req.questions.map(\.id), ["stack"])
        XCTAssertEqual(req.questions[0].options.map(\.label), ["Go", "Rust"])

        try await session.respondToUserInput(requestID: req.id, answers: ["stack": ["Swift on Linux"]])
        try await sendTask.value
        try await Task.sleep(nanoseconds: 40_000_000)

        let text = await collector.messageText()
        XCTAssertTrue(text.contains("Swift on Linux"), "Expected final streamed reply to include user's custom answer, got: \(text)")
        let reasons = await collector.turnCompletedReasons()
        XCTAssertEqual(reasons, ["end_turn"])

        await session.close()
    }

    // MARK: - Subagent Detection, Detached Transcript Sync & Cross-Provider Subagent Deltas

    func testAntigravitySubagentClassificationTranscriptParsingAndDetachedScan() throws {
        // 1. Live ACP `invoke_subagent` starts as `.running` even when initial ACK is `"completed"`.
        let launchUpdate: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call_16890841279476851765"),
                "title": .string("Running invoke_subagent"),
                "kind": .string("other"),
                "rawInput": .object([
                    "Role": .string("HelloWorld 测试助手"),
                    "TypeName": .string("self"),
                    "Prompt": .string("请直接回复 helloworld"),
                ]),
            ]),
        ])
        let launchDeltas = AntigravityDriver.parseSessionUpdate(launchUpdate)
        XCTAssertEqual(launchDeltas.count, 1)
        guard case let .subagentUpdated(startPayload) = launchDeltas[0] else {
            return XCTFail("Expected .subagentUpdated from Running invoke_subagent")
        }
        XCTAssertEqual(startPayload.subagentID, "call_16890841279476851765")
        XCTAssertEqual(startPayload.role, "HelloWorld 测试助手")
        XCTAssertEqual(startPayload.agentType, "self")
        XCTAssertEqual(startPayload.status, .running)

        let ackUpdate: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("call_16890841279476851765"),
                "title": .string("Running invoke_subagent"),
                "kind": .string("other"),
                "status": .string("completed"),
                "rawOutput": .string("Created the following subagent:\n{\"conversationId\":\"b0e5d3d9-9137-4f86-ab6d-3b058b051812\"}\nThe subagent will send you a message."),
            ]),
        ])
        let ackDeltas = AntigravityDriver.parseSessionUpdate(ackUpdate)
        guard case let .subagentUpdated(ackPayload) = ackDeltas.first else {
            return XCTFail("Expected .subagentUpdated on launch ACK")
        }
        XCTAssertEqual(ackPayload.childSessionID, "b0e5d3d9-9137-4f86-ab6d-3b058b051812")
        XCTAssertEqual(ackPayload.status, .running)

        // MCP lookalikes with `_meta.is_mcp_tool_call: true` must stay ordinary tools.
        let mcpLookalike: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("mcp-call-1"),
                "title": .string("Running invoke_subagent"),
                "kind": .string("other"),
                "_meta": .object(["is_mcp_tool_call": .bool(true)]),
            ]),
        ])
        let mcpDeltas = AntigravityDriver.parseSessionUpdate(mcpLookalike)
        guard case .toolCallStarted = mcpDeltas.first else {
            return XCTFail("Expected MCP lookalike to remain ordinary toolCallStarted")
        }

        // Swarm `action: "add"` with multiple tasks classifies cleanly into `@worker-1`, `@worker-2`.
        let swarmUpdate: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call_swarm_1"),
                "title": .string("Run swarm"),
                "kind": .string("other"),
                "rawInput": .object([
                    "action": .string("add"),
                    "name": .string("reviewer"),
                    "brief": .string("Audit module"),
                    "tasks": .array([.string("Part A"), .string("Part B")]),
                    "model": .string("gemini-4-hydrogen-high"),
                ]),
            ]),
        ])
        let swarmDeltas = AntigravityDriver.parseSessionUpdate(swarmUpdate)
        XCTAssertEqual(swarmDeltas.count, 2)
        if case let .subagentUpdated(w1) = swarmDeltas[0],
           case let .subagentUpdated(w2) = swarmDeltas[1] {
            XCTAssertEqual(w1.role, "@reviewer-1")
            XCTAssertEqual(w2.role, "@reviewer-2")
            XCTAssertEqual(w1.agentType, "swarm")
            XCTAssertEqual(w2.modelID, "gemini-4-hydrogen-high")
        } else {
            XCTFail("Expected two swarm .subagentUpdated deltas")
        }

        // 2. Full on-disk detached brain directory scan (`subagents/*.json` + child `transcript.jsonl` + parent inbox).
        let profileDir = try makeTempDir("dif-agy-subagent")
        let rootID = "b3bc38a1-fa7f-492d-8939-835debe6acfc"
        let childID = "b0e5d3d9-9137-4f86-ab6d-3b058b051812"
        let fm = FileManager.default
        let brainBase = profileDir.appendingPathComponent("antigravity-acp/brain", isDirectory: true)
        let rootSubDir = brainBase.appendingPathComponent("\(rootID)/.system_generated/subagents", isDirectory: true)
        let rootMsgDir = brainBase.appendingPathComponent("\(rootID)/.system_generated/messages", isDirectory: true)
        let childMsgDir = brainBase.appendingPathComponent("\(childID)/.system_generated/messages", isDirectory: true)
        let childLogDir = brainBase.appendingPathComponent("\(childID)/.system_generated/logs", isDirectory: true)
        for dir in [rootSubDir, rootMsgDir, childMsgDir, childLogDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try """
        {"conversationId":"\(childID)","subagentDescriptor":{"typeName":"self","role":"HelloWorld 测试助手"},"state":"SUBAGENT_STATE_ALIVE"}
        """.write(to: rootSubDir.appendingPathComponent("\(childID).json"), atomically: true, encoding: .utf8)

        try """
        {"sender":"\(rootID)","content":"请直接回复 helloworld","sourceMetadata":{"tool":{"conversationId":"\(rootID)","toolCall":{"id":"call_16890841279476851765","name":"invoke_subagent","argumentsJson":"{\\"Prompt\\":\\"请直接回复 helloworld\\",\\"Role\\":\\"HelloWorld 测试助手\\",\\"TypeName\\":\\"self\\"}"}}}}
        """.write(to: childMsgDir.appendingPathComponent("launch.json"), atomically: true, encoding: .utf8)

        let childTranscript = """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-11-28T09:58:11Z","content":"<SYSTEM_MESSAGE>请直接回复 helloworld</SYSTEM_MESSAGE>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-28T09:58:12Z","model":"gemini-4-hydrogen-high","input_tokens":1600,"cache_read_tokens":400,"output_tokens":35,"thinking":"Bypassing extra tools to answer directly.","tool_calls":[{"name":"send_message","args":{"Recipient":"\\"\(rootID)\\"","Message":"\\"helloworld\\""}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-11-28T09:58:15Z","content":"Created At: 2026-11-28T17:58:14+08:00\\nCompleted At: 2026-11-28T17:58:15+08:00\\nMessage sent."}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-28T09:58:16Z","model":"gemini-4-hydrogen-high","input_tokens":200,"cache_read_tokens":1200,"output_tokens":10,"content":"helloworld"}
        """
        try childTranscript.write(to: childLogDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        try """
        {"sender":"\(childID)","timestamp":"2026-11-28T09:58:16Z","content":"helloworld"}
        """.write(to: rootMsgDir.appendingPathComponent("reply.json"), atomically: true, encoding: .utf8)

        let tracked = AntigravitySubagentSupport.LaunchDescriptor(
            subagentID: "call_16890841279476851765",
            parentToolCallID: "call_16890841279476851765",
            role: "HelloWorld 测试助手",
            agentType: "self",
            modelID: nil,
            prompt: "请直接回复 helloworld",
            title: "HelloWorld 测试助手",
            childSessionID: childID,
            resultText: nil,
            isSwarm: false
        )
        let scans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            knownLaunchesBySubagentID: [tracked.subagentID: tracked],
            finalize: false
        )
        XCTAssertEqual(scans.count, 1)
        let scan = scans[0]
        XCTAssertEqual(scan.update.subagentID, "call_16890841279476851765")
        XCTAssertEqual(scan.update.childSessionID, childID)
        XCTAssertEqual(scan.update.status, .completed)
        XCTAssertEqual(scan.update.modelID, "gemini-4-hydrogen-high")
        XCTAssertEqual(scan.update.resultText, "helloworld")
        XCTAssertEqual(scan.update.usage?.inputTokens, 1800)
        XCTAssertEqual(scan.update.usage?.cachedInputTokens, 1600)
        XCTAssertEqual(scan.update.usage?.outputTokens, 45)
        XCTAssertEqual(scan.update.usage?.toolCallsCount, 1)
        XCTAssertEqual(scan.transcript.assistantMarkdown, "helloworld")
        XCTAssertTrue(scan.transcript.items.contains { if case .thinking = $0.kind { return true }; return false })
        XCTAssertTrue(scan.transcript.items.contains { if case .toolCall = $0.kind { return true }; return false })
    }

    func testAntigravitySubagentStaysRunningBetweenToolResultAndNextPlannerResponse() throws {
        let profileDir = try makeTempDir("dif-agy-subagent-noflicker")
        let rootID = "aaaaaaaa-1111-2222-3333-444444444444"
        let childID = "bbbbbbbb-1111-2222-3333-444444444444"
        let fm = FileManager.default
        let brainBase = profileDir.appendingPathComponent("antigravity-acp/brain", isDirectory: true)
        let rootSubDir = brainBase.appendingPathComponent("\(rootID)/.system_generated/subagents", isDirectory: true)
        let childLogDir = brainBase.appendingPathComponent("\(childID)/.system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: rootSubDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: childLogDir, withIntermediateDirectories: true)

        try """
        {"conversationId":"\(childID)","subagentDescriptor":{"typeName":"research","role":"排查员"},"state":"SUBAGENT_STATE_ALIVE"}
        """.write(to: rootSubDir.appendingPathComponent("\(childID).json"), atomically: true, encoding: .utf8)

        // Tool step just finished with status=DONE, model is still thinking before next PLANNER_RESPONSE
        let midTurnTranscript = """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-11-28T10:00:00Z","content":"Investigate issue"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-28T10:00:01Z","model":"gemini-4-hydrogen-high","tool_calls":[{"name":"read_file","args":{"Path":"\\"/tmp/foo.swift\\""}}]}
        {"step_index":2,"source":"TOOL","type":"READ_FILE","status":"DONE","created_at":"2026-11-28T10:00:02Z","content":"file contents"}
        """
        try midTurnTranscript.write(to: childLogDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let midScans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            knownLaunchesBySubagentID: [:],
            finalize: false
        )
        XCTAssertEqual(midScans.count, 1)
        XCTAssertEqual(midScans[0].update.status, .running, "Subagent must NOT flicker to .completed while waiting for next PLANNER_RESPONSE after tool result DONE")
        XCTAssertEqual(midScans[0].transcript.statusOverride, .running)

        // After a crash/restart resume, pre-existing stalled children on disk whose transcript has not grown
        // must be skipped so they are never revived as `.running` into the resumed turn.
        let baselineSizes = AntigravitySubagentSupport.captureExistingChildTranscriptSizes(
            profileDirectory: profileDir,
            rootSessionID: rootID
        )
        XCTAssertGreaterThan(baselineSizes[childID] ?? 0, 0)
        let skippedAfterResume = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            knownLaunchesBySubagentID: [:],
            finalize: false,
            preExistingChildTranscriptSizes: baselineSizes
        )
        XCTAssertTrue(skippedAfterResume.isEmpty, "Pre-existing stalled subagent must not be revived after session resume")

        // If that historical child later receives new transcript output, it is picked up again.
        let grownTranscript = midTurnTranscript + "\n" + """
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-28T10:00:05Z","model":"gemini-4-hydrogen-high","content":"All done"}
        """
        try grownTranscript.write(to: childLogDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        let resumedWithGrowth = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            knownLaunchesBySubagentID: [:],
            finalize: false,
            preExistingChildTranscriptSizes: baselineSizes
        )
        XCTAssertEqual(resumedWithGrowth.count, 1)
        XCTAssertEqual(resumedWithGrowth[0].update.status, .completed)

        // Batch invoke_subagent ACK with status=completed must stay .running
        let batchAck: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("call_batch_1"),
                "title": .string("Running invoke_subagent"),
                "kind": .string("other"),
                "status": .string("completed"),
                "rawInput": .object([
                    "Subagents": .array([
                        .object(["Role": .string("Worker A"), "Prompt": .string("Task A")]),
                        .object(["Role": .string("Worker B"), "Prompt": .string("Task B")]),
                    ]),
                ]),
                "rawOutput": .string("Launched 2 subagents asynchronously."),
            ]),
        ])
        let batchDeltas = AntigravityDriver.parseSessionUpdate(batchAck)
        XCTAssertEqual(batchDeltas.count, 2)
        for delta in batchDeltas {
            guard case let .subagentUpdated(payload) = delta else {
                return XCTFail("Expected .subagentUpdated")
            }
            XCTAssertEqual(payload.status, .running)
        }

        // Long-thread deferred hydration & tail-first windowing helpers
        let shortThread = AgentThreadRecord(
            title: "Short",
            turns: [AgentTurnRecord(userMessage: "hi", assistantMarkdown: "hello", status: .completed)]
        )
        XCTAssertFalse(AgentTimelineScrollView.needsDeferredHydration(for: shortThread))
        let longThread = AgentThreadRecord(
            title: "Long",
            turns: (0..<20).map { i in
                AgentTurnRecord(userMessage: "q\(i)", assistantMarkdown: "answer \(i)", status: .completed)
            }
        )
        XCTAssertTrue(AgentTimelineScrollView.needsDeferredHydration(for: longThread))
        XCTAssertEqual(AgentTimelineScrollView.visibleWindowRange(totalTurns: 20, windowCount: 6), 14..<20)
    }

    func testClaudeCodexOpenCodeSubagentDeltaParsing() {
        // 1. Claude Agent tool_use + parent_tool_use_id child event + tool_result completion
        var txtMap: [String: Bool] = [:]
        var thinkMap: [String: Bool] = [:]
        var subMap: [String: SubagentUpdatePayload] = [:]

        let launchFrame: JSONValue = .object([
            "type": .string("assistant"),
            "session_id": .string("claude-ses-1"),
            "message": .object([
                "content": .array([
                    .object([
                        "type": .string("tool_use"),
                        "id": .string("toolu_sub_1"),
                        "name": .string("Agent"),
                        "input": .object([
                            "description": .string("Inspect Auth Module"),
                            "subagent_type": .string("Explore"),
                            "prompt": .string("Find auth entrypoints"),
                            "model": .string("haiku"),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let c1 = ClaudeDriver.parseStreamFrame(launchFrame, sawPartialTextByStream: &txtMap, sawPartialThinkingByStream: &thinkMap, trackedSubagentsByID: &subMap)
        guard case let .subagentUpdated(cLaunch) = c1.deltas.first else {
            return XCTFail("Expected Claude Agent tool_use to emit .subagentUpdated")
        }
        XCTAssertEqual(cLaunch.title, "Inspect Auth Module")
        XCTAssertEqual(cLaunch.role, "Explore")
        XCTAssertEqual(cLaunch.modelID, "haiku")
        XCTAssertEqual(cLaunch.status, .running)

        let childFrame: JSONValue = .object([
            "type": .string("assistant"),
            "session_id": .string("claude-ses-1"),
            "parent_tool_use_id": .string("toolu_sub_1"),
            "message": .object([
                "content": .array([
                    .object(["type": .string("text"), "text": .string("Auth starts at AuthManager.swift")]),
                ]),
            ]),
        ])
        let c2 = ClaudeDriver.parseStreamFrame(childFrame, sawPartialTextByStream: &txtMap, sawPartialThinkingByStream: &thinkMap, trackedSubagentsByID: &subMap)
        if case let .subagentChildEvent(subID, _, .messageDelta(childText)) = c2.deltas.first {
            XCTAssertEqual(subID, "toolu_sub_1")
            XCTAssertEqual(childText, "Auth starts at AuthManager.swift")
        } else {
            XCTFail("Expected .subagentChildEvent for parent_tool_use_id")
        }

        let doneFrame: JSONValue = .object([
            "type": .string("user"),
            "session_id": .string("claude-ses-1"),
            "tool_use_result": .object(["agentId": .string("agent-xyz"), "totalTokens": .int(950), "totalDurationMs": .int(840)]),
            "message": .object([
                "content": .array([
                    .object(["type": .string("tool_result"), "tool_use_id": .string("toolu_sub_1"), "content": .string("Done inspecting auth")]),
                ]),
            ]),
        ])
        let c3 = ClaudeDriver.parseStreamFrame(doneFrame, sawPartialTextByStream: &txtMap, sawPartialThinkingByStream: &thinkMap, trackedSubagentsByID: &subMap)
        guard case let .subagentUpdated(cDone) = c3.deltas.first else {
            return XCTFail("Expected completed .subagentUpdated")
        }
        XCTAssertEqual(cDone.status, .completed)
        XCTAssertEqual(cDone.childSessionID, "agent-xyz")
        XCTAssertEqual(cDone.resultText, "Done inspecting auth")
        XCTAssertEqual(cDone.usage?.totalTokens, 950)

        // 2. Codex collabAgentToolCall
        let codexDeltas = CodexDriver.parseNotification(
            method: "item/completed",
            params: .object([
                "item": .object([
                    "id": .string("collab-1"),
                    "type": .string("collabAgentToolCall"),
                    "tool": .string("spawnAgent"),
                    "prompt": .string("Run unit tests"),
                    "model": .string("gpt-5-mini"),
                    "status": .string("completed"),
                    "receiverThreadIds": .array([.string("codex-child-9")]),
                    "agentsStates": .object([
                        "codex-child-9": .object([
                            "status": .string("completed"),
                            "message": .string("All 12 tests pass"),
                        ]),
                    ]),
                ]),
            ])
        )
        guard case let .subagentUpdated(codexSub) = codexDeltas.first else {
            return XCTFail("Expected .subagentUpdated from Codex collabAgentToolCall")
        }
        XCTAssertEqual(codexSub.childSessionID, "codex-child-9")
        XCTAssertEqual(codexSub.status, .completed)
        XCTAssertEqual(codexSub.resultText, "All 12 tests pass")

        // 3. OpenCode `task` part update
        let ocTask = OpenCodeDriver.parseSSEEventPayload(.object([
            "type": .string("message.part.updated"),
            "properties": .object([
                "part": .object([
                    "id": .string("part_1"),
                    "callID": .string("call_oc_1"),
                    "sessionID": .string("oc_root"),
                    "type": .string("tool"),
                    "tool": .string("task"),
                    "state": .object([
                        "status": .string("completed"),
                        "input": .object([
                            "description": .string("Summarize diff"),
                            "prompt": .string("Summarize staged changes"),
                            "subagent_type": .string("general"),
                        ]),
                        "metadata": .object([
                            "sessionId": .string("oc_child_2"),
                        ]),
                        "output": .string("Changed 2 files"),
                    ]),
                ]),
            ]),
        ]))
        guard case let .subagentUpdated(ocSub) = ocTask.deltas.first else {
            return XCTFail("Expected OpenCode `task` part to emit .subagentUpdated")
        }
        XCTAssertEqual(ocSub.childSessionID, "oc_child_2")
        XCTAssertEqual(ocSub.title, "Summarize diff")
        XCTAssertEqual(ocSub.status, .completed)
        XCTAssertEqual(ocSub.resultText, "Changed 2 files")
    }

    func testHTTPModelAPISessionCloseBeforeAndDuringStreamDoesNotCrashInvalidSession() async throws {
        let driver = OpenAICompatibleAPIDriver()
        let config = ProviderInstanceConfig(
            id: "openai-race-test",
            kind: .openAIAPI,
            label: "Race Test",
            authMethod: .none,
            endpointURL: URL(string: "http://127.0.0.1:9/v1")!
        )

        // Race immediate `close()` against `sendPrompt` scheduling `streamTask` / `URLSession.bytes(for:)`.
        for _ in 0..<8 {
            let session = try await driver.startSession(
                config: config,
                cwd: FileManager.default.temporaryDirectory,
                resumeSessionID: nil,
                runtimeMode: .disabled,
                modelSelection: ModelSelection(provider: .openAIAPI, instanceID: config.id, modelID: "gpt-5")
            )
            let collector = ACPTestDeltaCollector()
            let sendTask = Task {
                try await session.sendPrompt(
                    "Hello",
                    attachments: [],
                    interactionMode: .default,
                    runtimeMode: .disabled,
                    modelSelection: nil
                ) { delta in
                    Task { await collector.append(delta) }
                }
            }
            await Task.yield()
            await session.close()
            _ = try? await sendTask.value
        }

        // Calling `sendPrompt` on an already-closed session must throw CancellationError rather than crash.
        let closedSession = try await driver.startSession(
            config: config,
            cwd: FileManager.default.temporaryDirectory,
            resumeSessionID: nil,
            runtimeMode: .disabled,
            modelSelection: ModelSelection(provider: .openAIAPI, instanceID: config.id, modelID: "gpt-5")
        )
        await closedSession.close()
        do {
            try await closedSession.sendPrompt(
                "After close",
                attachments: [],
                interactionMode: .default,
                runtimeMode: .disabled,
                modelSelection: nil
            ) { _ in }
            XCTFail("Expected CancellationError when sending on a closed HTTPModelAPISession")
        } catch is CancellationError {
            // Expected
        }
    }

    func testAntigravityUpdateStepsAndACPPlanParsing() throws {
        var knownTaskStepIDs: Set<String> = []

        // 1. Antigravity `update_steps` `tool_call` maps all 5 statuses and suppresses generic tool cards.
        let updateStepsCall: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call_steps_1"),
                "title": .string("Run update_steps"),
                "kind": .string("other"),
                "rawInput": .object([
                    "steps": .array([
                        .object(["status": .string("done"), "title": .string("Read contracts")]),
                        .object(["status": .string("in_progress"), "title": .string("Inspect driver")]),
                        .object(["status": .string("pending"), "title": .string("Build overlay")]),
                        .object(["status": .string("skipped"), "title": .string("Skip legacy")]),
                        .object(["status": .string("failed"), "title": .string("Retry step")]),
                    ]),
                ]),
            ]),
        ])

        let stepDeltas = AntigravityDriver.parseSessionUpdate(updateStepsCall, knownTaskStepToolCallIDs: &knownTaskStepIDs)
        XCTAssertEqual(stepDeltas.count, 1)
        guard case let .taskStepsUpdated(parsedSteps) = stepDeltas[0] else {
            return XCTFail("Expected .taskStepsUpdated from Run update_steps")
        }
        XCTAssertEqual(parsedSteps.map(\.title), [
            "Read contracts",
            "Inspect driver",
            "Build overlay",
            "Skip legacy",
            "Retry step",
        ])
        XCTAssertEqual(parsedSteps.map(\.status), [
            .done,
            .inProgress,
            .pending,
            .skipped,
            .failed,
        ])
        XCTAssertTrue(knownTaskStepIDs.contains("call_steps_1"))

        // 2. Follow-up `tool_call_update` with matching `toolCallId` (even without title/rawInput) must be suppressed cleanly.
        let completionUpdate: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("call_steps_1"),
                "status": .string("completed"),
                "rawOutput": .string("Steps updated"),
            ]),
        ])
        XCTAssertEqual(
            AntigravityDriver.parseSessionUpdate(completionUpdate, knownTaskStepToolCallIDs: &knownTaskStepIDs),
            []
        )

        // 3. Follow-up `tool_call_update` carrying JSON-string `rawInput` and `name: "update_steps"` updates steps.
        let jsonStringUpdate: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("call_steps_2"),
                "name": .string("update_steps"),
                "rawInput": .string(#"{"steps":[{"status":"done","title":"Step A"},{"status":"done","title":"Step B"}]}"#),
            ]),
        ])
        let stringDeltas = AntigravityDriver.parseSessionUpdate(jsonStringUpdate)
        guard case let .taskStepsUpdated(stringSteps) = stringDeltas.first else {
            return XCTFail("Expected .taskStepsUpdated from JSON-string rawInput")
        }
        XCTAssertEqual(stringSteps.map(\.status), [.done, .done])

        // 4. MCP lookalikes with `_meta.is_mcp_tool_call: true` remain normal tool cards.
        let mcpUpdateSteps: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("mcp-steps-1"),
                "title": .string("Run update_steps"),
                "kind": .string("other"),
                "_meta": .object(["is_mcp_tool_call": .bool(true)]),
            ]),
        ])
        let mcpDeltas = AntigravityDriver.parseSessionUpdate(mcpUpdateSteps)
        guard case .toolCallStarted = mcpDeltas.first else {
            return XCTFail("Expected MCP lookalike to stay .toolCallStarted")
        }

        // 5. Standard ACP `sessionUpdate == "plan"` notification parses `entries` with content/title, status, and priority.
        let planUpdate: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("plan"),
                "entries": .array([
                    .object([
                        "content": .string("Analyze protocol"),
                        "status": .string("completed"),
                        "priority": .string("high"),
                    ]),
                    .object([
                        "title": .string("Wire overlay view"),
                        "status": .string("in_progress"),
                        "priority": .string("medium"),
                    ]),
                    .object([
                        "content": .string("Run test suite"),
                        "status": .string("pending"),
                        "priority": .string("low"),
                    ]),
                ]),
            ]),
        ])
        let planDeltas = AntigravityDriver.parseSessionUpdate(planUpdate)
        XCTAssertEqual(planDeltas.count, 1)
        guard case let .taskStepsUpdated(planSteps) = planDeltas[0] else {
            return XCTFail("Expected .taskStepsUpdated from ACP plan notification")
        }
        XCTAssertEqual(planSteps.map(\.title), ["Analyze protocol", "Wire overlay view", "Run test suite"])
        XCTAssertEqual(planSteps.map(\.status), [.done, .inProgress, .pending])
        XCTAssertEqual(planSteps.map(\.priority), [.high, .medium, .low])

        // 6. Summary calculation reflects active step and done/total progress.
        let summary = AgentTaskStepsSummary(steps: planSteps)
        XCTAssertEqual(summary.doneCount, 1)
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.activeStep?.title, "Wire overlay view")
        XCTAssertEqual(summary.progressFraction, 1.0 / 3.0, accuracy: 0.001)
        XCTAssertFalse(summary.isAllCompleted)
        XCTAssertFalse(summary.hasFailure)

        let completedSummary = AgentTaskStepsSummary(steps: stringSteps)
        XCTAssertEqual(completedSummary.doneCount, 2)
        XCTAssertEqual(completedSummary.totalCount, 2)
        XCTAssertTrue(completedSummary.isAllCompleted)
        XCTAssertEqual(completedSummary.progressFraction, 1.0, accuracy: 0.001)
    }

    func testSwarmBoardScanningReplyResolutionTreeBuildingAndPersistence() throws {
        let profileDir = try makeTempDir("dif-agy-swarm-board")
        let rootID = "93f8c8df-082a-4939-afe7-24402848a3c0"
        let swarmDir = profileDir
            .appendingPathComponent("antigravity-acp/brain/\(rootID)/.system_generated/swarm", isDirectory: true)
        try FileManager.default.createDirectory(at: swarmDir, withIntermediateDirectories: true)

        try """
        {"version":1,"backend":"local","swarm_id":"\(rootID)","created_at":"2026-11-29T02:21:10Z"}
        """.write(to: swarmDir.appendingPathComponent("swarm.json"), atomically: true, encoding: .utf8)

        try """
        {
          "title": "DiffCode Swarm Board",
          "members": {
            "worker-a": {
              "conversation_id": "11111111-1111-1111-1111-111111111111",
              "role": "worker",
              "desired_state": "RUNNING",
              "phase": "RUNNING",
              "wake_mode": "working",
              "last_read_seq": 4,
              "killed": false,
              "model": "gemini-4-hydrogen-high"
            },
            "coordinator": {
              "conversation_id": "\(rootID)",
              "role": "coordinator",
              "desired_state": "RUNNING",
              "phase": "RUNNING",
              "wake_mode": "mentions",
              "last_read_seq": 5,
              "killed": false,
              "model": "gemini-4-hydrogen-high"
            }
          }
        }
        """.write(to: swarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)

        try """
        {
          "goal": {"title": "Build Swarm Board", "line": "Forum drawer for board messages"},
          "tasks": {"worker-a": "Implement parser", "worker-b": "Build UI"},
          "threads": [{"id": "t-board", "title": "Board UI", "goal": "Threaded replies", "tasks": ["worker-a", "worker-b"]}]
        }
        """.write(to: swarmDir.appendingPathComponent("plan.json"), atomically: true, encoding: .utf8)

        let boardLines = [
            #"{"seq":1,"agent":"coordinator","text":"@worker-a Implement parser in Sources/Foo.swift#L12 with color #1a2b3c.\n# Heading ignored","time":"2026-11-29 10:21:11","kind":"brief","request_id":"req-1"}"#,
            #"{"seq":2,"agent":"worker-a","text":"@worker-b Need UI callback signature?","time":"2026-11-29 10:22:00","request_id":"req-2"}"#,
            #"{"seq":3,"agent":"worker-b","text":"@worker-a Here is the signature!","time":"2026-11-29 10:23:00","request_id":"req-3"}"#,
            #"{"seq":4,"agent":"coordinator","text":"@worker-a Please finish verification and report back.","time":"2026-11-29 10:25:00","request_id":"req-4"}"#,
            #"{"seq":5,"agent":"worker-a","text":"@coordinator [done] Completed parser and tests.","time":"2026-11-29 10:26:00","request_id":"req-5"}"#,
            #"{"seq":6,"agent":"monitor","text":"@coordinator [stall] Follow up on #4 and #5.","time":"2026-11-29 10:27:00","request_id":"req-6"}"#,
        ].joined(separator: "\n")
        try boardLines.write(to: swarmDir.appendingPathComponent("board.jsonl"), atomically: true, encoding: .utf8)

        let state = try XCTUnwrap(AntigravitySubagentSupport.scanSwarmBoardState(
            profileDirectory: profileDir,
            rootSessionID: rootID
        ))
        XCTAssertEqual(state.swarmID, rootID)
        XCTAssertEqual(state.title, "DiffCode Swarm Board")
        XCTAssertEqual(state.members.first?.name, "coordinator")
        XCTAssertEqual(state.plan?.goalTitle, "Build Swarm Board")
        XCTAssertEqual(state.plan?.threads.first?.tasks, ["worker-a", "worker-b"])
        XCTAssertEqual(state.messages.count, 6)

        let msg1 = state.messages[0]
        XCTAssertNil(msg1.inferredParentSeq)
        XCTAssertEqual(msg1.statusTag, "brief")
        XCTAssertTrue(msg1.referencedSeqs.isEmpty, "Must ignore #L12, #1a2b3c, and markdown heading")
        XCTAssertEqual(msg1.mentions, ["worker-a"])

        let msg3 = state.messages[2]
        XCTAssertEqual(msg3.inferredParentSeq, 2, "worker-b replying to worker-a should thread under #2")

        let msg4 = state.messages[3]
        XCTAssertEqual(msg4.inferredParentSeq, 1, "Coordinator follow-up to worker-a should thread under brief #1")

        let msg5 = state.messages[4]
        XCTAssertEqual(msg5.inferredParentSeq, 4, "worker-a [done] should reply to coordinator's latest prompt #4")
        XCTAssertEqual(msg5.statusTag, "done")

        let msg6 = state.messages[5]
        XCTAssertEqual(msg6.referencedSeqs, [4, 5])
        XCTAssertEqual(msg6.inferredParentSeq, 4, "Explicit #4 citation takes precedence as primary reply target")
        XCTAssertEqual(msg6.statusTag, "stall")

        // Verify SwarmBoardTreeBuilder builds nested forum threads without losing any node.
        let threads = SwarmBoardTreeBuilder.buildThreads(from: state.messages)
        XCTAssertEqual(threads.map(\.root.seq), [1, 2])
        XCTAssertEqual(threads[0].replies.map(\.message.seq), [4, 5, 6])
        XCTAssertEqual(threads[0].replies.map(\.depth), [1, 2, 2])
        XCTAssertEqual(threads[1].replies.map(\.message.seq), [3])

        // Verify AntigravityDriver detects swarm board tool calls and skips MCP lookalikes.
        var knownTaskStepIDs: Set<String> = []
        var sawSwarm = false
        _ = AntigravityDriver.parseSessionUpdate(
            .object([
                "update": .object([
                    "sessionUpdate": .string("tool_call"),
                    "toolCallId": .string("call_post_1"),
                    "title": .string("Run post_message"),
                    "kind": .string("other"),
                    "rawInput": .object(["text": .string("@coordinator [done]")]),
                ])
            ]),
            knownTaskStepToolCallIDs: &knownTaskStepIDs,
            sawSwarmActivity: &sawSwarm
        )
        XCTAssertTrue(sawSwarm)

        var sawMCPLookalike = false
        _ = AntigravityDriver.parseSessionUpdate(
            .object([
                "update": .object([
                    "sessionUpdate": .string("tool_call"),
                    "toolCallId": .string("call_mcp_post"),
                    "title": .string("post_message"),
                    "kind": .string("other"),
                    "_meta": .object(["is_mcp_tool_call": .bool(true)]),
                ])
            ]),
            knownTaskStepToolCallIDs: &knownTaskStepIDs,
            sawSwarmActivity: &sawMCPLookalike
        )
        XCTAssertFalse(sawMCPLookalike)

        // Verify delegated child/swarm worker tool calls (`<childUUID>:<callID>` or foreign `sessionId`)
        // are filtered from the parent timeline (including child `update_steps`) while flagging child activity.
        let childSessionUUID = "ede4c122-0629-4304-909d-796f3ca9b722"
        var sawDelegatedChild = false
        var sawSwarmFromChild = false
        let childToolDeltas = AntigravityDriver.parseSessionUpdate(
            .object([
                "sessionId": .string(rootID),
                "update": .object([
                    "sessionUpdate": .string("tool_call"),
                    "toolCallId": .string("\(childSessionUUID):call_18183475732492316456"),
                    "title": .string("定位草稿标题生成与顶部显示逻辑"),
                    "kind": .string("execute"),
                ])
            ]),
            rootSessionID: rootID,
            knownTaskStepToolCallIDs: &knownTaskStepIDs,
            sawSwarmActivity: &sawSwarmFromChild,
            sawDelegatedChildActivity: &sawDelegatedChild
        )
        XCTAssertTrue(childToolDeltas.isEmpty)
        XCTAssertTrue(sawDelegatedChild)

        var sawChildStepsFlag = false
        let childStepsDeltas = AntigravityDriver.parseSessionUpdate(
            .object([
                "sessionId": .string(rootID),
                "update": .object([
                    "sessionUpdate": .string("tool_call"),
                    "toolCallId": .string("\(childSessionUUID):call_steps_1"),
                    "title": .string("Run update_steps"),
                    "kind": .string("other"),
                    "rawInput": .object([
                        "steps": .array([.object(["status": .string("in_progress"), "title": .string("Child step")])])
                    ]),
                ])
            ]),
            rootSessionID: rootID,
            knownTaskStepToolCallIDs: &knownTaskStepIDs,
            sawSwarmActivity: &sawSwarmFromChild,
            sawDelegatedChildActivity: &sawChildStepsFlag
        )
        XCTAssertTrue(childStepsDeltas.isEmpty, "Child worker update_steps must not overwrite parent steps")
        XCTAssertTrue(sawChildStepsFlag)

        var sawForeignSession = false
        let foreignSessionDeltas = AntigravityDriver.parseSessionUpdate(
            .object([
                "sessionId": .string(childSessionUUID),
                "update": .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object(["type": .string("text"), "text": .string("Worker chunk")]),
                ])
            ]),
            rootSessionID: rootID,
            knownTaskStepToolCallIDs: &knownTaskStepIDs,
            sawSwarmActivity: &sawSwarmFromChild,
            sawDelegatedChildActivity: &sawForeignSession
        )
        XCTAssertTrue(foreignSessionDeltas.isEmpty)
        XCTAssertTrue(sawForeignSession)

        // Parent's own tool call (even if prefixed with rootID) is preserved.
        var sawParentOwnAsChild = false
        let parentOwnDeltas = AntigravityDriver.parseSessionUpdate(
            .object([
                "sessionId": .string(rootID),
                "update": .object([
                    "sessionUpdate": .string("tool_call"),
                    "toolCallId": .string("\(rootID):call_parent_1"),
                    "title": .string("Coordinator check"),
                    "kind": .string("execute"),
                ])
            ]),
            rootSessionID: rootID,
            knownTaskStepToolCallIDs: &knownTaskStepIDs,
            sawSwarmActivity: &sawSwarmFromChild,
            sawDelegatedChildActivity: &sawParentOwnAsChild
        )
        XCTAssertEqual(parentOwnDeltas.count, 1)
        XCTAssertFalse(sawParentOwnAsChild)

        // Verify AlmaSubagentLiveActivity resolves distinct semantic icons/phases for subagent actions.
        XCTAssertEqual(AlmaSubagentLiveActivity.resolve(status: .pending, childThread: nil), .starting)
        XCTAssertEqual(AlmaSubagentLiveActivity.resolve(status: .waiting, childThread: nil), .waiting)

        let cmdChild = AgentThreadRecord(
            title: "@typography",
            origin: .subagent,
            turns: [
                AgentTurnRecord(
                    userMessage: "Fix typography",
                    items: [
                        AgentTurnItem(kind: .thinking(text: "Checking...", isStreaming: false, durationSeconds: 1)),
                        AgentTurnItem(kind: .toolCall(id: "t1", title: "Run tests", kind: "execute", input: "swift test", output: nil, status: .inputAvailable, segmentKey: nil, durationMs: nil)),
                    ],
                    status: .running
                )
            ],
            isRunning: true
        )
        if case let .tool(symbol, _, title) = AlmaSubagentLiveActivity.resolve(status: .running, childThread: cmdChild) {
            XCTAssertEqual(symbol, "terminal")
            XCTAssertEqual(title, "Run tests")
        } else {
            XCTFail("Expected .tool(terminal) for active execute tool call")
        }

        let readChild = AgentThreadRecord(
            title: "@scroll-fix",
            origin: .subagent,
            turns: [
                AgentTurnRecord(
                    userMessage: "Read file",
                    items: [
                        AgentTurnItem(kind: .toolCall(id: "t2", title: "AgentWorkspaceView.swift:1-50", kind: "read", input: nil, output: nil, status: .inputAvailable, segmentKey: nil, durationMs: nil)),
                    ],
                    status: .running
                )
            ],
            isRunning: true
        )
        if case let .tool(symbol, _, _) = AlmaSubagentLiveActivity.resolve(status: .running, childThread: readChild) {
            XCTAssertEqual(symbol, "doc.text")
        } else {
            XCTFail("Expected .tool(doc.text) for active read tool call")
        }

        let editChild = AgentThreadRecord(
            title: "@edit",
            origin: .subagent,
            turns: [
                AgentTurnRecord(
                    userMessage: "Edit file",
                    items: [
                        AgentTurnItem(kind: .toolCall(id: "t3", title: "Edit Theme.swift", kind: "edit", input: nil, output: nil, status: .inputStreaming, segmentKey: nil, durationMs: nil)),
                    ],
                    status: .running
                )
            ],
            isRunning: true
        )
        if case let .tool(symbol, _, _) = AlmaSubagentLiveActivity.resolve(status: .running, childThread: editChild) {
            XCTAssertEqual(symbol, "pencil.line")
        } else {
            XCTFail("Expected .tool(pencil.line) for active edit tool call")
        }

        let thinkingChild = AgentThreadRecord(
            title: "@thinker",
            origin: .subagent,
            turns: [
                AgentTurnRecord(
                    userMessage: "Analyze",
                    items: [
                        AgentTurnItem(kind: .thinking(text: "Reasoning...", isStreaming: true, durationSeconds: nil)),
                    ],
                    status: .running
                )
            ],
            isRunning: true
        )
        XCTAssertEqual(AlmaSubagentLiveActivity.resolve(status: .running, childThread: thinkingChild), .thinking)

        let respondingChild = AgentThreadRecord(
            title: "@writer",
            origin: .subagent,
            turns: [
                AgentTurnRecord(
                    userMessage: "Reply",
                    items: [
                        AgentTurnItem(kind: .markdown(text: "Here is the summary")),
                    ],
                    status: .running
                )
            ],
            isRunning: true
        )
        XCTAssertEqual(AlmaSubagentLiveActivity.resolve(status: .running, childThread: respondingChild), .responding)

        // Verify AgentThreadRecord backward-compatible decoding and swarmBoardState persistence.
        var record = AgentThreadRecord(title: "Swarm Thread", swarmBoardState: state)
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(AgentThreadRecord.self, from: encoded)
        XCTAssertEqual(decoded.swarmBoardState, state)

        record.swarmBoardState = nil
        let legacyData = try JSONEncoder().encode(record)
        var legacyDict = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        legacyDict.removeValue(forKey: "swarmBoardState")
        let legacyCleanData = try JSONSerialization.data(withJSONObject: legacyDict)
        let decodedLegacy = try JSONDecoder().decode(AgentThreadRecord.self, from: legacyCleanData)
        XCTAssertNil(decodedLegacy.swarmBoardState)
    }

    func testSwarmBoardActiveVsEndedAndWaitingMemberStates() throws {
        let profileDir = try makeTempDir("dif-agy-swarm-spinner")
        let rootID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let swarmDir = profileDir
            .appendingPathComponent("antigravity-acp/brain/\(rootID)/.system_generated/swarm", isDirectory: true)
        try FileManager.default.createDirectory(at: swarmDir, withIntermediateDirectories: true)

        try """
        {
          "title": "Spinner Test Swarm",
          "members": {
            "coordinator": {
              "conversation_id": "\(rootID)",
              "role": "coordinator",
              "desired_state": "RUNNING",
              "phase": "RUNNING",
              "wake_mode": "working",
              "killed": false
            },
            "worker-working": {
              "conversation_id": "11111111-1111-1111-1111-111111111111",
              "role": "worker",
              "desired_state": "RUNNING",
              "phase": "RUNNING",
              "wake_mode": "working",
              "killed": false
            },
            "worker-waiting": {
              "conversation_id": "22222222-2222-2222-2222-222222222222",
              "role": "worker",
              "desired_state": "RUNNING",
              "phase": "RUNNING",
              "wake_mode": "mentions",
              "killed": false
            },
            "worker-killed": {
              "conversation_id": "33333333-3333-3333-3333-333333333333",
              "role": "worker",
              "desired_state": "KILLED",
              "phase": "KILLED",
              "killed": true
            }
          }
        }
        """.write(to: swarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)

        let liveBoard = try XCTUnwrap(AntigravitySubagentSupport.scanSwarmBoardState(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            finalize: false
        ))
        XCTAssertTrue(liveBoard.hasActiveWorkers)

        let runningTurn = AgentTurnRecord(userMessage: "Run swarm", status: .running)
        let runningThread = AgentThreadRecord(
            title: "Live Swarm",
            turns: [runningTurn],
            isRunning: true,
            latestTurnStatus: .running,
            swarmBoardState: liveBoard
        )
        XCTAssertTrue(liveBoard.isRunning(in: runningThread))

        let completedTurn = AgentTurnRecord(userMessage: "Run swarm", status: .completed)
        let endedThread = AgentThreadRecord(
            title: "Ended Swarm",
            turns: [completedTurn],
            isRunning: false,
            latestTurnStatus: .completed,
            swarmBoardState: liveBoard
        )
        XCTAssertFalse(liveBoard.isRunning(in: endedThread), "Ended host thread must stop Swarm spinner even with stale board snapshot")
        XCTAssertFalse(liveBoard.isRunning(in: nil))

        // Waiting (`mentions`/`anything` even when phase == RUNNING), stopped, and coordinator-only working must NOT spin.
        let waitingWorker = SwarmMemberSnapshot(name: "worker-wait", role: "worker", phase: "RUNNING", desiredState: "RUNNING", wakeMode: "mentions", killed: false)
        let anythingWorker = SwarmMemberSnapshot(name: "worker-any", role: "worker", phase: "RUNNING", desiredState: "RUNNING", wakeMode: "anything", killed: false)
        let stoppedWorker = SwarmMemberSnapshot(name: "worker-stop", role: "worker", phase: "STOPPED", desiredState: "STOPPED", wakeMode: nil, killed: false)
        let killedWorker = SwarmMemberSnapshot(name: "worker-dead", role: "worker", phase: "RUNNING", desiredState: "RUNNING", wakeMode: "working", killed: true)
        let coordinatorWorking = SwarmMemberSnapshot(name: "coordinator", role: "coordinator", phase: "RUNNING", desiredState: "RUNNING", wakeMode: "working", killed: false)

        XCTAssertFalse(waitingWorker.isActivelyWorking)
        XCTAssertFalse(anythingWorker.isActivelyWorking)
        XCTAssertFalse(stoppedWorker.isActivelyWorking)
        XCTAssertFalse(killedWorker.isActivelyWorking)
        XCTAssertEqual(SwarmBoardFormatting.memberStatusLabel(waitingWorker), L("Waiting for mentions", "等待 @ 唤醒"))
        XCTAssertEqual(SwarmBoardFormatting.memberStatusLabel(stoppedWorker), L("Stopped", "已停止"))

        let idleBoard = SwarmBoardState(
            swarmID: rootID,
            members: [coordinatorWorking, waitingWorker, anythingWorker, stoppedWorker, killedWorker]
        )
        XCTAssertFalse(idleBoard.hasActiveWorkers)
        XCTAssertFalse(idleBoard.isRunning(in: runningThread))

        // Scanning with finalize: true settles active/parked non-killed members to STOPPED and preserves killed members.
        let finalizedBoard = try XCTUnwrap(AntigravitySubagentSupport.scanSwarmBoardState(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            finalize: true
        ))
        XCTAssertFalse(finalizedBoard.hasActiveWorkers)
        XCTAssertFalse(finalizedBoard.needsFinalization)
        let finalizedWorking = try XCTUnwrap(finalizedBoard.members.first { $0.name == "worker-working" })
        XCTAssertEqual(finalizedWorking.phase, "STOPPED")
        XCTAssertEqual(finalizedWorking.desiredState, "STOPPED")
        XCTAssertNil(finalizedWorking.wakeMode)
        let finalizedKilled = try XCTUnwrap(finalizedBoard.members.first { $0.name == "worker-killed" })
        XCTAssertTrue(finalizedKilled.killed)
    }

    func testInterleavedImageReferencesAcrossCodexClaudeAGYAndGenericACP() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DifInterleavedImg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1URL = dir.appendingPathComponent("first.png")
        let img2URL = dir.appendingPathComponent("second.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: img1URL)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03, 0x04]).write(to: img2URL)

        let att1 = ChatAttachment(kind: .image, name: "first.png", path: img1URL.path, mimeType: "image/png", byteSize: 8)
        let att2 = ChatAttachment(kind: .image, name: "second.png", path: img2URL.path, mimeType: "image/png", byteSize: 8)
        let tok1 = ImageReferenceCodec.encodeToken(ImageReference(attachment: att1, index: 1))
        let tok2 = ImageReferenceCodec.encodeToken(ImageReference(attachment: att2, index: 2))
        let prompt = "Look at \(tok1) vs \(tok2) carefully"

        // 1. AGY ACP
        let agyBlocks = try AntigravitySession.buildPromptBlocks(prompt: prompt, attachments: [att1, att2])
        XCTAssertEqual(agyBlocks.map { $0["type"]?.stringValue }, ["text", "image", "text", "image", "text"])
        XCTAssertEqual(agyBlocks[0]["text"]?.stringValue, "Look at [Image #1: first.png]")
        XCTAssertEqual(agyBlocks[1]["mimeType"]?.stringValue, "image/png")
        XCTAssertEqual(agyBlocks[2]["text"]?.stringValue, " vs [Image #2: second.png]")
        XCTAssertEqual(agyBlocks[3]["mimeType"]?.stringValue, "image/png")
        XCTAssertEqual(agyBlocks[4]["text"]?.stringValue, " carefully")

        // 2. Codex App-Server
        let codexParams = CodexDriver.makeTurnStartParams(
            threadID: "t1",
            prompt: prompt,
            attachments: [att1, att2],
            cwd: dir,
            interactionMode: .default,
            runtimeMode: .autoAcceptEdits,
            modelSelection: nil
        )
        let codexInput = codexParams["input"]?.arrayValue ?? []
        XCTAssertEqual(codexInput.map { $0["type"]?.stringValue }, ["text", "localImage", "text", "localImage", "text"])
        XCTAssertEqual(codexInput[1]["path"]?.stringValue, img1URL.path)
        XCTAssertEqual(codexInput[3]["path"]?.stringValue, img2URL.path)

        // 3. Claude Stream-JSON
        let claudeFrame = ClaudeDriver.makeUserInputFrame(prompt: prompt, sessionID: "c1", attachments: [att1, att2])
        let claudeContent = claudeFrame["message"]?["content"]?.arrayValue ?? []
        XCTAssertEqual(claudeContent.map { $0["type"]?.stringValue }, ["text", "image", "text", "image", "text"])
        XCTAssertEqual(claudeContent[0]["text"]?.stringValue, "Look at [Image #1: first.png]")
        XCTAssertEqual(claudeContent[1]["source"]?["media_type"]?.stringValue, "image/png")
        XCTAssertEqual(claudeContent[2]["text"]?.stringValue, " vs [Image #2: second.png]")
        XCTAssertEqual(claudeContent[4]["text"]?.stringValue, " carefully")

        // 4. GenericACP (codex-acp / claude-agent-acp / custom ACP)
        let acpBlocks = GenericACPSession.buildPromptBlocks(prompt: prompt, attachments: [att1, att2], supportsImages: true)
        XCTAssertEqual(acpBlocks.map { $0["type"]?.stringValue }, ["text", "image", "text", "image", "text"])
        XCTAssertEqual(acpBlocks[1]["mimeType"]?.stringValue, "image/png")
        XCTAssertFalse((acpBlocks[1]["data"]?.stringValue ?? "").isEmpty)

        // Fallback when ACP server explicitly reports promptCapabilities.image == false
        let fallbackBlocks = GenericACPSession.buildPromptBlocks(prompt: prompt, attachments: [att1, att2], supportsImages: false)
        XCTAssertEqual(fallbackBlocks.map { $0["type"]?.stringValue }, ["text", "text", "text", "text", "text"])
        XCTAssertEqual(fallbackBlocks[1]["text"]?.stringValue, "@\(img1URL.path)")
    }

    // MARK: - Pipe Deadlock, Cancellation, UTF-8 Subagent & Multi-Driver Regression Tests

    func testInteractiveLineProcessBlockedWriteTerminateDoesNotDeadlockAndDeinitKillsChild() async throws {
        let dir = try makeTempDir("pipe-deadlock")
        let pidFile = dir.appendingPathComponent("child.pid")
        let stallScript = try makeExecutable(
            """
            #!/bin/sh
            echo $$ > "\(pidFile.path)"
            sleep 30
            """,
            name: "stall-stdin",
            in: dir
        )

        let proc = try InteractiveLineProcess(
            executable: stallScript.path,
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: dir
        )

        // Fill kernel stdin pipe (>256 KB) on a background task while child never reads stdin.
        let hugeLine = Data(repeating: 0x41, count: 300_000)
        let writeTask = Task.detached(priority: .userInitiated) {
            try? proc.sendLine(hugeLine)
        }
        try await Task.sleep(nanoseconds: 150_000_000)

        let t0 = Date()
        proc.terminate()
        let termElapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(termElapsed, 0.5, "terminate() must never deadlock waiting on blocked writeLock")
        let writeDone = await withTaskGroup(of: Bool.self) { group in
            group.addTask { _ = await writeTask.value; return true }
            group.addTask { try? await Task.sleep(nanoseconds: 2_000_000_000); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(writeDone)

        // Also verify deinit automatically terminates child process so no orphan remains.
        let pidFile2 = dir.appendingPathComponent("child2.pid")
        let stallScript2 = try makeExecutable(
            """
            #!/bin/sh
            echo $$ > "\(pidFile2.path)"
            exec sleep 30
            """,
            name: "stall-deinit",
            in: dir
        )
        do {
            let scoped: InteractiveLineProcess? = try InteractiveLineProcess(
                executable: stallScript2.path,
                arguments: [],
                environment: ProcessInfo.processInfo.environment,
                workingDirectory: dir
            )
            XCTAssertNotNil(scoped)
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        if let pidStr = try? String(contentsOf: pidFile2, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr), pid > 0 {
            XCTAssertNotEqual(Darwin.kill(pid, 0), 0, "deinit must terminate child process")
        }
    }

    func testAntigravityBrowserCommandEscapesSpacesAndPreservesServiceAccountCreds() throws {
        let dir = try makeTempDir("Application Support")
        let spacedDir = dir.appendingPathComponent("DiffCode App Support", isDirectory: true)
        try fm.createDirectory(at: spacedDir, withIntermediateDirectories: true)
        let captureFile = spacedDir.appendingPathComponent("browser-capture.txt")
        let scriptURL = try makeExecutable(
            """
            #!/bin/sh
            printf '%s\\n' "$1" > "\(captureFile.path)"
            """,
            name: "browser helper.sh",
            in: spacedDir
        )

        let cmd = AntigravityDriver.makeBrowserCommand(scriptURL: scriptURL)
        XCTAssertTrue(cmd.hasPrefix("'"), "BROWSER command must single-quote paths containing spaces")
        XCTAssertTrue(cmd.hasSuffix(" %s"))

        // Execute through /bin/sh replacing %s just like CLI BROWSER launchers do.
        let invoked = cmd.replacingOccurrences(of: "%s", with: "'https://accounts.google.com/o/oauth2/auth?code=ok'")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", invoked]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let captured = try String(contentsOf: captureFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(captured, "https://accounts.google.com/o/oauth2/auth?code=ok")

        // Verify GOOGLE_APPLICATION_CREDENTIALS is preserved for oauthBusiness/agentPlatform and stripped for oauthPersonal.
        let profile = dir.appendingPathComponent("profile", isDirectory: true)
        let baseEnv = ["PATH": "/usr/bin:/bin", "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/ambient-leak.json"]
        let bizCfg = ProviderInstanceConfig(
            id: "biz",
            kind: .agy,
            authMethod: .oauthBusiness,
            environmentOverrides: [
                "GOOGLE_CLOUD_PROJECT": "proj-1",
                "GOOGLE_CLOUD_LOCATION": "us-central1",
                "GOOGLE_APPLICATION_CREDENTIALS": "/path/to/sa.json",
            ]
        )
        let bizEnv = AntigravityDriver.sanitizedEnvironment(baseEnvironment: baseEnv, config: bizCfg, profileDirectory: profile)
        XCTAssertEqual(bizEnv["GOOGLE_APPLICATION_CREDENTIALS"], "/path/to/sa.json")

        let personalCfg = ProviderInstanceConfig(id: "personal", kind: .agy, authMethod: .oauthPersonal)
        let personalEnv = AntigravityDriver.sanitizedEnvironment(baseEnvironment: baseEnv, config: personalCfg, profileDirectory: profile)
        XCTAssertNil(personalEnv["GOOGLE_APPLICATION_CREDENTIALS"])
    }

    func testAntigravitySubagentReadTailUTF8HalfCharacterAndIncrementalScanCache() throws {
        let dir = try makeTempDir("subagent-utf8-cache")
        let tailFile = dir.appendingPathComponent("transcript.jsonl")
        // Build a file whose tail slice starts mid-character and ends with a half-written 3-byte Chinese UTF-8 char ("中" = E4 B8 AD).
        var raw = Data(repeating: 0x41, count: 64)
        raw.append(contentsOf: "第一行中文记录\n第二行正常输出\n".utf8)
        raw.append(contentsOf: [0xE4, 0xB8]) // truncated 2 of 3 bytes of '中'
        try raw.write(to: tailFile)

        // Slice right into the middle of a multi-byte character AND include trailing half-char.
        let decoded = AntigravitySubagentSupport.readTailUTF8(at: tailFile, maxBytes: 30)
        XCTAssertNotNil(decoded, "readTailUTF8 must never return nil on truncated multi-byte UTF-8")
        XCTAssertTrue(decoded?.contains("第二行正常输出") == true)

        // Incremental scan cache hit & invalidation on mtime/size change.
        let profile = dir.appendingPathComponent("profile", isDirectory: true)
        let rootSID = "root-session-1"
        let childSID = "child-session-1"
        let brainRoot = profile.appendingPathComponent("antigravity-acp/brain", isDirectory: true)
        let rootSubagents = brainRoot.appendingPathComponent("\(rootSID)/.system_generated/subagents", isDirectory: true)
        let childLogs = brainRoot.appendingPathComponent("\(childSID)/.system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: rootSubagents, withIntermediateDirectories: true)
        try fm.createDirectory(at: childLogs, withIntermediateDirectories: true)

        let childTranscript = childLogs.appendingPathComponent("transcript.jsonl")
        let entry1 = #"{"type":"assistant","content":"正在分析模块"}"# + "\n"
        try Data(entry1.utf8).write(to: childTranscript)

        let launch = AntigravitySubagentSupport.LaunchDescriptor(
            subagentID: childSID,
            parentToolCallID: "tc-1",
            role: "研究员",
            agentType: "research",
            modelID: "gemini-3",
            prompt: "分析架构",
            title: "模块分析",
            childSessionID: childSID,
            resultText: nil,
            isSwarm: false
        )
        var cache = AntigravitySubagentSupport.IncrementalScanCache()
        let first = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profile,
            rootSessionID: rootSID,
            knownLaunchesBySubagentID: [childSID: launch],
            finalize: false,
            cache: &cache
        )
        XCTAssertEqual(first.count, 1)
        XCTAssertGreaterThanOrEqual(cache.transcriptCacheMisses, 1)
        let hitsBefore = cache.transcriptCacheHits

        let second = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profile,
            rootSessionID: rootSID,
            knownLaunchesBySubagentID: [childSID: launch],
            finalize: false,
            cache: &cache
        )
        XCTAssertEqual(second.count, 1)
        XCTAssertGreaterThan(cache.transcriptCacheHits, hitsBefore, "Unchanged transcript must hit IncrementalScanCache")

        // Modify file and confirm cache invalidates and picks up new content.
        let entry2 = entry1 + #"{"type":"assistant","content":"已完成全部核查"}"# + "\n"
        try Data(entry2.utf8).write(to: childTranscript)
        let missesBefore = cache.transcriptCacheMisses
        let third = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profile,
            rootSessionID: rootSID,
            knownLaunchesBySubagentID: [childSID: launch],
            finalize: true,
            cache: &cache
        )
        XCTAssertEqual(third.count, 1)
        XCTAssertGreaterThan(cache.transcriptCacheMisses, missesBefore)
    }

    func testProviderDriverErrorBilingualDescriptions() {
        let samples: [ProviderDriverError] = [
            .unavailableInAppStore,
            .notInstalled(.claude, detail: "missing binary"),
            .unsupportedVersion(.agy, version: "1.4.0", minimum: "1.5.1"),
            .configurationInvalid(.openAIAPI, detail: "bad url"),
            .authenticationRequired(.anthropicAPI, detail: "no key"),
            .transportClosed(.codex, "EOF"),
            .protocolError(.opencode, detail: "invalid json"),
            .timedOut(.pi, operation: "listModels"),
            .sessionNotStarted(.grok),
        ]

        for err in samples {
            let desc = err.errorDescription ?? ""
            XCTAssertFalse(desc.isEmpty)
            let hasCJK = desc.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            XCTAssertEqual(hasCJK, Localization.isChinese, "ProviderDriverError.\(err) should match active locale")
        }
    }

    func testHTTPImageCacheOversizedPrecheckBoundedTextAndToolCallFixes() throws {
        let dir = try makeTempDir("http-img-cache")
        let imgURL = dir.appendingPathComponent("sample.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
        try pngBytes.write(to: imgURL)
        let att = ChatAttachment(kind: .image, name: "sample.png", path: imgURL.path, mimeType: "image/png")

        let cache = ProviderEncodedImageCache()
        let enc1 = try ProviderAttachmentEncoder.encodeImage(for: att, maxBytes: 1024, cache: cache)
        let enc2 = try ProviderAttachmentEncoder.encodeImage(for: att, maxBytes: 1024, cache: cache)
        XCTAssertEqual(enc1, enc2)
        let stats = cache.stats
        XCTAssertEqual(stats.misses, 1)
        XCTAssertEqual(stats.hits, 1)

        // Oversized image must be rejected via pre-read attributes check.
        XCTAssertThrowsError(try ProviderAttachmentEncoder.encodeImage(for: att, maxBytes: 4, cache: cache))

        // Bounded text read accepts files <= maxBytes and skips huge files without reading them into memory.
        let okTextURL = dir.appendingPathComponent("ok64k.txt")
        try Data(repeating: 0x61, count: 64_000).write(to: okTextURL)
        XCTAssertEqual(ProviderAttachmentEncoder.readBoundedTextFile(at: okTextURL.path, maxBytes: 64_000)?.utf8.count, 64_000)
        let bigTextURL = dir.appendingPathComponent("big.txt")
        try Data(repeating: 0x61, count: 100_000).write(to: bigTextURL)
        XCTAssertNil(ProviderAttachmentEncoder.readBoundedTextFile(at: bigTextURL.path, maxBytes: 64_000))

        // Duplicate streamed function name deduplication (proxies repeating full name on each chunk).
        XCTAssertEqual(
            HTTPStreamToolCallAccumulator.mergeStreamedFunctionName(existing: "ask_question", incoming: "ask_question"),
            "ask_question"
        )
        XCTAssertEqual(
            HTTPStreamToolCallAccumulator.mergeStreamedFunctionName(existing: "ask_", incoming: "question"),
            "ask_question"
        )
        XCTAssertEqual(
            HTTPStreamToolCallAccumulator.mergeStreamedFunctionName(existing: "ask_", incoming: "ask_question"),
            "ask_question"
        )

        // Responses multi-tool calls must preserve emission order rather than Swift Dictionary hash order.
        var acc = HTTPStreamToolCallAccumulator()
        _ = acc.ingestOpenAIFrame(
            payload: #"{"type":"response.output_item.added","item":{"type":"function_call","id":"item_z","call_id":"call_1","name":"tool_first","arguments":"{}"}}"#,
            wireProtocol: .openAIResponses,
            eventName: nil
        )
        _ = acc.ingestOpenAIFrame(
            payload: #"{"type":"response.output_item.added","item":{"type":"function_call","id":"item_a","call_id":"call_2","name":"tool_second","arguments":"{}"}}"#,
            wireProtocol: .openAIResponses,
            eventName: nil
        )
        _ = acc.ingestOpenAIFrame(
            payload: #"{"type":"response.output_item.added","item":{"type":"function_call","id":"item_m","call_id":"call_3","name":"tool_third","arguments":"{}"}}"#,
            wireProtocol: .openAIResponses,
            eventName: nil
        )
        let orderedCalls = acc.collectedToolCalls(for: .openAIResponses)
        XCTAssertEqual(orderedCalls.map(\.name), ["tool_first", "tool_second", "tool_third"])
    }

    func testClaudePrimaryModelContextWindowAndIsolatedHomeSlashCommands() async throws {
        let usage: [String: JSONValue] = [
            "claude-haiku-4-5": .object(["contextWindow": .int(200_000), "inputTokens": .int(500), "outputTokens": .int(100)]),
            "claude-sonnet-4-6": .object(["contextWindow": .int(1_000_000), "inputTokens": .int(12_000), "outputTokens": .int(3_000)]),
        ]
        XCTAssertEqual(
            ClaudeDriver.resolvePrimaryModelContextWindow(from: usage, preferredModelID: "claude-sonnet-4-6"),
            1_000_000
        )
        XCTAssertEqual(
            ClaudeDriver.resolvePrimaryModelContextWindow(from: usage, preferredModelID: nil),
            1_000_000
        )

        let dir = try makeTempDir("claude-isolated-home")
        let cmdDir = dir.appendingPathComponent("commands", isDirectory: true)
        try fm.createDirectory(at: cmdDir, withIntermediateDirectories: true)
        try Data("---\ndescription: Custom isolated command\n---\nRun check\n".utf8)
            .write(to: cmdDir.appendingPathComponent("isolated-check.md"))

        let driver = ClaudeDriver(searchPaths: [])
        let cfg = ProviderInstanceConfig(
            id: "claude-iso",
            kind: .claude,
            isolatedHomePath: dir.path
        )
        let commands = await driver.listSlashCommands(config: cfg, cwd: nil)
        XCTAssertTrue(commands.contains(where: { $0.name == "isolated-check" }))
    }

    func testSSEFrameParserMaxLineCapAndProviderPrimitives() async throws {
        // Oversized line is safely discarded without OOM while following frames still parse cleanly.
        var parser = SSEFrameParser(maxLineBytes: 1024, maxEventDataBytes: 4096)
        let hugeBadLine = "data: " + String(repeating: "x", count: 2048) + "\n\n"
        let goodFrame = "event: message\ndata: {\"ok\":true}\n\n"
        let frames = parser.append(Data((hugeBadLine + goodFrame).utf8))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.event, "message")
        XCTAssertEqual(frames.first?.data, "{\"ok\":true}")

        // ProviderTurnCompletionGate handles early completion before register() without hanging.
        actor GateBox {
            var gate = ProviderTurnCompletionGate<String?>()
            func runEarly() async throws -> String? {
                gate.beginTurn()
                gate.complete(.success("end_turn"))
                return try await withCheckedThrowingContinuation { cont in
                    gate.register(cont)
                }
            }
        }
        let reason = try await GateBox().runEarly()
        XCTAssertEqual(reason, "end_turn")
    }

    func testAntigravitySubagentDistinguishesCompletedSwarmKillMidwayCancelAndErrorInterruption() throws {
        let profileDir = try makeTempDir("dif-agy-subagent-status-distinction")
        let rootID = "380e0d8a-6eb3-42ff-aabf-d8745df284fd"
        let completedSwarmChildID = "6282fce8-57a4-4098-8cd5-cc1bcf295792"
        let midwayKilledChildID = "6673aaca-f67d-4bf0-bfb3-75721001d756"
        let round2InterruptedChildID = "e90904a7-b7b3-4fab-ba72-3ce26c451068"
        let errorInterruptedChildID = "0cd835d2-9174-4263-9dff-43c12026313a"
        let blockedKilledChildID = "11111111-2222-3333-4444-555555555555"

        let fm = FileManager.default
        let brainBase = profileDir.appendingPathComponent("antigravity-acp/brain", isDirectory: true)
        let rootSubDir = brainBase.appendingPathComponent("\(rootID)/.system_generated/subagents", isDirectory: true)
        let swarmDir = brainBase.appendingPathComponent("\(rootID)/.system_generated/swarm", isDirectory: true)
        try fm.createDirectory(at: rootSubDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: swarmDir, withIntermediateDirectories: true)

        for cid in [completedSwarmChildID, midwayKilledChildID, round2InterruptedChildID, errorInterruptedChildID, blockedKilledChildID] {
            let logDir = brainBase.appendingPathComponent("\(cid)/.system_generated/logs", isDirectory: true)
            try fm.createDirectory(at: logDir, withIntermediateDirectories: true)
            try """
            {"conversationId":"\(cid)","subagentDescriptor":{"typeName":"worker","role":"Swarm Worker"},"state":"SUBAGENT_STATE_KILLED"}
            """.write(to: rootSubDir.appendingPathComponent("\(cid).json"), atomically: true, encoding: .utf8)
        }

        try """
        {
          "title": "Distinction Swarm",
          "members": {
            "coordinator": {"conversation_id": "\(rootID)", "role": "coordinator", "desired_state": "RUNNING", "phase": "RUNNING", "killed": false},
            "worker-done": {"conversation_id": "\(completedSwarmChildID)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "worker-mid": {"conversation_id": "\(midwayKilledChildID)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "worker-r2": {"conversation_id": "\(round2InterruptedChildID)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "worker-err": {"conversation_id": "\(errorInterruptedChildID)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "worker-blocked": {"conversation_id": "\(blockedKilledChildID)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true}
          }
        }
        """.write(to: swarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)

        let boardLines = [
            #"{"seq":1,"agent":"coordinator","text":"@worker-done @worker-mid @worker-r2 @worker-err @worker-blocked start","time":"2026-12-02 14:15:00","kind":"brief"}"#,
            #"{"seq":2,"agent":"worker-done","text":"@coordinator [done] 已完成全部修复并提交。","time":"2026-12-02 14:28:15"}"#,
            #"{"seq":3,"agent":"worker-r2","text":"@coordinator [done] 第一轮完成。","time":"2026-12-02 14:20:00"}"#,
            #"{"seq":4,"agent":"coordinator","text":"@worker-r2 请补充第二轮复查。","time":"2026-12-02 14:22:00"}"#,
            #"{"seq":5,"agent":"worker-blocked","text":"@coordinator [blocked] 需要确认配置后再继续。","time":"2026-12-02 14:23:00"}"#,
        ].joined(separator: "\n")
        try boardLines.write(to: swarmDir.appendingPathComponent("board.jsonl"), atomically: true, encoding: .utf8)

        // 1. Finished worker (`post_message` + `swarm_wait` DONE) then cleaned up (`KILLED`) -> `.completed` with board `[done]` text.
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:00Z","content":"正在等待局部编译检查结果"}
        {"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:28:08Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [done] 已完成全部修复并提交。\\""}},{"name":"swarm_wait","args":{"since":"1"}}]}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:28:15Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":2}"}
        {"step_index":4,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:28:15Z","content":"Waiting for a message that calls on you by name."}
        """.write(to: brainBase.appendingPathComponent("\(completedSwarmChildID)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        // 2. Worker killed mid-tool-execution (`run_command` never finished) -> `.cancelled`.
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:16:00Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build"}}]}
        """.write(to: brainBase.appendingPathComponent("\(midwayKilledChildID)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        // 3. Worker finished Round 1, woke up for Round 2, then got killed after `read_file` before reporting -> `.cancelled`.
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:00Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [done] 第一轮完成。\\""}},{"name":"swarm_wait","args":{"since":"1"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:20:01Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":3}"}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:20:01Z","content":"Waiting for a message"}
        {"step_index":4,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:22:01Z","content":"<SYSTEM_MESSAGE>请补充第二轮复查</SYSTEM_MESSAGE>"}
        {"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:22:05Z","tool_calls":[{"name":"read_file","args":{"Path":"/tmp/a.swift"}}]}
        {"step_index":6,"source":"TOOL","type":"READ_FILE","status":"DONE","created_at":"2026-12-02T14:22:06Z","content":"ok"}
        """.write(to: brainBase.appendingPathComponent("\(round2InterruptedChildID)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        // 4. Worker emitted partial narration + open tool, then crashed with `ERROR_MESSAGE` (and was later KILLED) -> `.failed` with errorMessage.
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:16:00Z","content":"正在排查问题","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build"}}]}
        {"step_index":2,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"ERROR","created_at":"2026-12-02T14:16:10Z","error":"Upstream transport closed unexpectedly"}
        """.write(to: brainBase.appendingPathComponent("\(errorInterruptedChildID)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        // 5. Worker posted `[blocked]` and parked, then got killed without completing -> `.cancelled`.
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:23:00Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [blocked] 需要确认配置后再继续。\\""}},{"name":"swarm_wait","args":{"since":"1"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:23:01Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":5}"}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:23:01Z","content":"Waiting for a message"}
        """.write(to: brainBase.appendingPathComponent("\(blockedKilledChildID)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        let scans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: rootID,
            knownLaunchesBySubagentID: [:],
            finalize: false
        )
        let byChild = Dictionary(uniqueKeysWithValues: scans.compactMap { snap in
            snap.update.childSessionID.map { ($0, snap) }
        })

        XCTAssertEqual(byChild[completedSwarmChildID]?.update.status, .completed)
        XCTAssertEqual(byChild[completedSwarmChildID]?.update.resultText, "@coordinator [done] 已完成全部修复并提交。")
        XCTAssertEqual(byChild[midwayKilledChildID]?.update.status, .cancelled)
        XCTAssertEqual(byChild[round2InterruptedChildID]?.update.status, .cancelled)
        XCTAssertEqual(byChild[errorInterruptedChildID]?.update.status, .failed)
        XCTAssertEqual(byChild[errorInterruptedChildID]?.update.errorMessage, "Upstream transport closed unexpectedly")
        XCTAssertEqual(byChild[blockedKilledChildID]?.update.status, .cancelled)

        // Also verify non-swarm child mid-turn when parent turn is cancelled vs failed vs completed.
        let nonSwarmRoot = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let aliveInterruptedChild = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        let aliveRootSubDir = brainBase.appendingPathComponent("\(nonSwarmRoot)/.system_generated/subagents", isDirectory: true)
        let aliveChildLogDir = brainBase.appendingPathComponent("\(aliveInterruptedChild)/.system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: aliveRootSubDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: aliveChildLogDir, withIntermediateDirectories: true)
        try """
        {"conversationId":"\(aliveInterruptedChild)","subagentDescriptor":{"typeName":"research","role":"调研"},"state":"SUBAGENT_STATE_ALIVE"}
        """.write(to: aliveRootSubDir.appendingPathComponent("\(aliveInterruptedChild).json"), atomically: true, encoding: .utf8)
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:00:00Z","content":"Investigate"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:00:01Z","tool_calls":[{"name":"read_file","args":{"Path":"/tmp/x.swift"}}]}
        {"step_index":2,"source":"TOOL","type":"READ_FILE","status":"DONE","created_at":"2026-12-02T14:00:02Z","content":"contents"}
        """.write(to: aliveChildLogDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let parentCancelled = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: nonSwarmRoot,
            knownLaunchesBySubagentID: [:],
            finalize: true,
            parentTurnWasCancelled: true,
            parentTurnDidFail: false
        )
        XCTAssertEqual(parentCancelled.first?.update.status, .cancelled)

        let parentFailed = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: nonSwarmRoot,
            knownLaunchesBySubagentID: [:],
            finalize: true,
            parentTurnWasCancelled: false,
            parentTurnDidFail: true
        )
        XCTAssertEqual(parentFailed.first?.update.status, .failed)

        // Verify background task placeholder (`status: RUNNING`) followed by SYSTEM_MESSAGE wakeup + `[done]` completes cleanly,
        // whereas killing while still waiting on the background task resolves to `.cancelled`.
        let bgRoot = "cccccccc-cccc-cccc-cccc-cccccccccccc"
        let bgFinishedChild = "dddddddd-dddd-dddd-dddd-dddddddddddd"
        let bgStalledChild = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
        let bgSubDir = brainBase.appendingPathComponent("\(bgRoot)/.system_generated/subagents", isDirectory: true)
        let bgSwarmDir = brainBase.appendingPathComponent("\(bgRoot)/.system_generated/swarm", isDirectory: true)
        try fm.createDirectory(at: bgSubDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: bgSwarmDir, withIntermediateDirectories: true)
        for cid in [bgFinishedChild, bgStalledChild] {
            try fm.createDirectory(at: brainBase.appendingPathComponent("\(cid)/.system_generated/logs", isDirectory: true), withIntermediateDirectories: true)
            try """
            {"conversationId":"\(cid)","subagentDescriptor":{"typeName":"worker","role":"Swarm Worker"},"state":"SUBAGENT_STATE_KILLED"}
            """.write(to: bgSubDir.appendingPathComponent("\(cid).json"), atomically: true, encoding: .utf8)
        }
        try """
        {
          "title": "BG Swarm",
          "members": {
            "coordinator": {"conversation_id": "\(bgRoot)", "role": "coordinator", "desired_state": "RUNNING", "phase": "RUNNING", "killed": false},
            "bg-done": {"conversation_id": "\(bgFinishedChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "bg-stalled": {"conversation_id": "\(bgStalledChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true}
          }
        }
        """.write(to: bgSwarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)
        try #"{"seq":1,"agent":"bg-done","text":"@coordinator [done] 后台构建已完成。","time":"2026-12-02 14:30:00"}"#
            .write(to: bgSwarmDir.appendingPathComponent("board.jsonl"), atomically: true, encoding: .utf8)
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:20:00Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:05Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"RUNNING","created_at":"2026-12-02T14:20:10Z","content":"Tool is running as a background task with task id: task-1"}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:11Z","content":"正在等待编译结果。"}
        {"step_index":4,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:21:00Z","content":"<SYSTEM_MESSAGE>Task id \\"task-1\\" finished</SYSTEM_MESSAGE>"}
        {"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:21:10Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [done] 后台构建已完成。\\""}},{"name":"swarm_wait","args":{"since":"1"}}]}
        {"step_index":6,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:21:12Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":1}"}
        {"step_index":7,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:21:12Z","content":"Waiting for a message"}
        """.write(to: brainBase.appendingPathComponent("\(bgFinishedChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:20:00Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:05Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"RUNNING","created_at":"2026-12-02T14:20:10Z","content":"Tool is running as a background task with task id: task-2"}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:11Z","content":"正在等待编译结果。"}
        """.write(to: brainBase.appendingPathComponent("\(bgStalledChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        let bgScans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: bgRoot,
            knownLaunchesBySubagentID: [:],
            finalize: false
        )
        let bgByChild = Dictionary(uniqueKeysWithValues: bgScans.compactMap { snap in
            snap.update.childSessionID.map { ($0, snap) }
        })
        XCTAssertEqual(bgByChild[bgFinishedChild]?.update.status, .completed)
        XCTAssertEqual(bgByChild[bgStalledChild]?.update.status, .cancelled)

        // Reviewer regression cases:
        // (1) Round 2 interrupted worker whose members.json still retains `wake_mode: "mentions"` (live & killed)
        // (2) `[blocked]` worker with `wake_mode: "waiting"` / nil and `killed: false` on `finalize: true` -> `.cancelled`
        // (3) Regular `invoke_subagent` calling `send_message` without fresh inbox reply / final response on `finalize: true` -> `.cancelled`
        // (4) Swarm worker posting `[error]` followed by a closing text-only `PLANNER_RESPONSE` -> `.failed`
        // (5) Two concurrent background tasks (`task-a`, `task-b`) where only `task-a` finishes before kill -> `.cancelled`
        let regRoot = "f0f0f0f0-1111-2222-3333-444444444444"
        let r2StickyWakeChild = "f1111111-1111-2222-3333-444444444444"
        let blockedNoKillChild = "f2222222-1111-2222-3333-444444444444"
        let errorThenClosingTextChild = "f3333333-1111-2222-3333-444444444444"
        let twoBgTasksChild = "f4444444-1111-2222-3333-444444444444"
        let regSubDir = brainBase.appendingPathComponent("\(regRoot)/.system_generated/subagents", isDirectory: true)
        let regSwarmDir = brainBase.appendingPathComponent("\(regRoot)/.system_generated/swarm", isDirectory: true)
        try fm.createDirectory(at: regSubDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: regSwarmDir, withIntermediateDirectories: true)

        for cid in [r2StickyWakeChild, blockedNoKillChild, errorThenClosingTextChild, twoBgTasksChild] {
            try fm.createDirectory(at: brainBase.appendingPathComponent("\(cid)/.system_generated/logs", isDirectory: true), withIntermediateDirectories: true)
            let state = (cid == blockedNoKillChild || cid == r2StickyWakeChild) ? "SUBAGENT_STATE_ALIVE" : "SUBAGENT_STATE_KILLED"
            try """
            {"conversationId":"\(cid)","subagentDescriptor":{"typeName":"worker","role":"Swarm Worker"},"state":"\(state)"}
            """.write(to: regSubDir.appendingPathComponent("\(cid).json"), atomically: true, encoding: .utf8)
        }
        try """
        {
          "title": "Regression Swarm",
          "members": {
            "coordinator": {"conversation_id": "\(regRoot)", "role": "coordinator", "desired_state": "RUNNING", "phase": "RUNNING", "killed": false},
            "r2-sticky": {"conversation_id": "\(r2StickyWakeChild)", "role": "worker", "desired_state": "RUNNING", "phase": "RUNNING", "wake_mode": "mentions", "killed": false},
            "blocked-nokill": {"conversation_id": "\(blockedNoKillChild)", "role": "worker", "desired_state": "STOPPED", "phase": "STOPPED", "wake_mode": "waiting", "killed": false},
            "err-text": {"conversation_id": "\(errorThenClosingTextChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "two-bg": {"conversation_id": "\(twoBgTasksChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true}
          }
        }
        """.write(to: regSwarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)
        let regBoardLines = [
            #"{"seq":1,"agent":"r2-sticky","text":"@coordinator [done] Round 1 done.","time":"2026-12-02 14:20:00"}"#,
            #"{"seq":2,"agent":"blocked-nokill","text":"@coordinator [blocked] Need confirmation.","time":"2026-12-02 14:21:00"}"#,
            #"{"seq":3,"agent":"err-text","text":"@coordinator [error] Compilation failed.","time":"2026-12-02 14:22:00"}"#,
        ].joined(separator: "\n")
        try regBoardLines.write(to: regSwarmDir.appendingPathComponent("board.jsonl"), atomically: true, encoding: .utf8)

        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:00Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [done] Round 1 done.\\""}},{"name":"swarm_wait","args":{"since":"1"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:20:01Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":1}"}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:20:01Z","content":"Waiting"}
        {"step_index":4,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:20:30Z","content":"<SYSTEM_MESSAGE>Round 2</SYSTEM_MESSAGE>"}
        {"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:35Z","tool_calls":[{"name":"read_file","args":{"Path":"/tmp/a.swift"}}]}
        {"step_index":6,"source":"TOOL","type":"READ_FILE","status":"DONE","created_at":"2026-12-02T14:20:36Z","content":"ok"}
        """.write(to: brainBase.appendingPathComponent("\(r2StickyWakeChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:21:00Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [blocked] Need confirmation.\\""}},{"name":"swarm_wait","args":{"since":"1"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:21:01Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":2}"}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:21:01Z","content":"Waiting"}
        """.write(to: brainBase.appendingPathComponent("\(blockedNoKillChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:22:00Z","tool_calls":[{"name":"post_message","args":{"text":"\\"@coordinator [error] Compilation failed.\\""}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:22:01Z","content":"{\\"status\\":\\"posted\\",\\"seq\\":3}"}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:22:05Z","content":"已将错误汇报至看板。"}
        """.write(to: brainBase.appendingPathComponent("\(errorThenClosingTextChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:15:01Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:00Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"cmd1"}},{"name":"run_command","args":{"CommandLine":"cmd2"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"RUNNING","created_at":"2026-12-02T14:20:01Z","content":"Tool is running as a background task with task id: task-a"}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"RUNNING","created_at":"2026-12-02T14:20:01Z","content":"Tool is running as a background task with task id: task-b"}
        {"step_index":4,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:20:10Z","content":"<SYSTEM_MESSAGE>Task id \\"task-a\\" finished</SYSTEM_MESSAGE>"}
        {"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:20:12Z","content":"等待 task-b"}
        """.write(to: brainBase.appendingPathComponent("\(twoBgTasksChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)

        // While live (finalize: false, not killed), r2-sticky must stay .running despite residual `wake_mode: "mentions"`.
        let regLiveScans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: regRoot,
            knownLaunchesBySubagentID: [:],
            finalize: false
        )
        let regLiveByChild = Dictionary(uniqueKeysWithValues: regLiveScans.compactMap { s in s.update.childSessionID.map { ($0, s) } })
        XCTAssertEqual(regLiveByChild[r2StickyWakeChild]?.update.status, .running)
        XCTAssertEqual(regLiveByChild[blockedNoKillChild]?.update.status, .waiting)
        XCTAssertEqual(regLiveByChild[errorThenClosingTextChild]?.update.status, .failed)
        XCTAssertEqual(regLiveByChild[errorThenClosingTextChild]?.update.errorMessage, "@coordinator [error] Compilation failed.")
        XCTAssertEqual(regLiveByChild[twoBgTasksChild]?.update.status, .cancelled)

        // When parent finalizes without killing blocked-nokill, blocked-nokill -> .cancelled; if r2-sticky is killed with stale wake_mode -> .cancelled.
        try """
        {"conversationId":"\(r2StickyWakeChild)","subagentDescriptor":{"typeName":"worker","role":"Swarm Worker"},"state":"SUBAGENT_STATE_KILLED"}
        """.write(to: regSubDir.appendingPathComponent("\(r2StickyWakeChild).json"), atomically: true, encoding: .utf8)
        try """
        {
          "title": "Regression Swarm",
          "members": {
            "coordinator": {"conversation_id": "\(regRoot)", "role": "coordinator", "desired_state": "RUNNING", "phase": "RUNNING", "killed": false},
            "r2-sticky": {"conversation_id": "\(r2StickyWakeChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "wake_mode": "mentions", "killed": true},
            "blocked-nokill": {"conversation_id": "\(blockedNoKillChild)", "role": "worker", "desired_state": "STOPPED", "phase": "STOPPED", "wake_mode": "waiting", "killed": false},
            "err-text": {"conversation_id": "\(errorThenClosingTextChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true},
            "two-bg": {"conversation_id": "\(twoBgTasksChild)", "role": "worker", "desired_state": "KILLED", "phase": "KILLED", "killed": true}
          }
        }
        """.write(to: regSwarmDir.appendingPathComponent("members.json"), atomically: true, encoding: .utf8)
        let regFinalScans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: regRoot,
            knownLaunchesBySubagentID: [:],
            finalize: true
        )
        let regFinalByChild = Dictionary(uniqueKeysWithValues: regFinalScans.compactMap { s in s.update.childSessionID.map { ($0, s) } })
        XCTAssertEqual(regFinalByChild[r2StickyWakeChild]?.update.status, .cancelled)
        XCTAssertEqual(regFinalByChild[blockedNoKillChild]?.update.status, .cancelled)

        // Regular invoke_subagent calling `send_message` without matching fresh inbox reply or final response -> `.cancelled` on finalize.
        let sendMsgRoot = "f5555555-1111-2222-3333-444444444444"
        let sendMsgChild = "f6666666-1111-2222-3333-444444444444"
        try fm.createDirectory(at: brainBase.appendingPathComponent("\(sendMsgRoot)/.system_generated/subagents", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: brainBase.appendingPathComponent("\(sendMsgChild)/.system_generated/logs", isDirectory: true), withIntermediateDirectories: true)
        try """
        {"conversationId":"\(sendMsgChild)","subagentDescriptor":{"typeName":"research","role":"助手"},"state":"SUBAGENT_STATE_ALIVE"}
        """.write(to: brainBase.appendingPathComponent("\(sendMsgRoot)/.system_generated/subagents/\(sendMsgChild).json"), atomically: true, encoding: .utf8)
        try """
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T14:00:00Z","content":"Start"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-02T14:00:05Z","tool_calls":[{"name":"send_message","args":{"Recipient":"peer","Message":"progress"}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T14:00:06Z","content":"Message sent."}
        """.write(to: brainBase.appendingPathComponent("\(sendMsgChild)/.system_generated/logs/transcript.jsonl"), atomically: true, encoding: .utf8)
        let sendMsgScans = AntigravitySubagentSupport.scanSubagentSnapshots(
            profileDirectory: profileDir,
            rootSessionID: sendMsgRoot,
            knownLaunchesBySubagentID: [:],
            finalize: true
        )
        XCTAssertEqual(sendMsgScans.first?.update.status, .cancelled)
    }

    func testCodeBuddyACPConfigurationModelsAndMigration() async throws {
        XCTAssertEqual(T3ProviderKind.codebuddy.displayName, "CodeBuddy")
        XCTAssertTrue(ProviderRegistry.defaultConfigs.contains(where: { $0.id == "codebuddy-default" && $0.kind == .codebuddy }))
        XCTAssertEqual(GenericACPDriver.defaultExecutableName(for: .codebuddy), "codebuddy")
        XCTAssertEqual(GenericACPDriver.defaultArguments(for: .codebuddy, runtimeMode: .approvalRequired), ["--acp"])
        XCTAssertEqual(GenericACPDriver.defaultArguments(for: .codebuddy, runtimeMode: .autoAcceptEdits), ["--acp", "--permission-mode", "acceptEdits"])
        XCTAssertEqual(EffectRPCRouter.wireDriverKind(.codebuddy), "codebuddy")
        XCTAssertEqual(EffectRPCRouter.providerKind(fromInstanceID: "codebuddy-default"), .codebuddy)
        XCTAssertTrue(EffectRPCRouter.isT3ConnectCompatibleDriver(.codebuddy))
        XCTAssertTrue(EffectRPCRouter.supportsActiveSteering(for: .codebuddy))

        let envWithAPIKey = GenericACPDriver.buildEnvironment(
            config: ProviderInstanceConfig(kind: .codebuddy, authMethod: .apiKey, apiKey: "cb-test-key")
        )
        XCTAssertEqual(envWithAPIKey["CODEBUDDY_API_KEY"], "cb-test-key")

        // Verify v1 -> v2 built-in defaults migration injects `codebuddy-default` once when absent.
        let dir = try makeTempDir("codebuddy-migration")
        let configFile = dir.appendingPathComponent("providers.json")
        let v1Payload = """
        {
          "version": 1,
          "instances": [
            { "id": "agy-default", "kind": "agy", "label": "Antigravity", "authMethod": "oauthPersonal" }
          ]
        }
        """
        try Data(v1Payload.utf8).write(to: configFile)
        let registry = ProviderRegistry(fileURL: configFile)
        let loaded = await registry.loadConfigs()
        XCTAssertTrue(loaded.contains(where: { $0.id == "codebuddy-default" && $0.kind == .codebuddy }))

        // Verify CodeBuddy `session/new` metadata (`_meta.maxInputTokens` + `_meta.effortOptions`) parses cleanly.
        let sessionResult: JSONValue = .object([
            "sessionId": .string("cb-sess-1"),
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "currentValue": .string("glm-5.4"),
                    "options": .array([
                        .object(["value": .string("hy4std"), "name": .string("Hy4")]),
                        .object(["value": .string("glm-5.4"), "name": .string("GLM-5.4")]),
                    ]),
                ]),
                .object([
                    "id": .string("thought_level"),
                    "category": .string("thought_level"),
                    "currentValue": .string("enabled"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("high"), "name": .string("High")]),
                    ]),
                ]),
            ]),
            "models": .object([
                "currentModelId": .string("glm-5.4"),
                "availableModels": .array([
                    .object([
                        "modelId": .string("hy4std"),
                        "name": .string("Hy4"),
                        "_meta": .object([
                            "maxInputTokens": .int(960_000),
                            "effortOptions": .array([.object(["value": .string("high"), "name": .string("High")])]),
                        ]),
                    ]),
                    .object([
                        "modelId": .string("glm-5.4"),
                        "name": .string("GLM-5.4"),
                        "_meta": .object([
                            "maxInputTokens": .int(1_000_000),
                            "effortOptions": .array([
                                .object(["value": .string("low"), "name": .string("Low")]),
                                .object(["value": .string("high"), "name": .string("High")]),
                                .object(["value": .string("max"), "name": .string("Max")]),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let models = AntigravityDriver.parseModelDescriptors(from: sessionResult)
        XCTAssertEqual(models.map(\.id), ["hy4std", "glm-5.4"])
        XCTAssertEqual(models.first?.contextWindow, 960_000)
        XCTAssertEqual(models.first?.supportedReasoningEfforts, ["high"])
        XCTAssertEqual(models.last?.contextWindow, 1_000_000)
        XCTAssertEqual(models.last?.supportedReasoningEfforts, ["low", "high", "max"])
    }

    func testCodeBuddyUsageCreditsAndQuotaParsingAndAccumulation() async throws {
        // 1. Free/discounted CodeBuddy ACP `usage_update` payload (`_meta.usage` + `credit: 0`, `original_credit: 0.45`)
        let freeUpdate: JSONValue = .object([
            "sessionUpdate": .string("usage_update"),
            "used": .int(26847),
            "size": .int(256000),
            "_meta": .object([
                "codebuddy.ai/requestId": .string("req-free"),
                "codebuddy.ai/messageId": .string("msg-free-1"),
                "usage": .object([
                    "prompt_tokens": .int(26847),
                    "completion_tokens": .int(14),
                    "total_tokens": .int(26861),
                    "prompt_cache_hit_tokens": .int(1024),
                    "prompt_cache_miss_tokens": .int(25823),
                    "completion_thinking_tokens": .int(11),
                    "credit": .double(0),
                    "original_credit": .double(0.45),
                    "quota": .object([
                        "model": .string("hy4flash-free"),
                        "percent": .double(12),
                        "reset_at": .string("1796458561"),
                        "shared_models": .array([.string("hy4flash")]),
                    ]),
                ]),
            ]),
        ])
        let freeUsage = try XCTUnwrap(AntigravityDriver.parseUsage(from: freeUpdate))
        XCTAssertEqual(freeUsage.inputTokens, 26847)
        XCTAssertEqual(freeUsage.outputTokens, 14)
        XCTAssertEqual(freeUsage.cachedInputTokens, 1024)
        XCTAssertEqual(freeUsage.reasoningTokens, 11)
        XCTAssertEqual(freeUsage.totalTokens, 26861)
        XCTAssertEqual(freeUsage.usedContextTokens, 26847)
        XCTAssertEqual(freeUsage.contextWindowTokens, 256000)
        XCTAssertEqual(freeUsage.inputIncludesCachedTokens, true)
        XCTAssertEqual(freeUsage.creditsUsed, 0)
        XCTAssertEqual(freeUsage.originalCredits, 0.45)

        let quota = try XCTUnwrap(AntigravityDriver.parseCodeBuddyQuota(from: freeUpdate))
        XCTAssertEqual(quota.modelID, "hy4flash-free")
        XCTAssertEqual(quota.usedPercent, 12)
        XCTAssertEqual(quota.resetAt?.timeIntervalSince1970, 1796458561)
        XCTAssertEqual(quota.sharedModels, ["hy4flash"])

        // 1b. Real CodeBuddy payload mixes Anthropic-style zero placeholders with OpenAI-style cache hits;
        //     `cache_read_input_tokens: 0` must not mask the real `prompt_cache_hit_tokens` value.
        let mixedCacheUpdate: JSONValue = .object([
            "sessionUpdate": .string("usage_update"),
            "used": .int(24838),
            "size": .int(1_000_000),
            "cost": .object(["amount": .double(2.95), "currency": .string("")]),
            "_meta": .object([
                "codebuddy.ai/requestId": .string("req-mixed"),
                "codebuddy.ai/messageId": .string("msg-mixed"),
                "usage": .object([
                    "prompt_tokens": .int(24838),
                    "completion_tokens": .int(2),
                    "total_tokens": .int(24840),
                    "prompt_tokens_details": .object(["cached_tokens": .int(12800)]),
                    "prompt_cache_hit_tokens": .int(12800),
                    "prompt_cache_miss_tokens": .int(12038),
                    "cache_read_input_tokens": .int(0),
                    "cache_creation_input_tokens": .int(0),
                    "prompt_cache_write_tokens": .int(0),
                    "cached_tokens": .int(0),
                    "credit": .double(2.95),
                ]),
            ]),
        ])
        let mixedUsage = try XCTUnwrap(AntigravityDriver.parseUsage(from: mixedCacheUpdate))
        XCTAssertEqual(mixedUsage.inputTokens, 24838)
        XCTAssertEqual(mixedUsage.cachedInputTokens, 12800)
        XCTAssertEqual(mixedUsage.totalTokens, 24840)
        XCTAssertEqual(mixedUsage.inputIncludesCachedTokens, true)
        XCTAssertEqual(try XCTUnwrap(mixedUsage.cacheHitRate), 12800.0 / 24838.0, accuracy: 0.0001)

        // 2. Multi-step paid CodeBuddy turn accumulation + `used: 0, size: 0` tool-credit guard
        var acc = ACPTurnUsageAccumulator()
        let step1: JSONValue = .object([
            "sessionUpdate": .string("usage_update"),
            "used": .int(1000),
            "size": .int(256000),
            "cost": .object(["amount": .double(0.30), "currency": .string("")]),
            "_meta": .object([
                "codebuddy.ai/requestId": .string("req-1"),
                "codebuddy.ai/messageId": .string("msg-1"),
                "codebuddy.ai/requestCredits": .object(["req-1": .double(0.30)]),
                "usage": .object([
                    "prompt_tokens": .int(1000),
                    "completion_tokens": .int(50),
                    "total_tokens": .int(1050),
                    "credit": .double(0.30),
                ]),
            ]),
        ])
        let step2ToolCredit: JSONValue = .object([
            "sessionUpdate": .string("usage_update"),
            "used": .int(0),
            "size": .int(0),
            "cost": .object(["amount": .double(0.50), "currency": .string("")]),
            "_meta": .object([
                "codebuddy.ai/requestId": .string("req-1"),
                "codebuddy.ai/requestCredits": .object(["req-1": .double(0.80)]),
            ]),
        ])
        let step3: JSONValue = .object([
            "sessionUpdate": .string("usage_update"),
            "used": .int(2000),
            "size": .int(256000),
            "cost": .object(["amount": .double(0.45), "currency": .string("")]),
            "_meta": .object([
                "codebuddy.ai/requestId": .string("req-1"),
                "codebuddy.ai/messageId": .string("msg-2"),
                "codebuddy.ai/requestCredits": .object(["req-1": .double(1.25)]),
                "usage": .object([
                    "prompt_tokens": .int(2000),
                    "completion_tokens": .int(100),
                    "total_tokens": .int(2100),
                    "credit": .double(0.45),
                ]),
            ]),
        ])
        let u1 = acc.ingest(update: step1, parsed: try XCTUnwrap(AntigravityDriver.parseUsage(from: step1)))
        XCTAssertEqual(u1.creditsUsed, 0.30)
        let u2 = acc.ingest(update: step2ToolCredit, parsed: try XCTUnwrap(AntigravityDriver.parseUsage(from: step2ToolCredit)))
        XCTAssertEqual(u2.creditsUsed, 0.80)
        XCTAssertEqual(u2.usedContextTokens, 1000)
        XCTAssertEqual(u2.contextWindowTokens, 256000)
        let u3 = acc.ingest(update: step3, parsed: try XCTUnwrap(AntigravityDriver.parseUsage(from: step3)))
        XCTAssertEqual(u3.creditsUsed ?? -1, 1.25, accuracy: 0.0001)
        XCTAssertEqual(u3.inputTokens, 3000)
        XCTAssertEqual(u3.outputTokens, 150)
        XCTAssertEqual(u3.totalTokens, 3150)

        // 3. Local CodeBuddy `.jsonl` per-model quota + today credits scan
        let root = try makeTempDir("codebuddy-quota-scan")
        let home = root.appendingPathComponent(".codebuddy", isDirectory: true)
        let proj = home.appendingPathComponent("projects/sample-proj", isDirectory: true)
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let yesterdayMs = nowMs - Int64(2 * 86_400 * 1000)
        let jsonl = [
            #"{"type":"message","id":"m-old","model":"hy4-flash-free","timestamp":\#(yesterdayMs),"providerData":{"messageId":"m-old","rawUsage":{"credit":9.9,"quota":{"model":"old-model","percent":80,"reset_at":"1700000000"}}}}"#,
            #"{"type":"message","id":"m-free","model":"hy4-flash-free","timestamp":\#(nowMs - 1000),"providerData":{"messageId":"m-free","rawUsage":{"credit":0,"original_credit":0.45,"quota":{"model":"hy4flash-free","percent":15,"reset_at":"1999999999"}}}}"#,
            #"{"type":"message","id":"m-1","model":"deepseek-v4.1-flash","timestamp":\#(nowMs),"providerData":{"messageId":"m-1","rawUsage":{"credit":1.2,"quota":null}}}"#,
            #"{"type":"message","id":"m-1-dup","model":"deepseek-v4.1-flash","timestamp":\#(nowMs),"providerData":{"messageId":"m-1","rawUsage":{"credit":1.2}}}"#,
            #"{"type":"credit-usage","id":"cu-1","timestamp":\#(nowMs),"providerData":{"stageId":"gen-1","credit":0.5}}"#,
        ].joined(separator: "\n")
        try Data(jsonl.utf8).write(to: proj.appendingPathComponent("session.jsonl"))

        let service = ProviderQuotaService(realHomeDirectory: root.path)
        let cfg = ProviderInstanceConfig(
            id: "codebuddy-test",
            kind: .codebuddy,
            isolatedHomePath: home.path
        )
        // Selecting credit-billed DeepSeek must NOT display `hy4flash-free`'s unrelated quota.
        let dsSnap = await service.fetchQuota(for: cfg, preferredModelID: "deepseek-v4.1-flash", forceRefresh: false)
        XCTAssertNil(dsSnap.items.first(where: { $0.id == "model_quota" }))
        let todayItem = try XCTUnwrap(dsSnap.items.first(where: { $0.id == "credits_today" }))
        XCTAssertTrue(todayItem.valueText?.hasPrefix("1.7 ") == true)
        XCTAssertTrue(todayItem.detail?.contains("deepseek-v4.1-flash") == true)

        // Switching to `hy4-flash-free` matches `hy4flash-free` quota cleanly even without `forceRefresh`.
        let freeSnap = await service.fetchQuota(for: cfg, preferredModelID: "hy4-flash-free", forceRefresh: false)
        let quotaItem = try XCTUnwrap(freeSnap.items.first(where: { $0.id == "model_quota" }))
        XCTAssertEqual(quotaItem.usedPercent, 15)
        XCTAssertEqual(quotaItem.remainingPercent, 85)
    }

    func testAntigravityLeakedSystemMessageSanitizationAndTurnDecoding() throws {
        let leakedUnclosed = """
        正在等编译结果，马上就能见分晓～
        user
        The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.

        <SYSTEM_MESSAGE>
        [Message] timestamp=2026-12-07T03:28:40Z sender=2c0e1b95-e383-4bc2-bb20-57ae1768d915/task-92 priority=MESSAGE_PRIORITY_HIGH content=Task id "2c0e1b95-e383-4bc2-bb20-57ae1768d915/task-92" finished with result:
        Command exited with code 0.
        """
        XCTAssertEqual(
            AntigravityMessageSanitizer.sanitize(leakedUnclosed),
            "正在等编译结果，马上就能见分晓～"
        )

        // Streaming chunk-by-chunk (1-char split) must match static sanitization identically.
        var stream = AntigravityStreamingMessageSanitizer()
        var streamed = ""
        for ch in leakedUnclosed {
            streamed.append(stream.push(String(ch)))
        }
        streamed.append(stream.flush())
        XCTAssertEqual(streamed, "正在等编译结果，马上就能见分晓～")

        // Closed `<SYSTEM_MESSAGE>...</SYSTEM_MESSAGE>` followed by optional `model\n` preserves surrounding prose.
        let closedWithContinuation = """
        第一段回复
        user
        The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.

        <SYSTEM_MESSAGE>
        [Message] timestamp=2026-12-07T03:28:40Z content=done
        </SYSTEM_MESSAGE>
        model
        第二段真实回复
        """
        XCTAssertEqual(
            AntigravityMessageSanitizer.sanitize(closedWithContinuation),
            "第一段回复\n\n第二段真实回复"
        )

        // Normal prose mentioning `user` or `<SYSTEM_MESSAGE>` without Antigravity preamble/headers must pass untouched.
        let benign = "Here is how user\nauthentication works with `<SYSTEM_MESSAGE>` tags.\nThe following is a great example.\nEnding with user"
        XCTAssertEqual(AntigravityMessageSanitizer.sanitize(benign), benign)
        var benignStream = AntigravityStreamingMessageSanitizer()
        var benignOut = ""
        for ch in benign {
            benignOut.append(benignStream.push(String(ch)))
        }
        benignOut.append(benignStream.flush())
        XCTAssertEqual(benignOut, benign)

        // Persisted `AgentTurnRecord` JSON decoding must heal leaked `.markdown` items without truncating later items.
        var turn = AgentTurnRecord(
            userMessage: "test",
            items: [
                AgentTurnItem(kind: .markdown(text: "\n\n正在等编译结果～\nuser\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user.\n<SYSTEM_MESSAGE>\nCommand output:\nBuild complete!")),
                AgentTurnItem(kind: .thinking(text: "Checking result", isStreaming: false, durationSeconds: 0.4)),
                AgentTurnItem(kind: .markdown(text: "\n\n编译通过咯！")),
            ],
            assistantMarkdown: "\n\n正在等编译结果～\nuser\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user.\n<SYSTEM_MESSAGE>\nCommand output:\nBuild complete!\n\n编译通过咯！",
            status: .completed
        )
        let encoded = try JSONEncoder().encode(turn)
        let decoded = try JSONDecoder().decode(AgentTurnRecord.self, from: encoded)
        XCTAssertEqual(decoded.items.count, 3)
        if case .markdown(let firstText) = decoded.items[0].kind {
            XCTAssertEqual(firstText, "\n\n正在等编译结果～")
        } else {
            XCTFail("Expected first item to remain markdown")
        }
        if case .markdown(let thirdText) = decoded.items[2].kind {
            XCTAssertEqual(thirdText, "\n\n编译通过咯！")
        } else {
            XCTFail("Expected third item to remain markdown")
        }
        XCTAssertEqual(decoded.assistantMarkdown, "\n\n正在等编译结果～\n\n编译通过咯！")
        _ = turn
    }

    func testLiveMainAgentTokenAndCacheTrackingAcrossProviders() throws {
        // 1. Antigravity root transcript live usage polling ignores prior turns and aggregates active turn steps.
        let fm = FileManager.default
        let profileDir = try makeTempDir("agy-root-transcript-usage")
        let sessionID = "root-session-123"
        let logsDir = profileDir
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")

        let priorTurnLines = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE","content":"old prompt"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":5000,"cache_read_tokens":10000,"output_tokens":400}
        """ + "\n"
        try Data(priorTurnLines.utf8).write(to: transcriptURL)
        let offset = AntigravitySubagentSupport.captureRootTranscriptByteOffset(
            profileDirectory: profileDir,
            rootSessionID: sessionID
        )
        XCTAssertGreaterThan(offset, 0)

        var cache = AntigravitySubagentSupport.IncrementalScanCache()
        XCTAssertNil(AntigravitySubagentSupport.scanRootTurnUsage(
            profileDirectory: profileDir,
            rootSessionID: sessionID,
            startByteOffset: offset,
            cache: &cache
        ))

        let activeTurnStep1 = """
        {"step_index":2,"type":"USER_INPUT","status":"DONE","content":"new prompt"}
        {"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":1000,"cache_read_tokens":4000,"output_tokens":200}
        """ + "\n"
        let handle = try FileHandle(forUpdating: transcriptURL)
        try handle.seekToEnd()
        handle.write(Data(activeTurnStep1.utf8))
        let activeTurnStep2 = """
        {"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":500,"cache_read_tokens":4500,"output_tokens":300}
        """ + "\n"
        handle.write(Data(activeTurnStep2.utf8))
        try handle.close()

        let rootUsage = try XCTUnwrap(AntigravitySubagentSupport.scanRootTurnUsage(
            profileDirectory: profileDir,
            rootSessionID: sessionID,
            startByteOffset: offset,
            cache: &cache
        ))
        XCTAssertEqual(rootUsage.inputTokens, 1500)
        XCTAssertEqual(rootUsage.cachedInputTokens, 8500)
        XCTAssertEqual(rootUsage.outputTokens, 500)
        XCTAssertEqual(rootUsage.totalTokens, 10500)
        XCTAssertEqual(try XCTUnwrap(rootUsage.cacheHitRate), 8500.0 / 10000.0, accuracy: 0.0001)

        // 2. Claude stream_event live usage accumulation across message_start + message_delta.
        var textStreams: [String: Bool] = [:]
        var thinkingStreams: [String: Bool] = [:]
        var subagents: [String: SubagentUpdatePayload] = [:]
        var usageAccs: [String: ClaudeDriver.ClaudeTurnUsageAccumulator] = [:]
        let startFrame: JSONValue = .object([
            "type": .string("stream_event"),
            "event": .object([
                "type": .string("message_start"),
                "message": .object([
                    "id": .string("msg_1"),
                    "usage": .object([
                        "input_tokens": .int(200),
                        "cache_read_input_tokens": .int(1800),
                        "output_tokens": .int(10),
                    ]),
                ]),
            ]),
        ])
        let deltaFrame: JSONValue = .object([
            "type": .string("stream_event"),
            "event": .object([
                "type": .string("message_delta"),
                "usage": .object([
                    "output_tokens": .int(150),
                ]),
            ]),
        ])
        _ = ClaudeDriver.parseStreamFrame(
            startFrame,
            sawPartialTextByStream: &textStreams,
            sawPartialThinkingByStream: &thinkingStreams,
            trackedSubagentsByID: &subagents,
            usageAccumulatorByStream: &usageAccs
        )
        let deltaRes = ClaudeDriver.parseStreamFrame(
            deltaFrame,
            sawPartialTextByStream: &textStreams,
            sawPartialThinkingByStream: &thinkingStreams,
            trackedSubagentsByID: &subagents,
            usageAccumulatorByStream: &usageAccs
        )
        if case .usageUpdated(let claudeUsage)? = deltaRes.deltas.first {
            XCTAssertEqual(claudeUsage.inputTokens, 200)
            XCTAssertEqual(claudeUsage.cachedInputTokens, 1800)
            XCTAssertEqual(claudeUsage.outputTokens, 150)
            XCTAssertEqual(claudeUsage.effectiveTotalTokens, 2150)
        } else {
            XCTFail("Expected live usageUpdated from Claude stream_event")
        }

        // 3. Anthropic SSE message_delta (output_tokens only) must not overwrite totalTokens with output_tokens.
        let antStart = AnthropicAPIDriver.parseAnthropicSSEFrame(
            eventName: "message_start",
            data: #"{"type":"message_start","message":{"usage":{"input_tokens":300,"cache_read_input_tokens":1700,"output_tokens":5}}}"#
        )
        let antDelta = AnthropicAPIDriver.parseAnthropicSSEFrame(
            eventName: "message_delta",
            data: #"{"type":"message_delta","usage":{"output_tokens":250}}"#
        )
        guard case .usageUpdated(let uStart)? = antStart.first,
              case .usageUpdated(let uDelta)? = antDelta.first else {
            return XCTFail("Expected Anthropic SSE usage updates")
        }
        let mergedAnt = uStart.merging(uDelta)
        XCTAssertEqual(mergedAnt.totalTokens, 2005)
        XCTAssertEqual(mergedAnt.outputTokens, 250)
        XCTAssertEqual(mergedAnt.effectiveTotalTokens, 2005)
    }
}

private enum AntigravitySessionConnectHelper {
    static func connect(_ session: AntigravitySession) async throws -> String {
        try await session.connect(resumeSessionID: nil)
        return session.sessionID
    }
}

private actor ACPTestDeltaCollector {
    private var texts: [String] = []
    private var completedReasons: [String?] = []
    private var userInputRequests: [(id: String, questions: [UserInputQuestion])] = []

    func append(_ delta: ProviderStreamDelta) {
        switch delta {
        case .messageDelta(let s):
            texts.append(s)
        case .userInputRequested(let id, _, let questions):
            userInputRequests.append((id, questions))
        case .turnCompleted(let reason):
            completedReasons.append(reason)
        default:
            break
        }
    }

    func messageText() -> String {
        texts.joined()
    }

    func firstUserInputRequest() -> (id: String, questions: [UserInputQuestion])? {
        userInputRequests.first
    }

    func turnCompletedReasons() -> [String?] {
        completedReasons
    }
}

private final class StaticModelsMockDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .codex
    let transportKind: ProviderTransportKind = .jsonRpcStdio
    let models: [ProviderModelDescriptor]

    init(models: [ProviderModelDescriptor]) {
        self.models = models
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        models
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        throw ProviderDriverError.notInstalled(kind, detail: "mock")
    }
}
