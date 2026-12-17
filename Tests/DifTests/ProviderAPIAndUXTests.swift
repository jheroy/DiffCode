import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import DifKit

final class ProviderAPIAndUXTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testProviderInstanceConfigDisabledModelsAndAPIProtocolCodable() throws {
        let legacyJSON = """
        {
          "id": "agy-legacy",
          "kind": "agy",
          "label": "Antigravity"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ProviderInstanceConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.disabledModelIDs, [])
        XCTAssertNil(decodedLegacy.apiProtocol)
        XCTAssertTrue(decodedLegacy.isModelEnabled("gemini-4-hydrogen"))

        let apiCfg = ProviderInstanceConfig(
            id: "openai-1",
            kind: .openAIAPI,
            label: "OpenAI Gateway",
            authMethod: .apiKey,
            endpointURL: URL(string: "https://api.example.com"),
            apiKey: "sk-test",
            customModelIDs: ["gpt-5", "gpt-4o-mini"],
            apiProtocol: .openAIChat,
            disabledModelIDs: ["gpt-4o-mini"]
        )
        let data = try JSONEncoder().encode(apiCfg)
        let roundTripped = try JSONDecoder().decode(ProviderInstanceConfig.self, from: data)
        XCTAssertEqual(roundTripped.apiProtocol, .openAIChat)
        XCTAssertEqual(roundTripped.resolvedAPIProtocol, .openAIChat)
        XCTAssertEqual(roundTripped.disabledModelIDs, ["gpt-4o-mini"])
        XCTAssertTrue(roundTripped.isModelEnabled("gpt-5"))
        XCTAssertFalse(roundTripped.isModelEnabled("gpt-4o-mini"))
    }

    func testOpenAIAndAnthropicRequestBuildingAndSSEParsing() throws {
        let bareBase = URL(string: "https://api.openai.com")!
        XCTAssertEqual(
            OpenAICompatibleAPIDriver.buildModelsURL(baseURL: bareBase).absoluteString,
            "https://api.openai.com/v1/models"
        )
        XCTAssertEqual(
            OpenAICompatibleAPIDriver.buildEndpointURL(baseURL: bareBase, wireProtocol: .openAIChat).absoluteString,
            "https://api.openai.com/v1/chat/completions"
        )
        XCTAssertEqual(
            OpenAICompatibleAPIDriver.buildEndpointURL(baseURL: URL(string: "https://proxy.example.com/v1")!, wireProtocol: .openAIResponses).absoluteString,
            "https://proxy.example.com/v1/responses"
        )

        let msg = HTTPModelAPIMessage(role: .user, text: "Explain DiffCode")
        let chatBody = OpenAICompatibleAPIDriver.buildChatCompletionsBody(modelID: "gpt-5", messages: [msg], reasoningEffort: "high")
        XCTAssertEqual(chatBody["model"]?.stringValue, "gpt-5")
        XCTAssertEqual(chatBody["reasoning_effort"]?.stringValue, "high")
        XCTAssertEqual(chatBody["stream"]?.boolValue, true)

        let respBody = OpenAICompatibleAPIDriver.buildResponsesBody(modelID: "o3", messages: [msg], reasoningEffort: "xhigh")
        XCTAssertEqual(respBody["model"]?.stringValue, "o3")
        XCTAssertEqual(respBody["reasoning"]?["effort"]?.stringValue, "xhigh")

        let chatDeltas = OpenAICompatibleAPIDriver.parseOpenAISSEData(
            #"{"choices":[{"delta":{"reasoning_content":"Think ","content":"Answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":4,"total_tokens":16}}"#,
            wireProtocol: .openAIChat
        )
        XCTAssertTrue(chatDeltas.contains(.thinkingDelta("Think ")))
        XCTAssertTrue(chatDeltas.contains(.messageDelta("Answer")))
        XCTAssertTrue(chatDeltas.contains(.turnCompleted(stopReason: "stop")))

        let respDelta = OpenAICompatibleAPIDriver.parseOpenAISSEData(
            #"{"delta":"Reasoning chunk"}"#,
            wireProtocol: .openAIResponses,
            eventName: "response.reasoning_summary_text.delta"
        )
        XCTAssertEqual(respDelta, [.thinkingDelta("Reasoning chunk")])

        // Event header "message" must not shadow JSON "type" for OpenAI Responses SSE frames.
        let genericMessageEventDelta = OpenAICompatibleAPIDriver.parseOpenAISSEData(
            #"{"type":"response.output_text.delta","delta":"Visible chunk"}"#,
            wireProtocol: .openAIResponses,
            eventName: "message"
        )
        XCTAssertEqual(genericMessageEventDelta, [.messageDelta("Visible chunk")])

        let modelsData = Data(#"{"data":[{"id":"gpt-5","context_window":400000},{"id":"gpt-4.1"}]}"#.utf8)
        let parsedOpenAIModels = try OpenAICompatibleAPIDriver.parseOpenAIModelsResponse(modelsData)
        XCTAssertEqual(parsedOpenAIModels.map(\.id), ["gpt-5", "gpt-4.1"])
        XCTAssertEqual(parsedOpenAIModels.first?.contextWindow, 400_000)

        let antURL = AnthropicAPIDriver.buildMessagesURL(baseURL: URL(string: "https://api.anthropic.com")!)
        XCTAssertEqual(antURL.absoluteString, "https://api.anthropic.com/v1/messages")
        let antBody = AnthropicAPIDriver.buildMessagesBody(modelID: "claude-opus-4-6", messages: [msg], reasoningEffort: "medium")
        XCTAssertEqual(antBody["thinking"]?["type"]?.stringValue, "enabled")
        XCTAssertEqual(antBody["thinking"]?["budget_tokens"]?.intValue, 6000)

        let antThinking = AnthropicAPIDriver.parseAnthropicSSEFrame(
            eventName: "content_block_delta",
            data: #"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"Step 1"}}"#
        )
        XCTAssertEqual(antThinking, [.thinkingDelta("Step 1")])

        let antUsageDeltas = AnthropicAPIDriver.parseAnthropicSSEFrame(
            eventName: "message_start",
            data: #"{"type":"message_start","message":{"usage":{"input_tokens":120,"cache_read_input_tokens":800,"cache_creation_input_tokens":80}}}"#
        )
        if case let .usageUpdated(usage) = antUsageDeltas.first {
            XCTAssertEqual(usage.usedContextTokens, 1000)
        } else {
            XCTFail("Expected Anthropic usageUpdated delta")
        }

        let antStop = AnthropicAPIDriver.parseAnthropicSSEFrame(
            eventName: "message_stop",
            data: #"{"type":"message_stop"}"#
        )
        XCTAssertEqual(antStop, [.turnCompleted(stopReason: "end_turn")])

        let antError = AnthropicAPIDriver.parseAnthropicSSEFrame(
            eventName: "error",
            data: #"{"type":"error","error":{"message":"overloaded"}}"#
        )
        XCTAssertEqual(antError, [.turnFailed("overloaded")])
    }

    func testMercuryDecideProtocolRoutingRequestBuildingAndParsing() throws {
        XCTAssertTrue(ProviderAPIWireProtocol.isDecisionsOnlyModelID("mercury-decide"))
        XCTAssertTrue(ProviderAPIWireProtocol.isDecisionsOnlyModelID("inception/mercury-decide:free"))
        XCTAssertFalse(ProviderAPIWireProtocol.isDecisionsOnlyModelID("mercury-3"))

        let mixedCfg = ProviderInstanceConfig(
            id: "inception-1",
            kind: .openAIAPI,
            label: "Inception",
            authMethod: .apiKey,
            endpointURL: URL(string: "https://api.inceptionlabs.ai"),
            apiKey: "sk-test",
            customModelIDs: ["mercury-3", "mercury-decide"],
            apiProtocol: .openAIChat
        )
        XCTAssertEqual(mixedCfg.resolvedAPIProtocol(forModelID: "mercury-3"), .openAIChat)
        XCTAssertEqual(mixedCfg.resolvedAPIProtocol(forModelID: "mercury-decide"), .openAIDecisions)
        XCTAssertEqual(mixedCfg.resolvedAPIProtocol(forModelID: "inception/mercury-decide:free"), .openAIDecisions)

        let decisionsCfg = ProviderInstanceConfig(
            id: "decide-only",
            kind: .openAIAPI,
            label: "Decide",
            apiProtocol: .openAIDecisions
        )
        XCTAssertEqual(decisionsCfg.resolvedAPIProtocol(forModelID: "custom-judge"), .openAIDecisions)

        XCTAssertEqual(
            OpenAICompatibleAPIDriver.buildEndpointURL(
                baseURL: URL(string: "https://api.inceptionlabs.ai")!,
                wireProtocol: .openAIDecisions
            ).absoluteString,
            "https://api.inceptionlabs.ai/v1/decisions"
        )
        XCTAssertEqual(
            OpenAICompatibleAPIDriver.buildEndpointURL(
                baseURL: URL(string: "https://openrouter.ai/api/v1")!,
                wireProtocol: .openAIDecisions
            ).absoluteString,
            "https://openrouter.ai/api/alpha/decisions"
        )

        let msg = HTTPModelAPIMessage(role: .user, text: "Check if safe")
        let defaultBody = OpenAICompatibleAPIDriver.buildDecisionsBody(modelID: "mercury-decide", messages: [msg])
        XCTAssertEqual(defaultBody["model"]?.stringValue, "mercury-decide")
        XCTAssertEqual(defaultBody["state"]?.stringValue, "Check if safe")
        XCTAssertEqual(defaultBody["questions"]?["decision"]?["type"]?.stringValue, "noul")

        let envelopePrompt = OpenAICompatibleAPIDriver.buildDecisionsEnvelopePrompt(
            state: .string("guest text"),
            questions: .object([
                "risky": .object(["type": .string("noul")]),
            ])
        )
        XCTAssertNotNil(envelopePrompt)
        let envelopeBody = OpenAICompatibleAPIDriver.buildDecisionsBody(
            modelID: "mercury-decide",
            messages: [HTTPModelAPIMessage(role: .user, text: envelopePrompt!)]
        )
        XCTAssertEqual(envelopeBody["state"]?.stringValue, "guest text")
        XCTAssertEqual(envelopeBody["questions"]?["risky"]?["type"]?.stringValue, "noul")

        let rawResponse = """
        {
          "model": "mercury-decide",
          "answers": {
            "risky": { "type": "noul", "probability": 0.12 },
            "category": { "type": "choice", "choice": "safe", "confidence": 0.92, "probabilities": { "safe": 0.92, "other": 0.08 } }
          },
          "usage": { "prompt_tokens": 50, "completion_tokens": 0, "total_tokens": 50 }
        }
        """
        let parsed = try OpenAICompatibleAPIDriver.parseDecisionsResponse(Data(rawResponse.utf8))
        XCTAssertTrue(parsed.text.contains("risky: false"))
        XCTAssertTrue(parsed.text.contains("category: safe"))
        XCTAssertEqual(parsed.usage?.inputTokens, 50)
        XCTAssertEqual(parsed.usage?.outputTokens, 0)
    }

    func testCodexInitializeIncludesExperimentalApiCapability() {
        let params = CodexDriver.makeInitializeParams()
        XCTAssertEqual(params["capabilities"]?["experimentalApi"]?.boolValue, true)
    }

    func testAntigravityAuthDetectionRecognizesJetskiAndHomeAccountsWithoutOAuthCreds() throws {
        let fm = FileManager.default
        let supportDir = try makeTempDir("agy-auth-support")
        let fakeHome = try makeTempDir("agy-auth-home")
        let driver = AntigravityDriver(baseSupportDirectory: supportDir, userHome: fakeHome.path)

        let defaultCfg = ProviderInstanceConfig(id: "agy-default", kind: .agy, authMethod: .oauthPersonal)
        XCTAssertFalse(driver.checkAuthTokenOrKeyPresent(config: defaultCfg))

        // Global google_accounts.json activates default instance when isolatedHomePath is nil
        let homeGemini = fakeHome.appendingPathComponent(".gemini", isDirectory: true)
        try fm.createDirectory(at: homeGemini, withIntermediateDirectories: true)
        try Data(#"{"active":"user@example.com"}"#.utf8).write(to: homeGemini.appendingPathComponent("google_accounts.json"))
        XCTAssertTrue(driver.checkAuthTokenOrKeyPresent(config: defaultCfg))

        // Explicit isolated home without markers remains unauthenticated until that profile logs in
        let isolatedDir = try makeTempDir("agy-auth-isolated")
        let isolatedCfg = ProviderInstanceConfig(
            id: "agy-work",
            kind: .agy,
            authMethod: .oauthPersonal,
            isolatedHomePath: isolatedDir.path
        )
        XCTAssertFalse(driver.checkAuthTokenOrKeyPresent(config: isolatedCfg))

        let acpDir = isolatedDir.appendingPathComponent("antigravity-acp", isDirectory: true)
        try fm.createDirectory(at: acpDir, withIntermediateDirectories: true)
        try Data("signed_in: true".utf8).write(to: acpDir.appendingPathComponent("jetski_state.pbtxt"))
        XCTAssertTrue(driver.checkAuthTokenOrKeyPresent(config: isolatedCfg))

        // Isolated oauthBusiness must NOT inherit global ~/.gemini/oauth_creds.json.
        try Data("{}".utf8).write(to: homeGemini.appendingPathComponent("oauth_creds.json"))
        let isolatedBizDir = try makeTempDir("agy-auth-biz-isolated")
        let isolatedBizCfg = ProviderInstanceConfig(
            id: "agy-biz-isolated",
            kind: .agy,
            authMethod: .oauthBusiness,
            isolatedHomePath: isolatedBizDir.path,
            gcpProject: "proj-1",
            gcpLocation: "us-central1"
        )
        XCTAssertFalse(driver.checkAuthTokenOrKeyPresent(config: isolatedBizCfg))
    }

    func testAntigravityAvailableCommandsAndSlashTriggerParser() {
        let notifParams: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("available_commands_update"),
                "availableCommands": .array([
                    .object(["name": .string("/goal"), "description": .string("Run until goal finishes")]),
                    .object(["name": .string("plan"), "description": .string("Plan steps"), "input": .object(["hint": .string("topic")])]),
                ]),
            ]),
        ])
        let parsedCmds = AntigravityDriver.parseAvailableCommands(from: notifParams)
        XCTAssertEqual(parsedCmds.map(\.name), ["goal", "plan"])
        XCTAssertEqual(parsedCmds[1].inputHint, "topic")
        XCTAssertEqual(AntigravityDriver.parseSessionUpdate(notifParams), [.slashCommandsUpdated(parsedCmds)])

        let trigger1 = AgentComposerTriggerParser.detectSlashTrigger(in: "/pl")
        XCTAssertEqual(trigger1?.query, "pl")
        XCTAssertNil(AgentComposerTriggerParser.detectSlashTrigger(in: "path/to/file"))
        XCTAssertNil(AgentComposerTriggerParser.detectSlashTrigger(in: "/goal done"))
        XCTAssertEqual(AgentComposerTriggerParser.detectSlashTrigger(in: "hello /go")?.query, "go")

        let skills = [
            SkillDefinition(id: "ponytail", name: "ponytail", description: "Minimal path", source: .agentsDir, directoryPath: "/tmp/ponytail", skillFilePath: "/tmp/ponytail/SKILL.md", isEnabled: true),
            SkillDefinition(id: "goal", name: "goal", description: "Duplicate", source: .agentsDir, directoryPath: "/tmp/goal", skillFilePath: "/tmp/goal/SKILL.md", isEnabled: true),
            SkillDefinition(id: "disabled", name: "disabled", description: "Off", source: .agentsDir, directoryPath: "/tmp/d", skillFilePath: "/tmp/d/SKILL.md", isEnabled: false),
        ]
        let merged = AgentComposerTriggerParser.mergedSlashCommands(query: "", providerCommands: parsedCmds, skills: skills)
        XCTAssertEqual(merged.map(\.name), ["goal", "plan", "ponytail"])
        XCTAssertEqual(AgentComposerTriggerParser.replacingSlashToken(in: "hello /pl", with: "plan"), "hello /plan ")
    }

    func testOpenCodeCLIModelsAndConfigProviderDictParsing() throws {
        let cliOutput = """
        DESCRIPTION
          List models
        /usr/local/bin/opencode
        ./relative/script.sh
        ~/Library/file.txt
        https://api.example.com/v1/models
        --help/arg
        anthropic/claude-opus-4-6-thinking
        google/gemini-4-argon
        anthropic/claude-opus-4-6-thinking
        """
        let cliModels = OpenCodeDriver.parseCLIModelsOutput(cliOutput)
        XCTAssertEqual(cliModels.map(\.id), ["anthropic/claude-opus-4-6-thinking", "google/gemini-4-argon"])

        let configJSON: JSONValue = .object([
            "provider": .object([
                "custom-openai": .object([
                    "models": .object([
                        "gpt-5": .object(["name": .string("GPT-5")]),
                    ]),
                ]),
            ]),
        ])
        let cfgModels = OpenCodeDriver.parseProviderModels(from: configJSON)
        XCTAssertEqual(cfgModels.map(\.id), ["custom-openai/gpt-5"])

        // OpenCode v2 /api/config array document format + /api/model flat format.
        let v2ConfigArr: JSONValue = .array([
            .object([
                "type": .string("document"),
                "info": .object([
                    "providers": .object([
                        "anthropic": .object([
                            "models": .object([
                                "claude-opus-4-6-thinking": .object(["name": .string("Claude Opus 4.6")]),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ])
        XCTAssertEqual(OpenCodeDriver.parseProviderModels(from: v2ConfigArr).map(\.id), ["anthropic/claude-opus-4-6-thinking"])

        let modelSel = ModelSelection(provider: .opencode, modelID: "anthropic/claude-opus-4-6-thinking", reasoningEffort: "high")
        let createBody = OpenCodeDriver.makeSessionCreateBody(cwd: URL(fileURLWithPath: "/tmp/repo"), modelSelection: modelSel, runtimeMode: .fullAccess)
        XCTAssertEqual(createBody["location"]?["directory"]?.stringValue, "/tmp/repo")
        XCTAssertEqual(createBody["model"]?["providerID"]?.stringValue, "anthropic")
        XCTAssertEqual(createBody["model"]?["id"]?.stringValue, "claude-opus-4-6-thinking")
        XCTAssertEqual(createBody["model"]?["variant"]?.stringValue, "high")

        // OpenCode v2 /api/model flat format with reasoning variants + non-colliding sub-provider models.
        let v2ModelsJSON: JSONValue = .object([
            "data": .array([
                .object([
                    "id": .string("gemini-4-hydrogen"),
                    "providerID": .string("google"),
                    "name": .string("Gemini 4 Hydrogen"),
                    "type": .string("chat"),
                    "enabled": .bool(true),
                    "variants": .array([
                        .object(["id": .string("low")]),
                        .object(["id": .string("medium")]),
                        .object(["id": .string("high")]),
                        .object(["id": .string("xhigh")]),
                    ]),
                    "limit": .object(["context": .int(1_048_576)]),
                ]),
                .object([
                    "id": .string("gemini-4-hydrogen"),
                    "providerID": .string("google-ai-plan"),
                    "name": .string("Gemini 4 Hydrogen"),
                    "type": .string("chat"),
                    "enabled": .bool(true),
                    "variants": .array([
                        .object(["id": .string("low")]),
                        .object(["id": .string("medium")]),
                        .object(["id": .string("high")]),
                        .object(["id": .string("xhigh")]),
                    ]),
                    "limit": .object(["context": .int(1_048_576)]),
                ]),
                .object([
                    "id": .string("gemini-3.5-flash-lite"),
                    "providerID": .string("google-ai-plan"),
                    "name": .string("Gemini 3.5 Flash-Lite"),
                    "type": .string("chat"),
                    "variants": .array([
                        .object(["id": .string("minimal")]),
                        .object(["id": .string("low")]),
                        .object(["id": .string("medium")]),
                        .object(["id": .string("high")]),
                    ]),
                ]),
                .object([
                    "id": .string("disabled-model"),
                    "providerID": .string("google"),
                    "enabled": .bool(false),
                ]),
            ]),
        ])
        let v2Models = OpenCodeDriver.parseProviderModels(from: v2ModelsJSON)
        XCTAssertEqual(v2Models.map(\.id), [
            "google/gemini-4-hydrogen",
            "google-ai-plan/gemini-4-hydrogen",
            "google-ai-plan/gemini-3.5-flash-lite",
        ])
        XCTAssertEqual(v2Models[1].supportedReasoningEfforts, ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(v2Models[1].defaultReasoningEffort, "medium")
        XCTAssertEqual(v2Models[2].supportedReasoningEfforts, ["minimal", "low", "medium", "high"])

        let baseOC = AgentModelDisplayHelpers.baseModels(from: v2Models, selectedModelID: nil)
        XCTAssertEqual(baseOC.count, 3)
        XCTAssertFalse(AgentModelDisplayHelpers.isModelMatch(
            baseOC[0],
            selectedID: "google-ai-plan/gemini-4-hydrogen",
            availableModels: v2Models
        ))
        XCTAssertEqual(
            AgentModelDisplayHelpers.reasoningChoices(for: baseOC[1], provider: .opencode).map(\.value),
            ["low", "medium", "high", "xhigh"]
        )

        // Legacy dict variants + inline #variant fallback in makeModelRef.
        let legacyVariantJSON: JSONValue = .object([
            "provider": .object([
                "google-ai-plan": .object([
                    "models": .object([
                        "gemini-4-carbon": .object([
                            "name": .string("Gemini 4 Carbon"),
                            "variants": .object(["high": .object([:]), "low": .object([:])]),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let legacyModels = OpenCodeDriver.parseProviderModels(from: legacyVariantJSON)
        XCTAssertEqual(legacyModels.first?.supportedReasoningEfforts, ["low", "high"])

        let inlineVariantRef = OpenCodeDriver.makeModelRef(from: ModelSelection(
            provider: .opencode,
            modelID: "google-ai-plan/gemini-4-hydrogen#xhigh"
        ))
        XCTAssertEqual(inlineVariantRef?["providerID"]?.stringValue, "google-ai-plan")
        XCTAssertEqual(inlineVariantRef?["id"]?.stringValue, "gemini-4-hydrogen")
        XCTAssertEqual(inlineVariantRef?["variant"]?.stringValue, "xhigh")

        let promptBody = OpenCodeDriver.makePromptRequestBody(prompt: "Hello OpenCode", delivery: "steer")
        XCTAssertEqual(promptBody["text"]?.stringValue, "Hello OpenCode")
        XCTAssertEqual(promptBody["delivery"]?.stringValue, "steer")
        XCTAssertNil(promptBody["parts"])

        let v2TextDelta = OpenCodeDriver.parseSSEEventPayload(.object([
            "type": .string("session.text.delta"),
            "data": .object([
                "sessionID": .string("ses_1"),
                "assistantMessageID": .string("msg_1"),
                "ordinal": .int(0),
                "delta": .string("Hi!"),
            ]),
        ]))
        XCTAssertEqual(v2TextDelta.sessionID, "ses_1")
        XCTAssertEqual(v2TextDelta.deltas, [.messageDelta("Hi!")])

        let v2ToolCall = OpenCodeDriver.parseSSEEventPayload(.object([
            "type": .string("session.tool.success"),
            "data": .object([
                "sessionID": .string("ses_1"),
                "id": .string("tool_1"),
                "content": .array([.object(["type": .string("text"), "text": .string("done")])]),
            ]),
        ]))
        XCTAssertEqual(v2ToolCall.deltas, [.toolCallUpdated(id: "tool_1", title: nil, status: .outputAvailable, input: nil, output: "done")])

        // CloudRelayAndNotifyService discovers managed cloudflared installed by T3 Code under ~/.t3/tools/cloudflared.
        let fakeHome = try makeTempDir("t3-tools-home")
        let cfDir = fakeHome.appendingPathComponent(".t3/tools/cloudflared/2026.10.4/darwin-arm64", isDirectory: true)
        try FileManager.default.createDirectory(at: cfDir, withIntermediateDirectories: true)
        let cfBin = cfDir.appendingPathComponent("cloudflared")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: cfBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cfBin.path)
        XCTAssertEqual(
            CloudRelayAndNotifyService.resolveCloudflaredExecutable(userHome: fakeHome.path, pathEnvironment: "/usr/bin"),
            cfBin.path
        )
    }

    @MainActor
    func testThreadBranchPillPinnedToOwningWorktree() throws {
        let vm = AgentWorkspaceViewModel()
        let repoA = try makeTempDir("repo-a")
        let repoB = try makeTempDir("repo-b")
        let projA = WorkspaceProjectItem(id: UUID(), name: "repoA", branch: "master", path: repoA.path)
        let projB = WorkspaceProjectItem(id: UUID(), name: "repoB", branch: "develop", path: repoB.path, isWorktree: true, parentID: projA.id)

        vm.projectsSnapshot = [projA, projB]
        vm.activeProjectID = projB.id
        vm.activeWorktreePath = repoB.path
        vm.activeBranchName = "develop"

        let threadInA = AgentThreadRecord(
            id: UUID(),
            title: "Thread A",
            projectID: projA.id,
            repoRootPath: repoA.path,
            worktreePath: repoA.path
        )
        XCTAssertEqual(vm.branchLabel(forThread: threadInA), "master")

        // When repoC is removed from projectsSnapshot, reads .git/HEAD cleanly instead of inheriting repoB's "develop"
        let repoC = try makeTempDir("repo-c")
        let dotGit = repoC.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)
        try Data("ref: refs/heads/feature/isolated-branch\n".utf8).write(to: dotGit.appendingPathComponent("HEAD"))
        let threadInC = AgentThreadRecord(
            id: UUID(),
            title: "Thread C",
            repoRootPath: repoC.path,
            worktreePath: repoC.path
        )
        XCTAssertEqual(vm.branchLabel(forThread: threadInC), "feature/isolated-branch")
    }

    func testIntegratedAgentVisibilityOnProjectSwitchAndDetachedUnrestricted() {
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .rightPane,
                targetWorktreeHasSession: false,
                targetWorktreeHasOpenedFileOrDiff: false,
                rememberedVisible: true
            ),
            false
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .rightPane,
                targetWorktreeHasSession: false,
                targetWorktreeHasOpenedFileOrDiff: true,
                rememberedVisible: true
            ),
            false
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .replaceViewer,
                targetWorktreeHasSession: false,
                targetWorktreeHasOpenedFileOrDiff: false,
                rememberedVisible: nil
            ),
            false
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .replaceViewer,
                targetWorktreeHasSession: true,
                targetWorktreeHasOpenedFileOrDiff: true,
                rememberedVisible: true
            ),
            false
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .replaceViewer,
                targetWorktreeHasSession: true,
                targetWorktreeHasOpenedFileOrDiff: false,
                rememberedVisible: false
            ),
            true
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .rightPane,
                targetWorktreeHasSession: true,
                targetWorktreeHasOpenedFileOrDiff: false,
                rememberedVisible: false
            ),
            true
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .rightPane,
                targetWorktreeHasSession: true,
                targetWorktreeHasOpenedFileOrDiff: true,
                rememberedVisible: nil
            ),
            true
        )
        XCTAssertEqual(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .rightPane,
                targetWorktreeHasSession: true,
                targetWorktreeHasOpenedFileOrDiff: true,
                rememberedVisible: false
            ),
            false
        )
        XCTAssertNil(
            AppStore.resolveIntegratedVisibilityOnSwitch(
                layoutMode: .detachedWindow,
                targetWorktreeHasSession: false,
                targetWorktreeHasOpenedFileOrDiff: false,
                rememberedVisible: nil
            )
        )
    }

    @MainActor
    func testMarkdownTableReconstructionAndSnapshotImageClipboard() throws {
        let md = MarkdownTableView.markdownSource(
            headers: ["Col A", "Col B"],
            alignments: [.leading, .center],
            rows: [["1", "a | b"]]
        )
        XCTAssertEqual(
            md,
            """
            | Col A | Col B |
            | :--- | :---: |
            | 1 | a \\| b |
            """
        )

        let pb = NSPasteboard.withUniqueName()
        let copiedTable = AgentSnapshotClipboard.copyTableAsImage(
            headers: ["Col A", "Col B"],
            alignments: [.leading, .trailing],
            rows: [["Foo", "42"]],
            repoRootPath: nil,
            colorScheme: .dark,
            pasteboard: pb
        )
        XCTAssertTrue(copiedTable)
        XCTAssertNotNil(pb.data(forType: .png))

        if case let .parsed(diagram) = MermaidDiagramParser.inspect("flowchart LR\nA[Start] --> B[Done]") {
            let pbDiagram = NSPasteboard.withUniqueName()
            XCTAssertTrue(AgentSnapshotClipboard.copyMermaidDiagramAsImage(diagram, colorScheme: .dark, pasteboard: pbDiagram))
            XCTAssertNotNil(pbDiagram.data(forType: .png))
        } else {
            XCTFail("Expected Mermaid flowchart parse")
        }

        let pbTurn = NSPasteboard.withUniqueName()
        let turnCopied = AgentSnapshotClipboard.copyViewAsImage(
            AlmaTurnSnapshotView(
                userMessage: "Show me a summary table",
                assistantMarkdown: "| Item | Status |\n| --- | --- |\n| Glass | Done |",
                turnNumber: 1,
                startedAt: Date(),
                repoRootPath: nil
            ),
            fixedWidth: 560,
            colorScheme: .dark,
            pasteboard: pbTurn
        )
        XCTAssertTrue(turnCopied)
        XCTAssertNotNil(pbTurn.data(forType: .png))
    }

    @MainActor
    func testAgentChatWidthModeAndPaneRangeSettingsPersistence() {
        XCTAssertEqual(AgentChatWidthMode.narrow.maxContentWidthPoints, 880)
        XCTAssertEqual(AgentChatWidthMode.narrow.leadingInsetPoints, 14)
        XCTAssertEqual(AgentChatWidthMode.narrow.trailingInsetPoints, 14)
        XCTAssertNil(AgentChatWidthMode.comfortable.maxContentWidthPoints)
        XCTAssertEqual(AgentChatWidthMode.comfortable.leadingInsetPoints, 96)
        XCTAssertEqual(AgentChatWidthMode.comfortable.trailingInsetPoints, 96)
        XCTAssertNil(AgentChatWidthMode.full.maxContentWidthPoints)
        XCTAssertEqual(AgentChatWidthMode.full.leadingInsetPoints, 32)
        XCTAssertEqual(AgentChatWidthMode.full.trailingInsetPoints, 32)
        XCTAssertGreaterThanOrEqual(Settings.agentPaneRange.upperBound, 1200)

        let suiteName = "com.nanshanbei.DiffCode.tests.chatwidth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertEqual(initial.agentChatWidthMode, .comfortable)

        initial.agentChatWidthMode = .full
        initial.agentPaneWidth = 980
        initial.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.agentChatWidthMode, .full)
        XCTAssertEqual(reloaded.agentPaneWidth, 980)

        reloaded.agentChatWidthMode = .narrow
        reloaded.save()
        XCTAssertEqual(Settings(defaults: defaults).agentChatWidthMode, .narrow)

        // Right sidebar always resolves effective width to .full regardless of stored .narrow / .comfortable preference;
        // replaceViewer and detachedWindow honor the stored preference.
        let vm = AgentWorkspaceViewModel()
        for preset in AgentChatWidthMode.allCases {
            vm.chatWidthMode = preset
            vm.layoutMode = .rightPane
            XCTAssertEqual(vm.effectiveChatWidthMode, .full)

            vm.layoutMode = .replaceViewer
            XCTAssertEqual(vm.effectiveChatWidthMode, preset)

            vm.layoutMode = .detachedWindow
            XCTAssertEqual(vm.effectiveChatWidthMode, preset)
        }
    }

    func testProviderRegistryPersistsModelCacheAcrossInstancesForAllEnabledProviders() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-cache-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let providersURL = tmpDir.appendingPathComponent("providers.json", isDirectory: false)
        let configs: [ProviderInstanceConfig] = [
            ProviderInstanceConfig(id: "claude-main", kind: .claude, label: "Claude", isEnabled: true, customModelIDs: ["claude-custom"]),
            ProviderInstanceConfig(id: "codex-main", kind: .codex, label: "Codex", isEnabled: true),
            ProviderInstanceConfig(id: "openai-main", kind: .openAIAPI, label: "OpenAI", isEnabled: true),
            ProviderInstanceConfig(id: "grok-off", kind: .grok, label: "Grok", isEnabled: false),
        ]

        let driverMap1: [T3ProviderKind: any T3ProviderDriver] = [
            .claude: StubModelDriver(kind: .claude, models: [
                ProviderModelDescriptor(id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5", provider: .claude, isDefault: true),
            ]),
            .codex: StubModelDriver(kind: .codex, models: [
                ProviderModelDescriptor(id: "gpt-5.3-codex", name: "GPT-5.3 Codex", provider: .codex, isDefault: true),
            ]),
            .openAIAPI: StubModelDriver(kind: .openAIAPI, models: [
                ProviderModelDescriptor(id: "gpt-4.1", name: "GPT-4.1", provider: .openAIAPI, isDefault: true),
            ]),
            .grok: StubModelDriver(kind: .grok, models: [
                ProviderModelDescriptor(id: "grok-4", name: "Grok 4", provider: .grok),
            ]),
        ]

        let registry1 = ProviderRegistry(fileURL: providersURL, drivers: driverMap1)
        try await registry1.saveConfigs(configs)
        for cfg in configs where cfg.isEnabled {
            _ = try await registry1.listModels(for: cfg.kind, config: cfg, forceRefresh: true)
        }

        // Fresh registry instance with offline/failing drivers must restore cached models for all enabled providers.
        let offlineDriverMap: [T3ProviderKind: any T3ProviderDriver] = [
            .claude: FailingModelDriver(kind: .claude),
            .codex: FailingModelDriver(kind: .codex),
            .openAIAPI: FailingModelDriver(kind: .openAIAPI),
            .grok: FailingModelDriver(kind: .grok),
        ]
        let registry2 = ProviderRegistry(fileURL: providersURL, drivers: offlineDriverMap)
        let restored = await registry2.cachedModels()
        let restoredIDs = Set(restored.map(\.id))
        XCTAssertTrue(restoredIDs.contains("claude-sonnet-4-5"))
        XCTAssertTrue(restoredIDs.contains("claude-custom"))
        XCTAssertTrue(restoredIDs.contains("gpt-5.3-codex"))
        XCTAssertTrue(restoredIDs.contains("gpt-4.1"))
        XCTAssertFalse(restoredIDs.contains("grok-4"))

        // Offline forceRefresh failure still falls back cleanly to persisted cache.
        let offlineCodex = try await registry2.listModels(for: .codex, forceRefresh: true)
        XCTAssertEqual(offlineCodex.map(\.id), ["gpt-5.3-codex"])
    }

    func testOrchestrationMarkThreadReadClearsUnreadFlagAndPersists() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unread-clear-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        var record = AgentThreadRecord(
            title: "Completed Thread",
            origin: .chat,
            hasUnread: true,
            latestTurnStatus: .completed
        )
        try await store.save(record)

        let engine = OrchestrationEngine(threadStore: store)
        let updated = try await engine.markThreadRead(id: record.id)
        XCTAssertEqual(updated?.hasUnread, false)

        let reloaded = await ThreadStore(directoryURL: tmpDir).thread(id: record.id)
        XCTAssertEqual(reloaded?.hasUnread, false)
        record.hasUnread = false
        XCTAssertEqual(reloaded?.id, record.id)
    }

    func testClaudeStreamSystemInitParsesSlashCommandsAndSkills() {
        var sawText = false
        var sawThinking = false
        let frame: JSONValue = .object([
            "type": .string("system"),
            "subtype": .string("init"),
            "session_id": .string("claude-sid-1"),
            "slash_commands": .array([
                .string("compact"),
                .object(["name": .string("review"), "description": .string("Review pending changes")]),
            ]),
            "skills": .array([
                .string("frontend-design"),
                .object(["name": .string("security-audit"), "description": .string("Run security checks")]),
            ]),
        ])

        let parsed = ClaudeDriver.parseStreamFrame(
            frame,
            sawPartialText: &sawText,
            sawPartialThinking: &sawThinking
        )
        XCTAssertEqual(parsed.sessionID, "claude-sid-1")
        let expected = [
            ProviderSlashCommandDescriptor(name: "compact", source: .providerCommand),
            ProviderSlashCommandDescriptor(name: "review", description: "Review pending changes", source: .providerCommand),
            ProviderSlashCommandDescriptor(name: "frontend-design", source: .providerCommand),
            ProviderSlashCommandDescriptor(name: "security-audit", description: "Run security checks", source: .providerCommand),
        ]
        XCTAssertEqual(parsed.deltas, [.slashCommandsUpdated(expected)])
    }

    func testProviderCommandDiscoveryAndSlashCommandCachePersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("slash-cmd-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let skillsDir = tmpDir.appendingPathComponent("skills", isDirectory: true)
        let customSkillDir = skillsDir.appendingPathComponent("deploy-check", isDirectory: true)
        try FileManager.default.createDirectory(at: customSkillDir, withIntermediateDirectories: true)
        try """
        ---
        name: deploy-check
        description: Verify pre-release checks
        ---
        Instructions body
        """.write(to: customSkillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let commandsDir = tmpDir.appendingPathComponent("commands/git", isDirectory: true)
        try FileManager.default.createDirectory(at: commandsDir, withIntermediateDirectories: true)
        try """
        ---
        description: Create a conventional commit
        ---
        Commit steps
        """.write(to: commandsDir.appendingPathComponent("commit.md"), atomically: true, encoding: .utf8)
        try "# Ignore readme".write(to: commandsDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let scannedSkills = ProviderRegistry.ProviderCommandDiscovery.scanSkillDirectories([skillsDir])
        XCTAssertEqual(scannedSkills.map(\.name), ["deploy-check"])
        XCTAssertEqual(scannedSkills.first?.description, "Verify pre-release checks")

        let scannedCommands = ProviderRegistry.ProviderCommandDiscovery.scanMarkdownCommands(
            in: [tmpDir.appendingPathComponent("commands", isDirectory: true)]
        )
        XCTAssertEqual(scannedCommands.map(\.name), ["git:commit"])
        XCTAssertEqual(scannedCommands.first?.description, "Create a conventional commit")

        let merged = ProviderRegistry.ProviderCommandDiscovery.merge([
            [ProviderSlashCommandDescriptor(name: "/git:commit", description: "")],
            scannedCommands,
            scannedSkills,
        ])
        XCTAssertEqual(merged.map(\.name), ["git:commit", "deploy-check"])
        XCTAssertEqual(merged.first?.description, "Create a conventional commit")

        // Verify ProviderRegistry persists non-empty slash commands across instances and never overwrites with empty [].
        let providersURL = tmpDir.appendingPathComponent("providers.json", isDirectory: false)
        let cfg = ProviderInstanceConfig(id: "claude-cmd", kind: .claude, label: "Claude", isEnabled: true)
        let reg1 = ProviderRegistry(fileURL: providersURL, drivers: [
            .claude: StubModelDriver(kind: .claude, models: [], slashCommands: merged),
        ])
        try await reg1.saveConfigs([cfg])
        let fetched = await reg1.listSlashCommands(for: .claude, config: cfg, forceRefresh: true)
        XCTAssertEqual(fetched.map(\.name), ["git:commit", "deploy-check"])

        let reg2 = ProviderRegistry(fileURL: providersURL, drivers: [
            .claude: StubModelDriver(kind: .claude, models: [], slashCommands: []),
        ])
        let cached = await reg2.cachedSlashCommands()
        XCTAssertEqual(cached[.claude]?.map(\.name), ["git:commit", "deploy-check"])
        let refreshedEmpty = await reg2.listSlashCommands(for: .claude, config: cfg, forceRefresh: true)
        XCTAssertEqual(refreshedEmpty.map(\.name), ["git:commit", "deploy-check"])
    }

    func testComposerMentionTriggerParserAndWorkspaceFileFiltering() {
        XCTAssertEqual(AgentComposerTriggerParser.detectMentionTrigger(in: "@wor")?.query, "wor")
        XCTAssertEqual(AgentComposerTriggerParser.detectMentionTrigger(in: "inspect @Src")?.query, "Src")
        XCTAssertNil(AgentComposerTriggerParser.detectMentionTrigger(in: "user@example.com"))
        XCTAssertNil(AgentComposerTriggerParser.detectMentionTrigger(in: "@file.swift done"))

        XCTAssertEqual(
            AgentComposerTriggerParser.replacingMentionToken(in: "check @work", with: "Sources/Workspace.swift"),
            "check @Sources/Workspace.swift "
        )

        let files = [
            "docs/notes/view_guide.md",
            "Sources/UI/AgentWorkspaceView.swift",
            "Sources/App/WorktreeService.swift",
            "Tests/WorkspaceTests.swift",
        ]
        let filtered = AgentComposerTriggerParser.filterWorkspaceFiles(query: "work", files: files)
        XCTAssertEqual(filtered.first, "Sources/App/WorktreeService.swift")
        XCTAssertTrue(filtered.contains("Sources/UI/AgentWorkspaceView.swift"))
        XCTAssertFalse(filtered.contains("docs/notes/view_guide.md"))
    }

    @MainActor
    func testNewThreadShortcutCommandsAndNoDuplicateKeymap() {
        let commands = AppStore.shared.commands
        if !AppEnvironment.isAppStore {
            let newThread = commands.first { $0.id == "agent.newThread" }
            XCTAssertEqual(newThread?.key, "n")
            XCTAssertEqual(newThread?.modifiers, .command)

            let pickProject = commands.first { $0.id == "agent.newThreadInProject" }
            XCTAssertEqual(pickProject?.key, "n")
            XCTAssertEqual(pickProject?.modifiers, [.command, .shift])

            let addProj = commands.first { $0.id == "project.add" }
            XCTAssertEqual(addProj?.key, "")
        }
        KeymapTests().testNoDuplicateShortcutsAcrossCommandsAndStandardMenus()
    }

    @MainActor
    func testNewThreadProjectPickerOrderingSearchAndCurrentProjectResolution() {
        let rootA = UUID()
        let wtA1 = UUID()
        let rootB = UUID()
        let wtA2 = UUID()

        let items = [
            WorkspaceProjectItem(id: rootA, name: "MyDiffCode", branch: "main", path: "/Users/dev/MyDiffCode"),
            WorkspaceProjectItem(id: rootB, name: "AlmaServer", branch: "master", path: "/Volumes/ext/AlmaServer"),
            WorkspaceProjectItem(id: wtA1, name: "feat-auth", branch: "feat/oauth-login", path: "/Users/dev/wt-auth", isWorktree: true, parentID: rootA),
            WorkspaceProjectItem(id: wtA2, name: "fix-ui", branch: "fix/payments", path: "/Users/dev/wt-ui", isWorktree: true, parentID: rootA),
        ]

        // Empty query keeps worktrees nested directly beneath their parent root.
        let flat = NewThreadProjectPickerLogic.entries(from: items, query: "")
        XCTAssertEqual(flat.map(\.item.id), [rootA, wtA1, wtA2, rootB])
        XCTAssertEqual(flat.map(\.isIndented), [false, true, true, false])
        XCTAssertEqual(flat[1].parentName, "MyDiffCode")

        // Search by worktree branch name.
        let byBranch = NewThreadProjectPickerLogic.entries(from: items, query: "payments")
        XCTAssertEqual(byBranch.first?.item.id, wtA2)

        // Search by parent repo name finds both root and its worktrees.
        let byParent = NewThreadProjectPickerLogic.entries(from: items, query: "MyDiff")
        XCTAssertEqual(byParent.first?.item.id, rootA)
        XCTAssertEqual(Set(byParent.map(\.item.id)), Set([rootA, wtA1, wtA2]))

        // Fuzzy abbreviation search.
        let byFuzzy = NewThreadProjectPickerLogic.entries(from: items, query: "mdc")
        XCTAssertEqual(byFuzzy.first?.item.id, rootA)

        // Verify integrated vs detached current-project resolution for ⌘N.
        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevThreads = store.agentWorkspace.threads
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        defer {
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
        }

        let projMain = Project(url: URL(fileURLWithPath: "/tmp/proj-a-\(UUID().uuidString)"))
        let projWorktree = Project(url: URL(fileURLWithPath: "/tmp/proj-wt-\(UUID().uuidString)"))
        projWorktree.worktreeOf = projMain.id
        store.projects = [projMain, projWorktree]
        store.selectedProjectID = projMain.id

        let wtThread = AgentThreadRecord(title: "WT Thread", projectID: projWorktree.id)
        store.agentWorkspace.threads = [wtThread]
        store.agentWorkspace.selectedThreadID = wtThread.id

        XCTAssertEqual(store.resolveCurrentProjectForNewThread(preferDetachedThreadContext: false)?.id, projMain.id)
        XCTAssertEqual(store.resolveCurrentProjectForNewThread(preferDetachedThreadContext: true)?.id, projWorktree.id)
    }

    @MainActor
    func testProjectSwitcherShortcutCommandAndPopupToggle() {
        let store = AppStore.shared
        let prevPopup = store.popup
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        defer {
            store.popup = prevPopup
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
        }

        let switchCmd = store.commands.first { $0.id == "nav.switchProject" }
        XCTAssertNotNil(switchCmd)
        XCTAssertEqual(switchCmd?.key, "p")
        XCTAssertEqual(switchCmd?.modifiers, [.command, .shift])
        XCTAssertEqual(switchCmd?.group, .navigate)
        KeymapTests().testNoDuplicateShortcutsAcrossCommandsAndStandardMenus()

        let projA = Project(url: URL(fileURLWithPath: "/tmp/proj-switch-a-\(UUID().uuidString)"))
        let projB = Project(url: URL(fileURLWithPath: "/tmp/proj-switch-b-\(UUID().uuidString)"))
        store.projects = [projA, projB]
        store.selectedProjectID = projA.id
        store.popup = nil

        let tokenBefore = store.projectPickerFocusToken
        store.presentProjectSwitcher()
        XCTAssertEqual(store.popup, .projectPicker)
        XCTAssertEqual(store.projectPickerFocusToken, tokenBefore + 1)

        // Calling again toggles the popup closed.
        store.presentProjectSwitcher()
        XCTAssertNil(store.popup)

        // Selecting project B via snapshot switches project focus cleanly.
        let snapshot = store.workspaceProjectItemsSnapshot()
        XCTAssertEqual(snapshot.map(\.id), [projA.id, projB.id])
        store.select(projB)
        XCTAssertEqual(store.selectedProjectID, projB.id)
    }

    @MainActor
    func testNoProjectPickerRowsScratchDirectoryAndSidebarGrouping() async throws {
        let rootA = UUID()
        let items = [
            WorkspaceProjectItem(id: rootA, name: "MyDiffCode", branch: "main", path: "/Users/dev/MyDiffCode"),
        ]

        let newThreadRows = NewThreadProjectPickerLogic.rows(from: items, query: "", includeNoProject: true)
        XCTAssertEqual(newThreadRows.first?.id, "no-project")
        XCTAssertEqual(newThreadRows.count, 2)

        let switchRows = NewThreadProjectPickerLogic.rows(from: items, query: "", includeNoProject: false)
        XCTAssertEqual(switchRows.count, 1)
        XCTAssertFalse(switchRows.contains { $0.id == "no-project" })

        let filteredProjectOnly = NewThreadProjectPickerLogic.rows(from: items, query: "MyDiff", includeNoProject: true)
        XCTAssertFalse(filteredProjectOnly.contains { $0.id == "no-project" })
        XCTAssertEqual(filteredProjectOnly.count, 1)

        for keyword in ["no project", "tmp", "无项目", "自由对话"] {
            let matched = NewThreadProjectPickerLogic.rows(from: items, query: keyword, includeNoProject: true)
            XCTAssertEqual(matched.first?.id, "no-project", "Expected no-project option for query '\(keyword)'")
        }

        // Empty project list still offers the No Project option for ⌘⇧N.
        let emptyProjectRows = NewThreadProjectPickerLogic.rows(from: [], query: "", includeNoProject: true)
        XCTAssertEqual(emptyProjectRows.map(\.id), ["no-project"])

        // Scratch working directory is created under /tmp/ and recognized as a scratch path.
        let scratchPath = AppStore.createScratchWorkspaceDirectory()
        defer { try? FileManager.default.removeItem(atPath: scratchPath) }
        XCTAssertTrue(scratchPath.hasPrefix("/tmp/dif-scratch-"))
        XCTAssertTrue(AppStore.isScratchWorkspacePath(scratchPath))
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratchPath, isDirectory: &isDir) && isDir.boolValue)

        // No-project draft does not leak into real projects in SidebarView or branchLabel.
        let projA = Project(url: URL(fileURLWithPath: "/tmp/proj-unlinked-\(UUID().uuidString)"))
        let vm = AgentWorkspaceViewModel()
        vm.projectsSnapshot = [WorkspaceProjectItem(id: projA.id, name: projA.name, branch: "main", path: projA.url.path)]
        vm.beginNewDraft(
            projectID: nil,
            repoRootPath: nil,
            worktreePath: scratchPath,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil
        )
        XCTAssertNil(vm.branchLabel(forThread: nil))
        vm.draftText = "问一个和任何项目无关的问题"
        vm.syncActiveDraftContent()
        XCTAssertTrue(SidebarView.draftsByProjectID(projects: [projA], drafts: vm.visibleDraftThreads).isEmpty)
        XCTAssertEqual(SidebarView.unlinkedDrafts(projects: [projA], drafts: vm.visibleDraftThreads).count, 1)

        // Active no-project thread goes to unlinkedActiveThreads and detached "other-detached" group.
        let unlinkedThread = AgentThreadRecord(
            title: "General Question",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: scratchPath,
            modelSelection: ModelSelection(provider: .agy)
        )
        XCTAssertNil(vm.branchLabel(forThread: unlinkedThread))
        XCTAssertTrue(SidebarView.activeThreadsByProjectID(projects: [projA], threads: [unlinkedThread]).isEmpty)
        XCTAssertEqual(SidebarView.unlinkedActiveThreads(projects: [projA], threads: [unlinkedThread]).map(\.id), [unlinkedThread.id])
        let detachedGroups = AgentStandaloneWindowView.buildActiveProjectGroups(
            projects: vm.projectsSnapshot,
            unsettledThreads: [unlinkedThread],
            filter: ""
        )
        XCTAssertEqual(detachedGroups.map(\.id), ["other-detached"])

        // OrchestrationEngine recreates a deleted /tmp/dif-scratch-* directory when resuming a no-project thread.
        try FileManager.default.removeItem(atPath: scratchPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchPath))
        let threadStoreDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratch-orch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: threadStoreDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: threadStoreDir) }

        let engine = OrchestrationEngine(
            threadStore: ThreadStore(directoryURL: threadStoreDir),
            driverLookup: { _ in SlowSessionStubDriver() }
        )
        let created = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Scratch",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: scratchPath,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        )))
        _ = try await engine.dispatchMessage(
            threadID: created.id,
            text: "Hello from /tmp",
            attachments: [],
            mode: .startImmediately
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratchPath, isDirectory: &isDir) && isDir.boolValue)
        _ = try? await engine.execute(.stopThread(threadID: created.id))
    }

    func testOptimisticDispatchMessageReturnsImmediatelyBeforeSlowSessionStarts() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fast-send-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let slowDriver = SlowSessionStubDriver()
        let engine = OrchestrationEngine(
            threadStore: store,
            driverLookup: { _ in slowDriver }
        )

        let rawCreated = try await engine.execute(.createThread(
            id: nil,
            title: "Instant Send",
            origin: .chat,
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        let created = try XCTUnwrap(rawCreated)

        let customTurnID = UUID()
        let startedAt = Date()
        let afterDispatch = try await engine.dispatchMessage(
            threadID: created.id,
            text: "Hello instant UI",
            attachments: [],
            mode: .startImmediately,
            turnID: customTurnID
        )
        let dispatchElapsed = Date().timeIntervalSince(startedAt)

        XCTAssertLessThan(dispatchElapsed, 0.12)
        XCTAssertEqual(afterDispatch.turns.last?.id, customTurnID)
        XCTAssertEqual(afterDispatch.turns.last?.status, .running)
        XCTAssertEqual(afterDispatch.turns.last?.userMessage, "Hello instant UI")
        XCTAssertTrue(afterDispatch.isRunning)

        await MainActor.run {
            let vm = AgentWorkspaceViewModel()
            vm.markRecentSentTurn(customTurnID)
            XCTAssertTrue(vm.recentSentTurnIDs.contains(customTurnID))
        }

        // Wait for the background slow session to finish cleanly before teardown.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if await engine.thread(id: created.id)?.isRunning == false {
                break
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        let finished = await engine.thread(id: created.id)
        XCTAssertEqual(finished?.isRunning, false)
        XCTAssertEqual(finished?.turns.last?.id, customTurnID)
        XCTAssertEqual(finished?.turns.last?.assistantMarkdown, "Slow reply")
    }

    @MainActor
    func testAlmaComposerHeightMeasurementClampsWithinBounds() async {
        let tv = AlmaComposerEditor.TextView()
        var reported: [CGFloat] = []
        tv.frame = NSRect(x: 0, y: 0, width: 320, height: 42)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        tv.textContainerInset = NSSize(width: 2, height: 3)
        tv.font = NSFont.systemFont(ofSize: 12)
        tv.minEditorHeight = 42
        tv.maxEditorHeight = 144
        tv.onIdealHeightChange = { reported.append($0) }

        tv.string = Array(repeating: "Line of text for multiline auto grow", count: 12).joined(separator: "\n")
        XCTAssertEqual(tv.measuredIdealHeight(), 144)
        tv.recomputeIdealHeight(force: true)

        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(reported.isEmpty)
        XCTAssertEqual(reported.last, 144)

        tv.string = ""
        XCTAssertEqual(tv.measuredIdealHeight(), 42)
        tv.recomputeIdealHeight(force: true)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(reported.last, 42)
    }

    @MainActor
    func testPerProviderRuntimeModePersistenceAndDefaults() {
        let suiteName = "com.nanshanbei.DiffCode.tests.runtimemode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertEqual(initial.runtimeMode(for: .agy), .approvalRequired)
        XCTAssertEqual(initial.runtimeMode(for: .codex), .approvalRequired)
        XCTAssertEqual(initial.runtimeMode(for: .claude), .approvalRequired)

        initial.setRuntimeMode(.fullAccess, for: .codex)
        initial.setRuntimeMode(.autoAcceptEdits, for: .claude)
        initial.setRuntimeMode(.disabled, for: .agy)

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.runtimeMode(for: .codex), .fullAccess)
        XCTAssertEqual(reloaded.runtimeMode(for: .claude), .autoAcceptEdits)
        XCTAssertEqual(reloaded.runtimeMode(for: .agy), .approvalRequired)
    }

    func testResolveWorkspaceFilesIndexesBeyond2000IncludingUntrackedAndNonGitFallback() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Git.executable)
        proc.arguments = ["init", "-q"]
        proc.currentDirectoryURL = tmpRoot
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        try "ignored.log\n.env.local\n".write(to: tmpRoot.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "secret".write(to: tmpRoot.appendingPathComponent("ignored.log"), atomically: true, encoding: .utf8)
        try "TOKEN=1\n".write(to: tmpRoot.appendingPathComponent(".env.local"), atomically: true, encoding: .utf8)

        let aDir = tmpRoot.appendingPathComponent("a_bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: aDir, withIntermediateDirectories: true)
        for idx in 0..<2050 {
            let fileURL = aDir.appendingPathComponent(String(format: "f_%04d.txt", idx))
            FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        }
        let msgDir = tmpRoot.appendingPathComponent("message", isDirectory: true)
        try FileManager.default.createDirectory(at: msgDir, withIntermediateDirectories: true)
        try "package message\n".write(to: msgDir.appendingPathComponent("msgtype.go"), atomically: true, encoding: .utf8)

        // Stage the bulk files + .gitignore, leaving message/msgtype.go untracked and ignored.log / .env.local gitignored.
        let addProc = Process()
        addProc.executableURL = URL(fileURLWithPath: Git.executable)
        addProc.arguments = ["add", ".gitignore", "a_bulk"]
        addProc.currentDirectoryURL = tmpRoot
        try addProc.run()
        addProc.waitUntilExit()
        XCTAssertEqual(addProc.terminationStatus, 0)

        let files = await AppStore.resolveWorkspaceFiles(in: tmpRoot)
        XCTAssertGreaterThan(files.count, 2050)
        XCTAssertTrue(files.contains("message/msgtype.go"))
        XCTAssertTrue(files.contains("ignored.log"))
        XCTAssertTrue(files.contains(".env.local"))
        XCTAssertEqual(
            AgentComposerTriggerParser.filterWorkspaceFiles(query: "msgtype.go", files: files).first,
            "message/msgtype.go"
        )
        XCTAssertEqual(
            AgentComposerTriggerParser.filterWorkspaceFiles(query: "ignored.log", files: files).first,
            "ignored.log"
        )
        XCTAssertEqual(
            AgentComposerTriggerParser.filterWorkspaceFiles(query: ".env", files: files).first,
            ".env.local"
        )
        // Empty query should prioritize non-hidden files over hidden paths.
        let emptyQueryResults = AgentComposerTriggerParser.filterWorkspaceFiles(query: "", files: files, limit: 10)
        XCTAssertEqual(emptyQueryResults.count, 10)
        XCTAssertTrue(emptyQueryResults.allSatisfy { !FileTree.isHiddenPath($0) })

        // Hidden build artifacts (even exceeding `limit`) must not crowd out visible source files on non-empty queries.
        var buildHeavyFiles: [String] = (0..<60).map { String(format: ".build/debug/Store_%02d.d", $0) }
        buildHeavyFiles.append(".env.local")
        buildHeavyFiles.append("docs/中文说明.md")
        buildHeavyFiles.append("Sources/Store.swift")
        buildHeavyFiles.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let storeMatches = AgentComposerTriggerParser.filterWorkspaceFiles(query: "Store", files: buildHeavyFiles, limit: 40)
        XCTAssertEqual(storeMatches.first, "Sources/Store.swift")
        XCTAssertEqual(
            AgentComposerTriggerParser.filterWorkspaceFiles(query: ".env", files: buildHeavyFiles, limit: 40).first,
            ".env.local"
        )
        XCTAssertEqual(
            AgentComposerTriggerParser.filterWorkspaceFiles(query: "中文", files: buildHeavyFiles, limit: 40).first,
            "docs/中文说明.md"
        )

        // ConnectWorkspaceEntriesService should also prioritize visible entries on empty & non-empty queries while keeping ignored/hidden files searchable.
        let buildDir = tmpRoot.appendingPathComponent(".build/debug", isDirectory: true)
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        for idx in 0..<15 {
            try "dep".write(to: buildDir.appendingPathComponent(String(format: "Store_%02d.d", idx)), atomically: true, encoding: .utf8)
        }
        let sourcesDir = tmpRoot.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourcesDir, withIntermediateDirectories: true)
        try "struct Store {}".write(to: sourcesDir.appendingPathComponent("Store.swift"), atomically: true, encoding: .utf8)

        let entriesService = ConnectWorkspaceEntriesService()
        let emptyConnectResult = try await entriesService.searchEntries(payload: .object([
            "cwd": .string(tmpRoot.path),
            "query": .string(""),
            "limit": .int(10),
        ]))
        let emptyConnectPaths = (emptyConnectResult.objectValue?["entries"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["path"]?.stringValue }
        XCTAssertEqual(emptyConnectPaths.count, 10)
        XCTAssertTrue(emptyConnectPaths.allSatisfy { !FileTree.isHiddenPath($0) })

        let storeConnectResult = try await entriesService.searchEntries(payload: .object([
            "cwd": .string(tmpRoot.path),
            "query": .string("Store"),
            "limit": .int(10),
        ]))
        let storeConnectPaths = (storeConnectResult.objectValue?["entries"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["path"]?.stringValue }
        XCTAssertEqual(storeConnectPaths.first, "Sources/Store.swift")

        let envConnectResult = try await entriesService.searchEntries(payload: .object([
            "cwd": .string(tmpRoot.path),
            "query": .string(".env"),
            "limit": .int(10),
        ]))
        let envConnectPaths = (envConnectResult.objectValue?["entries"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["path"]?.stringValue }
        XCTAssertEqual(envConnectPaths.first, ".env.local")

        let ignoredConnectResult = try await entriesService.searchEntries(payload: .object([
            "cwd": .string(tmpRoot.path),
            "query": .string("ignored.log"),
            "limit": .int(10),
        ]))
        let ignoredConnectPaths = (ignoredConnectResult.objectValue?["entries"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["path"]?.stringValue }
        XCTAssertEqual(ignoredConnectPaths.first, "ignored.log")

        // Non-git fallback (outside any parent git worktree) should skip node_modules/.git and still discover nested sources.
        let nonGitRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-nongit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: nonGitRoot) }
        let nmDir = nonGitRoot.appendingPathComponent("node_modules/pkg", isDirectory: true)
        let srcDir = nonGitRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: nmDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try "ignored".write(to: nmDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        try "ok".write(to: srcDir.appendingPathComponent("main.go"), atomically: true, encoding: .utf8)

        let nonGitFiles = await AppStore.resolveWorkspaceFiles(in: nonGitRoot)
        XCTAssertEqual(nonGitFiles, ["src/main.go"])
    }

    func testTimelineScrollAnchorInvariantAndStrandedViewportGuard() {
        // Content grew downward while user stayed put -> stay locked near bottom.
        XCTAssertTrue(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: true,
                previousDistanceFromBottom: 12,
                distanceFromBottom: 220,
                previousContentOffsetY: 1400,
                contentOffsetY: 1400,
                hasPinnedAnchor: false
            )
        )

        // User explicitly scrolled up by trackpad/wheel (even slightly within 96pt of bottom) -> immediately unlock auto-follow.
        XCTAssertFalse(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: true,
                previousDistanceFromBottom: 12,
                distanceFromBottom: 24,
                previousContentOffsetY: 1400,
                contentOffsetY: 1388,
                hasPinnedAnchor: false
            )
        )

        // Starting an upward scroll from 0pt by even 3pt (within the 8pt reattach zone) must immediately detach, never snap back!
        XCTAssertFalse(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: true,
                previousDistanceFromBottom: 0,
                distanceFromBottom: 3,
                previousContentOffsetY: 1600,
                contentOffsetY: 1597,
                hasPinnedAnchor: false,
                isUserScrolling: true,
                isUserDetached: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: false,
                previousDistanceFromBottom: 0,
                distanceFromBottom: 3,
                previousContentOffsetY: 1600,
                contentOffsetY: 1597,
                hasPinnedAnchor: false,
                isUserScrolling: true,
                isUserDetached: true
            )
        )
        // Stationary detached viewport within 8pt while streaming grows must also stay detached (no downward user motion).
        XCTAssertFalse(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: false,
                previousDistanceFromBottom: 3,
                distanceFromBottom: 6,
                previousContentOffsetY: 1597,
                contentOffsetY: 1597,
                hasPinnedAnchor: false,
                isUserScrolling: false,
                isUserDetached: true
            )
        )

        // Staying above the very bottom (e.g. 40pt away) while detached must NOT get yanked back by streaming output.
        XCTAssertFalse(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: false,
                previousDistanceFromBottom: 220,
                distanceFromBottom: 40,
                previousContentOffsetY: 1380,
                contentOffsetY: 1560,
                hasPinnedAnchor: false,
                isUserDetached: true
            )
        )

        // Scrolling all the way back to the very bottom (<= 8pt) re-locks auto-follow.
        XCTAssertTrue(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: false,
                previousDistanceFromBottom: 40,
                distanceFromBottom: 4,
                previousContentOffsetY: 1560,
                contentOffsetY: 1596,
                hasPinnedAnchor: false,
                isUserDetached: true
            )
        )

        // Trackpad rubber-band rebound at bottom (`distanceFromBottom` rebounding from -18pt back to 0pt,
        // where `contentOffsetY` decreases) must NOT misclassify as an upward user scroll away from bottom.
        XCTAssertTrue(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: true,
                previousDistanceFromBottom: -18,
                distanceFromBottom: -4,
                previousContentOffsetY: 1618,
                contentOffsetY: 1604,
                hasPinnedAnchor: false,
                isUserScrolling: true,
                isUserDetached: false
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: true,
                previousDistanceFromBottom: -4,
                distanceFromBottom: 0,
                previousContentOffsetY: 1604,
                contentOffsetY: 1600,
                hasPinnedAnchor: false,
                isUserScrolling: true,
                isUserDetached: false
            )
        )

        // Stranded viewport after active block collapses (offset way below shrunk stack).
        XCTAssertTrue(
            AgentTimelineScrollView.isViewportStrandedBelowContent(
                contentFrame: CGRect(x: 0, y: -1200, width: 600, height: 420),
                viewportHeight: 600
            )
        )
        // Normal short content anchored from top (minY == 0) is NOT stranded.
        XCTAssertFalse(
            AgentTimelineScrollView.isViewportStrandedBelowContent(
                contentFrame: CGRect(x: 0, y: 0, width: 600, height: 260),
                viewportHeight: 600
            )
        )

        // Completion height shrink stranding clipView origin past document maxY clamps synchronously.
        XCTAssertEqual(
            AgentTimelineScrollView.clampedOriginYIfOvershot(
                currentOriginY: 1200,
                documentBounds: CGRect(x: 0, y: 0, width: 640, height: 900),
                viewportHeight: 600,
                isFlipped: true
            ),
            300
        )
        // Shrinking shorter than viewport clamps back to document origin 0.
        XCTAssertEqual(
            AgentTimelineScrollView.clampedOriginYIfOvershot(
                currentOriginY: 800,
                documentBounds: CGRect(x: 0, y: 0, width: 640, height: 420),
                viewportHeight: 600,
                isFlipped: true
            ),
            0
        )
        // Normal scroll offset inside bounds is never disturbed when user reads history.
        XCTAssertNil(
            AgentTimelineScrollView.clampedOriginYIfOvershot(
                currentOriginY: 200,
                documentBounds: CGRect(x: 0, y: 0, width: 640, height: 1800),
                viewportHeight: 600,
                isFlipped: true
            )
        )
        // Non-flipped AppKit coordinate system uses bottomInset at minY and topInset at maxY.
        XCTAssertNil(
            AgentTimelineScrollView.clampedOriginYIfOvershot(
                currentOriginY: -24,
                documentBounds: CGRect(x: 0, y: 0, width: 640, height: 1200),
                viewportHeight: 600,
                isFlipped: false,
                topInset: 8,
                bottomInset: 24
            )
        )
        XCTAssertEqual(
            AgentTimelineScrollView.clampedOriginYIfOvershot(
                currentOriginY: 640,
                documentBounds: CGRect(x: 0, y: 0, width: 640, height: 1200),
                viewportHeight: 600,
                isFlipped: false,
                topInset: 8,
                bottomInset: 24
            ),
            608
        )
    }

    func testCodexReasoningCompletedFallbackAndDebouncedThreadStorePersistence() async throws {
        let reasoningParams: JSONValue = .object([
            "item": .object([
                "id": .string("rs_1"),
                "type": .string("reasoning"),
                "summary": .array([
                    .object(["type": .string("summary_text"), "text": .string("Inspecting msgtype mapping")])
                ])
            ])
        ])
        let deltas = CodexDriver.parseNotification(method: "item/completed", params: reasoningParams)
        XCTAssertEqual(deltas.count, 2)
        guard case .thinkingDelta(let text) = deltas[0],
              case .thinkingFinished = deltas[1] else {
            return XCTFail("Expected thinkingDelta + thinkingFinished")
        }
        XCTAssertEqual(text, "Inspecting msgtype mapping")

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("threadstore-debounce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ThreadStore(directoryURL: tmpDir)
        let thread = AgentThreadRecord(title: "Debounce Test")
        try await store.save(thread)

        let updated = try await store.mutateReturning(id: thread.id, persistPolicy: .debounced) { record in
            record.title = "Updated In Memory"
            return true
        }
        XCTAssertEqual(updated?.record.title, "Updated In Memory")
        let inMem = await store.thread(id: thread.id)
        XCTAssertEqual(inMem?.title, "Updated In Memory")

        try await store.flush(id: thread.id)
        await store.reloadFromDisk()
        let reloaded = await store.thread(id: thread.id)
        XCTAssertEqual(reloaded?.title, "Updated In Memory")
    }

    func testComposeViewerSelectionPromptFormatsDisplayAndContextEnvelope() {
        let result = AppStore.composeViewerSelectionPrompt(
            filePath: "message/msgtype.go",
            lineRange: 10...24,
            paneSide: .right,
            isDiff: true,
            selectedText: "func ParseMsg() {}\n",
            question: "为什么这里返回 nil？"
        )
        XCTAssertEqual(result.displayText, "@message/msgtype.go (L10-L24)\n为什么这里返回 nil？")
        let extracted = AgentPromptContextEnvelope.extract(from: result.fullPrompt)
        XCTAssertEqual(extracted.userMessage, result.displayText)
        let extractedFull = extracted.fullPrompt ?? ""
        XCTAssertNotNil(extracted.fullPrompt)
        XCTAssertTrue(extractedFull.contains("Selected code from `message/msgtype.go` (L10-L24, Working Tree):"))
        XCTAssertTrue(extractedFull.contains("```go\nfunc ParseMsg() {}\n```"))
    }

    func testPromptContextEnvelopeMergesNestedWrapsAndStripsMultipleEnvelopes() {
        let composed = AppStore.composeViewerSelectionPrompt(
            filePath: "datastruct/datastruct.go",
            lineRange: 5133...5134,
            paneSide: .right,
            isDiff: false,
            selectedText: "CDCount    int8\n    CDTime        time.Time\n",
            question: "这两个赋值是按当前联盟所有记录的最大的 Count 给的吗"
        )
        let doubleWrapped = AgentPromptContextEnvelope.wrap(
            context: "# Persona: Alma\nVerify code carefully.",
            userMessage: composed.fullPrompt
        )
        XCTAssertEqual(
            doubleWrapped.components(separatedBy: AgentPromptContextEnvelope.startTag).count - 1,
            1
        )
        let extracted = AgentPromptContextEnvelope.extract(from: doubleWrapped)
        XCTAssertEqual(extracted.userMessage, composed.displayText)
        XCTAssertFalse(extracted.userMessage.contains(AgentPromptContextEnvelope.startTag))
        let full = extracted.fullPrompt ?? ""
        XCTAssertTrue(full.contains("# Persona: Alma"))
        XCTAssertTrue(full.contains("Selected code from `datastruct/datastruct.go` (L5133-L5134):"))
        XCTAssertFalse(full.contains(AgentPromptContextEnvelope.startTag))

        // Legacy consecutive envelopes should also peel cleanly.
        let legacyConsecutive = """
        \(AgentPromptContextEnvelope.startTag)
        # Persona: Alma
        \(AgentPromptContextEnvelope.endTag)
        \(composed.fullPrompt)
        """
        let legacyExtracted = AgentPromptContextEnvelope.extract(from: legacyConsecutive)
        XCTAssertEqual(legacyExtracted.userMessage, composed.displayText)
        XCTAssertTrue((legacyExtracted.fullPrompt ?? "").contains("Selected code from `datastruct/datastruct.go` (L5133-L5134):"))
    }

    func testUserBubbleExtractContentFormatsQuotedCodeFromEnvelopeAndInlineFences() {
        let composed = AppStore.composeViewerSelectionPrompt(
            filePath: "datastruct/datastruct.go",
            lineRange: 5133...5134,
            paneSide: .right,
            isDiff: false,
            selectedText: "CDCount    int8\n    CDTime        time.Time",
            question: "这两个赋值是按当前联盟所有记录的最大的 Count 给的吗"
        )
        let envelopeExtracted = AgentPromptContextEnvelope.extract(from: composed.fullPrompt)
        let fromFullPrompt = AlmaUserBubbleBlock.extractBubbleContent(
            from: envelopeExtracted.userMessage,
            fullPrompt: envelopeExtracted.fullPrompt,
            hasAttachments: false
        )
        XCTAssertEqual(fromFullPrompt.quotedCodeBlocks.count, 1)
        XCTAssertEqual(fromFullPrompt.quotedCodeBlocks.first?.filePath, "datastruct/datastruct.go")
        XCTAssertEqual(fromFullPrompt.quotedCodeBlocks.first?.lineLabel, "L5133-L5134")
        XCTAssertEqual(fromFullPrompt.quotedCodeBlocks.first?.language, "go")
        XCTAssertEqual(fromFullPrompt.quotedCodeBlocks.first?.code, "CDCount    int8\n    CDTime        time.Time")
        XCTAssertEqual(fromFullPrompt.proseText, "这两个赋值是按当前联盟所有记录的最大的 Count 给的吗")

        // Legacy persisted double-wrapped `userMessage` still recovers clean formatted card without raw tags.
        let fromLegacyText = AlmaUserBubbleBlock.extractBubbleContent(
            from: composed.fullPrompt,
            fullPrompt: nil,
            hasAttachments: false
        )
        XCTAssertEqual(fromLegacyText.quotedCodeBlocks, fromFullPrompt.quotedCodeBlocks)
        XCTAssertEqual(fromLegacyText.proseText, "这两个赋值是按当前联盟所有记录的最大的 Count 给的吗")
        XCTAssertFalse(fromLegacyText.plainBody.contains(AgentPromptContextEnvelope.startTag))

        // Inline quote inserted via `quoteViewerSelectionIntoCurrentThread` formats into `.codeBlock` + `.text`.
        let inlineText = """
        @message/msgtype.go (L10-L24)
        ```go
        func ParseMsg() {}
        ```

