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
        // writeTextFile MUST be false in initialize
        let initParams = AntigravityDriver.makeInitializeParams()
        XCTAssertEqual(initParams["clientCapabilities"]?["fs"]?["readTextFile"]?.boolValue, true)
        XCTAssertEqual(initParams["clientCapabilities"]?["fs"]?["writeTextFile"]?.boolValue, false)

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