        为什么这里返回 nil？
        """
        let fromInline = AlmaUserBubbleBlock.extractBubbleContent(
            from: inlineText,
            fullPrompt: nil,
            hasAttachments: false
        )
        XCTAssertEqual(fromInline.quotedCodeBlocks.count, 0)
        XCTAssertEqual(fromInline.bodySegments.count, 2)
        if case .codeBlock(let inlineBlock) = fromInline.bodySegments[0] {
            XCTAssertEqual(inlineBlock.filePath, "message/msgtype.go")
            XCTAssertEqual(inlineBlock.lineLabel, "L10-L24")
            XCTAssertEqual(inlineBlock.language, "go")
            XCTAssertEqual(inlineBlock.code, "func ParseMsg() {}")
        } else {
            XCTFail("Expected inline code block segment")
        }
        XCTAssertEqual(fromInline.proseText, "为什么这里返回 nil？")
    }

    func testNormalizeQuotedCodeDedentCommonIndentationAndParseLineRangeBounds() {
        let uniformTabs = "\n\t\tCDCount            int8\n\t\tCDTime             time.Time\n"
        XCTAssertEqual(
            AppStore.normalizeQuotedCode(uniformTabs),
            "CDCount            int8\nCDTime             time.Time"
        )

        let nestedTabs = "\t\tif ok {\n\t\t\treturn\n\t\t}"
        XCTAssertEqual(
            AppStore.normalizeQuotedCode(nestedTabs),
            "if ok {\n\treturn\n}"
        )

        let blockRange = AlmaUserQuotedCodeBlock(
            id: "1",
            filePath: "datastruct/datastruct.go",
            lineLabel: "L5133-L5134",
            sideLabel: nil,
            language: "go",
            code: "CDCount int8"
        )
        XCTAssertEqual(blockRange.lineRangeBounds?.start, 5133)
        XCTAssertEqual(blockRange.lineRangeBounds?.end, 5134)

        let singleLine = AlmaUserQuotedCodeBlock(
            id: "2",
            filePath: "datastruct/datastruct.go",
            lineLabel: "L5133",
            sideLabel: nil,
            language: "go",
            code: "CDCount int8"
        )
        XCTAssertEqual(singleLine.lineRangeBounds?.start, 5133)
        XCTAssertNil(singleLine.lineRangeBounds?.end)
    }

    func testCodeCanvasSelectionOverlayLineRangeMatchesOneBasedLinesWithoutDoubleOffset() {
        let lines = [
            "type StWonderBattleInfo struct {",
            "\tWBId uint8",
            "\tCDTime time.Time",
            "}",
            ""
        ]
        let doc = DiffDocument(left: .empty, right: TextBuffer(lines: lines), hunks: [], language: .go, isPlainFile: true)
        let canvas = CodeCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        canvas.setDocument(doc, mode: .single)

        final class SpyDelegate: CodeCanvasDelegate {
            var lastOverlay: ViewerSelectionOverlay?
            func canvasDidRequestExit(_ canvas: CodeCanvasView) {}
            func canvasContextMenu(_ canvas: CodeCanvasView) -> NSMenu? { nil }
            func canvasDidMagnify(_ canvas: CodeCanvasView, by delta: CGFloat) {}
            func canvas(_ canvas: CodeCanvasView, revertHunk index: Int) {}
            func canvas(_ canvas: CodeCanvasView, resolveConflict index: Int, choice: ConflictChoice) {}
            func canvas(_ canvas: CodeCanvasView, toggleCommitHunk index: Int) {}
            func canvasDidEdit(_ canvas: CodeCanvasView) {}
            func canvas(_ canvas: CodeCanvasView, hoverAnnotation entry: LineAnnotations.Entry?, anchor: CGPoint) {}
            func canvas(_ canvas: CodeCanvasView, openAnnotation entry: LineAnnotations.Entry) {}
            func canvas(_ canvas: CodeCanvasView, goToDefinitionAt line: Int, character: Int) {}
            func canvas(_ canvas: CodeCanvasView, goToImplementationAt line: Int, character: Int) {}
            func canvas(_ canvas: CodeCanvasView, didUpdateVimState state: VimUIState) {}
            func canvas(_ canvas: CodeCanvasView, performVimAction action: VimAction, line: Int, column: Int) {}
            func canvas(_ canvas: CodeCanvasView, recordJumpOrigin origin: TextPosition) {}
            func canvas(_ canvas: CodeCanvasView, jumpToMoveCounterpart hunkIndex: Int) {}
            func canvas(_ canvas: CodeCanvasView, expandFoldSegment segmentIndex: Int) {}
            func canvas(_ canvas: CodeCanvasView, didSelectHunk index: Int) {}
            func canvas(_ canvas: CodeCanvasView, didClickStickyLine line: Int, side: Side, slotIndex: Int) {}
            func canvas(_ canvas: CodeCanvasView, didUpdateSelection selection: ViewerSelectionOverlay?) {
                lastOverlay = selection
            }
        }

        let spy = SpyDelegate()
        canvas.delegate = spy
        canvas.selection = TextSelection(
            pane: .right,
            anchor: TextPosition(row: 0, column: 0),
            head: TextPosition(row: 3, column: 1)
        )
        XCTAssertEqual(canvas.selectedLineRange(), 1...4)
        XCTAssertEqual(spy.lastOverlay?.lineRange, 1...4)

        // Ending at column 0 on row 4 (without selecting any character on row 4) stays 1...4.
        canvas.selection = TextSelection(
            pane: .right,
            anchor: TextPosition(row: 0, column: 0),
            head: TextPosition(row: 4, column: 0)
        )
        XCTAssertEqual(canvas.selectedLineRange(), 1...4)
        XCTAssertEqual(spy.lastOverlay?.lineRange, 1...4)
    }

    func testTimelineScrollPhysicsAccelerationDecelerationAndNoOvershoot() {
        var pos: CGFloat = 0
        var vel: CGFloat = 0
        let target: CGFloat = 240
        var velocities: [CGFloat] = []

        for _ in 0..<150 {
            let next = TimelineScrollPhysics.step(
                position: pos,
                velocity: vel,
                target: target,
                dt: 1.0 / 120.0,
                omega: 9.2,
                zeta: 1.0
            )
            pos = next.position
            vel = next.velocity
            velocities.append(vel)
            XCTAssertGreaterThanOrEqual(pos, 0)
            XCTAssertLessThanOrEqual(pos, target)
            if next.isSettled { break }
        }

        // Starts smoothly from rest, accelerates to a peak velocity, then decelerates without overshooting.
        let peakIndex = velocities.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        XCTAssertGreaterThan(peakIndex, 3)
        XCTAssertGreaterThan(velocities[peakIndex], 100)
        XCTAssertLessThan(vel, velocities[peakIndex])
        XCTAssertEqual(pos, target, accuracy: 0.5)
    }

    @MainActor
    func testTimelineDampedScrollerJumpToBottomInitialBottomAndMinimapTopOffsetJump() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 6000))
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let scroller = TimelineDampedScroller()
        var detachedEvents: [Bool] = []
        scroller.onUserDetachmentChanged = { detached in
            detachedEvents.append(detached)
        }
        scroller.attach(to: scrollView)

        // 1. Mid-scroll jumpToBottom must land at bottom and remain attached (no false button reappearance).
        _ = scroller.scrollToTopOffsetY(2200)
        scroller.setUserDetachedFromBottom(true)
        var settledCallbackCalled = false
        let jumpedBottom = scroller.jumpToBottom(omega: 15.5) {
            settledCallbackCalled = true
        }
        XCTAssertTrue(jumpedBottom)
        let jumpDeadline = Date(timeIntervalSinceNow: 1.5)
        while !settledCallbackCalled && Date() < jumpDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(settledCallbackCalled)
        XCTAssertTrue(scroller.isAtBottom)
        XCTAssertFalse(scroller.isUserDetachedFromBottom)
        XCTAssertFalse(detachedEvents.last ?? false)

        // 2. Long conversation initial placement stays pinned to bottom across late document expansions.
        let threadID = UUID()
        docView.setFrameSize(NSSize(width: 600, height: 1400))
        scroller.armInitialPlacement(.bottom, for: threadID, settleDuration: 0.48)
        XCTAssertTrue(scroller.isAtBottom)
        docView.setFrameSize(NSSize(width: 600, height: 8500))
        XCTAssertTrue(scroller.isAtBottom)
        XCTAssertFalse(scroller.isUserDetachedFromBottom)

        // 3. Minimap turn anchor lookup + far jumpToTopOffsetY pre-positions near target and settles smoothly.
        let registry = TimelineTurnAnchorRegistry()
        let turnID = UUID()
        let turnMarker = NSView(frame: NSRect(x: 0, y: 920, width: 560, height: 180))
        docView.addSubview(turnMarker)
        registry.register(turnMarker, for: turnID)
        let resolvedOffset = registry.topOffsetY(forTurnID: turnID, in: scrollView)
        XCTAssertEqual(resolvedOffset ?? -1, 920, accuracy: 0.5)

        scroller.setUserDetachedFromBottom(true)
        var minimapSettled = false
        let startedMinimapJump = scroller.jumpToTopOffsetY(920, omega: 15.5, onSettled: {
            minimapSettled = true
        })
        XCTAssertTrue(startedMinimapJump)
        // Far jump (> 900pt) immediately pre-positions within one lead screen (<= 560pt away from target).
        XCTAssertLessThanOrEqual(abs((scroller.currentTopOffsetY() ?? 0) - 920), 565)
        let minimapDeadline = Date(timeIntervalSinceNow: 1.5)
        while !minimapSettled && Date() < minimapDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(minimapSettled)
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, 920, accuracy: 1.0)
        XCTAssertTrue(scroller.isUserDetachedFromBottom)

        scroller.detach()
    }

    @MainActor
    func testMarkdownTableColumnLayoutWrapsLongDescriptionColumn() throws {
        let headers = ["检查项", "结论", "说明"]
        let rows = [
            ["锁与并发", "未发现新增嵌套锁", "本次仅在 [quickdeploy_webadmin.go](file:///tmp/quickdeploy_webadmin.go#L42) 沿用 t.mu，与 t.saveMu 锁序保持一致"],
            ["存量兼容", "无已知破坏", "未引入硬编码 Phases[2] 下标，兼容 4 阶段历史运行记录"],
        ]
        let widths = try XCTUnwrap(MarkdownTableColumnLayout.resolveColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: 560,
            fontSize: 12.5
        ))
        XCTAssertEqual(widths.count, 3)
        XCTAssertEqual(widths.reduce(0, +), 560, accuracy: 1.0)
        XCTAssertGreaterThan(widths[2], widths[0])
        XCTAssertGreaterThan(widths[2], widths[1])

        // Wide many-column tables that cannot fit comfortably still fall back to horizontal scrolling (`nil`).
        let wideHeaders = (1...8).map { "Column \($0)" }
        let wideRows = [(1...8).map { "Value \($0)" }]
        XCTAssertNil(MarkdownTableColumnLayout.resolveColumnWidths(
            headers: wideHeaders,
            rows: wideRows,
            availableWidth: 400,
            fontSize: 12.5
        ))
    }

    func testMermaidResponsiveDiagramConvertsOverflowingLRToTD() throws {
        let source = """
        flowchart LR
            A[execMigrate 启动 SSH 执行 migrate-only 参数] --> B[点跳过终止或 10m 超时触发]
            B --> C[清理残留进程与本地状态]
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .flowchart(let raw) = diagram else { return XCTFail("Expected flowchart") }
        XCTAssertEqual(raw.direction, .lr)

        let narrowDiagram = MermaidDiagramView.responsiveDiagram(for: diagram, availableWidth: 440)
        guard case .flowchart(let vertical) = narrowDiagram else { return XCTFail("Expected flowchart") }
        XCTAssertEqual(vertical.direction, .td)

        let wideDiagram = MermaidDiagramView.responsiveDiagram(for: diagram, availableWidth: 1600)
        guard case .flowchart(let keptLR) = wideDiagram else { return XCTFail("Expected flowchart") }
        XCTAssertEqual(keptLR.direction, .lr)
    }

    @MainActor
    func testNarrowMarkdownWithListAndOverflowingLRMermaidStaysWithinBound() {
        let md = """
        1. [高] 远程 SQL 迁移超时未终止进程，并可能重放启用/重启
           - 位置：`autoDeploy.py`, `autoDeploy_webadmin.py`, `webadmin.go`
           - 直观流程：

        ```mermaid
        flowchart LR
            A[execMigrate 启动 SSH 执行 migrate-only 参数] --> B[点跳过终止或 10m 超时触发]
            B --> C[CommandContext 仅杀本地进程]
            C --> D[远端服务忽略 SIGHUP 继续存活]
            D --> E{后续操作}
        ```

           - 原因：所有服务均调用 `utils.IgnoreSignal()`（如 `gameserver/main.go`）忽略 `SIGHUP`，且 `ssh` 未带 `-t` 参数或超时清理逻辑，导致远端迁移进程残留并引发状态不一致，进而影响后续步骤执行。
           - 建议：在远端创建隔离进程组并超时发送显式终止信号，同时持久化幂等标记防止重放冲突。

        2. [中] Webadmin 部署步骤先替换二进制再执行 migrate，可能导致版本断档与配置读取异常，需要在 `DeployWebadminLocal` 前置完成幂等校验并回滚残留文件。
        """

        let maxColWidth: CGFloat = 852
        let view = AlmaMarkdownView(
            markdown: md,
            repoRootPath: nil,
            isStreaming: false
        )
        .environment(\.almaMarkdownMaxWidth, maxColWidth)
        .frame(width: maxColWidth, alignment: .leading)

        let hv = NSHostingView(rootView: view)
        hv.frame = NSRect(x: 0, y: 0, width: maxColWidth, height: 1200)
        hv.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hv.fittingSize.width, maxColWidth + 0.5)
    }

    @MainActor
    func testThinkingFinalizesImmediatelyWhenNextOperationStarts() {
        var turn = AgentTurnRecord(userMessage: "Analyze deployment timeout", status: .running)

        AppStore.applyDelta(.thinkingDelta("First phase reasoning inspecting logs..."), to: &turn)
        XCTAssertEqual(turn.items.count, 1)
        if case .thinking(_, let streaming1, _) = turn.items[0].kind {
            XCTAssertTrue(streaming1)
        } else {
            XCTFail("Expected initial thinking item")
        }

        // Starting the next tool call immediately finalizes the prior streaming thinking block.
        AppStore.applyDelta(.toolCallStarted(id: "tool-1", title: "Read main.go", kind: "read", input: nil, segmentKey: nil), to: &turn)
        AppStore.applyDelta(.thinkingDelta("Second phase reasoning after tool start..."), to: &turn)

        XCTAssertEqual(turn.items.count, 3)
        if case .thinking(_, let firstStreamingAfterTool, _) = turn.items[0].kind {
            XCTAssertFalse(firstStreamingAfterTool)
        } else {
            XCTFail("Expected finalized first thinking item")
        }
        if case .thinking(_, let secondStreaming, _) = turn.items[2].kind {
            XCTAssertTrue(secondStreaming)
        } else {
            XCTFail("Expected active second thinking item")
        }

        // Emitting assistant reply immediately finalizes the second thinking item too.
        AppStore.applyDelta(.messageDelta("Here are the findings."), to: &turn)
        if case .thinking(_, let secondAfterReply, _) = turn.items[2].kind {
            XCTAssertFalse(secondAfterReply)
        } else {
            XCTFail("Expected finalized second thinking item after messageDelta")
        }
    }

    @MainActor
    func testProviderConfigCustomIconAndModelDisplayAliasesCodableAndMerge() throws {
        let legacyJSON = """
        {
          "id": "codex-legacy",
          "kind": "codex",
          "label": "Codex"
        }
        """
        let legacy = try JSONDecoder().decode(ProviderInstanceConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.customIconData)
        XCTAssertEqual(legacy.modelDisplayNames, [:])
        XCTAssertFalse(legacy.isCustomEndpointInstance)

        let officialOpenAI = ProviderInstanceConfig(
            id: "oai-official",
            kind: .openAIAPI,
            endpointURL: URL(string: "https://api.openai.com/v1")
        )
        XCTAssertFalse(officialOpenAI.isCustomEndpointInstance)

        let deepSeek = ProviderInstanceConfig(
            id: "oai-deepseek",
            kind: .openAIAPI,
            label: "DeepSeek",
            endpointURL: URL(string: "https://api.deepseek.com/v1"),
            customModelIDs: ["deepseek-chat"],
            customIconData: Data([0x89, 0x50, 0x4E, 0x47]),
            modelDisplayNames: [
                "deepseek-chat": "DeepSeek V3 Custom",
                "gpt-5": "GPT-5 Flagship",
            ]
        )
        XCTAssertTrue(deepSeek.isCustomEndpointInstance)

        let encoded = try JSONEncoder().encode(deepSeek)
        let decoded = try JSONDecoder().decode(ProviderInstanceConfig.self, from: encoded)
        XCTAssertEqual(decoded.customIconData, Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertEqual(decoded.displayName(forModelID: "deepseek-chat", defaultName: "deepseek-chat"), "DeepSeek V3 Custom")

        let base = AgentModelDisplayHelpers.baseModels(from: [
            ProviderModelDescriptor(id: "gpt-5", name: "GPT-5 (Medium)", provider: .openAIAPI, supportedReasoningEfforts: ["medium"]),
            ProviderModelDescriptor(id: "gpt-5", name: "GPT-5 (High)", provider: .openAIAPI, supportedReasoningEfforts: ["high"]),
        ], selectedModelID: nil)
        let merged = AgentModelDisplayHelpers.mergedModels(for: decoded, kind: .openAIAPI, baseModels: base)
        XCTAssertEqual(merged.map(\.id), ["gpt-5", "deepseek-chat"])
        XCTAssertEqual(merged.map(\.name), ["GPT-5 Flagship", "DeepSeek V3 Custom"])
    }

    @MainActor
    func testSettingsUnifiedAITaskModelSelectionAndProjectCustomIcons() throws {
        let suiteName = "DifTests-UnifiedAI-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to allocate isolated UserDefaults")
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        settings.setAIProvider(.claude, for: .commit)
        settings.setAIModel("claude-sonnet-4-6", for: .claude, task: .commit)
        let migratedCommit = settings.aiTaskModelSelection(for: .commit)
        XCTAssertEqual(migratedCommit.provider, .claude)
        XCTAssertEqual(migratedCommit.modelID, "claude-sonnet-4-6")

        let customSelection = ModelSelection(
            provider: .openAIAPI,
            instanceID: "deepseek-1",
            modelID: "deepseek-reasoner"
        )
        settings.setAITaskModelSelection(customSelection, for: .grouping)

        let tempRepo = try makeTempDir("project-icon-repo")
        let iconBytes = Data([0x01, 0x02, 0x03, 0x04])
        settings.setProjectCustomIconData(iconBytes, forRepoPath: tempRepo.path)

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.aiTaskModelSelection(for: .grouping), customSelection)
        XCTAssertEqual(reloaded.projectCustomIconData(forRepoPath: tempRepo.path), iconBytes)

        reloaded.setProjectCustomIconData(nil, forRepoPath: tempRepo.path)
        let cleared = Settings(defaults: defaults)
        XCTAssertNil(cleared.projectCustomIconData(forRepoPath: tempRepo.path))
    }

    @MainActor
    func testProviderIconGenerationAndSettledThreadProjectGrouping() throws {
        for kind in T3ProviderKind.allCases {
            let img = ProviderIconService.shared.iconNSImage(for: nil, kind: kind, size: 16)
            XCTAssertEqual(img.size.width, 16, accuracy: 0.1)
            XCTAssertEqual(img.size.height, 16, accuracy: 0.1)
            XCTAssertFalse(img.isTemplate)
            XCTAssertFalse(img.representations.isEmpty)
        }

        let customAPI = ProviderInstanceConfig(
            id: "custom-llm",
            kind: .openAIAPI,
            label: "DeepSeek",
            endpointURL: URL(string: "https://api.deepseek.invalid/v1")
        )
        let monogram = ProviderIconService.shared.iconNSImage(for: customAPI, kind: .openAIAPI, size: 16)
        XCTAssertEqual(monogram.size, NSSize(width: 16, height: 16))
        XCTAssertFalse(monogram.isTemplate)

        let rootURL = try makeTempDir("repo-main")
        let wtURL = try makeTempDir("repo-wt")
        let otherURL = try makeTempDir("repo-other")
        let rootProject = Project(url: rootURL)
        let wtProject = Project(url: wtURL)
        wtProject.worktreeOf = rootProject.id
        let otherProject = Project(url: otherURL)

        var t1 = AgentThreadRecord(
            title: "Fix sidebar icons",
            origin: .chat,
            projectID: rootProject.id,
            repoRootPath: rootURL.path,
            worktreePath: rootURL.path
        )
        t1.settledOverride = .settled
        var t2 = AgentThreadRecord(
            title: "Worktree refactor",
            origin: .chat,
            projectID: wtProject.id,
            repoRootPath: rootURL.path,
            worktreePath: wtURL.path
        )
        t2.settledOverride = .settled
        var t3 = AgentThreadRecord(
            title: "Other repo cleanup",
            origin: .chat,
            projectID: otherProject.id,
            repoRootPath: otherURL.path,
            worktreePath: otherURL.path
        )
        t3.settledOverride = .settled

        let groups = SidebarView.groupSettledThreads([t1, t2, t3], projects: [rootProject, wtProject, otherProject])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(try XCTUnwrap(groups[0].project).id, rootProject.id)
        XCTAssertEqual(groups[0].threads.map(\.id), [t1.id, t2.id])
        XCTAssertEqual(try XCTUnwrap(groups[1].project).id, otherProject.id)
        XCTAssertEqual(groups[1].threads.map(\.id), [t3.id])
    }

    @MainActor
    func testBitmapIconFullFrameNoQuarterClippingAndWebsiteURLCodable() throws {
        // 1. Opaque rectangular image with 4 quadrant colors should center-crop and fill all 4 quadrants without 1/4-corner clipping.
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cgCtx = CGContext(
            data: nil,
            width: 80,
            height: 40,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return XCTFail("Failed to allocate CoreGraphics bitmap context")
        }
        cgCtx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); cgCtx.fill(CGRect(x: 0, y: 20, width: 40, height: 20))   // Top-left
        cgCtx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1); cgCtx.fill(CGRect(x: 40, y: 20, width: 40, height: 20))  // Top-right
        cgCtx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); cgCtx.fill(CGRect(x: 0, y: 0, width: 40, height: 20))    // Bottom-left
        cgCtx.setFillColor(red: 1, green: 1, blue: 0, alpha: 1); cgCtx.fill(CGRect(x: 40, y: 0, width: 40, height: 20))   // Bottom-right
        let srcCG = try XCTUnwrap(cgCtx.makeImage())
        let srcRep = NSBitmapImageRep(cgImage: srcCG)
        let srcImage = NSImage(size: NSSize(width: 80, height: 40))
        srcImage.addRepresentation(srcRep)

        let pngData = try XCTUnwrap(EntityIconUtils.normalizePNGData(from: srcImage, targetPixelSize: 64))
        let renderedMenu = try XCTUnwrap(EntityIconUtils.menuSizedNSImage(from: pngData, pointSize: 16, cornerRadiusFraction: 0))
        let menuBitmap = try XCTUnwrap(renderedMenu.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        let midX = menuBitmap.pixelsWide / 2
        let midY = menuBitmap.pixelsHigh / 2
        XCTAssertGreaterThan(menuBitmap.pixelsWide, 16)

        // All 4 quadrants must have opaque pixels (regression check against bottom-left 1/4 corner bug).
        let q1 = try XCTUnwrap(menuBitmap.colorAt(x: midX / 2, y: midY / 2))
        let q2 = try XCTUnwrap(menuBitmap.colorAt(x: midX + midX / 2, y: midY / 2))
        let q3 = try XCTUnwrap(menuBitmap.colorAt(x: midX / 2, y: midY + midY / 2))
        let q4 = try XCTUnwrap(menuBitmap.colorAt(x: midX + midX / 2, y: midY + midY / 2))
        XCTAssertGreaterThan(q1.alphaComponent, 0.9)
        XCTAssertGreaterThan(q2.alphaComponent, 0.9)
        XCTAssertGreaterThan(q3.alphaComponent, 0.9)
        XCTAssertGreaterThan(q4.alphaComponent, 0.9)

        // 2. All official built-in provider icons must render across quadrants outside bottom-left only,
        // and Antigravity must render across both upper and lower halves (guard against PNG IDAT truncation).
        for kind in [T3ProviderKind.agy, .claude, .anthropicAPI, .codex, .openAIAPI, .opencode, .pi, .grok, .kiro, .fx] {
            let icon = ProviderIconService.shared.iconNSImage(for: nil, kind: kind, size: 16)
            let rep = try XCTUnwrap(icon.representations.compactMap { $0 as? NSBitmapImageRep }.first, "Missing bitmap rep for \(kind)")
            var nonBottomLeftOpaquePixels = 0
            var topHalfOpaque = 0
            var bottomHalfOpaque = 0
            let halfW = rep.pixelsWide / 2
            let halfH = rep.pixelsHigh / 2
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.1 {
                        if x >= halfW || y < halfH {
                            nonBottomLeftOpaquePixels += 1
                        }
                        if y < halfH { topHalfOpaque += 1 } else { bottomHalfOpaque += 1 }
                    }
                }
            }
            XCTAssertGreaterThan(nonBottomLeftOpaquePixels, 8, "Official icon for \(kind) looks quarter-clipped or blank")
            if kind == .agy {
                XCTAssertGreaterThan(topHalfOpaque, 20, "Antigravity icon top half looks missing")
                XCTAssertGreaterThan(bottomHalfOpaque, 20, "Antigravity icon bottom half looks truncated")
            }
        }

        // 3. Provider websiteURL precedence and Codable compatibility.
        let legacyJSON = #"{"id":"oai-1","kind":"openAIAPI","label":"Proxy"}"#
        let legacy = try JSONDecoder().decode(ProviderInstanceConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.websiteURL)

        let customWithSite = ProviderInstanceConfig(
            id: "deepseek-api",
            kind: .openAIAPI,
            label: "DeepSeek",
            endpointURL: URL(string: "https://api.deepseek.com/v1"),
            websiteURL: URL(string: "https://www.deepseek.com")
        )
        XCTAssertEqual(customWithSite.resolvedFaviconSourceURL?.host, "www.deepseek.com")
        let encoded = try JSONEncoder().encode(customWithSite)
        let decoded = try JSONDecoder().decode(ProviderInstanceConfig.self, from: encoded)
        XCTAssertEqual(decoded.websiteURL, URL(string: "https://www.deepseek.com"))
    }

    @MainActor
    func testCustomModelDisplayNamesEverywhereAndAgyACPAssembly() throws {
        let thoughtOpt = ProviderOptionDescriptor(
            id: "thought_level",
            label: "Thinking",
            choices: [
                ProviderOptionChoice(value: "low", label: "Low"),
                ProviderOptionChoice(value: "high", label: "High"),
            ]
        )
        let rawModels = [
            ProviderModelDescriptor(
                id: "gemini-4-hydrogen-low",
                name: "Gemini 4 Hydrogen (Low)",
                provider: .agy,
                supportedReasoningEfforts: ["low", "high"],
                defaultReasoningEffort: "high",
                options: [thoughtOpt]
            ),
            ProviderModelDescriptor(
                id: "gemini-4-hydrogen-high",
                name: "Gemini 4 Hydrogen (High)",
                provider: .agy,
                supportedReasoningEfforts: ["low", "high"],
                defaultReasoningEffort: "high",
                options: [thoughtOpt]
            ),
        ]
        let agyConfig = ProviderInstanceConfig(
            id: "agy-default",
            kind: .agy,
            label: "Antigravity",
            modelDisplayNames: ["gemini-4-hydrogen": "Hydrogen"]
        )

        let legacySelection = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-hydrogen-low")
        XCTAssertEqual(
            AgentModelDisplayHelpers.resolvedModelDisplayName(for: legacySelection, instance: agyConfig, availableModels: rawModels),
            "Hydrogen"
        )
        XCTAssertEqual(
            AgentModelDisplayHelpers.resolvedReasoningEffort(for: legacySelection, descriptor: rawModels.first),
            "low"
        )

        let normalized = AgentModelDisplayHelpers.normalizedBaseSelection(legacySelection, availableModels: rawModels)
        XCTAssertEqual(normalized.modelID, "gemini-4-hydrogen")
        XCTAssertEqual(normalized.reasoningEffort, "low")
        XCTAssertEqual(normalized.options.first(where: { $0.optionID == "thought_level" })?.value, "low")

        // ACP target resolution: clean base + thought_level
        let cleanTarget = AntigravityDriver.resolveACPInvocationTarget(
            for: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen", reasoningEffort: "high"),
            configModelIDs: ["gemini-4-hydrogen", "gemini-4-neon"],
            catalogModelIDs: [],
            hasThoughtLevelOption: true
        )
        XCTAssertEqual(cleanTarget.configModelValue, "gemini-4-hydrogen")
        XCTAssertEqual(cleanTarget.thoughtLevel, "high")

        // ACP target resolution: variant-suffixed catalog target assembly
        let assembledTarget = AntigravityDriver.resolveACPInvocationTarget(
            for: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen", reasoningEffort: "low"),
            configModelIDs: ["gemini-4-hydrogen-low", "gemini-4-hydrogen-high"],
            catalogModelIDs: [],
            hasThoughtLevelOption: false
        )
        XCTAssertEqual(assembledTarget.configModelValue, "gemini-4-hydrogen-low")
    }

    @MainActor
    func testDraftThreadLifecycleAndSidebarDraftGrouping() throws {
        let repoURL = try makeTempDir("draft-repo")
        let repoProject = Project(url: repoURL)
        let vm = AgentWorkspaceViewModel()
        vm.projectsSnapshot = [
            WorkspaceProjectItem(id: repoProject.id, name: repoProject.name, branch: "main", path: repoURL.path)
        ]

        // Opening a new draft should NOT populate sidebar until the user enters content.
        vm.beginNewDraft(
            projectID: repoProject.id,
            repoRootPath: repoURL.path,
            worktreePath: nil,
            createNewWorktree: true,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil
        )
        let draftID = try XCTUnwrap(vm.activeDraftID)
        XCTAssertNil(vm.selectedThread)
        XCTAssertTrue(vm.visibleDraftThreads.isEmpty)
        XCTAssertEqual(SidebarView.draftsByProjectID(projects: [repoProject], drafts: vm.visibleDraftThreads).count, 0)
        XCTAssertTrue((vm.branchLabel(forThread: nil) ?? "").contains("Worktree"))

        // Entering text surfaces the draft in sidebar preview & project grouping.
        vm.draftText = "修复模型别名显示"
        vm.syncActiveDraftContent()
        XCTAssertEqual(vm.visibleDraftThreads.count, 1)
        XCTAssertEqual(vm.visibleDraftThreads.first?.sidebarPreviewTitle, "修复模型别名显示")
        XCTAssertEqual(vm.visibleDraftThreads.first?.headerPreviewTitle, "修复模型别名显示")

        // Long draft text keeps full preview for tooltips/sidebar while headerPreviewTitle truncates with trailing ellipsis.
        let longDraft = "这是一段非常长的草稿输入内容用于验证顶部栏只会截取前面一部分并追加省略号"
        vm.draftText = longDraft
        vm.syncActiveDraftContent()
        XCTAssertEqual(vm.visibleDraftThreads.first?.sidebarPreviewTitle, longDraft)
        XCTAssertEqual(
            vm.visibleDraftThreads.first?.headerPreviewTitle,
            String(longDraft.prefix(ThreadTitleService.defaultInputPrefixMaxChars)) + "…"
        )
        XCTAssertTrue((vm.visibleDraftThreads.first?.headerPreviewTitle.count ?? 0) <= ThreadTitleService.defaultInputPrefixMaxChars + 1)
        let grouped = SidebarView.draftsByProjectID(projects: [repoProject], drafts: vm.visibleDraftThreads)
        XCTAssertEqual(grouped[repoProject.id]?.map(\.id), [draftID])

        // Clearing composer text removes the unsent draft from sidebar again.
        vm.draftText = "   \n "
        vm.syncActiveDraftContent()
        XCTAssertTrue(vm.visibleDraftThreads.isEmpty)

        // Consuming draft on Send removes draft and returns metadata.
        vm.draftText = "正式发送的消息"
        vm.syncActiveDraftContent()
        let consumed = try XCTUnwrap(vm.consumeDraftForSend(id: draftID))
        XCTAssertTrue(consumed.createNewWorktree)
        XCTAssertTrue(vm.visibleDraftThreads.isEmpty)
        XCTAssertNil(vm.activeDraftID)
    }

    func testCombinedTitleAndWorktreeGenerationRandomPlaceholderAndInputPrefixFallback() {
        let randomBranch = ThreadTitleService.makeRandomWorktreeBranch()
        XCTAssertNotNil(randomBranch.range(of: #"^agent-wt-[a-z0-9]{6}$"#, options: .regularExpression))
        XCTAssertTrue(ThreadTitleService.isAutoGeneratedWorktreeBranch(randomBranch))
        XCTAssertTrue(ThreadTitleService.isAutoGeneratedWorktreeBranch("agent-repo-1128-093012"))
        XCTAssertFalse(ThreadTitleService.isAutoGeneratedWorktreeBranch("agent-fix-sidebar-title"))

        XCTAssertEqual(
            ThreadTitleService.inputPrefixFallbackTitle(from: "测试中文标题生成", attachmentNames: []),
            "测试中文标题生成"
        )
        XCTAssertEqual(
            ThreadTitleService.inputPrefixFallbackTitle(from: "   \n  ", attachmentNames: ["screenshot.png"]),
            "screenshot.png"
        )
        let truncated = ThreadTitleService.inputPrefixFallbackTitle(
            from: "This is a much longer first message from the user",
            maxChars: 12
        )
        XCTAssertEqual(truncated, "This is a mu…")

        let parsed = ThreadTitleService.parseTitleAndWorktreeResponse(
            """
            ```json
            {"title":"测试中文标题生成","branch":"test-chinese-title-gen","needsRefinement":false}
            ```
            """,
            projectTitle: "titan"
        )
        XCTAssertEqual(parsed?.title, "测试中文标题生成")
        XCTAssertEqual(parsed?.worktreeSlug, "test-chinese-title-gen")
    }

    @MainActor
    func testOldThreadUnsentInputPerModelReasoningAndWorktreeCollapse() throws {
        // 1. Old (already-sent) thread displays unsent-draft state whenever it retains unsent composer input.
        let t1 = AgentThreadRecord(title: "Thread 1", origin: .chat)
        let t2 = AgentThreadRecord(title: "Thread 2", origin: .chat)
        let vm = AgentWorkspaceViewModel()
        vm.threads = [t1, t2]
        vm.selectRealThread(t1.id)
        XCTAssertFalse(vm.hasUnsentInput(for: t1.id))

        vm.draftText = "Follow-up prompt not sent yet"
        vm.syncActiveRealThreadUnsentState(for: t1.id)
        XCTAssertTrue(vm.hasUnsentInput(for: t1.id))

        vm.selectRealThread(t2.id)
        XCTAssertTrue(vm.hasUnsentInput(for: t1.id))
        XCTAssertFalse(vm.hasUnsentInput(for: t2.id))

        vm.selectRealThread(t1.id)
        XCTAssertEqual(vm.draftText, "Follow-up prompt not sent yet")
        vm.clearUnsentInput(for: t1.id)
        vm.draftText = ""
        XCTAssertFalse(vm.hasUnsentInput(for: t1.id))

        // 2. Per-model reasoning strength choices follow each specific model rather than a hardcoded list.
        let modelA = ProviderModelDescriptor(
            id: "gemini-4-hydrogen",
            name: "Hydrogen",
            provider: .agy,
            supportedReasoningEfforts: ["low", "medium", "high"]
        )
        let modelB = ProviderModelDescriptor(
            id: "claude-opus",
            name: "Opus",
            provider: .agy,
            supportedReasoningEfforts: ["low", "high", "xhigh"]
        )
        let nonReasoning = ProviderModelDescriptor(
            id: "gpt-4o",
            name: "GPT-4o",
            provider: .openAIAPI,
            supportedReasoningEfforts: []
        )
        XCTAssertEqual(
            AgentModelDisplayHelpers.reasoningChoices(for: modelA, provider: .agy).map(\.value),
            ["low", "medium", "high"]
        )
        XCTAssertEqual(
            AgentModelDisplayHelpers.reasoningChoices(for: modelB, provider: .agy).map(\.value),
            ["low", "high", "xhigh"]
        )
        XCTAssertTrue(AgentModelDisplayHelpers.reasoningChoices(for: nonReasoning, provider: .openAIAPI).isEmpty)

        // 3. Sidebar tree collapse hides nested sub-repos & root threads, while keeping linked worktrees visible.
        let paths = ["/repo/app", "/repo/app-wt1", "/repo/app/subrepo"]
        let owners: [Int?] = [nil, 0, nil]
        let defaultRows = ProjectTree.rows(paths: paths, owners: owners, collapsed: ["/repo/app"])
        XCTAssertEqual(defaultRows.map(\.index), [0])

        let visibleWorktreeRows = ProjectTree.rows(
            paths: paths,
            owners: owners,
            collapsed: ["/repo/app"],
            collapseHidesWorktrees: false
        )
        XCTAssertEqual(visibleWorktreeRows.map(\.index), [0, 1])
        XCTAssertEqual(visibleWorktreeRows.map(\.depth), [0, 1])
    }

    @MainActor
    func testMiddleListPaneDefaultHiddenPersistenceEmptyChangesLogAndNoAutoSelect() async throws {
        // 1. Settings.listVisible defaults to false and persists changes.
        let suiteName = "com.nanshanbei.DiffCode.tests.listvisible.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let initialSettings = Settings(defaults: defaults)
        XCTAssertFalse(initialSettings.listVisible)
        initialSettings.listVisible = true
        initialSettings.save()
        XCTAssertTrue(Settings(defaults: defaults).listVisible)

        // 2. Store opens empty-changes project to .log when middle pane opens, and never auto-selects/opens first item.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-middle-pane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Git.executable)
            p.arguments = ["--no-pager", "-c", "commit.gpgsign=false"] + args
            p.currentDirectoryURL = root
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        try "a1\n".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"])
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", "initial"])

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevListVisible = store.listVisible
        let prevSettingsListVisible = store.settings.listVisible
        let prevRequest = store.viewer.request
        defer {
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.listVisible = prevListVisible
            store.settings.listVisible = prevSettingsListVisible
            store.settings.save()
            if let prevRequest { store.viewer.open(prevRequest) } else { store.viewer.clear() }
        }

        store.viewer.clear()
        let project = Project(url: root)
        project.hasLoaded = true
        project.status.changes = []
        store.projects = [project]
        store.selectedProjectID = project.id
        store.listVisible = false

        // Opening middle pane with clean working tree -> defaults to .log without selecting commit #1 or opening a diff.
        store.listVisible = true
        XCTAssertEqual(project.tab, .log)
        XCTAssertNil(project.selectedCommitID)
        XCTAssertNil(store.viewer.request)

        // Wait briefly for loadLog to finish and verify commits loaded without auto-selecting the first commit.
        let deadline = Date().addingTimeInterval(3.0)
        while project.commits.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(project.commits.isEmpty)
        XCTAssertNil(project.selectedCommitID)
        XCTAssertNil(store.viewer.request)

        // Now add working-tree changes and click .changes tab -> still no auto-select/open of first file!
        try "a2\n".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        project.status.changes = [FileChange(path: "a.swift", oldPath: nil, kind: .modified, additions: 1, deletions: 1)]
        store.setTab(.changes)
        XCTAssertEqual(project.tab, .changes)
        XCTAssertNil(project.selectedChangeID)
        XCTAssertNil(store.viewer.request)

        // Arrow-key / explicit stepFile(1) selects and opens the change.
        XCTAssertTrue(store.stepFile(1))
        XCTAssertEqual(project.selectedChangeID, ChangeRow.fileID("a.swift"))
        XCTAssertEqual(store.viewer.request?.path, "a.swift")

        // Clicking .groups with an unselected group session does not auto-open any group file.
        store.viewer.clear()
        let group = AIHunkGroup(name: "Group", summary: "Summary", files: [AIHunkGroupFile(path: "a.swift", hunkIndices: [0])])
        let result = AIHunkGroupingResult(groups: [group], totalHunks: 1, totalFiles: 1, provider: .codex, model: nil, generatedAt: Date())
        let session = AIGroupSession(source: .workingTree, result: result, files: project.status.changes, selectedGroupID: group.id)
        project.aiGroupSessions = [session]
        project.activeGroupSessionID = session.id
        store.setTab(.groups)
        XCTAssertEqual(project.tab, .groups)
        XCTAssertNil(project.selectedGroupFilePath)
        XCTAssertNil(store.viewer.request)
    }

    func testAlmaGlassPanelRolesHaveDistinctTintsAcrossDarkAndLightModes() {
        for dark in [false, true] {
            for role in AlmaGlassPanelRole.allCases {
                let app = role.appearance(isDark: dark)
                XCTAssertNotEqual(app.tint, .clear)
                XCTAssertNotEqual(app.fallbackFill, .clear)
                XCTAssertNotEqual(app.border, .clear)
            }
            for well in AlmaGlassWellRole.allCases {
                let colors = well.colors(isDark: dark)
                XCTAssertNotEqual(colors.fill, .clear)
                XCTAssertNotEqual(colors.border, .clear)
            }
            // Key panel types keep distinct base hues/tints (thinking vs toolCall vs mermaid vs changedFiles vs trace).
            let distinct = Set([
                NSColor(AlmaGlassPanelRole.thinking.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.toolCall.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.toolRunning.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.toolError.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.mermaid.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.codeBlock.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.diffBlock.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.table.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.changedFiles.appearance(isDark: dark).tint),
                NSColor(AlmaGlassPanelRole.trace.appearance(isDark: dark).tint),
            ])
            XCTAssertEqual(distinct.count, 10)
            // Tool input and tool output inner wells use distinct base tints.
            XCTAssertNotEqual(
                NSColor(AlmaGlassWellRole.toolInput.colors(isDark: dark).fill),
                NSColor(AlmaGlassWellRole.toolOutput.colors(isDark: dark).fill)
            )
            // Tool row status wells (running, error, neutral) keep distinct tints in both light and dark modes.
            let rowWellFills = Set([
                NSColor(AlmaGlassWellRole.toolRunningRow.colors(isDark: dark).fill),
                NSColor(AlmaGlassWellRole.toolErrorRow.colors(isDark: dark).fill),
                NSColor(AlmaGlassWellRole.toolRow.colors(isDark: dark).fill),
            ])
            XCTAssertEqual(rowWellFills.count, 3)

            XCTAssertEqual(ToolCallStatus.outputError.almaWellRole, .toolErrorRow)
            XCTAssertEqual(ToolCallStatus.outputDenied.almaWellRole, .toolErrorRow)
            XCTAssertEqual(ToolCallStatus.permissionDenied.almaWellRole, .toolErrorRow)
            XCTAssertEqual(ToolCallStatus.inputStreaming.almaWellRole, .toolRunningRow)
            XCTAssertEqual(ToolCallStatus.inputAvailable.almaWellRole, .toolRunningRow)
            XCTAssertEqual(ToolCallStatus.permissionRequested.almaWellRole, .toolRunningRow)
            XCTAssertEqual(ToolCallStatus.approvalRequested.almaWellRole, .toolRunningRow)
            XCTAssertEqual(ToolCallStatus.outputAvailable.almaWellRole, .toolRow)
            XCTAssertEqual(ToolCallStatus.approvalResponded.almaWellRole, .toolRow)
            XCTAssertEqual(ToolCallStatus.cancelled.almaWellRole, .toolRow)

            XCTAssertNotEqual(ToolCallStatus.outputError.almaRowBackgroundTint(isDark: dark), .clear)
            XCTAssertNotEqual(ToolCallStatus.inputAvailable.almaRowBackgroundTint(isDark: dark), .clear)
            XCTAssertEqual(ToolCallStatus.outputAvailable.almaRowBackgroundTint(isDark: dark), .clear)
            XCTAssertEqual(ToolCallStatus.cancelled.almaRowBackgroundTint(isDark: dark), .clear)

            XCTAssertNotNil(ToolCallStatus.outputError.almaRowAccentEdgeColor)
            XCTAssertNotNil(ToolCallStatus.outputDenied.almaRowAccentEdgeColor)
            XCTAssertNotNil(ToolCallStatus.permissionDenied.almaRowAccentEdgeColor)
            XCTAssertNotNil(ToolCallStatus.inputStreaming.almaRowAccentEdgeColor)
            XCTAssertNotNil(ToolCallStatus.inputAvailable.almaRowAccentEdgeColor)
            XCTAssertNil(ToolCallStatus.outputAvailable.almaRowAccentEdgeColor)
            XCTAssertNil(ToolCallStatus.approvalResponded.almaRowAccentEdgeColor)
            XCTAssertNil(ToolCallStatus.cancelled.almaRowAccentEdgeColor)
        }
    }

    @MainActor
    func testDualLiquidGlassSettingsDefaultOffAndToggleIndependently() {
        let suite = "DifDualLiquidGlassSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = Settings(defaults: defaults)
        XCTAssertFalse(initial.agentContentLiquidGlass)
        XCTAssertFalse(initial.markdownPreviewLiquidGlass)

        initial.agentContentLiquidGlass = true
        initial.save()
        let reloadedAgentOnly = Settings(defaults: defaults)
        XCTAssertTrue(reloadedAgentOnly.agentContentLiquidGlass)
        XCTAssertFalse(reloadedAgentOnly.markdownPreviewLiquidGlass)

        reloadedAgentOnly.agentContentLiquidGlass = false
        reloadedAgentOnly.markdownPreviewLiquidGlass = true
        reloadedAgentOnly.save()
        let reloadedMarkdownOnly = Settings(defaults: defaults)
        XCTAssertFalse(reloadedMarkdownOnly.agentContentLiquidGlass)
        XCTAssertTrue(reloadedMarkdownOnly.markdownPreviewLiquidGlass)

        XCTAssertFalse(AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 680,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        ).liquidGlassEnabled)

        XCTAssertFalse(AlmaVirtualMarkdownCellEnvSnapshot(
            colorScheme: .dark,
            typography: .current(settings: reloadedMarkdownOnly),
            maxWidth: 680,
            viewportHeight: 600,
            repoRootPath: nil
        ).liquidGlassEnabled)
    }

    @MainActor
    func testCommandWClosesFilesDiffsPopupsAndAgentSessionsWithoutClosingWindow() async throws {
        final class CloseTrackingWindow: NSWindow {
            var performCloseCount = 0
            override func performClose(_ sender: Any?) {
                performCloseCount += 1
            }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-cmdw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Git.executable)
            p.arguments = ["--no-pager", "-c", "commit.gpgsign=false"] + args
            p.currentDirectoryURL = root
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        try "v1\n".write(to: root.appendingPathComponent("file.swift"), atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"])
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", "initial"])

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevListVisible = store.listVisible
        let prevPopup = store.popup
        let prevExternal = store.externalRequest
        let prevRequest = store.viewer.request
        let prevWindow = store.window
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevThreads = store.agentWorkspace.threads
        let prevDrafts = store.agentWorkspace.draftThreads
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        let prevActiveDraftID = store.agentWorkspace.activeDraftID
        let prevPendingDraft = store.agentWorkspace.pendingDraft
        let prevSideChatID = store.agentWorkspace.activeSideChatThreadID
        let prevClosedFlag = store.agentWorkspace.hasClosedActiveSession
        let prevDraftText = store.agentWorkspace.draftText
        let prevMainFocus = store.agentWorkspace.isMainComposerFocused
        let prevSideFocus = store.agentWorkspace.isSideChatComposerFocused
        let prevSurface = store.lastFocusedContentSurface

        let trackedWindow = CloseTrackingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        store.window = trackedWindow

        defer {
            store.window = prevWindow
            store.popup = prevPopup
            store.externalRequest = prevExternal
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.listVisible = prevListVisible
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayoutMode
            store.agentWorkspace.layoutMode = prevLayoutMode
            store.settings.save()
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.draftThreads = prevDrafts
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
            store.agentWorkspace.activeDraftID = prevActiveDraftID
            store.agentWorkspace.pendingDraft = prevPendingDraft
            store.agentWorkspace.activeSideChatThreadID = prevSideChatID
            store.agentWorkspace.hasClosedActiveSession = prevClosedFlag
            store.agentWorkspace.draftText = prevDraftText
            store.agentWorkspace.isMainComposerFocused = prevMainFocus
            store.agentWorkspace.isSideChatComposerFocused = prevSideFocus
            store.lastFocusedContentSurface = prevSurface
            if let prevRequest { store.viewer.open(prevRequest) } else { store.viewer.clear() }
        }

        let project = Project(url: root)
        project.hasLoaded = true
        store.projects = [project]
        store.selectedProjectID = project.id
        store.agentPaneVisible = false

        // 1. Open working-tree diff via Changes tab -> ⌘W closes only the diff and clears selection.
        try "v2\n".write(to: root.appendingPathComponent("file.swift"), atomically: true, encoding: .utf8)
        let change = FileChange(path: "file.swift", oldPath: nil, kind: .modified, additions: 1, deletions: 1)
        project.status.changes = [change]
        project.tab = .changes
        project.selectedChangeID = ChangeRow.fileID("file.swift")
        store.changeSelectionChanged(project)
        XCTAssertEqual(store.viewer.request?.path, "file.swift")

        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .viewerDocument)
        XCTAssertNil(store.viewer.request)
        XCTAssertNil(project.selectedChangeID)
        store.syncViewer()
        XCTAssertNil(store.viewer.request)

        // 2. Open plain file + FindBar -> ⌘W closes file & FindBar & clears tree selection.
        project.tab = .files
        project.treeSelectedID = TreeRow.fileID("file.swift")
        store.openFile(in: project, path: "file.swift", line: 1)
        store.viewer.findVisible = true
        XCTAssertEqual(store.viewer.request?.path, "file.swift")

        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .viewerDocument)
        XCTAssertNil(store.viewer.request)
        XCTAssertNil(project.browsedPath)
        XCTAssertNil(project.treeSelectedID)
        XCTAssertFalse(store.viewer.findVisible)

        // 3. Open Group file diff -> ⌘W clears active group file selection & viewer.
        let group = AIHunkGroup(name: "G", summary: "S", files: [AIHunkGroupFile(path: "file.swift", hunkIndices: [0])])
        let gResult = AIHunkGroupingResult(groups: [group], totalHunks: 1, totalFiles: 1, provider: .codex, model: nil, generatedAt: Date())
        let gSession = AIGroupSession(source: .workingTree, result: gResult, files: [change], selectedGroupID: group.id)
        project.aiGroupSessions = [gSession]
        project.activeGroupSessionID = gSession.id
        project.tab = .groups
        store.openGroupItem(project: project, group: group, filePath: "file.swift", hunkIndex: 0)
        XCTAssertEqual(store.viewer.request?.path, "file.swift")

        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .viewerDocument)
        XCTAssertNil(store.viewer.request)
        XCTAssertNil(project.selectedGroupFilePath)
        XCTAssertNil(project.selectedGroupRowID)

        // 4. Open external file -> ⌘W exits external mode and clears viewer.
        let extReq = DiffRequest(root: root, path: "file.swift", oldPath: nil, kind: nil, source: .file)
        store.externalRequest = extReq
        store.viewer.open(extReq)
        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .viewerDocument)
        XCTAssertNil(store.externalRequest)
        XCTAssertNil(store.viewer.request)

        // 5. Open popup -> ⌘W dismisses popup without closing viewer or window.
        store.present(.settings)
        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .popup)
        XCTAssertNil(store.popup)

        // 6. Right-pane Agent session with side-chat + unsent text -> ⌘W closes side-chat first, then active thread,
        // preserving unsent text and not snapping back to visibleThreads.first.
        let t1 = AgentThreadRecord(title: "Thread A", origin: .chat)
        let t2 = AgentThreadRecord(title: "Thread B", origin: .chat)
        let side = AgentThreadRecord(title: "Side", origin: .sideChat, parentThreadID: t1.id)
        store.settings.agentLayoutMode = .rightPane
        store.agentWorkspace.layoutMode = .rightPane
        store.agentPaneVisible = true
        store.agentWorkspace.threads = [t1, t2, side]
        store.agentWorkspace.selectRealThread(t1.id)
        store.agentWorkspace.activeSideChatThreadID = side.id
        store.agentWorkspace.draftText = "unsent follow up"
        store.agentWorkspace.syncActiveRealThreadUnsentState(for: t1.id)
        store.agentWorkspace.isMainComposerFocused = true

        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .agentSession)
        XCTAssertNil(store.agentWorkspace.activeSideChatThreadID)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, t1.id)

        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .agentSession)
        XCTAssertNil(store.agentWorkspace.selectedThread)
        XCTAssertTrue(store.agentWorkspace.hasClosedActiveSession)
        XCTAssertTrue(store.agentWorkspace.hasUnsentInput(for: t1.id))
        XCTAssertTrue(store.agentWorkspace.draftText.isEmpty)

        // Typing into composer clears closed state cleanly and opens a draft; empty pending draft closes cleanly.
        store.agentWorkspace.beginNewDraft(
            projectID: project.id,
            repoRootPath: root.path,
            worktreePath: root.path,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            personaID: nil
        )
        store.agentWorkspace.isMainComposerFocused = true
        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .agentSession)
        XCTAssertNil(store.agentWorkspace.activeDraft)
        XCTAssertTrue(store.agentWorkspace.visibleDraftThreads.isEmpty)

        // Pressing ⌘W on already-empty right pane closes only the pane, and when nothing is open it is a no-op.
        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .agentPane)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .none)

        // 7. ReplaceViewer mode closes both active session and replaceViewer pane back to empty viewer.
        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.agentPaneVisible = true
        store.agentWorkspace.selectRealThread(t2.id)
        XCTAssertEqual(store.closeActiveTargetWithCommandW(keyWindow: trackedWindow), .agentSession)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertNil(store.agentWorkspace.selectedThread)

        XCTAssertEqual(trackedWindow.performCloseCount, 0)
    }

    @MainActor
    func testSidebarWorktreeTreeGeometryAndSessionIndentationHierarchy() {
        for nested in [false, true] {
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: 0)
            let worktreeX = SidebarTreeGeometry.worktreeLeading(ownerDepth: 0, nested: nested)
            let avatarAnchorX = SidebarTreeGeometry.avatarStemAnchorX(ownerDepth: 0, nested: nested)
            let projectSessionX = SidebarTreeGeometry.sessionIndent(ownerDepth: 0, isWorktreeOwner: false)
            let worktreeSessionX = SidebarTreeGeometry.sessionIndent(ownerDepth: 1, isWorktreeOwner: true)

            // Worktree connector spans strictly right from trunkX to the worktree card's leading edge.
            XCTAssertGreaterThan(worktreeX, trunkX)
            // Parent icon anchor connects cleanly down-left onto trunkX (or equals worktreeX when unnested).
            XCTAssertGreaterThanOrEqual(avatarAnchorX, trunkX)
            // Direct sessions stay clear of the vertical worktree trunk, and worktree sessions indent deeper than worktrees.
            XCTAssertGreaterThan(projectSessionX, trunkX)
            XCTAssertGreaterThan(worktreeSessionX, worktreeX)
            XCTAssertGreaterThan(worktreeSessionX, projectSessionX)
        }

        // Connector stroke stays hairline-thin (< 1.0pt) and bridges the inter-row spacing without gaps.
        XCTAssertLessThan(SidebarTreeGeometry.connectorLineWidth, 1.0)
        XCTAssertGreaterThan(SidebarTreeGeometry.connectorLineWidth, 0.5)

        let halfGap = SidebarView.rowSpacing * 0.5
        let trunkView = VStack(spacing: 0) {
            LazyVStack(spacing: SidebarView.rowSpacing) {
                ZStack(alignment: .leading) {
                    SidebarParentWorktreeStartLine(ownerDepth: 0, halfGap: halfGap)
                    Color.clear
                }
                .frame(width: 60, height: SidebarView.rowHeight)

                ZStack(alignment: .leading) {
                    SidebarWorktreeTrunkPassThroughLine(ownerDepth: 0, halfGap: halfGap)
                    Color.clear
                }
                .frame(width: 60, height: SidebarView.threadRowHeight)

                ZStack(alignment: .leading) {
                    SidebarWorktreeBranchLine(ownerDepth: 0, nested: true, connectsBelow: true, halfGap: halfGap)
                    Color.clear
                }
                .frame(width: 60, height: SidebarView.rowHeight)

                ZStack(alignment: .leading) {
                    SidebarWorktreeBranchLine(ownerDepth: 0, nested: true, connectsBelow: false, halfGap: halfGap)
                    Color.clear
                }
                .frame(width: 60, height: SidebarView.rowHeight)
            }
            Spacer(minLength: 0)
        }
        .frame(width: 60, height: 170)
        .background(Color.black)

        let window = NSWindow(
            contentRect: NSRect(x: -1000, y: -1000, width: 60, height: 170),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: trunkView)
        window.contentView = host
        window.orderBack(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        host.displayIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / max(1, host.bounds.width)
            let trunkPixelX = Int((SidebarTreeGeometry.trunkX(ownerDepth: 0) * scale).rounded())
            let startPixelY = Int((UI.s(30) * scale).rounded())
            let endPixelY = Int(((SidebarView.rowHeight * 2 + SidebarView.threadRowHeight + SidebarView.rowSpacing * 3 + 10) * scale).rounded())
            for py in startPixelY...endPixelY {
                let color = rep.colorAt(x: trunkPixelX, y: py)
                XCTAssertGreaterThan(color?.brightnessComponent ?? 0, 0.02, "Trunk line broken at pixel y=\(py)")
            }
        }
        window.close()

        // Verify transparent margin trimming expands squircle/app-style custom icons to full target edge.
        let side = 128
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        NSColor.systemTeal.setFill()
        NSBezierPath(roundedRect: NSRect(x: 16, y: 16, width: 96, height: 96), xRadius: 20, yRadius: 20).fill()
        NSGraphicsContext.restoreGraphicsState()
        let paddedData = rep.representation(using: .png, properties: [:])!
        let rendered = EntityIconUtils.projectMenuNSImage(
            name: "MyDiffCode",
            repoPath: nil,
            customIconData: paddedData,
            pointSize: 24
        )
        let cg = rendered.cgImage(forProposedRect: nil, context: nil, hints: nil)
        XCTAssertNotNil(cg)
        // After trimming the 16px transparent border, the rendered 24pt retina bitmap has no remaining large margin.
        if let cg {
            XCTAssertNil(EntityIconUtils.trimmedContentRect(for: cg, alphaThreshold: 48))
        }
    }
}

private final class SlowSessionStubSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .agy
    let sessionID: String = "slow-session-1"

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        onDelta(.messageDelta("Slow reply"))
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func interrupt() async throws {}
    func close() async {}
}

private final class SlowSessionStubDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .agy
    let transportKind: ProviderTransportKind = .acp

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        []
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await Task.sleep(for: .milliseconds(160))
        return SlowSessionStubSession()
    }
}

private final class StubModelDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp
    let models: [ProviderModelDescriptor]
    let slashCommands: [ProviderSlashCommandDescriptor]

    init(
        kind: T3ProviderKind,
        models: [ProviderModelDescriptor],
        slashCommands: [ProviderSlashCommandDescriptor] = []
    ) {
        self.kind = kind
        self.models = models
        self.slashCommands = slashCommands
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        models
    }

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        slashCommands
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        throw ProviderDriverError.protocolError(kind, detail: "unused")
    }
}

private final class FailingModelDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp

    init(kind: T3ProviderKind) {
        self.kind = kind
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: false, isAuthenticated: false, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        throw ProviderDriverError.timedOut(kind, operation: "offline")
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        throw ProviderDriverError.timedOut(kind, operation: "offline")
    }
}

// MARK: - Steer/Queue Preference, Quota Service & Rollback Autofill Tests

extension ProviderAPIAndUXTests {
    @MainActor
    func testActiveTurnSendPreferencePersistenceQuotaConfigAndRollbackDraftRestore() throws {
        let suiteName = "com.nanshanbei.DiffCode.tests.sendpref.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.agentActiveTurnSendPreference, .steer)
        settings.agentActiveTurnSendPreference = .queue
        settings.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.agentActiveTurnSendPreference, .queue)

        // ProviderInstanceConfig Codable round-trip with usageScript & hiddenQuotaItemIDs + legacy compatibility
        let configured = ProviderInstanceConfig(
            id: "custom-api-1",
            kind: .openAIAPI,
            label: "Custom OpenAI",
            usageScript: "echo '{\"remainingPercent\": 80}'",
            hiddenQuotaItemIDs: ["gemini-weekly", "3p-5h"]
        )
        let encoded = try JSONEncoder().encode(configured)
        let decoded = try JSONDecoder().decode(ProviderInstanceConfig.self, from: encoded)
        XCTAssertEqual(decoded.usageScript, "echo '{\"remainingPercent\": 80}'")
        XCTAssertEqual(decoded.hiddenQuotaItemIDs, ["gemini-weekly", "3p-5h"])

        let legacyJSON = Data("{\"id\":\"legacy-agy\",\"kind\":\"agy\",\"label\":\"Antigravity\",\"authMethod\":\"oauthPersonal\"}".utf8)
        let legacyDecoded = try JSONDecoder().decode(ProviderInstanceConfig.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.usageScript)
        XCTAssertTrue(legacyDecoded.hiddenQuotaItemIDs.isEmpty)

        // AgentWorkspaceViewModel tracks activeTurnSendPreference and rollback composer draft restoration
        let vm = AgentWorkspaceViewModel()
        let attachment = ChatAttachment(kind: .image, name: "error.png", path: "/tmp/error.png", mimeType: "image/png", byteSize: 128)
        let thread = AgentThreadRecord(title: "Rollback Autofill", origin: .chat)
        vm.threads = [thread]
        vm.selectRealThread(thread.id)

        vm.activeTurnSendPreference = .queue
        XCTAssertEqual(vm.activeTurnSendPreference, .queue)

        vm.draftText = "Rewinded prompt"
        vm.pendingAttachments = [attachment]
        vm.syncActiveRealThreadUnsentState(for: thread.id)
        XCTAssertTrue(vm.hasUnsentInput(for: thread.id))
        XCTAssertEqual(vm.draftText, "Rewinded prompt")
        XCTAssertEqual(vm.pendingAttachments, [attachment])
    }

    func testProviderQuotaParsersVisibilityFilteringAndCustomScriptExecution() async throws {
        // 1. Antigravity RetrieveUserQuotaSummary parser: Gemini 5h/weekly & Claude 5h/weekly
        let agyJSON = Data("""
        {
          "response": {
            "groups": [
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.45, "resetTime": "2026-12-01T10:00:00Z"},
                  {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 0.80, "resetTime": "2026-11-28T18:00:00Z"}
                ]
              },
              {
                "displayName": "Gemini Models",
                "buckets": [
                  {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.62},
                  {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.95}
                ]
              }
            ]
          }
        }
        """.utf8)
        let agyItems = ProviderQuotaService.parseAntigravityQuotaSummary(from: agyJSON)
        XCTAssertEqual(agyItems.map(\.id), ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"])
        XCTAssertEqual(agyItems.map(\.brandIcon), [.gemini, .gemini, .claude, .claude])
        XCTAssertEqual(Int((agyItems[0].remainingPercent ?? -1).rounded()), 95)
        XCTAssertEqual(Int((agyItems[2].usedPercent ?? -1).rounded()), 20)
        XCTAssertNotNil(agyItems[2].resetAt)

        // Filtering honors hiddenQuotaItemIDs per provider instance
        let agySnapshot = ProviderQuotaSnapshot(instanceID: "agy-1", provider: .agy, items: agyItems)
        let agyConfig = ProviderInstanceConfig(
            id: "agy-1",
            kind: .agy,
            label: "AGY",
            hiddenQuotaItemIDs: ["gemini-weekly", "3p-5h"]
        )
        let filtered = ProviderQuotaService.visibleItems(from: agySnapshot, config: agyConfig)
        XCTAssertEqual(filtered.map(\.id), ["gemini-5h", "3p-weekly"])

        // 2. Codex WHAM & App-Server RPC parsers
        let codexWham = Data("""
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": {"used_percent": 15, "limit_window_seconds": 18000, "reset_at": 1796000000},
            "secondary_window": {"used_percent": 40, "limit_window_seconds": 604800, "reset_at": 1796500000}
          }
        }
        """.utf8)
        let whamItems = ProviderQuotaService.parseCodexWhamUsage(from: codexWham)
        XCTAssertEqual(whamItems.map(\.id), ["session", "weekly"])
        XCTAssertEqual(Int((whamItems[0].remainingPercent ?? -1).rounded()), 85)
        XCTAssertEqual(Int((whamItems[1].usedPercent ?? -1).rounded()), 40)

        let rpcPayload = try JSONValue.decode(from: Data("""
        {
          "rateLimitsByLimitId": {
            "codex": {
              "planType": "pro",
              "primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1796000000},
              "secondary": {"usedPercent": 28, "windowDurationMins": 10080, "resetsAt": 1796500000},
              "individualLimit": {"remainingPercent": 77, "resetsAt": 1797000000}
            }
          }
        }
        """.utf8))
        let rpcItems = ProviderQuotaService.parseCodexRateLimitsRPC(rpcPayload)
        XCTAssertEqual(rpcItems.map(\.id), ["session", "weekly", "individual"])
        XCTAssertEqual(Int((rpcItems[2].remainingPercent ?? -1).rounded()), 77)

        // 3. Claude OAuth usage parser
        let claudeData = Data("""
        {
          "five_hour": {"utilization": 22.0, "resets_at": "2026-11-28T20:00:00Z"},
          "seven_day": {"utilization": 65.0, "resets_at": "2026-12-03T00:00:00Z"},
          "extra_usage": {"is_enabled": true, "used_credits": 25, "monthly_limit": 100}
        }
        """.utf8)
        let claudeItems = ProviderQuotaService.parseClaudeOAuthUsage(from: claudeData)
        XCTAssertEqual(claudeItems.map(\.id), ["five_hour", "seven_day", "monthly_spend"])
        XCTAssertEqual(claudeItems.map(\.brandIcon), [.claude, .claude, .claude])
        XCTAssertEqual(Int((claudeItems[0].remainingPercent ?? -1).rounded()), 78)
        XCTAssertEqual(Int((claudeItems[2].remainingPercent ?? -1).rounded()), 75)

        // 4. OpenCode Go & Grok Billing parsers
        let goData = Data("""
        {
          "usage": {
            "rolling": {"percent": 10, "resetsAt": "2026-11-28T19:00:00Z"},
            "weekly": {"percent": 35}
          }
        }
        """.utf8)
        let goItems = ProviderQuotaService.parseOpenCodeGoUsage(from: goData)
        XCTAssertEqual(goItems.map(\.id), ["go_rolling", "go_weekly"])
        XCTAssertEqual(Int((goItems[0].remainingPercent ?? -1).rounded()), 90)

        let grokData = Data("""
        {
          "config": {
            "creditUsagePercent": 30,
            "currentPeriod": {"type": "MONTHLY", "end": "2026-12-28T00:00:00Z"}
          }
        }
        """.utf8)
        let grokItems = ProviderQuotaService.parseGrokBillingUsage(from: grokData)
        XCTAssertEqual(grokItems.map(\.id), ["subscription"])
        XCTAssertEqual(Int((grokItems[0].remainingPercent ?? -1).rounded()), 70)

        // 5. Custom script JSON formats (envelope, array, single object, flat object, error)
        let envItems = try ProviderQuotaService.parseCustomUsageJSON(Data("""
        {"items": [{"id": "bal", "label": "Balance", "valueText": "$12.50", "remainingPercent": 62.5}]}
        """.utf8))
        XCTAssertEqual(envItems.count, 1)
        XCTAssertEqual(envItems[0].valueText, "$12.50")
        XCTAssertEqual(envItems[0].remainingPercent, 62.5)

        let arrItems = try ProviderQuotaService.parseCustomUsageJSON(Data("""
        [{"id": "tok", "label": "Tokens", "remainingFraction": 0.4, "brand": "openai"}]
        """.utf8))
        XCTAssertEqual(arrItems.count, 1)
        XCTAssertEqual(arrItems[0].brandIcon, .openai)
        XCTAssertEqual(Int((arrItems[0].remainingPercent ?? -1).rounded()), 40)

        let singleObjItems = try ProviderQuotaService.parseCustomUsageJSON(Data("""
        {"balance": "$9.00", "remainingPercent": 90}
        """.utf8))
        XCTAssertEqual(singleObjItems.count, 1)
        XCTAssertEqual(singleObjItems[0].valueText, "$9.00")
        XCTAssertEqual(singleObjItems[0].remainingPercent, 90)

        let flatItems = try ProviderQuotaService.parseCustomUsageJSON(Data("""
        {"balance": "$9.00", "remaining_tokens": "120k"}
        """.utf8))
        XCTAssertEqual(flatItems.map(\.id), ["balance", "remaining_tokens"])
        XCTAssertEqual(flatItems[0].valueText, "$9.00")
        XCTAssertEqual(flatItems[1].valueText, "120k")

        do {
            _ = try ProviderQuotaService.parseCustomUsageJSON(Data("not json".utf8))
            XCTFail("Expected invalid JSON error")
        } catch {
            // expected
        }

        // 6. Live shell script execution with Dif provider env vars injected
        let tmpHome = try makeTempDir("quota-script")
        let quotaService = ProviderQuotaService(realHomeDirectory: tmpHome.path)
        let customCfg = ProviderInstanceConfig(
            id: "custom-api-live",
            kind: .openAIAPI,
            label: "Live Custom API",
            endpointURL: URL(string: "https://api.example.test/v1"),
            apiKey: "sk-test-secret-key",
            usageScript: """
            printf '{"items":[{"id":"api-bal","label":"%s","valueText":"%s"}]}' "$DIF_PROVIDER_ID" "$DIF_API_KEY"
            """
        )
        let liveSnapshot = await quotaService.fetchQuota(for: customCfg, forceRefresh: true)
        XCTAssertNil(liveSnapshot.errorMessage)
        XCTAssertEqual(liveSnapshot.items.count, 1)
        XCTAssertEqual(liveSnapshot.items[0].title, "custom-api-live")
        XCTAssertEqual(liveSnapshot.items[0].valueText, "sk-test-secret-key")
    }

    @MainActor
    func testPagedAskQuestionAutoAdvanceAndQuotaResetFormatting() {
        let singleQ = UserInputQuestion(
            id: "q1",
            question: "Pick one",
            isMultiSelect: false,
            options: [UserInputQuestion.Option(label: "A"), UserInputQuestion.Option(label: "B")]
        )
        let multiQ = UserInputQuestion(
            id: "q2",
            question: "Pick many",
            isMultiSelect: true,
            options: [UserInputQuestion.Option(label: "X"), UserInputQuestion.Option(label: "Y")]
        )

        // Single-select advances only when selecting (not deselecting) before the final question
        XCTAssertTrue(AlmaRuntimeRequestCard.shouldAutoAdvanceAfterOptionTap(
            question: singleQ,
            wasAlreadySelected: false,
            currentIndex: 0,
            totalQuestions: 2
        ))
        XCTAssertFalse(AlmaRuntimeRequestCard.shouldAutoAdvanceAfterOptionTap(
            question: singleQ,
            wasAlreadySelected: true,
            currentIndex: 0,
            totalQuestions: 2
        ))
        XCTAssertFalse(AlmaRuntimeRequestCard.shouldAutoAdvanceAfterOptionTap(
            question: singleQ,
            wasAlreadySelected: false,
            currentIndex: 1,
            totalQuestions: 2
        ))
        // Multi-select never auto-advances on option tap
        XCTAssertFalse(AlmaRuntimeRequestCard.shouldAutoAdvanceAfterOptionTap(
            question: multiQ,
            wasAlreadySelected: false,
            currentIndex: 0,
            totalQuestions: 2
        ))

        // Answered detection supports both preset options and free-text Other answers
        XCTAssertFalse(AlmaRuntimeRequestCard.isQuestionAnswered(singleQ, selectedOptions: [:], freeTextAnswers: [:]))
        XCTAssertFalse(AlmaRuntimeRequestCard.isQuestionAnswered(singleQ, selectedOptions: ["q1": []], freeTextAnswers: ["q1": "   \n"]))
        XCTAssertTrue(AlmaRuntimeRequestCard.isQuestionAnswered(singleQ, selectedOptions: ["q1": ["A"]], freeTextAnswers: [:]))
        XCTAssertTrue(AlmaRuntimeRequestCard.isQuestionAnswered(multiQ, selectedOptions: ["q2": []], freeTextAnswers: ["q2": "custom note"]))

        // Quota reset formatting for relative + exact timestamp
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(AgentComposerWorkspaceControls.formatResetRelative(base.addingTimeInterval(30), relativeTo: base).isEmpty)
        let twoHoursRel = AgentComposerWorkspaceControls.formatResetRelative(base.addingTimeInterval(2 * 3600 + 15 * 60), relativeTo: base)
        XCTAssertTrue(twoHoursRel.contains("2"))
        XCTAssertTrue(twoHoursRel.contains("15"))

        let summary = AgentComposerWorkspaceControls.formatResetSummary(base.addingTimeInterval(2 * 86_400 + 3600), relativeTo: base)
        XCTAssertTrue(summary.contains("2"))
        XCTAssertFalse(AgentComposerWorkspaceControls.formatResetExactTime(base.addingTimeInterval(2 * 86_400), relativeTo: base).isEmpty)
    }

    func testAntigravityWorkspaceScopedSkillsAndSlashCommandIsolation() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("AgyWorkspaceSkillsTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        let emptyHome = tmp.appendingPathComponent("home", isDirectory: true)
        let titan = tmp.appendingPathComponent("titan", isDirectory: true)
        let war = tmp.appendingPathComponent("war", isDirectory: true)

        // Titan uses symlinked `.agent/skills` & `.agents/skills` -> `../.codex/skills`
        let titanCodexSkill = titan.appendingPathComponent(".codex/skills/titan-deploy", isDirectory: true)
        let titanWorkflowDir = titan.appendingPathComponent(".agent/workflows", isDirectory: true)
        try fm.createDirectory(at: titanCodexSkill, withIntermediateDirectories: true)
        try fm.createDirectory(at: titanWorkflowDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: titan.appendingPathComponent(".agents", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        try """
        ---
        name: titan-deploy
        description: Deploy titan service
        ---
        """.write(to: titanCodexSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try """
        ---
        description: Release titan package
        ---
        """.write(to: titanWorkflowDir.appendingPathComponent("titan-release.md"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(
            atPath: titan.appendingPathComponent(".agent/skills").path,
            withDestinationPath: "../.codex/skills"
        )
        try fm.createSymbolicLink(
            atPath: titan.appendingPathComponent(".agents/skills").path,
            withDestinationPath: "../.codex/skills"
        )

        // War uses direct `.agent/skills` + `.gemini/skills` + `.agent/workflows`
        let warAgentSkill = war.appendingPathComponent(".agent/skills/war-battle", isDirectory: true)
        let warGeminiSkill = war.appendingPathComponent(".gemini/skills/war-check", isDirectory: true)
        let warWorkflowDir = war.appendingPathComponent(".agent/workflows", isDirectory: true)
        try fm.createDirectory(at: warAgentSkill, withIntermediateDirectories: true)
        try fm.createDirectory(at: warGeminiSkill, withIntermediateDirectories: true)
        try fm.createDirectory(at: warWorkflowDir, withIntermediateDirectories: true)
        try """
        ---
        name: war-battle
        description: Inspect war battle cooldown
        ---
        """.write(to: warAgentSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try """
        ---
        name: war-check
        description: Check war arena state
        ---
        """.write(to: warGeminiSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try """
        ---
        description: Verify war config
        ---
        """.write(to: warWorkflowDir.appendingPathComponent("war-verify.md"), atomically: true, encoding: .utf8)

        let skillReg = SkillRegistry(userHome: emptyHome.path)
        let titanSkillNames = await skillReg.listSkills(repoRootPath: titan.path).map(\.name)
        XCTAssertEqual(titanSkillNames.filter { $0 == "titan-deploy" }.count, 1)
        XCTAssertFalse(titanSkillNames.contains("war-battle"))
        XCTAssertFalse(titanSkillNames.contains("war-check"))

        let warSkillNames = await skillReg.listSkills(repoRootPath: war.path).map(\.name)
        XCTAssertTrue(warSkillNames.contains("war-battle"))
        XCTAssertTrue(warSkillNames.contains("war-check"))
        XCTAssertFalse(warSkillNames.contains("titan-deploy"))

        // Point AntigravityDriver search paths at an empty bin folder so tests never spawn external processes.
        let agyDriver = AntigravityDriver(
            baseSupportDirectory: tmp.appendingPathComponent("support", isDirectory: true),
            userHome: emptyHome.path,
            searchPaths: []
        )
        let agyConfig = ProviderInstanceConfig(id: "agy-test", kind: .agy, label: "Antigravity", isEnabled: true)
        let titanCmds = await agyDriver.listSlashCommands(config: agyConfig, cwd: titan).map(\.name)
        XCTAssertTrue(titanCmds.contains("titan-deploy"))
        XCTAssertTrue(titanCmds.contains("titan-release"))
        XCTAssertFalse(titanCmds.contains("war-battle"))

        let warCmds = await agyDriver.listSlashCommands(config: agyConfig, cwd: war).map(\.name)
        XCTAssertTrue(warCmds.contains("war-battle"))
        XCTAssertTrue(warCmds.contains("war-check"))
        XCTAssertTrue(warCmds.contains("war-verify"))
        XCTAssertFalse(warCmds.contains("titan-deploy"))
        XCTAssertFalse(warCmds.contains("titan-release"))

        // Verify ProviderRegistry keeps ACP runtime commands isolated per workspace across persistence reloads.
        let providersURL = tmp.appendingPathComponent("providers.json", isDirectory: false)
        let reg1 = ProviderRegistry(fileURL: providersURL, drivers: [.agy: agyDriver])
        try await reg1.saveConfigs([agyConfig])
        await reg1.recordRuntimeSlashCommands(
            [ProviderSlashCommandDescriptor(name: "titan-acp-only", description: "Titan runtime command")],
            for: .agy,
            instanceID: agyConfig.id,
            cwd: titan
        )
        let reg2 = ProviderRegistry(fileURL: providersURL, drivers: [.agy: agyDriver])
        let persistedTitan = await reg2.cachedSlashCommands(for: [agyConfig], cwd: titan)[.agy]?.map(\.name) ?? []
        let persistedWar = await reg2.cachedSlashCommands(for: [agyConfig], cwd: war)[.agy]?.map(\.name) ?? []
        XCTAssertTrue(persistedTitan.contains("titan-acp-only"))
        XCTAssertFalse(persistedWar.contains("titan-acp-only"))
    }

    @MainActor
    func testSideChatFloatingLayoutStatusAndQuotaIdleRefreshPolicy() {
        var sideThread = AgentThreadRecord(title: "Side chat", origin: .sideChat)
        XCTAssertEqual(AgentSideChatOrbStatus.resolve(for: sideThread), .idle)

        sideThread.isRunning = true
        XCTAssertEqual(AgentSideChatOrbStatus.resolve(for: sideThread), .working)

        sideThread.isRunning = false
        var completedTurn = AgentTurnRecord(userMessage: "Check", modelSelection: ModelSelection(provider: .agy, modelID: "m1"))
        completedTurn.status = .completed
        sideThread.turns = [completedTurn]
        XCTAssertEqual(AgentSideChatOrbStatus.resolve(for: sideThread), .completed)

        var failedTurn = completedTurn
        failedTurn.status = .failed("boom")
        sideThread.turns = [failedTurn]
        XCTAssertEqual(AgentSideChatOrbStatus.resolve(for: sideThread), .failed)

        let container = CGSize(width: 900, height: 640)
        let panelSize = AgentSideChatFloatingLayout.floatingPanelSize(for: container)
        XCTAssertGreaterThanOrEqual(panelSize.width, 280)
        XCTAssertLessThanOrEqual(panelSize.width, 400)
        let clampedOrb = AgentSideChatFloatingLayout.clampedOrigin(
            CGPoint(x: 9999, y: -200),
            itemSize: AgentSideChatFloatingLayout.orbSize,
            in: container
        )
        XCTAssertLessThanOrEqual(clampedOrb.x + AgentSideChatFloatingLayout.orbSize.width, container.width)
        XCTAssertGreaterThanOrEqual(clampedOrb.y, AgentSideChatFloatingLayout.edgeMargin)

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(AppStore.shouldTriggerIdleQuotaRefresh(
            hasRunningThreads: true,
            lastActivityAt: now.addingTimeInterval(-600),
            lastQuotaRefreshAt: now.addingTimeInterval(-600),
            now: now
        ))
        XCTAssertFalse(AppStore.shouldTriggerIdleQuotaRefresh(
            hasRunningThreads: false,
            lastActivityAt: now.addingTimeInterval(-299),
            lastQuotaRefreshAt: now.addingTimeInterval(-600),
            now: now
        ))
        XCTAssertFalse(AppStore.shouldTriggerIdleQuotaRefresh(
            hasRunningThreads: false,
            lastActivityAt: now.addingTimeInterval(-600),
            lastQuotaRefreshAt: now.addingTimeInterval(-200),
            now: now
        ))
        XCTAssertTrue(AppStore.shouldTriggerIdleQuotaRefresh(
            hasRunningThreads: false,
            lastActivityAt: now.addingTimeInterval(-300),
            lastQuotaRefreshAt: now.addingTimeInterval(-300),
            now: now
        ))
    }

    func testSideChatFloatingPanelResizeClampingAndEdgeAnchoring() {
        let container = CGSize(width: 900, height: 640)
        let base = CGRect(x: 420, y: 120, width: 360, height: 400)

        // Trailing & bottom resize preserves top-left anchor.
        let expandedBottomTrailing = AgentSideChatFloatingLayout.resizedRect(
            from: base,
            edge: .bottomTrailing,
            translation: CGSize(width: 80, height: 60),
            in: container
        )
        XCTAssertEqual(expandedBottomTrailing.minX, base.minX, accuracy: 0.5)
        XCTAssertEqual(expandedBottomTrailing.minY, base.minY, accuracy: 0.5)
        XCTAssertEqual(expandedBottomTrailing.width, 440, accuracy: 0.5)
        XCTAssertEqual(expandedBottomTrailing.height, 460, accuracy: 0.5)

        // Leading & top resize preserves bottom-right anchor and clamps at minimum size without drifting.
        let shrunkTopLeading = AgentSideChatFloatingLayout.resizedRect(
            from: base,
            edge: .topLeading,
            translation: CGSize(width: 500, height: 500),
            in: container
        )
        XCTAssertEqual(shrunkTopLeading.width, AgentSideChatFloatingLayout.minPanelSize.width, accuracy: 0.5)
        XCTAssertEqual(shrunkTopLeading.height, AgentSideChatFloatingLayout.minPanelSize.height, accuracy: 0.5)
        XCTAssertEqual(shrunkTopLeading.maxX, base.maxX, accuracy: 0.5)
        XCTAssertEqual(shrunkTopLeading.maxY, base.maxY, accuracy: 0.5)

        // Oversized drag stays inside viewport edge margins.
        let oversizedLeading = AgentSideChatFloatingLayout.resizedRect(
            from: base,
            edge: .leading,
            translation: CGSize(width: -999, height: 0),
            in: container
        )
        XCTAssertGreaterThanOrEqual(oversizedLeading.minX, AgentSideChatFloatingLayout.edgeMargin)
        XCTAssertEqual(oversizedLeading.maxX, base.maxX, accuracy: 0.5)
    }

    @MainActor
    func testSessionScopedReviewThreadsNestUnderSourceParentWhileStandaloneReviewsStayTopLevel() {
        let parentID = UUID()
        let parent = AgentThreadRecord(
            id: parentID,
            title: "Parent Feature Thread",
            origin: .chat,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo"
        )
        let sessionReview = AgentThreadRecord(
            title: "Review: Session Changes",
            origin: .review,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo",
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: parentID
            )
        )
        let standaloneReview = AgentThreadRecord(
            title: "Review: Working Tree",
            origin: .review,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo",
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: nil
            )
        )

        // Verify unhydrated index stub preserves session-scoped nesting.
        let indexEntry = ThreadIndexEntry(record: sessionReview)
        let stubReview = AgentThreadRecord(indexEntry: indexEntry)
        XCTAssertEqual(stubReview.reviewSourceThreadID, parentID)
        XCTAssertEqual(stubReview.nestedParentThreadID, parentID)
        XCTAssertTrue(stubReview.isNestedChildThread)
        XCTAssertFalse(standaloneReview.isNestedChildThread)

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent, stubReview, standaloneReview]

        XCTAssertEqual(Set(vm.sidebarActiveThreads.map(\.id)), Set([parent.id, standaloneReview.id]))
        let children = vm.sidebarChildThreadsByParentID[parentID] ?? []
        XCTAssertEqual(children.count, 1)
        XCTAssertEqual(children.first?.threadID, sessionReview.id)
        XCTAssertEqual(children.first?.isReviewChild, true)
        XCTAssertEqual(children.first?.isSideChat, false)
        XCTAssertEqual(children.first?.isCLISpawnedChild, false)

        // Settled parent must not swallow a completed review child; second-level CLI child's review bubbles to active ancestor.
        var settledParent = AgentThreadRecord(
            title: "Settled Parent",
            origin: .chat,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo"
        )
        settledParent.settledOverride = .settled
        let orphanCompletedReview = AgentThreadRecord(
            title: "Review: Orphan Completed",
            origin: .review,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo",
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: settledParent.id
            )
        )
        var cliChild = AgentThreadRecord(
            title: "CLI Child",
            origin: .chat,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo"
        )
        cliChild.spawnedByThreadID = parentID
        let nestedCLIReview = AgentThreadRecord(
            title: "Review: CLI Child Changes",
            origin: .review,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo",
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: cliChild.id
            )
        )
        // Subagents spawned by a session-scoped review nest under that review thread (never promoted as top-level orphans).
        var reviewSubagent = AgentThreadRecord(
            title: "Code Reviewer Subagent",
            origin: .subagent,
            repoRootPath: "/tmp/repo",
            worktreePath: "/tmp/repo",
            isRunning: true,
            parentThreadID: sessionReview.id
        )
        reviewSubagent.subagentMetadata = AgentSubagentMetadata(
            providerSubagentID: "sub-review-1",
            status: .running
        )
        vm.threads = [parent, stubReview, standaloneReview, settledParent, orphanCompletedReview, cliChild, nestedCLIReview, reviewSubagent]
        XCTAssertTrue(vm.sidebarActiveThreads.contains(where: { $0.id == orphanCompletedReview.id }))
        XCTAssertFalse(vm.sidebarActiveThreads.contains(where: { $0.id == reviewSubagent.id }))
        let reviewChildren = vm.sidebarChildThreadsByParentID[sessionReview.id] ?? []
        XCTAssertEqual(reviewChildren.map(\.threadID), [reviewSubagent.id])
        let cliChildren = vm.sidebarChildThreadsByParentID[cliChild.id] ?? []
        XCTAssertTrue(cliChildren.contains(where: { $0.threadID == nestedCLIReview.id && $0.isReviewChild }))
    }

    @MainActor
    func testSessionReviewSettledLifecycleTracksParentAndSkipsCommitCleanup() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-review-settled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = ThreadStore(directoryURL: tempRoot)
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints
        )

        let parentID = UUID()
        let parent = AgentThreadRecord(
            id: parentID,
            title: "Main Feature Thread",
            origin: .chat,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path
        )
        let reviewID = UUID()
        var sessionReview = AgentThreadRecord(
            id: reviewID,
            title: "Review: Session Changes · Main Feature Thread",
            origin: .review,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            queuedMessages: [QueuedThreadMessage(text: "Follow-up queued message")],
            hasUnread: true,
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: parentID,
                reviewChangedFiles: ["Sources/App.swift"]
            )
        )
        sessionReview.hasUnread = true

        let standaloneReviewID = UUID()
        let standaloneReview = AgentThreadRecord(
            id: standaloneReviewID,
            title: "Review: Working Tree",
            origin: .review,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            reviewMetadata: AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: nil,
                reviewChangedFiles: ["Sources/App.swift"]
            )
        )

        try await store.save(parent)
        try await store.save(sessionReview)
        try await store.save(standaloneReview)

        // 1. Commit-driven cleanup removes standalone workingTree review, but preserves session-scoped review.
        _ = await engine.deleteReadOnlyContextThreads { record in
            record.origin == .review
                && record.reviewSourceThreadID == nil
                && record.reviewMetadata?.targetKind == Project.AIReviewTarget.workingTree.targetKind
        }
        let afterCommitStandalone = await store.thread(id: standaloneReviewID)
        let afterCommitSessionReview = await store.thread(id: reviewID)
        XCTAssertNil(afterCommitStandalone)
        XCTAssertNotNil(afterCommitSessionReview)

        // 2. Settling the parent cascades to the session-scoped review, clearing queuedMessages & unread so isSettled == true.
        _ = try await engine.execute(.setThreadSettled(threadID: parentID, settled: true))
        let settledParent = try XCTUnwrap(await store.thread(id: parentID))
        let settledReview = try XCTUnwrap(await store.thread(id: reviewID))
        XCTAssertTrue(settledParent.isSettled)
        XCTAssertTrue(settledReview.isSettled)
        XCTAssertTrue(settledReview.queuedMessages.isEmpty)
        XCTAssertFalse(settledReview.hasUnread)

        let vm = AgentWorkspaceViewModel()
        vm.threads = [settledParent, settledReview]
        XCTAssertTrue(vm.sidebarActiveThreads.isEmpty)
        XCTAssertEqual(vm.sidebarSettledThreads.map(\.id), [parentID])

        // 3. Reopening the parent cascades unsettle back to the session-scoped review.
        _ = try await engine.execute(.setThreadSettled(threadID: parentID, settled: false))
        let reopenedParent = try XCTUnwrap(await store.thread(id: parentID))
        let reopenedReview = try XCTUnwrap(await store.thread(id: reviewID))
        XCTAssertFalse(reopenedParent.isSettled)
        XCTAssertFalse(reopenedReview.isSettled)
        vm.threads = [reopenedParent, reopenedReview]
        XCTAssertEqual(vm.sidebarActiveThreads.map(\.id), [parentID])
        XCTAssertEqual(vm.sidebarChildThreadsByParentID[parentID]?.map(\.threadID), [reviewID])
    }

    @MainActor
    func testSnapshotTableLayoutWrappingAndLongTimelineScrollGuards() {
        // Table snapshot allocates wider width to verbose behavior columns and renders multi-line height without truncation.
        let headers = ["环节", "代码位置", "实际行为"]
        let rows = [
            ["1. 拼装多语言邮件", "[GetSysMailFromConfig](GetSysMailFromConfig)", "按各语种列原样拼装 `Title + \"\\001\" + Content`，不做英语兜底。"],
            ["2. 按玩家语种取值", "[GetMailDetailsByLocal](GetMailDetailsByLocal)", "仅 `default`(未知 `local`) 返回 `mail.Content`，已支持语种空串直接拦截丢弃。"],
            ["3. 发信拦截", "[SendSysMailToPlayerWithoutLock](SendSysMailToPlayerWithoutLock)", "检查 `strings.HasPrefix(mailgs.Content, \"notice mail.Content is nil\")` 并丢弃发送。"],
        ]
        let preferredWidth = MarkdownTableColumnLayout.preferredSnapshotWidth(
            headers: headers,
            rows: rows,
            fontSize: 13
        )
        XCTAssertGreaterThanOrEqual(preferredWidth, 700)
        XCTAssertLessThanOrEqual(preferredWidth, 860)

        let cols = MarkdownTableColumnLayout.resolveSnapshotColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: 708,
            fontSize: 13
        )
        XCTAssertEqual(cols.count, 3)
        XCTAssertGreaterThan(cols[2], cols[0] * 1.5)

        let snapshotView = AlmaAssistantReplySnapshotView(
            markdown: MarkdownTableView.markdownSource(headers: headers, alignments: [.leading, .leading, .leading], rows: rows),
            repoRootPath: nil
        )
        let image = AgentSnapshotClipboard.renderNSImage(snapshotView, fixedWidth: 740, colorScheme: .dark)
        XCTAssertNotNil(image)
        if let image {
            // Wrapped 3-row table + header must comfortably exceed single-line row heights (~150pt+).
            XCTAssertGreaterThan(image.size.height, 145)
        }

        // Long timeline keeps recent tail eager and ignores LazyVStack upward re-estimation when user is not scrolling.
        let shortSplit = AgentTimelineScrollView.splitPrefixAndTailCount(totalTurns: 20)
        XCTAssertEqual(shortSplit.lazyPrefixCount, 0)
        XCTAssertEqual(shortSplit.eagerStartIndex, 0)

        let longSplit = AgentTimelineScrollView.splitPrefixAndTailCount(totalTurns: 80)
        XCTAssertEqual(longSplit.lazyPrefixCount, 72)
        XCTAssertEqual(longSplit.eagerStartIndex, 72)

        XCTAssertTrue(
            AgentTimelineScrollView.resolvedNearBottom(
                wasNearBottom: true,
                previousDistanceFromBottom: 40,
                distanceFromBottom: 180,
                previousContentOffsetY: 18000,
                contentOffsetY: 15000,
                hasPinnedAnchor: false,
                isUserScrolling: false
            )
        )
        XCTAssertEqual(
            AgentTimelineScrollView.clampedOriginYIfOvershot(
                currentOriginY: 1200,
                documentBounds: CGRect(x: 0, y: 0, width: 640, height: 900),
                viewportHeight: 600,
                isFlipped: true,
                bottomInset: 24
            ),
            324
        )

        // Dual-mode active trace footer pinning & segment item ID tracking
        let activeTurnWithTrace = AgentTurnRecord(
            userMessage: "run",
            assistantMarkdown: "streaming",
            trace: MessageTraceUsage(inputTokens: 10, outputTokens: 5),
            status: .running
        )
        let activeTurnWithoutTrace = AgentTurnRecord(
            userMessage: "run",
            assistantMarkdown: "",
            trace: nil,
            status: .running
        )
        let completedTurnWithTrace = AgentTurnRecord(
            userMessage: "done",
            assistantMarkdown: "ok",
            trace: MessageTraceUsage(inputTokens: 10, outputTokens: 5),
            status: .completed
        )
        XCTAssertFalse(AgentTimelineScrollView.hasContentFilledViewport(contentHeight: 320, viewportHeight: 600))
        XCTAssertTrue(AgentTimelineScrollView.hasContentFilledViewport(contentHeight: 620, viewportHeight: 600))
        XCTAssertFalse(
            AgentTimelineScrollView.shouldPinActiveTraceFooter(
                lastTurn: activeTurnWithTrace,
                isNearBottom: true,
                hasContentReachedBottom: false
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.shouldPinActiveTraceFooter(
                lastTurn: activeTurnWithTrace,
                isNearBottom: true,
                hasContentReachedBottom: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldPinActiveTraceFooter(
                lastTurn: activeTurnWithTrace,
                isNearBottom: false,
                hasContentReachedBottom: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldPinActiveTraceFooter(
                lastTurn: activeTurnWithoutTrace,
                isNearBottom: true,
                hasContentReachedBottom: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldPinActiveTraceFooter(
                lastTurn: completedTurnWithTrace,
                isNearBottom: true,
                hasContentReachedBottom: true
            )
        )

        let itemA = AgentTurnItem(kind: .thinking(text: "step1", isStreaming: false, durationSeconds: nil))
        let itemB = AgentTurnItem(kind: .toolCall(id: "c1", title: "read", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil))
        let grouped = AlmaTimelineSegment.group([itemA, itemB], isTurnActive: false)
        XCTAssertEqual(grouped.first?.underlyingItemIDs, [itemA.id, itemB.id])
    }

    @MainActor
    func testAntigravityCLIUsageParsingAndFloatingQuestionOverlayLayout() {
        // 1. Official `agy -p /usage --output-format json` payload parsing + 1970 sentinel cleanup
        let cliJSON = Data("""
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.69, "reset_time": "2026-12-03T07:03:57Z"},
                    {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.96, "reset_time": "2026-11-28T16:26:33Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.99, "reset_time": "2026-12-02T12:41:42Z"},
                    {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                    {"id": "3p-disabled", "name": "Disabled Bucket", "window": "5h", "disabled": true}
                  ]
                }
              ]
            }
          }
        }
        """.utf8)
        let cliItems = ProviderQuotaService.parseAntigravityQuotaSummary(from: cliJSON)
        XCTAssertEqual(cliItems.map(\.id), ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"])
        XCTAssertEqual(Int((cliItems[0].remainingPercent ?? -1).rounded()), 96)
        XCTAssertNotNil(cliItems[0].resetAt)
        // Epoch sentinel 1970-01-01T00:00:00Z must be stripped to nil.
        XCTAssertNil(cliItems[2].resetAt)

        // 2. Floating question overlay shows full content without scrolling until exceeding 80% window height.
        let normalLayout = AgentFloatingQuestionOverlay.resolvedLayout(
            containerHeight: 760,
            composerDockHeight: 124,
            intrinsicCardHeight: 280
        )
        XCTAssertEqual(normalLayout.maxHeight, 608)
        XCTAssertFalse(normalLayout.needsScroll)
        XCTAssertEqual(normalLayout.bottomPadding, 134)

        let hugeLayout = AgentFloatingQuestionOverlay.resolvedLayout(
            containerHeight: 760,
            composerDockHeight: 124,
            intrinsicCardHeight: 740
        )
        XCTAssertEqual(hugeLayout.maxHeight, 608)
        XCTAssertTrue(hugeLayout.needsScroll)
        XCTAssertEqual(hugeLayout.bottomPadding, 134)

        // Unresolved question detection ignores resolved turns and non-question permissions.
        var thread = AgentThreadRecord(title: "Ask", origin: .chat)
        thread.isRunning = true
        var turn = AgentTurnRecord(userMessage: "Run", modelSelection: ModelSelection(provider: .agy, modelID: "m1"))
        turn.status = .waitingApproval
        let q = UserInputQuestion(id: "q1", header: "H", question: "Pick?", isMultiSelect: false, options: [])
        turn.items = [
            AgentTurnItem(kind: .runtimeRequest(requestID: "req-1", title: "Need input", detail: nil, questions: [q], resolution: nil)),
        ]
        thread.turns = [turn]
        XCTAssertEqual(AgentFloatingQuestionOverlay.latestPendingInteractiveQuestion(in: thread)?.requestID, "req-1")
        XCTAssertEqual(thread.pendingInputKind, .question)
        XCTAssertEqual(AgentSideChatOrbStatus.resolve(for: thread), .waitingInput(.question))

        // Permission request (no questions) maps to .approval even while isRunning is true.
        var approvalThread = thread
        approvalThread.turns[0].items = [
            AgentTurnItem(kind: .runtimeRequest(requestID: "req-2", title: "Approve", detail: nil, questions: [], resolution: nil)),
        ]
        XCTAssertEqual(approvalThread.pendingInputKind, .approval)

        // Once resolved and resumed, pendingInputKind returns nil so working indicator resumes.
        approvalThread.turns[0].items = [
            AgentTurnItem(kind: .runtimeRequest(requestID: "req-1", title: "Need input", detail: nil, questions: [q], resolution: RuntimeRequestResolution(decision: .submitAnswers, answers: ["q1": ["A"]]))),
        ]
        approvalThread.turns[0].status = .running
        approvalThread.latestTurnStatus = .running
        XCTAssertNil(approvalThread.pendingInputKind)
    }

    @MainActor
    func testQuestionDraftCodablePendingInputAfterRestartAndTurnEquality() throws {
        let draft = RuntimeRequestDraft(
            selectedOptions: ["q1": ["a", "b"]],
            freeTextAnswers: ["q2": "custom response"],
            activeCustomOtherIDs: ["q2"],
            currentQuestionIndex: 1
        )
        XCTAssertFalse(draft.isEmpty)
        XCTAssertTrue(RuntimeRequestDraft().isEmpty)

        let q = UserInputQuestion(id: "q1", header: "H", question: "Pick?", isMultiSelect: false, options: [])
        var thread = AgentThreadRecord(
            title: "Waiting",
            origin: .chat,
            turns: [AgentTurnRecord(
                userMessage: "Ask",
                items: [AgentTurnItem(kind: .runtimeRequest(
                    requestID: "req-1",
                    title: "Need input",
                    detail: nil,
                    questions: [q],
                    resolution: nil
                ))],
                status: .waitingApproval
            )],
            isRunning: false,
            latestTurnStatus: .waitingApproval,
            questionDraftsByRequestID: ["req-1": draft]
        )

        // Preserved question after restart keeps pendingInputKind == .question even when isRunning == false.
        XCTAssertEqual(thread.pendingInputKind, .question)
        XCTAssertEqual(AgentFloatingQuestionOverlay.latestPendingInteractiveQuestion(in: thread)?.requestID, "req-1")
        XCTAssertEqual(AgentSideChatOrbStatus.resolve(for: thread), .waitingInput(.question))

        let encoded = try JSONEncoder().encode(thread)
        let decoded = try JSONDecoder().decode(AgentThreadRecord.self, from: encoded)
        XCTAssertEqual(decoded.questionDraftsByRequestID["req-1"], draft)
        XCTAssertFalse(decoded.turns[0].isAutoResumeContinuation)

        // Clearing draft restores isEmpty.
        thread.questionDraftsByRequestID.removeAll()
        XCTAssertTrue(thread.questionDraftsByRequestID.isEmpty)
    }

    @MainActor
    func testCacheHitRateAccountingAndResponsiveResizeLayout() throws {
        // Screenshot reproducer: Antigravity/Anthropic uncached 24.8k + cached 45.2k => ~65% (never clamped to 100%).
        let disjoint = MessageTraceUsage(
            inputTokens: 24_800,
            outputTokens: 2_200,
            cachedInputTokens: 45_200,
            inputIncludesCachedTokens: false
        )
        XCTAssertFalse(disjoint.resolvedInputIncludesCachedTokens)
        XCTAssertEqual(disjoint.totalInputTokensForCacheRate, 70_000)
        XCTAssertEqual(try XCTUnwrap(disjoint.cacheHitRate), 45_200.0 / 70_000.0, accuracy: 0.0001)
        XCTAssertEqual(disjoint.effectiveUsedContextTokens, 72_200)

        // Legacy record without explicit flag also infers disjoint when cached > input.
        let legacyDisjoint = MessageTraceUsage(
            inputTokens: 24_800,
            outputTokens: 2_200,
            cachedInputTokens: 45_200
        )
        XCTAssertFalse(legacyDisjoint.resolvedInputIncludesCachedTokens)
        XCTAssertEqual(try XCTUnwrap(legacyDisjoint.cacheHitRate), 45_200.0 / 70_000.0, accuracy: 0.0001)

        // Inclusive OpenAI/Codex accounting keeps cached / input and avoids double-counting total context.
        let inclusive = MessageTraceUsage(
            inputTokens: 9_000,
            outputTokens: 500,
            cachedInputTokens: 6_000,
            totalTokens: 9_500,
            inputIncludesCachedTokens: true
        )
        XCTAssertTrue(inclusive.resolvedInputIncludesCachedTokens)
        XCTAssertEqual(inclusive.totalInputTokensForCacheRate, 9_000)
        XCTAssertEqual(try XCTUnwrap(inclusive.cacheHitRate), 6_000.0 / 9_000.0, accuracy: 0.0001)

        // Trace footer formats cache hit percentage to two decimal places.
        let disjointFooter = AlmaMessageTraceFooter(
            status: .completed,
            trace: disjoint,
            startedAt: Date(),
            finishedAt: Date()
        )
        XCTAssertEqual(disjointFooter.cacheDisplayValue, "64.57%")
        let inclusiveFooter = AlmaMessageTraceFooter(
            status: .completed,
            trace: inclusive,
            startedAt: Date(),
            finishedAt: Date()
        )
        XCTAssertEqual(inclusiveFooter.cacheDisplayValue, "66.67%")
        XCTAssertEqual(AlmaMessageTraceFooter.formatCacheHitPercentage(0.5), "50.00%")
        XCTAssertEqual(AlmaMessageTraceFooter.formatCacheHitPercentage(1.0), "100.00%")

        // Adaptive horizontal insets stay generous when wide and compact cleanly when narrow.
        let wideInsets = AgentChatWidthMode.comfortable.resolvedHorizontalInsets(for: 1000)
        XCTAssertEqual(wideInsets.leading, 96)
        XCTAssertEqual(wideInsets.trailing, 96)

        let narrowInsets = AgentChatWidthMode.comfortable.resolvedHorizontalInsets(for: 420)
        XCTAssertEqual(narrowInsets.leading, 14)
        XCTAssertEqual(narrowInsets.trailing, 14)

        // Single-line queue preview & collapsed summary formatting.
        let wrappedPrompt = AgentPromptContextEnvelope.wrap(context: "hidden context", userMessage: "第一行需求\n  第二行补充")
        XCTAssertEqual(AgentQueuedMessagesStrip.singleLinePreview(for: wrappedPrompt), "第一行需求 第二行补充")
        XCTAssertEqual(AgentQueuedMessagesStrip.rawEnvelopeContext(in: wrappedPrompt), "hidden context")
        let queued = [
            QueuedThreadMessage(text: wrappedPrompt, attachments: [ChatAttachment(kind: .image, name: "a.png", path: "/tmp/a.png", mimeType: "image/png")]),
            QueuedThreadMessage(text: "第二条"),
        ]
        let summary = AgentQueuedMessagesStrip.collapsedSummaryText(for: queued)
        XCTAssertTrue(summary.contains("2"))
        XCTAssertTrue(summary.contains("1"))
        XCTAssertTrue(summary.contains("第一行需求 第二行补充"))
    }

    @MainActor
    func testInPlaceUserEntryAndComposerRecoilRenderCleanlyAcrossAllStyles() {
        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 22,
            bottomLeadingRadius: 22,
            bottomTrailingRadius: 22,
            topTrailingRadius: 5,
            style: .continuous
        )
        for style in Settings.AgentSendAnimationStyle.allCases {
            XCTAssertFalse(style.displayTitle.isEmpty)
            XCTAssertFalse(style.displayDetail.isEmpty)
            XCTAssertFalse(style.symbolName.isEmpty)

            let host = NSHostingView(
                rootView: VStack(alignment: .trailing, spacing: 8) {
                    Text("你好，测试发送动效 \(style.rawValue)")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .modifier(AlmaUserMessageEntryModifier(shouldAnimate: true, bubbleShape: bubbleShape, style: style))
                    Text("图片附件")
                        .modifier(AlmaUserAttachmentEntryModifier(shouldAnimate: true, style: style))
                    Text("#1 · 18:10")
                        .modifier(AlmaUserFooterEntryModifier(shouldAnimate: true, style: style))
                    Text("输入框回弹测试")
                        .padding(10)
                        .almaComposerSendRecoil(
                            trigger: 1,
                            style: style,
                            cornerRadius: 16,
                            sentPreviewText: "你好，测试视线接力"
                        )
                }
                .environment(\.almaUseFlatSurface, true)
                .frame(width: 480, height: 260)
            )
            host.frame = CGRect(x: 0, y: 0, width: 480, height: 260)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 20)
        }

        // Clean preview text strips context envelopes, citation tokens, and session reference payloads.
        let citation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: UUID(),
            turnID: UUID(),
            messageID: "turn-1",
            text: "quoted snippet",
            prefix: nil,
            suffix: nil,
            comment: nil,
            sourceOrigin: .sideChat
        )
        let sessionRef = SessionReference(id: UUID(), title: "重构规划", turnCount: 4)
        let rawDraft = "\(citation.encodeMarkdownLink()) 帮我看看 \(SessionReferenceCodec.encodeToken(sessionRef))\n第二行补充"
        let cleaned = AlmaComposerSendRecoilModifier.cleanPreviewText(from: rawDraft, hasAttachments: false)
        XCTAssertTrue(cleaned.contains("帮我看看"))
        XCTAssertTrue(cleaned.contains("重构规划"))
        XCTAssertTrue(cleaned.contains("第二行补充"))
        XCTAssertFalse(cleaned.contains("\n"))
        XCTAssertFalse(cleaned.contains("dif-cite://"))
        XCTAssertFalse(cleaned.contains(SessionReferenceCodec.tokenPrefix))

        // Settings persistence round-trip across all send animation styles.
        let originalStyle = Settings.shared.agentSendAnimationStyle
        defer {
            Settings.shared.agentSendAnimationStyle = originalStyle
            Settings.shared.save()
        }
        let roundTripOrder: [Settings.AgentSendAnimationStyle] = [
            .handoffPush, .pulseCondense, .minimalFade, .off, .floatSheen
        ]
        for style in roundTripOrder {
            Settings.shared.agentSendAnimationStyle = style
            Settings.shared.save()
            XCTAssertEqual(UserDefaults.standard.string(forKey: "agentSendAnimationStyle"), style.rawValue)
        }
    }

    func testActiveElapsedTimerFormatting() {
        XCTAssertEqual(AlmaActiveElapsedTimerPill.formatElapsed(seconds: 0), "0s")
        XCTAssertEqual(AlmaActiveElapsedTimerPill.formatElapsed(seconds: 42), "42s")
        XCTAssertEqual(AlmaActiveElapsedTimerPill.formatElapsed(seconds: 65), "1m 05s")
        XCTAssertEqual(AlmaActiveElapsedTimerPill.formatElapsed(seconds: 3661), "1h 01m 01s")
    }

    func testTurnHandoverResolutionAndHistoricalInference() {
        let m1 = ModelSelection(provider: .codex, modelID: "gpt-5.3", reasoningEffort: "medium")
        let m2 = ModelSelection(provider: .codex, modelID: "gpt-5.4", reasoningEffort: "medium")
        let m1High = ModelSelection(provider: .codex, modelID: "gpt-5.3", reasoningEffort: "high")
        let claude = ModelSelection(provider: .claude, modelID: "claude-sonnet-4-5", reasoningEffort: nil)

        // Same model & resumed session -> no handover
        XCTAssertNil(TurnHandoverInfo.resolve(previousModel: m1, currentModel: m1, sessionWasRecreated: false))

        // Mid-thread model switch -> .modelSwitch
        let modelSwitch = TurnHandoverInfo.resolve(previousModel: m1, currentModel: m2, sessionWasRecreated: false)
        XCTAssertEqual(modelSwitch?.kind, .modelSwitch)
        XCTAssertEqual(modelSwitch?.fromModelID, "gpt-5.3")
        XCTAssertEqual(modelSwitch?.toModelID, "gpt-5.4")

        // Same model but reasoning effort changed -> .modelSwitch
        let effortSwitch = TurnHandoverInfo.resolve(previousModel: m1, currentModel: m1High, sessionWasRecreated: false)
        XCTAssertEqual(effortSwitch?.kind, .modelSwitch)
        XCTAssertEqual(effortSwitch?.fromReasoningEffort, "medium")
        XCTAssertEqual(effortSwitch?.toReasoningEffort, "high")

        // Rebuilt session even with identical model -> .sessionRebuilt
        let rebuiltSameModel = TurnHandoverInfo.resolve(
            previousModel: m1,
            currentModel: m1,
            sessionWasRecreated: true,
            rebuildReason: "session_recreated"
        )
        XCTAssertEqual(rebuiltSameModel?.kind, .sessionRebuilt)
        XCTAssertEqual(rebuiltSameModel?.reason, "session_recreated")

        // Provider switch + model switch -> .providerAndModelSwitch
        let providerSwitch = TurnHandoverInfo.resolve(
            previousModel: m1,
            currentModel: claude,
            sessionWasRecreated: true,
            rebuildReason: "provider_switch"
        )
        XCTAssertEqual(providerSwitch?.kind, .providerAndModelSwitch)
        XCTAssertEqual(providerSwitch?.fromProvider, .codex)
        XCTAssertEqual(providerSwitch?.toProvider, .claude)

        // Legacy turn historical inference by session ID change (same model)
        let prevTurn = AgentTurnRecord(userMessage: "first", modelSelection: m1, providerSessionID: "sess-1", status: .completed)
        let currTurn = AgentTurnRecord(userMessage: "second", modelSelection: m1, providerSessionID: "sess-2", status: .completed)
        let inferred = TurnHandoverInfo.inferHistoricalSwitch(previous: prevTurn, current: currTurn)
        XCTAssertEqual(inferred?.kind, .sessionRebuilt)

        // Default instance equivalence: nil <-> "<kind>-default" should not trigger a handover
        let agyNilInstance = ModelSelection(provider: .agy, instanceID: nil, modelID: "gemini-4-neon", reasoningEffort: "high")
        let agyDefaultInstance = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon", reasoningEffort: "high")
        XCTAssertNil(TurnHandoverInfo.resolve(previousModel: agyNilInstance, currentModel: agyDefaultInstance, sessionWasRecreated: false))

        // Distinct custom instance still triggers handover
        let agyCustomInstance = ModelSelection(provider: .agy, instanceID: "agy-work", modelID: "gemini-4-neon", reasoningEffort: "high")
        let customHandover = TurnHandoverInfo.resolve(previousModel: agyDefaultInstance, currentModel: agyCustomInstance, sessionWasRecreated: false)
        XCTAssertEqual(customHandover?.kind, .providerAndModelSwitch)
        XCTAssertEqual(customHandover?.reason, "session_recreated")
    }

    func testChangedFilesAITaskStateIdleTracking() {
        var state = AgentChangedFilesAITaskState()
        XCTAssertTrue(state.isIdle)
        state.review = .running(startedAt: Date())
        XCTAssertFalse(state.isIdle)
        state.review = .completed(markdown: "# OK", fileURL: nil, filePaths: ["a.swift"], modelLabel: "gpt-5", finishedAt: Date())
        XCTAssertFalse(state.isIdle)
        state.review = .idle
        XCTAssertTrue(state.isIdle)
    }

    @MainActor
    func testWorktreeFocusSwitchPriorityAndSessionClickSwitchesProject() async throws {
        let dirA = try makeTempDir("wt-focus-a")
        let dirB = try makeTempDir("wt-focus-b")
        let dirC = try makeTempDir("wt-focus-c")
        try "let a = 1\n".write(to: dirA.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try "let c = 1\n".write(to: dirC.appendingPathComponent("c.swift"), atomically: true, encoding: .utf8)

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevListVisible = store.listVisible
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevSurface = store.lastFocusedContentSurface
        let prevThreads = store.agentWorkspace.threads
        let prevDrafts = store.agentWorkspace.draftThreads
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        let prevActiveDraftID = store.agentWorkspace.activeDraftID
        let prevPendingDraft = store.agentWorkspace.pendingDraft
        let prevClosed = store.agentWorkspace.hasClosedActiveSession
        let prevWorktreeStates = store.worktreeStates
        let prevIntegratedVisible = store.integratedAgentVisibleByWorktree
        let prevRequest = store.viewer.request
        let prevExternal = store.externalRequest

        defer {
            store.worktreeStates = prevWorktreeStates
            store.integratedAgentVisibleByWorktree = prevIntegratedVisible
            store.projects = prevProjects
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = prevSelectedID
            store.suppressAgentSwitchReconcile = false
            store.listVisible = prevListVisible
            store.agentPaneVisible = prevAgentVisible
            store.lastFocusedContentSurface = prevSurface
            store.settings.agentLayoutMode = prevLayoutMode
            store.agentWorkspace.layoutMode = prevLayoutMode
            store.settings.save()
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.draftThreads = prevDrafts
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
            store.agentWorkspace.activeDraftID = prevActiveDraftID
            store.agentWorkspace.pendingDraft = prevPendingDraft
            store.agentWorkspace.hasClosedActiveSession = prevClosed
            store.externalRequest = prevExternal
            if let prevRequest { store.viewer.open(prevRequest) } else { store.viewer.clear() }
        }

        let projA = Project(url: dirA)
        let projB = Project(url: dirB)
        let projC = Project(url: dirC)
        projA.hasLoaded = true
        projB.hasLoaded = true
        projC.hasLoaded = true

        let threadA1 = AgentThreadRecord(title: "Thread A1", projectID: projA.id, repoRootPath: dirA.path, worktreePath: dirA.path)
        let threadC1 = AgentThreadRecord(title: "Thread C1", projectID: projC.id, repoRootPath: dirC.path, worktreePath: dirC.path)
        let draftC1 = AgentDraftThread(
            id: UUID(),
            projectID: projC.id,
            repoRootPath: dirC.path,
            worktreePath: dirC.path,
            createNewWorktree: false,
            draftText: "Draft for C",
            pendingAttachments: [],
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        let noProjectThread = AgentThreadRecord(title: "No Project Chat", projectID: nil, repoRootPath: nil, worktreePath: nil)

        store.worktreeStates = [:]
        store.integratedAgentVisibleByWorktree = [:]
        store.projects = [projA, projB, projC]
        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.agentWorkspace.threads = [threadA1, threadC1, noProjectThread]
        store.agentWorkspace.draftThreads = [draftC1]
        store.suppressAgentSwitchReconcile = true
        store.selectedProjectID = projA.id
        store.suppressAgentSwitchReconcile = false
        store.agentPaneVisible = true
        store.agentWorkspace.selectRealThread(threadA1.id)
        store.lastFocusedContentSurface = .agent

        // 1. Clicking clean project B (no file/diff, no session) -> ViewerEmptyState.
        store.select(projB)
        XCTAssertEqual(store.selectedProjectID, projB.id)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertEqual(store.lastFocusedContentSurface, .viewer)
        XCTAssertNil(store.agentWorkspace.selectedThread)
        XCTAssertTrue(store.agentWorkspace.hasClosedActiveSession)
        XCTAssertNil(store.viewer.request)

        // 2. Clicking project A (no file/diff, has session) -> shows A's recent session.
        store.select(projA)
        XCTAssertEqual(store.selectedProjectID, projA.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.lastFocusedContentSurface, .agent)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, threadA1.id)

        // 3. Clicking another project's thread C1 directly switches project focus to C and opens thread C1.
        SidebarView.openThread(threadC1.id, in: projC, store: store)
        XCTAssertEqual(store.selectedProjectID, projC.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.lastFocusedContentSurface, .agent)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, threadC1.id)

        // 4. Clicking draft in project A/C via selectAgentDraftFromUI switches focus to that draft's owner.
        store.select(projB)
        XCTAssertEqual(store.selectedProjectID, projB.id)
        store.selectAgentDraftFromUI(draftC1.id)
        XCTAssertEqual(store.selectedProjectID, projC.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.activeDraftID, draftC1.id)

        // 5. File/diff priority over session in .replaceViewer:
        //    Open file a.swift in A, switch to A's session, then click project A row -> switches back to a.swift!
        store.openFile(in: projA, path: "a.swift", line: nil)
        XCTAssertEqual(store.selectedProjectID, projA.id)
        XCTAssertFalse(store.agentPaneVisible)
        store.selectAgentThreadFromUI(threadA1.id)
        XCTAssertTrue(store.agentPaneVisible)
        store.select(projA)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertEqual(store.lastFocusedContentSurface, .viewer)
        XCTAssertEqual(store.viewer.request?.path, "a.swift")

        //    Closing file with Cmd+W clears file selection; after switching away and back, A falls back to threadA1.
        XCTAssertTrue(store.closeCurrentViewerDocument())
        XCTAssertNil(store.viewer.request)
        XCTAssertNil(projA.browsedPath)
        store.select(projB)
        store.select(projA)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, threadA1.id)

        //    A clean project previously captured with `hasClosedAgentSession = true` still shows a newly arrived active thread when clicked.
        store.select(projB)
        store.select(projA)
        XCTAssertTrue(store.worktreeStates[projB.id]?.hasClosedAgentSession == true)
        let threadBNew = AgentThreadRecord(title: "Thread B New", projectID: projB.id, repoRootPath: dirB.path, worktreePath: dirB.path)
        store.agentWorkspace.threads.append(threadBNew)
        store.select(projB)
        XCTAssertEqual(store.selectedProjectID, projB.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, threadBNew.id)
        store.agentWorkspace.threads.removeAll { $0.id == threadBNew.id }

        // 6. No-Project session keeps current selectedProjectID and never pollutes project A's own state.
        store.selectAgentThreadFromUI(noProjectThread.id)
        XCTAssertEqual(store.selectedProjectID, projA.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, noProjectThread.id)

        store.select(projB)
        XCTAssertEqual(store.selectedProjectID, projB.id)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertNil(store.agentWorkspace.selectedThread)

        store.select(projA)
        XCTAssertEqual(store.selectedProjectID, projA.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, threadA1.id)

        // 7. RightPane mode: clean project B hides right pane and clears selection; session-only project shows right pane.
        store.settings.agentLayoutMode = .rightPane
        store.agentWorkspace.layoutMode = .rightPane
        store.select(projB)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertNil(store.agentWorkspace.selectedThread)
        XCTAssertNil(store.agentWorkspace.activeDraftID)

        store.openFile(in: projA, path: "a.swift", line: nil)
        store.agentPaneVisible = true
        store.select(projB)
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertNil(store.agentWorkspace.selectedThread)
        store.select(projA)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.viewer.request?.path, "a.swift")
        XCTAssertEqual(store.agentWorkspace.selectedThread?.id, threadA1.id)
    }

    @MainActor
    func testTerminalVisibilityFollowsProjectAndSessionFocusSwitch() async throws {
        let dirA = try makeTempDir("term-focus-a")
        let dirB = try makeTempDir("term-focus-b")

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevThreads = store.agentWorkspace.threads
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        let prevWorktreeStates = store.worktreeStates

        let projA = Project(url: dirA)
        let projB = Project(url: dirB)
        projA.hasLoaded = true
        projB.hasLoaded = true

        defer {
            store.terminals.removeAll(for: projA)
            store.terminals.removeAll(for: projB)
            store.worktreeStates = prevWorktreeStates
            store.projects = prevProjects
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = prevSelectedID
            store.suppressAgentSwitchReconcile = false
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayoutMode
            store.agentWorkspace.layoutMode = prevLayoutMode
            store.settings.save()
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
        }

        let threadB = AgentThreadRecord(title: "Thread B", projectID: projB.id, repoRootPath: dirB.path, worktreePath: dirB.path)
        store.worktreeStates = [:]
        store.projects = [projA, projB]
        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.agentWorkspace.threads = [threadB]
        store.agentPaneVisible = false
        store.select(projA)

        // Open terminal in projA; projA has terminal visible, projB does not.
        store.terminals.open(in: projA, directory: dirA)
        XCTAssertTrue(store.terminals.isVisible(for: projA.id))
        XCTAssertTrue(store.terminals.isVisible)

        // Switch to projB (no terminal opened) -> terminal panel hides.
        store.select(projB)
        XCTAssertEqual(store.selectedProjectID, projB.id)
        XCTAssertFalse(store.terminals.isVisible(for: projB.id))
        XCTAssertFalse(store.terminals.isVisible)

        // Switch back to projA -> projA's terminal visibility is restored.
        store.select(projA)
        XCTAssertEqual(store.selectedProjectID, projA.id)
        XCTAssertTrue(store.terminals.isVisible)

        // Clicking projB's thread switches project focus to projB and hides projA's terminal.
        store.selectAgentThreadFromUI(threadB.id)
        XCTAssertEqual(store.selectedProjectID, projB.id)
        XCTAssertFalse(store.terminals.isVisible)
    }

    @MainActor
    func testPreHydrationWorktreeSwitchDoesNotWipeOldThreadUnsentDrafts() async throws {
        let dir = try makeTempDir("draft-hydration-guard")
        let storageURL = dir.appendingPathComponent("agent-drafts.json", isDirectory: false)
        let storage = AgentDraftStorage(fileURL: storageURL)

        let oldThread = AgentThreadRecord(
            title: "Settled Old Thread",
            origin: .chat,
            repoRootPath: dir.path,
            worktreePath: dir.path,
            isRunning: false,
            settledOverride: .settled
        )
        let newDraft = AgentDraftThread(
            id: UUID(),
            repoRootPath: dir.path,
            worktreePath: dir.path,
            createNewWorktree: false,
            draftText: "Brand new draft",
            pendingAttachments: [],
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        storage.saveImmediately(PersistedAgentDraftState(
            draftThreads: [newDraft],
            unsentComposersByThreadID: [
                oldThread.id.uuidString: PersistedUnsentComposer(text: "Unsent on old thread", attachments: [])
            ],
            activeDraftID: nil,
            selectedThreadID: oldThread.id
        ))

        let vm = AgentWorkspaceViewModel()
        vm.isAwaitingInitialDraftHydration = true
        vm.onDraftStateChanged = { state, immediate in
            if immediate {
                storage.saveImmediately(state)
            } else {
                storage.scheduleSave(state, delaySeconds: 0.02)
            }
        }

        // Simulate a worktree switch firing before `reloadAgentBootstrapState` finishes hydration.
        vm.clearActiveSelectionForWorktreeSwitch()
        try await Task.sleep(for: .milliseconds(60))

        // Disk state must stay intact and hydrate cleanly once threads + persisted drafts load.
        let reloaded = storage.load()
        vm.threads = [oldThread]
        vm.restorePersistedDraftState(reloaded)

        XCTAssertFalse(vm.isAwaitingInitialDraftHydration)
        XCTAssertTrue(vm.restoredPersistedActiveSelectionOnLaunch)
        XCTAssertEqual(vm.selectedThreadID, oldThread.id)
        XCTAssertEqual(vm.draftText, "Unsent on old thread")
        XCTAssertTrue(vm.hasUnsentInput(for: oldThread.id))
        XCTAssertEqual(vm.draftThreads.map(\.id), [newDraft.id])
    }

    @MainActor
    func testWorktreeStateMemoryRestoresViewerScrollCaretAndPanels() async throws {
        let dirA = try makeTempDir("wt-mem-a")
        let dirB = try makeTempDir("wt-mem-b")
        let fileA = dirA.appendingPathComponent("long.swift")
        let contentA = (1...120).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try contentA.write(to: fileA, atomically: true, encoding: .utf8)

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevListVisible = store.listVisible
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevContainer = store.viewer.container
        let prevRequest = store.viewer.request
        let prevWorktreeStates = store.worktreeStates
        let prevExternal = store.externalRequest
        let prevMarkdownRendered = store.viewer.isMarkdownRendered

        defer {
            store.worktreeStates = prevWorktreeStates
            store.projects = prevProjects
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = prevSelectedID
            store.suppressAgentSwitchReconcile = false
            store.listVisible = prevListVisible
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayoutMode
            store.agentWorkspace.layoutMode = prevLayoutMode
            store.viewer.isMarkdownRendered = prevMarkdownRendered
            store.externalRequest = prevExternal
            if let prevContainer { store.viewer.attach(prevContainer) }
            if let prevRequest { store.viewer.open(prevRequest) } else { store.viewer.clear() }
        }

        let projA = Project(url: dirA)
        let projB = Project(url: dirB)
        projA.hasLoaded = true
        projB.hasLoaded = true
        projA.tab = .files
        projA.treeSelectedID = TreeRow.fileID("long.swift")

        store.worktreeStates = [:]
        store.projects = [projA, projB]
        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.agentPaneVisible = false
        store.suppressAgentSwitchReconcile = true
        store.selectedProjectID = projA.id
        store.suppressAgentSwitchReconcile = false

        let container = CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 220))
        container.layoutSubtreeIfNeeded()
        store.viewer.attach(container)

        store.listVisible = true
        store.openFile(in: projA, path: "long.swift", line: nil)
        for _ in 0..<80 {
            if !store.viewer.isLoading, store.viewer.document != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        container.layoutSubtreeIfNeeded()
        container.restoreScrollOrigin(CGPoint(x: 0, y: 310))
        container.canvas.placeCaret(line: 44, column: 2)
        let expectedY = container.scrollOrigin.y
        XCTAssertGreaterThan(expectedY, 100)

        // Switch away to projB (no open file/diff -> viewer clears, listVisible defaults).
        store.listVisible = false
        store.select(projB)
        XCTAssertNil(store.viewer.request)

        // Ensure projA captured listVisible=false or restore back with updated state: verify scroll & file restoration.
        store.select(projA)
        for _ in 0..<80 {
            if !store.viewer.isLoading, store.viewer.document != nil, store.viewer.pendingWorktreeRestore == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(store.viewer.request?.path, "long.swift")
        XCTAssertEqual(Double(container.scrollOrigin.y), Double(expectedY), accuracy: 2.0)
        XCTAssertEqual(store.viewer.currentCaretPosition().row, 44)
    }

    @MainActor
    func testFinishedThreadScrollMemoryAndClearedOnSettled() {
        let vm = AgentWorkspaceViewModel()
        let runningThread = AgentThreadRecord(title: "Running", isRunning: true)
        let finishedThread = AgentThreadRecord(title: "Finished", isRunning: false)
        let settledThread = AgentThreadRecord(title: "Settled", isRunning: false, settledOverride: .settled)
        vm.threads = [runningThread, finishedThread, settledThread]

        XCTAssertFalse(AgentTimelineScrollView.isScrollMemoryEligible(for: runningThread))
        XCTAssertTrue(AgentTimelineScrollView.isScrollMemoryEligible(for: finishedThread))
        XCTAssertFalse(AgentTimelineScrollView.isScrollMemoryEligible(for: settledThread))

        let midOffset = AgentWorkspaceViewModel.TimelineScrollMemory(offsetY: 420, wasAtBottom: false)
        vm.recordTimelineScrollMemory(midOffset, for: runningThread.id)
        XCTAssertNil(vm.timelineScrollMemoryByThreadID[runningThread.id])

        vm.recordTimelineScrollMemory(midOffset, for: finishedThread.id)
        XCTAssertEqual(vm.timelineScrollMemoryByThreadID[finishedThread.id], midOffset)
        XCTAssertTrue(
            AgentTimelineScrollView.shouldRestoreSavedScroll(
                for: finishedThread,
                memory: vm.timelineScrollMemoryByThreadID[finishedThread.id],
                hasTimelineJump: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldRestoreSavedScroll(
                for: finishedThread,
                memory: vm.timelineScrollMemoryByThreadID[finishedThread.id],
                hasTimelineJump: true
            )
        )

        vm.clearTimelineScrollMemory(for: finishedThread.id)
        XCTAssertNil(vm.timelineScrollMemoryByThreadID[finishedThread.id])
    }

    @MainActor
    func testCmdTTerminalDirectoryResolutionForMainWindow() throws {
        let dirA = try makeTempDir("cmdt-a")
        let dirB = try makeTempDir("cmdt-b")
        let scratchDir = try makeTempDir("dif-scratch-test")

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevThreads = store.agentWorkspace.threads
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        let prevActiveDraftID = store.agentWorkspace.activeDraftID
        let prevClosed = store.agentWorkspace.hasClosedActiveSession

        defer {
            store.projects = prevProjects
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = prevSelectedID
            store.suppressAgentSwitchReconcile = false
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayoutMode
            store.agentWorkspace.layoutMode = prevLayoutMode
            store.settings.save()
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
            store.agentWorkspace.activeDraftID = prevActiveDraftID
            store.agentWorkspace.hasClosedActiveSession = prevClosed
        }

        let projA = Project(url: dirA)
        let projB = Project(url: dirB)
        let threadB = AgentThreadRecord(title: "Thread B", projectID: projB.id, repoRootPath: dirB.path, worktreePath: dirB.path)
        let scratchThread = AgentThreadRecord(title: "Scratch", projectID: nil, repoRootPath: nil, worktreePath: scratchDir.path)

        store.projects = [projA, projB]
        store.suppressAgentSwitchReconcile = true
        store.selectedProjectID = projA.id
        store.suppressAgentSwitchReconcile = false
        store.agentWorkspace.threads = [threadB, scratchThread]

        // 1. ReplaceViewer + Agent visible + Agent on threadB (while sidebar is on projA) -> uses projB!
        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.agentPaneVisible = true
        store.agentWorkspace.selectRealThread(threadB.id)
        let targetReplace = store.resolveMainWindowTerminalTarget()
        XCTAssertEqual(targetReplace.project?.id, projB.id)
        XCTAssertEqual(targetReplace.directory?.standardizedFileURL.path, dirB.standardizedFileURL.path)

        // 2. ReplaceViewer + Agent visible + No-Project scratch thread -> uses scratchDir!
        store.agentWorkspace.selectRealThread(scratchThread.id)
        let targetScratch = store.resolveMainWindowTerminalTarget()
        XCTAssertEqual(targetScratch.directory?.standardizedFileURL.path, scratchDir.standardizedFileURL.path)

        // 3. ReplaceViewer + Agent hidden (Viewer showing projA) -> uses projA!
        store.agentPaneVisible = false
        let targetViewer = store.resolveMainWindowTerminalTarget()
        XCTAssertEqual(targetViewer.project?.id, projA.id)
        XCTAssertEqual(targetViewer.directory?.standardizedFileURL.path, dirA.standardizedFileURL.path)

        // 4. RightPane mode (Viewer is main window even when Agent is peeking at threadB) -> uses projA!
        store.settings.agentLayoutMode = .rightPane
        store.agentWorkspace.layoutMode = .rightPane
        store.agentPaneVisible = true
        store.agentWorkspace.selectRealThread(threadB.id)
        let targetRightPane = store.resolveMainWindowTerminalTarget()
        XCTAssertEqual(targetRightPane.project?.id, projA.id)
        XCTAssertEqual(targetRightPane.directory?.standardizedFileURL.path, dirA.standardizedFileURL.path)
    }

    func testFloatingAttachmentStripDoesNotAlterTimelineBottomOverlayInset() {
        // Baseline without pending attachments: timeline inset only accounts for composer + queued/task overlays.
        let baseline = AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: 120,
            queuedStripHeight: 36,
            hasQueuedStrip: true,
            attachmentStripHeight: 0,
            hasPendingAttachments: false,
            taskStepsOverlayHeight: 0
        )
        XCTAssertEqual(baseline.timelineBottomOverlayInset, 162)
        XCTAssertEqual(baseline.taskStepsDockHeight, 162)
        XCTAssertEqual(baseline.floatingQuestionDockHeight, 162)

        // Pasting an image opens the floating attachment strip (82pt tall):
        // floating overlays shift above it, while timelineBottomOverlayInset stays strictly invariant.
        let withPastedImage = AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: 120,
            queuedStripHeight: 36,
            hasQueuedStrip: true,
            attachmentStripHeight: 82,
            hasPendingAttachments: true,
            taskStepsOverlayHeight: 0
        )
        XCTAssertEqual(withPastedImage.timelineBottomOverlayInset, baseline.timelineBottomOverlayInset)
        XCTAssertEqual(withPastedImage.taskStepsDockHeight, 252)
        XCTAssertEqual(withPastedImage.floatingQuestionDockHeight, 252)

        // With an active task steps overlay visible too, pasting/removing attachments still leaves timeline inset untouched.
        let withTaskStepsNoImage = AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: 120,
            queuedStripHeight: 0,
            hasQueuedStrip: false,
            attachmentStripHeight: 0,
            hasPendingAttachments: false,
            taskStepsOverlayHeight: 48
        )
        let withTaskStepsAndImage = AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: 120,
            queuedStripHeight: 0,
            hasQueuedStrip: false,
            attachmentStripHeight: 82,
            hasPendingAttachments: true,
            taskStepsOverlayHeight: 48
        )
        XCTAssertEqual(withTaskStepsNoImage.timelineBottomOverlayInset, 176)
        XCTAssertEqual(withTaskStepsAndImage.timelineBottomOverlayInset, withTaskStepsNoImage.timelineBottomOverlayInset)
        XCTAssertEqual(withTaskStepsAndImage.taskStepsDockHeight, 210)
        XCTAssertEqual(withTaskStepsAndImage.floatingQuestionDockHeight, 266)

        // Side-chat compact spacing also keeps timeline inset unchanged when attachments are added or removed.
        let sideBaseline = AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: 68,
            attachmentStripHeight: 0,
            hasPendingAttachments: false,
            attachmentGap: 6,
            taskStepsOverlayHeight: 40,
            taskStepsGap: 6
        )
        let sideWithImage = AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: 68,
            attachmentStripHeight: 74,
            hasPendingAttachments: true,
            attachmentGap: 6,
            taskStepsOverlayHeight: 40,
            taskStepsGap: 6
        )
        XCTAssertEqual(sideBaseline.timelineBottomOverlayInset, 114)
        XCTAssertEqual(sideWithImage.timelineBottomOverlayInset, sideBaseline.timelineBottomOverlayInset)
        XCTAssertEqual(sideWithImage.taskStepsDockHeight, 148)
    }

    func testProviderRegistryKeychainMigrationPermissionsFallbackAndReadOnlyGitEnv() async throws {
        let dir = try makeTempDir("registry-sec")
        let configDir = dir.appendingPathComponent("DiffCode", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let configFile = configDir.appendingPathComponent("providers.json")

        // Write legacy plaintext providers.json with loose 0644 permissions.
        let legacyConfig = ProviderInstanceConfig(
            id: "openai-legacy",
            kind: .openAIAPI,
            label: "OpenAI",
            authMethod: .apiKey,
            apiKey: "sk-legacy-secret",
            serverPassword: "srv-legacy-password"
        )
        let legacyData = try JSONEncoder().encode([legacyConfig])
        try legacyData.write(to: configFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: configFile.path)

        // 1. Loading with an active credential store migrates secrets, redacts JSON, and enforces 0700/0600 permissions.
        let secretStore = InMemoryProviderCredentialStore()
        let registry = ProviderRegistry(fileURL: configFile, credentialStore: secretStore)
        let loaded = await registry.loadConfigs()
        XCTAssertEqual(loaded.first?.apiKey, "sk-legacy-secret")
        XCTAssertEqual(loaded.first?.serverPassword, "srv-legacy-password")
        XCTAssertEqual(secretStore.loadSecret(instanceID: "openai-legacy", field: .apiKey), "sk-legacy-secret")
        XCTAssertEqual(secretStore.loadSecret(instanceID: "openai-legacy", field: .serverPassword), "srv-legacy-password")

        let redactedOnDisk = try String(contentsOf: configFile, encoding: .utf8)
        XCTAssertFalse(redactedOnDisk.contains("sk-legacy-secret"))
        XCTAssertFalse(redactedOnDisk.contains("srv-legacy-password"))

        let fileMode = ((try FileManager.default.attributesOfItem(atPath: configFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let dirMode = ((try FileManager.default.attributesOfItem(atPath: configDir.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(fileMode, 0o600)
        XCTAssertEqual(dirMode, 0o700)

        // 2. Default ProviderRegistry (and failing store fallback) persists secrets in 0600 JSON without touching Keychain.
        let defaultFile = dir.appendingPathComponent("DefaultLocal/providers.json")
        let defaultRegistry = ProviderRegistry(fileURL: defaultFile)
        try await defaultRegistry.saveConfigs([legacyConfig])
        let defaultFileMode = ((try FileManager.default.attributesOfItem(atPath: defaultFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(defaultFileMode, 0o600)
        let reloadedDefault = await ProviderRegistry(fileURL: defaultFile).loadConfigs()
        XCTAssertEqual(reloadedDefault.first?.apiKey, "sk-legacy-secret")
        XCTAssertEqual(reloadedDefault.first?.serverPassword, "srv-legacy-password")

        let failingStore = InMemoryProviderCredentialStore(failSaves: true)
        let fallbackFile = dir.appendingPathComponent("Fallback/providers.json")
        let fallbackRegistry = ProviderRegistry(fileURL: fallbackFile, credentialStore: failingStore)
        try await fallbackRegistry.saveConfigs([legacyConfig])
        let fallbackRegistry2 = ProviderRegistry(fileURL: fallbackFile, credentialStore: failingStore)
        let reloadedFallback = await fallbackRegistry2.loadConfigs()
        XCTAssertEqual(reloadedFallback.first?.apiKey, "sk-legacy-secret")

        // 3. Read-only Git environment variables injected for .readOnly and .disabled, untouched for .fullAccess.
        let readOnlyCfg = ProviderRegistry.applyingReadOnlyGitEnvironment(to: legacyConfig, runtimeMode: .readOnly)
        XCTAssertEqual(readOnlyCfg.environmentOverrides["GIT_OPTIONAL_LOCKS"], "0")
        XCTAssertEqual(readOnlyCfg.environmentOverrides["GIT_PAGER"], "cat")
        XCTAssertEqual(readOnlyCfg.environmentOverrides["GIT_TERMINAL_PROMPT"], "0")
        let fullAccessCfg = ProviderRegistry.applyingReadOnlyGitEnvironment(to: legacyConfig, runtimeMode: .fullAccess)
        XCTAssertNil(fullAccessCfg.environmentOverrides["GIT_OPTIONAL_LOCKS"])
    }

    func testProviderQuotaServiceLargeOutputNoPipeDeadlockCancelImmediateAndCoalescing() async throws {
        let dir = try makeTempDir("quota-service")
        let service = ProviderQuotaService()

        // 1. >128KB stdout + >128KB stderr must complete cleanly without 64KB pipe deadlock.
        let bigScript = """
        python3 -c 'import sys, json; sys.stderr.write("E"*140000); sys.stderr.flush(); pad="P"*140000; print(json.dumps({"items":[{"id":"main","label":"测试额度","remainingPercent":77,"detail":pad[:16]}]}))'
        """
        let bigCfg = ProviderInstanceConfig(
            id: "quota-big-\(UUID().uuidString)",
            kind: .agy,
            usageScript: bigScript
        )
        let bigSnapshot = await service.fetchQuota(for: bigCfg, forceRefresh: true)
        XCTAssertEqual(bigSnapshot.errorMessage, nil)
        XCTAssertEqual(bigSnapshot.items.first?.remainingPercent ?? -1, 77, accuracy: 0.5)

        // 2. Cancelling a long-running script terminates immediately instead of spinning CPU for 10-18s.
        let slowCfg = ProviderInstanceConfig(
            id: "quota-slow-\(UUID().uuidString)",
            kind: .agy,
            usageScript: "sleep 20"
        )
        let start = Date()
        let task = Task {
            await service.fetchQuota(for: slowCfg, forceRefresh: true)
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        task.cancel()
        _ = await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "Cancelled quota script must terminate immediately")

        // 3. Concurrent refreshes for same instanceID coalesce to a single execution.
        let countFile = dir.appendingPathComponent("invocations.log")
        let coalesceScript = """
        echo 1 >> "\(countFile.path)"
        sleep 0.25
        echo '{"items":[{"id":"main","label":"合并额度","remainingPercent":64}]}'
        """
        let coalCfg = ProviderInstanceConfig(
            id: "quota-coalesce-\(UUID().uuidString)",
            kind: .agy,
            usageScript: coalesceScript
        )
        async let r1 = service.fetchQuota(for: coalCfg, forceRefresh: true)
        async let r2 = service.fetchQuota(for: coalCfg, forceRefresh: true)
        async let r3 = service.fetchQuota(for: coalCfg, forceRefresh: true)
        let results = await [r1, r2, r3]
        XCTAssertEqual(results.compactMap { $0.items.first?.remainingPercent }.count, 3)
        let invocations = (try? String(contentsOf: countFile, encoding: .utf8))?
            .split(whereSeparator: \.isNewline).count ?? 0
        XCTAssertEqual(invocations, 1, "Concurrent fetchQuota for same instanceID must coalesce into 1 run")
    }

    func testProviderSettingsDraftStateIsolatesModelEditsAndExternalSync() throws {
        let initial = ProviderInstanceConfig(
            id: "openai-custom",
            kind: .openAIAPI,
            label: "OpenAI",
            endpointURL: URL(string: "https://api.openai.com/v1"),
            customModelIDs: ["gpt-5-custom"],
            disabledModelIDs: ["model-b", "model-a"],
            modelDisplayNames: ["gpt-4o": "4o"]
        )

        var state = ProviderSettingsDraftState()
        state.load(from: initial)
        XCTAssertFalse(state.isDirty)
        XCTAssertFalse(state.hasPendingInlineInputs)
        XCTAssertEqual(state.externalSyncAction(for: [initial]), .none)

        // 1. Toggling model visibility stays local to draft and keeps originalSnapshot untouched.
        state.toggleModelEnabled(modelID: "model-a")
        XCTAssertTrue(state.isDirty)
        XCTAssertEqual(state.originalSnapshot?.disabledModelIDs, ["model-b", "model-a"])
        XCTAssertEqual(state.externalSyncAction(for: [initial]), .none)

        // Toggling back restores clean state regardless of disabledModelIDs array order.
        state.toggleModelEnabled(modelID: "model-a")
        XCTAssertFalse(state.isDirty)

        // 2. Adding / removing custom models and toggling all only mutate draft until Save/Revert.
        state.newCustomModelID = "  deepseek-r1  "
        XCTAssertTrue(state.hasPendingInlineInputs)
        XCTAssertEqual(state.externalSyncAction(for: [initial]), .none)
        state.addCustomModelID()
        XCTAssertEqual(state.newCustomModelID, "")
        XCTAssertEqual(state.draft?.customModelIDs, ["gpt-5-custom", "deepseek-r1"])
        XCTAssertEqual(state.originalSnapshot?.customModelIDs, ["gpt-5-custom"])
        XCTAssertTrue(state.isDirty)

        state.setAllModelsEnabled(false, allIDs: ["gpt-5-custom", "deepseek-r1", "gpt-4o"])
        XCTAssertEqual(Set(state.draft?.disabledModelIDs ?? []), ["gpt-5-custom", "deepseek-r1", "gpt-4o"])
        XCTAssertTrue(state.isDirty)

        XCTAssertTrue(state.revert())
        XCTAssertFalse(state.isDirty)
        XCTAssertEqual(state.draft, initial)

        // 3. Inline alias editing marks dirty before Apply, can be canceled, or commits on Save.
        state.beginEditingAlias(for: "gpt-4o", currentAlias: "4o")
        XCTAssertTrue(state.hasPendingInlineInputs)
        XCTAssertFalse(state.isDirty)
        state.editingAliasText = "GPT-4o Fast"
        XCTAssertTrue(state.isDirty)

        state.cancelEditingAlias()
        XCTAssertNil(state.editingAliasModelID)
        XCTAssertFalse(state.isDirty)

        state.beginEditingAlias(for: "gpt-4o", currentAlias: "4o")
        state.editingAliasText = "GPT-4o Pro"
        let prepared = try state.validateAndPrepareForSave().get()
        XCTAssertEqual(prepared.modelDisplayNames["gpt-4o"], "GPT-4o Pro")
        state.load(from: prepared)
        XCTAssertFalse(state.isDirty)
        XCTAssertNil(state.editingAliasModelID)

        // 4. External sync ignores identical snapshots and respects dirty/inline inputs, reloading only real external changes.
        var externallyUpdated = prepared
        externallyUpdated.label = "OpenAI Updated"
        state.newCustomModelID = "in-progress-model"
        XCTAssertEqual(state.externalSyncAction(for: [externallyUpdated]), .none)
        state.newCustomModelID = ""
        XCTAssertEqual(state.externalSyncAction(for: [prepared]), .none)
        XCTAssertEqual(state.externalSyncAction(for: [externallyUpdated]), .reload(externallyUpdated))

        // 5. Removing selected instance selects next available or clears when empty.
        let fallback = ProviderInstanceConfig(id: "claude-default", kind: .claude, label: "Claude")
        XCTAssertEqual(state.externalSyncAction(for: [fallback]), .select(fallback))
        XCTAssertEqual(state.externalSyncAction(for: []), .clear)
    }

    func testProviderSettingsDraftStateModelSearchAndScopedSelection() {
        XCTAssertTrue(ProviderSettingsDraftState.matchesModelSearch(query: "   ", id: "gpt-5", name: "GPT-5", alias: nil))
        XCTAssertTrue(ProviderSettingsDraftState.matchesModelSearch(query: "claude sonnet", id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", alias: nil))
        XCTAssertTrue(ProviderSettingsDraftState.matchesModelSearch(query: "fast", id: "gpt-4o", name: "GPT-4o", alias: "Fast Daily"))
        XCTAssertFalse(ProviderSettingsDraftState.matchesModelSearch(query: "opus", id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", alias: "Sonnet"))

        let initial = ProviderInstanceConfig(
            id: "openai-custom",
            kind: .openAIAPI,
            label: "OpenAI",
            disabledModelIDs: ["gpt-4o", "o3-mini"]
        )
        var state = ProviderSettingsDraftState()
        state.load(from: initial)

        // Enabling filtered matches leaves unmatched disabled models disabled.
        state.setModelsEnabled(true, modelIDs: ["gpt-4o", "gpt-5"])
        XCTAssertEqual(Set(state.draft?.disabledModelIDs ?? []), ["o3-mini"])

        // Disabling filtered matches adds them without clearing existing disabled models.
        state.setModelsEnabled(false, modelIDs: ["gpt-5"])
        XCTAssertEqual(Set(state.draft?.disabledModelIDs ?? []), ["o3-mini", "gpt-5"])
    }

    @MainActor
    func testSidebarOwningProjectPrefersWorktreePathAcrossSiblingWorktrees() throws {
        let mainDir = try makeTempDir("owning-main")
        let wt1Dir = try makeTempDir("owning-wt1")
        let wt2Dir = try makeTempDir("owning-wt2")
        let nestedDir = mainDir.appendingPathComponent("packages/subrepo", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let mainProj = Project(url: mainDir)
        let wt1Proj = Project(url: wt1Dir)
        wt1Proj.worktreeOf = mainProj.id
        wt1Proj.isDerived = true
        let wt2Proj = Project(url: wt2Dir)
        wt2Proj.worktreeOf = mainProj.id
        wt2Proj.isDerived = true
        let nestedProj = Project(url: nestedDir)

        let projects = [mainProj, wt1Proj, wt2Proj, nestedProj]
        let (byID, byPath) = SidebarView.projectLookup(for: projects)

        // Thread started from sibling worktree wt1 whose worktreePath moved to wt2 must belong to wt2.
        let siblingThread = AgentThreadRecord(
            title: "Sibling Worktree Thread",
            projectID: wt1Proj.id,
            repoRootPath: mainDir.path,
            worktreePath: wt2Dir.path
        )
        XCTAssertEqual(SidebarView.owningProject(for: siblingThread, byID: byID, byPath: byPath)?.id, wt2Proj.id)

        let siblingDraft = AgentDraftThread(
            id: UUID(),
            projectID: wt1Proj.id,
            repoRootPath: mainDir.path,
            worktreePath: wt2Dir.path,
            createNewWorktree: false,
            draftText: "draft",
            pendingAttachments: [],
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        XCTAssertEqual(
            SidebarView.owningDraftProject(for: siblingDraft, projects: projects, byID: byID, byPath: byPath)?.id,
            wt2Proj.id
        )

        // Nested subrepo inside mainDir should still resolve to nestedProj when projectID points to it.
        let nestedThread = AgentThreadRecord(
            title: "Nested Repo Thread",
            projectID: nestedProj.id,
            repoRootPath: mainDir.path,
            worktreePath: mainDir.path
        )
        XCTAssertEqual(SidebarView.owningProject(for: nestedThread, byID: byID, byPath: byPath)?.id, nestedProj.id)
    }

    @MainActor
    func testProvisionRandomWorktreeAndRenamePreservesActiveSessionAndMovesThreadToNewWorktree() async throws {
        let mainDir = try makeTempDir("wt-send-main")
        _ = try await Git.run(["init", "-b", "main"], in: mainDir)
        _ = try await Git.run(["config", "user.name", "Test User"], in: mainDir)
        _ = try await Git.run(["config", "user.email", "test@example.com"], in: mainDir)
        try "hello\n".write(to: mainDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await Git.run(["add", "README.md"], in: mainDir)
        _ = try await Git.run(["commit", "-m", "initial commit"], in: mainDir)

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevCollapsed = store.collapsedProjects
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevSettingsVisible = store.settings.agentPaneVisible
        let prevOpenedPaths = store.settings.openedAgentWorktreePaths
        let prevThreads = store.agentWorkspace.threads
        let prevDrafts = store.agentWorkspace.draftThreads
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        let prevActiveDraftID = store.agentWorkspace.activeDraftID
        let prevPendingDraft = store.agentWorkspace.pendingDraft
        let prevClosed = store.agentWorkspace.hasClosedActiveSession
        let prevDraftText = store.agentWorkspace.draftText
        let prevWorktreeStates = store.worktreeStates
        let prevIntegratedVisible = store.integratedAgentVisibleByWorktree
        let prevSurface = store.lastFocusedContentSurface
        let prevPeek = store.preForeignAgentSnapshot
        let prevCoordinator = store.agentServices

        let mainProject = Project(url: mainDir)
        mainProject.hasLoaded = true
        mainProject.status.branch = "main"

        var createdWorktreePathsToClean: [String] = []
        let coordinator = AgentServicesCoordinator(settings: store.settings)
        defer {
            for wtPath in createdWorktreePathsToClean {
                try? FileManager.default.removeItem(atPath: wtPath)
            }
            mainProject.stopWatching()
            for proj in store.projects where proj.url.standardizedFileURL.path != mainDir.standardizedFileURL.path
                && !prevProjects.contains(where: { $0.id == proj.id }) {
                proj.stopWatching()
            }
            store.worktreeStates = prevWorktreeStates
            store.integratedAgentVisibleByWorktree = prevIntegratedVisible
            store.preForeignAgentSnapshot = prevPeek
            store.projects = prevProjects
            store.collapsedProjects = prevCollapsed
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = prevSelectedID
            store.suppressAgentSwitchReconcile = false
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayoutMode
            store.agentWorkspace.layoutMode = prevLayoutMode
            store.settings.agentPaneVisible = prevSettingsVisible
            store.settings.openedAgentWorktreePaths = prevOpenedPaths
            store.settings.save()
            store.agentWorkspace.threads = prevThreads
            store.agentWorkspace.draftThreads = prevDrafts
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
            store.agentWorkspace.activeDraftID = prevActiveDraftID
            store.agentWorkspace.pendingDraft = prevPendingDraft
            store.agentWorkspace.hasClosedActiveSession = prevClosed
            store.agentWorkspace.draftText = prevDraftText
            store.lastFocusedContentSurface = prevSurface
            store.agentServices = prevCoordinator
        }

        store.agentServices = coordinator
        store.worktreeStates = [:]
        store.integratedAgentVisibleByWorktree = [:]
        store.preForeignAgentSnapshot = nil
        store.projects = [mainProject]
        store.collapsedProjects = []
        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.suppressAgentSwitchReconcile = true
        store.selectedProjectID = mainProject.id
        store.suppressAgentSwitchReconcile = false
        store.agentPaneVisible = true
        store.lastFocusedContentSurface = .agent
        store.agentWorkspace.threads = []
        store.agentWorkspace.draftThreads = []

        // 1. Begin a new draft with `createNewWorktree: true`, type a message, and consume on Send.
        store.agentWorkspace.beginNewDraft(
            projectID: mainProject.id,
            repoRootPath: mainDir.path,
            worktreePath: mainDir.path,
            createNewWorktree: true,
            baseBranch: "main",
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            personaID: nil
        )
        let threadID = try XCTUnwrap(store.agentWorkspace.activeDraftID)
        store.agentWorkspace.draftText = "fix login timeout"
        store.agentWorkspace.syncActiveDraftContent()
        let consumed = try XCTUnwrap(store.agentWorkspace.consumeDraftForSend(id: threadID))
        XCTAssertTrue(consumed.createNewWorktree)

        let optimisticTurn = AgentTurnRecord(
            userMessage: "fix login timeout",
            fullPrompt: "fix login timeout",
            interactionMode: .default,
            runtimeMode: .fullAccess,
            modelSelection: ModelSelection(provider: .agy),
            status: .running
        )
        let placeholder = AgentThreadRecord(
            id: threadID,
            title: "fix login timeout",
            origin: .chat,
            projectID: mainProject.id,
            repoRootPath: mainDir.path,
            worktreePath: mainDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            turns: [optimisticTurn],
            isRunning: true,
            latestTurnStatus: .running
        )
        store.agentWorkspace.threads = [placeholder]
        store.agentWorkspace.selectedThreadID = threadID

        // 2. Provision the random worktree while the user is viewing the optimistic thread.
        let provisioned = await store.provisionRandomWorktree(
            from: mainProject,
            fallbackRepoPath: mainDir.path,
            fallbackSourcePath: mainDir.path,
            baseRef: "main",
            transitioningThreadID: threadID,
            selectInMainWindow: true
        )
        let provisionedResult = try XCTUnwrap(provisioned)
        createdWorktreePathsToClean.append(provisionedResult.worktreePath)
        let createdProject = try XCTUnwrap(provisionedResult.project)

        XCTAssertEqual(createdProject.worktreeOf, mainProject.id)
        XCTAssertEqual(store.selectedProjectID, createdProject.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.lastFocusedContentSurface, .agent)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, threadID)
        XCTAssertFalse(store.agentWorkspace.hasClosedActiveSession)
        XCTAssertNotEqual(store.worktreeStates[mainProject.id]?.selectedAgentThreadID, threadID)

        let activeByProjectAfterProvision = SidebarView.activeThreadSummariesByProjectID(
            projects: store.projects,
            threads: store.agentWorkspace.sidebarActiveThreads
        )
        XCTAssertEqual(activeByProjectAfterProvision[createdProject.id]?.map(\.id), [threadID])
        XCTAssertNil(activeByProjectAfterProvision[mainProject.id])

        // 3. Persist the thread in orchestration and simulate semantic worktree rename/move.
        let persisted = try await coordinator.orchestration.execute(.createThread(
            id: threadID,
            title: "Fix login timeout",
            origin: .chat,
            projectID: createdProject.id,
            repoRootPath: mainDir.path,
            worktreePath: provisionedResult.worktreePath,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let persistedThread = try XCTUnwrap(persisted)
        store.upsertThreadInViewModel(persistedThread)
        let oldBranch = try XCTUnwrap(await Worktree.currentBranch(in: URL(fileURLWithPath: provisionedResult.worktreePath, isDirectory: true)))
        let renamed = await store.renamePlaceholderWorktreeAndBranch(
            thread: persistedThread,
            oldBranch: oldBranch,
            oldURL: URL(fileURLWithPath: provisionedResult.worktreePath, isDirectory: true),
            mainURL: mainDir,
            slug: "fix-login-timeout",
            moveDirectory: true,
            coordinator: coordinator
        )
        let renamedThread = try XCTUnwrap(renamed)
        if let renamedPath = renamedThread.worktreePath {
            createdWorktreePathsToClean.append(renamedPath)
        }

        XCTAssertNotEqual(
            AppStore.canonicalWorktreeKey(for: renamedThread.worktreePath ?? ""),
            AppStore.canonicalWorktreeKey(for: provisionedResult.worktreePath)
        )
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.lastFocusedContentSurface, .agent)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, threadID)
        XCTAssertFalse(store.agentWorkspace.hasClosedActiveSession)

        let renamedProject = try XCTUnwrap(store.currentProject)
        XCTAssertEqual(
            AppStore.canonicalWorktreeKey(for: renamedProject.url.path),
            AppStore.canonicalWorktreeKey(for: renamedThread.worktreePath ?? "")
        )
        let activeByProjectAfterRename = SidebarView.activeThreadSummariesByProjectID(
            projects: store.projects,
            threads: store.agentWorkspace.sidebarActiveThreads
        )
        XCTAssertEqual(activeByProjectAfterRename[renamedProject.id]?.map(\.id), [threadID])
        XCTAssertNil(activeByProjectAfterRename[mainProject.id])

        _ = try? await coordinator.orchestration.execute(.deleteThread(threadID: threadID))
    }

    func testCodeBuddyModelCreditMultiplierAndPromotionsParsing() async throws {
        let sessionResult: JSONValue = .object([
            "models": .object([
                "availableModels": .array([
                    .object([
                        "modelId": .string("hy4std"),
                        "name": .string("Hy4"),
                        "description": .string("x0.29 credits"),
                        "_meta": .object([
                            "credits": .string("x0.29 credits"),
                            "maxInputTokens": .int(960000),
                        ]),
                    ]),
                    .object([
                        "modelId": .string("hy4flash-free"),
                        "name": .string("Hy4 flash"),
                        "description": .string("x0.00 credits"),
                        "_meta": .object([
                            "credits": .string("x0.00 credits"),
                        ]),
                    ]),
                ]),
            ]),
        ])

        let descriptors = AntigravityDriver.parseModelDescriptors(from: sessionResult)
        XCTAssertEqual(descriptors.count, 2)
        XCTAssertEqual(descriptors[0].creditMultiplier, 0.29)
        XCTAssertEqual(descriptors[0].formattedCreditMultiplier, "0.29x")
        XCTAssertEqual(descriptors[1].creditMultiplier, 0)
        XCTAssertEqual(descriptors[1].formattedCreditMultiplier, "0x")

        let promoPayload: JSONValue = .object([
            "code": .int(0),
            "data": .object([
                "modelPromotions": .array([
                    .object([
                        "id": .string("night-discount"),
                        "enabled": .bool(true),
                        "priority": .int(200),
                        "modelIds": .array([.string("deepseek-v4.1-flash")]),
                        "badge": .object([
                            "label": .string("夜间折扣"),
                            "labelEn": .string("Night Discount"),
                        ]),
                        "schedule": .object([
                            "timezone": .string("Asia/Shanghai"),
                            "daily": .object([
                                "start": .string("23:00"),
                                "end": .string("07:50"),
                            ]),
                        ]),
                    ]),
                ]),
                "modelTiers": .array([
                    .object([
                        "id": .string("exclusive-free"),
                        "priority": .int(100),
                        "modelIds": .array([.string("step-5-preview")]),
                        "badge": .object([
                            "label": .string("ExclusiveFree"),
                            "labelEn": .string("ExclusiveFree"),
                        ]),
                    ]),
                ]),
            ]),
        ])

        let promos = CodeBuddyAccountService.parsePromotions(from: promoPayload)
        XCTAssertEqual(promos.count, 2)

        var shanghaiCal = Calendar(identifier: .gregorian)
        shanghaiCal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let nightDate = shanghaiCal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 23, minute: 30))!
        let dayDate = shanghaiCal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 14, minute: 0))!

        XCTAssertEqual(
            CodeBuddyAccountService.activePromotionLabel(for: "deepseek-v4.1-flash", in: promos, at: nightDate, preferChinese: true),
            "夜间折扣"
        )
        XCTAssertNil(
            CodeBuddyAccountService.activePromotionLabel(for: "deepseek-v4.1-flash", in: promos, at: dayDate, preferChinese: true)
        )
        XCTAssertEqual(
            CodeBuddyAccountService.activePromotionLabel(for: "step-5-preview", in: promos, at: dayDate, preferChinese: true),
            "ExclusiveFree"
        )
    }

    func testCodeBuddyCreditsParsingAndPrivateStorage() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let personalRoot: JSONValue = .object([
            "code": .int(0),
            "data": .object([
                "Response": .object([
                    "Data": .object([
                        "Accounts": .array([
                            .object([
                                "PackageName": .string("月度套餐"),
                                "CapacityType": .int(4),
                                "CycleCapacitySizePrecise": .string("1000"),
                                "CycleCapacityRemainPrecise": .string("456.78"),
                                "CycleEndTime": .string("2027-02-01T00:00:00Z"),
                            ]),
                            .object([
                                "PackageName": .string("赠送积分"),
                                "CapacityType": .int(1),
                                "CapacitySizePrecise": .string("200"),
                                "CapacityRemainPrecise": .string("50.22"),
                                "ExpiredTime": .string("2027-01-16T00:00:00Z"),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let personalSummary = CodeBuddyAccountService.parsePersonalCredits(from: personalRoot, now: now)
        XCTAssertFalse(personalSummary.isEnterprise)
        XCTAssertEqual(personalSummary.total, 507.0, accuracy: 0.001)
        XCTAssertEqual(personalSummary.packages.count, 2)

        let enterpriseRoot: JSONValue = .object([
            "code": .int(0),
            "data": .object([
                "limitNum": .int(5000),
                "credit": .double(1234.5),
                "cycleResetTime": .string("2027-02-01 00:00:00"),
            ]),
        ])
        let enterpriseSummary = try XCTUnwrap(CodeBuddyAccountService.parseEnterpriseCredits(from: enterpriseRoot, now: now))
        XCTAssertTrue(enterpriseSummary.isEnterprise)
        XCTAssertEqual(enterpriseSummary.total, 3765.5, accuracy: 0.001)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("codebuddy-oauth-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let storeURL = tmpDir.appendingPathComponent("codebuddy-oauth.json")
        let service = CodeBuddyAccountService(storeURL: storeURL)
        let cred = CodeBuddyOAuthCredential(
            accessToken: "tok",
            refreshToken: "ref",
            expiresAtMs: 0,
            refreshExpiresAtMs: nil,
            domain: "codebuddy.cn",
            uid: "u1",
            nickname: "Tester",
            uin: nil,
            enterpriseId: nil,
            updatedAt: now
        )
        try await service.saveCredential(cred, for: "cb-test")
        let loaded = await service.credential(for: "cb-test")
        XCTAssertEqual(loaded, cred)
        let attrs = try FileManager.default.attributesOfItem(atPath: storeURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posix, 0o600)
    }
}
