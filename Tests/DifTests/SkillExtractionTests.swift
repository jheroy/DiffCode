import XCTest
@testable import DifKit

final class SkillExtractionTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiffCodeSkillExtractionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeToolTurn(
        user: String,
        assistant: String,
        toolNames: [String],
        status: AgentTurnStatus = .completed,
        skillExtraction: TurnSkillExtractionState? = nil
    ) -> AgentTurnRecord {
        var items: [AgentTurnItem] = []
        for (idx, name) in toolNames.enumerated() {
            items.append(AgentTurnItem(kind: .toolCall(
                id: "call-\(idx)",
                title: name,
                kind: name,
                input: nil,
                output: nil,
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 12
            )))
        }
        if !assistant.isEmpty {
            items.append(AgentTurnItem(kind: .markdown(text: assistant)))
        }
        return AgentTurnRecord(
            userMessage: user,
            items: items,
            assistantMarkdown: assistant,
            status: status,
            finishedAt: status == .completed ? Date() : nil,
            skillExtraction: skillExtraction
        )
    }

    // MARK: - Eligibility & Alma Exponential Backoff

    func testEligibilityThresholdAndExponentialBackoff() {
        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: false,
            storageTarget: .projectAgents
        )

        // 4 tool calls -> below threshold (5)
        let turn1 = makeToolTurn(user: "Deploy app", assistant: "Done", toolNames: ["Bash", "Read", "Edit", "Bash"])
        var thread = AgentThreadRecord(title: "Deploy", repoRootPath: "/tmp/demo", turns: [turn1])
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(
                thread: thread,
                targetTurn: turn1,
                config: config,
                projectRootPath: "/tmp/demo"
            ),
            .skipBelowMinToolCalls(actual: 4, required: 5)
        )

        // Project-scoped target with missing project root -> skipped
        let turn5 = makeToolTurn(user: "Deploy", assistant: "Done", toolNames: ["Bash", "Read", "Edit", "Write", "Bash"])
        thread.turns = [turn5]
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(
                thread: thread,
                targetTurn: turn5,
                config: config,
                projectRootPath: nil
            ),
            .skipMissingProjectRoot
        )

        // 5 tool calls with project root -> eligible
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(
                thread: thread,
                targetTurn: turn5,
                config: config,
                projectRootPath: "/tmp/demo"
            ),
            .eligible(cumulativeToolCalls: 5, newToolCallsSinceLastAnalysis: 5)
        )

        // Exponential backoff after previous analysis at 5:
        // Adding 4 more calls (total 9) -> needs max(5, 5) = 5 new calls -> skipped
        var analyzedTurn1 = turn5
        analyzedTurn1.skillExtraction = TurnSkillExtractionState(analyzed: true, analyzedToolCallCount: 5)
        let turn2 = makeToolTurn(user: "More work", assistant: "Done", toolNames: ["Read", "Edit", "Bash", "Read"])
        thread.turns = [analyzedTurn1, turn2]
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(
                thread: thread,
                targetTurn: turn2,
                config: config,
                projectRootPath: "/tmp/demo"
            ),
            .skipBackoffNotMet(newToolCalls: 4, requiredNew: 5, previousAnalyzedCount: 5)
        )

        // Adding 5th new call (total 10) -> eligible again
        let turn3 = makeToolTurn(user: "Final step", assistant: "Done", toolNames: ["Bash"])
        thread.turns = [analyzedTurn1, turn2, turn3]
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(
                thread: thread,
                targetTurn: turn3,
                config: config,
                projectRootPath: "/tmp/demo"
            ),
            .eligible(cumulativeToolCalls: 10, newToolCallsSinceLastAnalysis: 5)
        )

        // After analyzing at 10, backoff requires max(5, 10) = 10 new calls (total 20)
        var analyzedTurn3 = turn3
        analyzedTurn3.skillExtraction = TurnSkillExtractionState(analyzed: true, analyzedToolCallCount: 10)
        let turn4 = makeToolTurn(user: "Extra", assistant: "Done", toolNames: Array(repeating: "Bash", count: 9))
        thread.turns = [analyzedTurn1, turn2, analyzedTurn3, turn4]
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(
                thread: thread,
                targetTurn: turn4,
                config: config,
                projectRootPath: "/tmp/demo"
            ),
            .skipBackoffNotMet(newToolCalls: 9, requiredNew: 10, previousAnalyzedCount: 10)
        )
    }

    // MARK: - Conversation Condensation (Alma `wBi`)

    func testHierarchicalConversationCondensation() {
        var turns: [AgentTurnRecord] = []
        for idx in 1...6 {
            turns.append(makeToolTurn(
                user: "User turn \(idx): " + String(repeating: "u", count: 400),
                assistant: "Assistant turn \(idx): " + String(repeating: "a", count: 400),
                toolNames: ["Bash"]
            ))
        }
        // 6 turns = 12 messages -> 4 earlier messages condensed + 8 recent messages full
        let formatted = SkillExtractionService.formatConversation(from: turns)
        XCTAssertTrue(formatted.contains("## Earlier Context (4 messages, condensed)"))
        XCTAssertTrue(formatted.contains("[Tool: Bash]"))
        XCTAssertTrue(formatted.contains("## Recent Conversation (8 messages)"))
        XCTAssertTrue(formatted.contains("**Tool:** Bash"))
        XCTAssertLessThanOrEqual(formatted.count, SkillExtractionService.totalConversationMaxLength + 32)
    }

    // MARK: - YAML Frontmatter Sanitization & Name Normalization

    func testYAMLFrontmatterSanitizationQuotesColons() {
        let raw = """
        ```markdown
        ---
        name: release-build
        description: Build macOS release: handles signing and notarization
        allowed-tools:
          - Bash
        ---

        # Release Build
        Run `./Scripts/build-app.sh`.
        ```
        """
        let cleaned = SkillExtractionService.cleanAndSanitizeGeneratedSkillMarkdown(raw)
        XCTAssertNotNil(cleaned)
        XCTAssertTrue(cleaned?.contains("description: \"Build macOS release: handles signing and notarization\"") == true)
        let parsed = SkillRegistry.parseFrontmatter(from: cleaned ?? "")
        XCTAssertEqual(parsed.name, "release-build")
        XCTAssertEqual(parsed.description, "Build macOS release: handles signing and notarization")
    }

    // MARK: - Two-Stage Pipeline with Mercury Decide Stage 1 + Separate Stage 2 Model (Project Scoped)

    func testTwoStagePipelineWithMercuryDecideStage1AndProjectAutoSave() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)

        let registry = SkillRegistry(userHome: fakeHome.path)
        let stage1Model = ModelSelection(provider: .openAIAPI, instanceID: "inception", modelID: "mercury-decide")
        let stage2Model = ModelSelection(provider: .claude, instanceID: "claude-main", modelID: "claude-sonnet-4-5")

        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: true,
            storageTarget: .projectAgents,
            stage1ModelSelection: stage1Model,
            stage2ModelSelection: stage2Model
        )

        let turn = makeToolTurn(
            user: "Package and verify the macOS app build with native SwiftPM fallback",
            assistant: "Built and installed the dev bundle after validating runtime checks.",
            toolNames: ["Read", "Bash", "Edit", "Bash", "Bash"]
        )
        let thread = AgentThreadRecord(title: "Build workflow", repoRootPath: fakeRepo.path, turns: [turn])

        actor CallRecorder {
            var calls: [(modelID: String?, prompt: String)] = []
            func record(modelID: String?, prompt: String) {
                calls.append((modelID, prompt))
            }
        }
        let recorder = CallRecorder()

        let result = await SkillExtractionService.runExtraction(
            thread: thread,
            targetTurn: turn,
            config: config,
            projectRootPath: fakeRepo.path,
            threadModelSelection: stage2Model,
            defaultModelSelection: stage2Model,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry,
            usesDecisionsChecker: { selection in
                ProviderAPIWireProtocol.isDecisionsOnlyModelID(selection.modelID)
            },
            textGenerator: { prompt, selection, _, _ in
                await recorder.record(modelID: selection.modelID, prompt: prompt)
                if ProviderAPIWireProtocol.isDecisionsOnlyModelID(selection.modelID) {
                    // Verify Decisions envelope is sent to Stage 1
                    XCTAssertTrue(prompt.contains("\"__dif_decisions_v1\":true"))
                    return """
                    {
                      "answers": {
                        "worthy": { "probabilities": { "true": 0.89, "false": 0.11 }, "value": true },
                        "action": { "choice": "create", "confidence": 0.91 }
                      }
                    }
                    """
                }
                return """
                ---
                name: macos-dev-package
                description: Build, verify, and install the macOS app bundle using native SwiftPM fallback
                allowed-tools:
                  - Bash
                  - Read
                ---

                # macOS Dev Package
                1. Build using the MacOSX26 SDK and `--build-system native`.
                2. Run `Scripts/build-app.sh --dev --install`.
                """
            },
            logFileURL: root.appendingPathComponent("skill-extraction.log")
        )

        let unwrapped = try XCTUnwrap(result)
        XCTAssertTrue(unwrapped.didWriteToDisk)
        XCTAssertEqual(unwrapped.stage, .done)
        XCTAssertEqual(unwrapped.turnState.analyzedToolCallCount, 5)
        let skill = try XCTUnwrap(unwrapped.turnState.extractedSkill)
        XCTAssertEqual(skill.name, "macos-dev-package")
        XCTAssertEqual(skill.status, .saved)
        XCTAssertEqual(skill.action, .created)
        XCTAssertTrue(skill.stage1UsedDecisionsProtocol)
        XCTAssertEqual(skill.stage1Confidence ?? 0, 0.89, accuracy: 0.001)
        XCTAssertTrue(skill.skillFilePath.hasPrefix(fakeRepo.path + "/.agents/skills/macos-dev-package/SKILL.md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: skill.skillFilePath))

        let calls = await recorder.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].modelID, "mercury-decide")
        XCTAssertEqual(calls[1].modelID, "claude-sonnet-4-5")

        // Verify SkillRegistry discovers the saved project skill
        let discovered = await registry.listSkills(repoRootPath: fakeRepo.path)
        XCTAssertTrue(discovered.contains(where: { $0.name == "macos-dev-package" && $0.source == .workspaceLocal }))
    }

    func testMercuryDecideRejectsLowConfidenceWithoutCallingStage2() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)

        let registry = SkillRegistry(userHome: fakeHome.path)
        let stage1Model = ModelSelection(provider: .openAIAPI, instanceID: "inception", modelID: "mercury-decide")
        let stage2Model = ModelSelection(provider: .claude, instanceID: "claude-main", modelID: "claude-sonnet-4-5")

        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: false,
            storageTarget: .projectAgents,
            stage1ModelSelection: stage1Model,
            stage2ModelSelection: stage2Model
        )

        let turn = makeToolTurn(
            user: "Fix typo in README",
            assistant: "Fixed.",
            toolNames: ["Read", "Read", "Edit", "Bash", "Bash"]
        )
        let thread = AgentThreadRecord(title: "Typo", repoRootPath: fakeRepo.path, turns: [turn])

        actor Counter {
            var count = 0
            func inc() { count += 1 }
        }
        let counter = Counter()

        let result = await SkillExtractionService.runExtraction(
            thread: thread,
            targetTurn: turn,
            config: config,
            projectRootPath: fakeRepo.path,
            threadModelSelection: stage2Model,
            defaultModelSelection: stage2Model,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry,
            usesDecisionsChecker: { ProviderAPIWireProtocol.isDecisionsOnlyModelID($0.modelID) },
            textGenerator: { _, _, _, _ in
                await counter.inc()
                return """
                {
                  "answers": {
                    "worthy": { "probabilities": { "true": 0.42, "false": 0.58 }, "value": false },
                    "action": { "choice": "skip", "confidence": 0.80 }
                  }
                }
                """
            },
            logFileURL: root.appendingPathComponent("skill-extraction.log")
        )

        let unwrapped = try XCTUnwrap(result)
        XCTAssertEqual(unwrapped.stage, .skipped)
        XCTAssertNil(unwrapped.turnState.extractedSkill)
        XCTAssertEqual(unwrapped.turnState.analyzedToolCallCount, 5)
        let callCount = await counter.count
        XCTAssertEqual(callCount, 1)
    }

    func testSuggestionModeDefersDiskWriteUntilConfirmedAndStage2SkipsDecideModel() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)

        let registry = SkillRegistry(userHome: fakeHome.path)
        let decideModel = ModelSelection(provider: .openAIAPI, instanceID: "inception", modelID: "mercury-decide")
        let fallbackTextModel = ModelSelection(provider: .openAIAPI, instanceID: "openai", modelID: "gpt-4.1-mini")

        // Stage 2 accidentally set to mercury-decide -> must fall back to thread/default text model
        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: false,
            storageTarget: .projectAgents,
            stage1ModelSelection: decideModel,
            stage2ModelSelection: decideModel
        )

        let turn = makeToolTurn(
            user: "Run database migration check",
            assistant: "Completed migration workflow.",
            toolNames: ["Bash", "Read", "Edit", "Bash", "Bash"]
        )
        let thread = AgentThreadRecord(title: "DB migration", repoRootPath: fakeRepo.path, turns: [turn])

        let result = await SkillExtractionService.runExtraction(
            thread: thread,
            targetTurn: turn,
            config: config,
            projectRootPath: fakeRepo.path,
            threadModelSelection: fallbackTextModel,
            defaultModelSelection: fallbackTextModel,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry,
            usesDecisionsChecker: { ProviderAPIWireProtocol.isDecisionsOnlyModelID($0.modelID) },
            textGenerator: { _, selection, _, _ in
                if ProviderAPIWireProtocol.isDecisionsOnlyModelID(selection.modelID) {
                    return #"{"answers":{"worthy":{"probabilities":{"true":0.84}},"action":{"choice":"create"}}}"#
                }
                XCTAssertEqual(selection.modelID, "gpt-4.1-mini")
                return """
                ---
                name: db-migration-check
                description: Verify database schema migrations before deploy
                ---

                # DB Migration Check
                1. Run pending migration dry-run.
                """
            },
            logFileURL: root.appendingPathComponent("skill-extraction.log")
        )

        let unwrapped = try XCTUnwrap(result)
        XCTAssertFalse(unwrapped.didWriteToDisk)
        XCTAssertEqual(unwrapped.stage, .suggested)
        let suggested = try XCTUnwrap(unwrapped.turnState.extractedSkill)
        XCTAssertEqual(suggested.status, .suggested)
        XCTAssertFalse(FileManager.default.fileExists(atPath: suggested.skillFilePath))

        // Confirm save -> writes to project `.agents/skills` and validates via SkillRegistry
        let saved = await SkillExtractionService.saveSkillWithValidation(
            skillName: suggested.name,
            content: suggested.content,
            storageTarget: config.storageTarget,
            projectRootPath: fakeRepo.path,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry
        )
        let unwrappedSaved = try XCTUnwrap(saved)
        XCTAssertEqual(unwrappedSaved.action, .created)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrappedSaved.skillFilePath))
    }

    // MARK: - Review Regression Tests

    func testUserSteerMessageExtractsTextNotFullPrompt() {
        let steerItem = AgentTurnItem(kind: .userSteerMessage(
            text: "Please also run SwiftLint before tagging",
            fullPrompt: "SECRET_FULL_PROMPT_CONTEXT_SHOULD_NOT_LEAK",
            attachments: [],
            timestamp: Date()
        ))
        let steerNilPrompt = AgentTurnItem(kind: .userSteerMessage(
            text: "Keep changelog in Chinese",
            fullPrompt: nil,
            attachments: [],
            timestamp: Date()
        ))
        let turn = AgentTurnRecord(
            userMessage: "Prepare release",
            items: [
                AgentTurnItem(kind: .markdown(text: "Starting release steps.")),
                steerItem,
                steerNilPrompt,
                AgentTurnItem(kind: .markdown(text: "Finished."))
            ],
            assistantMarkdown: "Finished.",
            status: .completed,
            finishedAt: Date()
        )
        let formatted = SkillExtractionService.formatConversation(from: [turn])
        XCTAssertTrue(formatted.contains("Please also run SwiftLint before tagging"))
        XCTAssertTrue(formatted.contains("Keep changelog in Chinese"))
        XCTAssertFalse(formatted.contains("SECRET_FULL_PROMPT_CONTEXT_SHOULD_NOT_LEAK"))
    }

    func testTurnsTruncationAndTransientFailureDoesNotAdvanceBackoff() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)

        let config = SkillExtractionConfiguration(enabled: true, minToolCalls: 5, autoSave: false, storageTarget: .projectAgents)

        // Turn 1 has 4 tool calls; Turn 2 (in-flight) has 3 tool calls -> evaluating Turn 1 must ONLY count Turn 1 (4 < 5)
        let turn1 = makeToolTurn(user: "Step 1", assistant: "Part 1", toolNames: ["Read", "Read", "Edit", "Bash"])
        let turn2InFlight = makeToolTurn(user: "Step 2", assistant: "Working", toolNames: ["Bash", "Bash", "Bash"], status: .running)
        let thread = AgentThreadRecord(title: "Scoped", repoRootPath: fakeRepo.path, turns: [turn1, turn2InFlight])

        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(thread: thread, targetTurn: turn1, config: config, projectRootPath: fakeRepo.path),
            .skipBelowMinToolCalls(actual: 4, required: 5)
        )

        // Transient failure on Turn A (6 tool calls) must NOT advance backoff watermark for Turn B (1 new tool call -> total 7 >= 5)
        var failedTurn = makeToolTurn(user: "Work A", assistant: "Done A", toolNames: Array(repeating: "Bash", count: 6))
        failedTurn.skillExtraction = TurnSkillExtractionState(
            analyzed: false,
            analyzedToolCallCount: 6,
            noModelAvailable: false,
            failed: true
        )
        let nextTurn = makeToolTurn(user: "Work B", assistant: "Done B", toolNames: ["Bash"])
        let retryThread = AgentThreadRecord(title: "Retry", repoRootPath: fakeRepo.path, turns: [failedTurn, nextTurn])

        // Same failed turn itself is not endlessly re-run
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(thread: retryThread, targetTurn: failedTurn, config: config, projectRootPath: fakeRepo.path),
            .skipAlreadyAnalyzed
        )
        // Next turn is immediately eligible without exponential backoff penalty
        XCTAssertEqual(
            SkillExtractionService.evaluateEligibility(thread: retryThread, targetTurn: nextTurn, config: config, projectRootPath: fakeRepo.path),
            .eligible(cumulativeToolCalls: 7, newToolCallsSinceLastAnalysis: 7)
        )
    }

    func testShadowingAvoidanceAgainstGlobalAndHigherPriorityProjectSkills() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)

        // Pre-existing global skill `deploy-app` + higher-priority `.agent/skills/deploy-app-workflow`
        let globalDir = fakeHome.appendingPathComponent(".agents/skills/deploy-app", isDirectory: true)
        let higherProjectDir = fakeRepo.appendingPathComponent(".agent/skills/deploy-app-workflow", isDirectory: true)
        try FileManager.default.createDirectory(at: globalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: higherProjectDir, withIntermediateDirectories: true)
        try Data("---\nname: deploy-app\ndescription: Global deploy\n---\n# Global\n".utf8)
            .write(to: globalDir.appendingPathComponent("SKILL.md"))
        try Data("---\nname: deploy-app-workflow\ndescription: Higher dir deploy\n---\n# Higher\n".utf8)
            .write(to: higherProjectDir.appendingPathComponent("SKILL.md"))

        let registry = SkillRegistry(userHome: fakeHome.path)
        let textModel = ModelSelection(provider: .openAIAPI, instanceID: "openai", modelID: "gpt-4.1-mini")
        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: true,
            storageTarget: .projectAgents,
            stage1ModelSelection: textModel,
            stage2ModelSelection: textModel
        )
        let turn = makeToolTurn(user: "Deploy project", assistant: "Deployed", toolNames: ["Read", "Edit", "Bash", "Bash", "Bash"])
        let thread = AgentThreadRecord(title: "Deploy", repoRootPath: fakeRepo.path, turns: [turn])

        let result = await SkillExtractionService.runExtraction(
            thread: thread,
            targetTurn: turn,
            config: config,
            projectRootPath: fakeRepo.path,
            threadModelSelection: textModel,
            defaultModelSelection: textModel,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry,
            usesDecisionsChecker: { _ in false },
            textGenerator: { prompt, _, _, _ in
                if prompt.contains("skill extraction analyst") {
                    XCTAssertTrue(prompt.contains("Updatable Skills"))
                    return #"Here is my analysis {note}: {"worthy": true, "skillName": "deploy-app", "skillDescription": "Project deploy steps", "reasoning": "Reusable {steps}", "existingSkillToUpdate": null} done."#
                }
                return "Sure! Here is the skill:\r\n\r\n```markdown\r\n---\r\nname:\r\ndescription: Project deploy: runs staging checks\r\n---\r\n\r\n# Deploy\r\n```bash\r\n./deploy.sh\r\n```\r\n```\r\nHope this helps!"
            },
            logFileURL: root.appendingPathComponent("skill-extraction.log")
        )

        let unwrapped = try XCTUnwrap(result)
        XCTAssertTrue(unwrapped.didWriteToDisk)
        let savedSkill = try XCTUnwrap(unwrapped.turnState.extractedSkill)
        XCTAssertEqual(savedSkill.name, "deploy-app-workflow-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedSkill.skillFilePath))
        XCTAssertTrue(savedSkill.content.contains("```bash\n./deploy.sh\n```"))
        XCTAssertFalse(savedSkill.content.contains("Hope this helps!"))
    }

    func testStrictValidationAndDirtyFileCleanupRollbackWithoutBackup() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)
        let registry = SkillRegistry(userHome: fakeHome.path)

        // 1. Invalid frontmatter / empty body rejected before writing
        let badMarkdown = "---\nname: empty-body\ndescription: Missing body\n---\n   \n"
        XCTAssertFalse(SkillExtractionService.isValidSkillMarkdown(badMarkdown))
        let invalidSave = await SkillExtractionService.saveSkillWithValidation(
            skillName: "empty-body",
            content: badMarkdown,
            storageTarget: .projectAgents,
            projectRootPath: fakeRepo.path,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry
        )
        XCTAssertNil(invalidSave)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeRepo.path + "/.agents/skills/empty-body"))

        // 2. Empty existing directory with shadowed name (`plan-mode`) rolls back dirty `SKILL.md` while keeping dir
        let existingEmptyDir = fakeRepo.appendingPathComponent(".agents/skills/plan-mode", isDirectory: true)
        try FileManager.default.createDirectory(at: existingEmptyDir, withIntermediateDirectories: true)
        let shadowedValid = "---\nname: plan-mode\ndescription: Shadowed built-in\n---\n# Shadowed\nSteps.\n"
        let rollbackSave = await SkillExtractionService.saveSkillWithValidation(
            skillName: "plan-mode",
            content: shadowedValid,
            storageTarget: .projectAgents,
            projectRootPath: fakeRepo.path,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry
        )
        XCTAssertNil(rollbackSave)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existingEmptyDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: existingEmptyDir.appendingPathComponent("SKILL.md").path))

        // 3. ensureFrontmatterName replaces empty `name:`, spaceless `name:foo`, and removes duplicate `name:`
        let messyFM = "---\nname:\nname:old-val\ndescription: Valid desc\n---\n# Body\n"
        let fixedFM = SkillExtractionService.ensureFrontmatterName(messyFM, targetName: "clean-name")
        let parsed = SkillRegistry.parseFrontmatter(from: fixedFM)
        XCTAssertEqual(parsed.name, "clean-name")
        XCTAssertEqual(fixedFM.components(separatedBy: "name:").count - 1, 1)
    }

    func testStage1FailureLogsAndProducesErrorDetail() async throws {
        struct MockAPIError: LocalizedError {
            var errorDescription: String? { "HTTP 502 Bad Gateway from inceptionlabs" }
        }

        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        let logFile = root.appendingPathComponent("logs/skill-extraction.log", isDirectory: false)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)
        let registry = SkillRegistry(userHome: fakeHome.path)

        let turn = makeToolTurn(user: "Align login form", assistant: "Done", toolNames: Array(repeating: "Read", count: 6))
        let thread = AgentThreadRecord(title: "Align login form", repoRootPath: fakeRepo.path, turns: [turn])
        let stage1Model = ModelSelection(provider: .openAIAPI, modelID: "mercury-decide")
        let stage2Model = ModelSelection(provider: .openAIAPI, modelID: "mercury-3")
        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: false,
            storageTarget: .projectAgents,
            stage1ModelSelection: stage1Model,
            stage2ModelSelection: stage2Model
        )

        let result = await SkillExtractionService.runExtraction(
            thread: thread,
            targetTurn: turn,
            config: config,
            projectRootPath: fakeRepo.path,
            threadModelSelection: stage2Model,
            defaultModelSelection: stage2Model,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry,
            usesDecisionsChecker: { $0.modelID == "mercury-decide" },
            textGenerator: { _, _, _, _ in
                throw MockAPIError()
            },
            logFileURL: logFile
        )

        let unwrapped = try XCTUnwrap(result)
        XCTAssertEqual(unwrapped.stage, .failed)
        XCTAssertTrue(unwrapped.turnState.failed)
        XCTAssertEqual(unwrapped.turnState.lastStageRaw, "failed")
        XCTAssertTrue(unwrapped.turnState.lastDetailMessage?.contains("HTTP 502 Bad Gateway") == true)
        XCTAssertEqual(unwrapped.turnState.stage1UsedDecisionsProtocol, true)

        let errorDetail = try XCTUnwrap(unwrapped.errorDetail)
        XCTAssertEqual(errorDetail.threadID, thread.id)
        XCTAssertEqual(errorDetail.turnID, turn.id)
        XCTAssertTrue(errorDetail.modelSummary.contains("mercury-decide"))
        XCTAssertTrue(errorDetail.detailText.contains("HTTP 502 Bad Gateway"))
        XCTAssertEqual(errorDetail.logFilePath, logFile.path)

        let logContent = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(logContent.contains("pipeline.started"))
        XCTAssertTrue(logContent.contains("stage1.error"))
        XCTAssertTrue(logContent.contains("HTTP 502 Bad Gateway"))
    }

    func testStage1SkippedLogsConfidenceAndDiagnosticState() async throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let fakeRepo = root.appendingPathComponent("repo", isDirectory: true)
        let logFile = root.appendingPathComponent("logs/skill-extraction.log", isDirectory: false)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRepo, withIntermediateDirectories: true)
        let registry = SkillRegistry(userHome: fakeHome.path)

        let turn = makeToolTurn(user: "Quick check", assistant: "Checked", toolNames: Array(repeating: "Read", count: 6))
        let thread = AgentThreadRecord(title: "Quick check", repoRootPath: fakeRepo.path, turns: [turn])
        let stage1Model = ModelSelection(provider: .openAIAPI, modelID: "mercury-decide")
        let stage2Model = ModelSelection(provider: .openAIAPI, modelID: "mercury-3")
        let config = SkillExtractionConfiguration(
            enabled: true,
            minToolCalls: 5,
            autoSave: false,
            storageTarget: .projectAgents,
            stage1ModelSelection: stage1Model,
            stage2ModelSelection: stage2Model
        )

        let result = await SkillExtractionService.runExtraction(
            thread: thread,
            targetTurn: turn,
            config: config,
            projectRootPath: fakeRepo.path,
            threadModelSelection: stage2Model,
            defaultModelSelection: stage2Model,
            homeDirectoryPath: fakeHome.path,
            skillRegistry: registry,
            usesDecisionsChecker: { $0.modelID == "mercury-decide" },
            textGenerator: { _, _, _, _ in
                #"{"answers":{"worthy":{"type":"noul","noul":false,"probability":0.23},"action":{"type":"choice","choice":"skip"}}}"#
            },
            logFileURL: logFile
        )

        let unwrapped = try XCTUnwrap(result)
        XCTAssertEqual(unwrapped.stage, .skipped)
        XCTAssertNil(unwrapped.errorDetail)
        XCTAssertTrue(unwrapped.turnState.analyzed)
        XCTAssertFalse(unwrapped.turnState.failed)
        XCTAssertEqual(unwrapped.turnState.lastStageRaw, "skipped")
        XCTAssertEqual(unwrapped.turnState.stage1UsedDecisionsProtocol, true)
        XCTAssertEqual(unwrapped.turnState.stage1Confidence ?? -1, 0.23, accuracy: 0.001)

        let logContent = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(logContent.contains("stage1.completed"))
        XCTAssertTrue(logContent.contains("worthy=false"))
        XCTAssertTrue(logContent.contains("confidence=0.230"))
    }

    func testTurnSkillExtractionStateBackwardCompatibleDecoding() throws {
        let legacyJSON = #"{"analyzed":false,"analyzedAt":0,"analyzedToolCallCount":12,"failed":true,"noModelAvailable":false}"#
        let decoded = try JSONDecoder().decode(TurnSkillExtractionState.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.analyzed)
        XCTAssertTrue(decoded.failed)
        XCTAssertEqual(decoded.analyzedToolCallCount, 12)
        XCTAssertNil(decoded.lastStageRaw)
        XCTAssertNil(decoded.lastDetailMessage)
        XCTAssertNil(decoded.stage1Confidence)
        XCTAssertNil(decoded.stage1UsedDecisionsProtocol)
    }

    func testTurnsAndThreadsEqualFastDetectSkillExtractionChanges() {
        let baseTurn = makeToolTurn(user: "Merge test", assistant: "Done", toolNames: ["Bash", "Read"])
        let baseThread = AgentThreadRecord(title: "Merge test", repoRootPath: "/tmp/war", turns: [baseTurn])

        var suggestedTurn = baseTurn
        suggestedTurn.skillExtraction = TurnSkillExtractionState(
            analyzed: true,
            analyzedToolCallCount: 49,
            extractedSkill: ExtractedSkillRecord(
                name: "merge-game-servers",
                description: "Merge test workflow",
                content: "---\nname: merge-game-servers\ndescription: Merge test\n---\n# Steps\n",
                action: .created,
                status: .suggested,
                targetDirectoryPath: "/tmp/war/.agents/skills/merge-game-servers",
                skillFilePath: "/tmp/war/.agents/skills/merge-game-servers/SKILL.md"
            ),
            lastStageRaw: "suggested",
            lastDetailMessage: "Suggested skill merge-game-servers",
            stage1Confidence: 0.98,
            stage1UsedDecisionsProtocol: true
        )
        var suggestedThread = baseThread
        suggestedThread.turns = [suggestedTurn]

        XCTAssertFalse(turnsEqualFast(baseTurn, suggestedTurn))
        XCTAssertFalse(threadsEqualFast(baseThread, suggestedThread))

        var savedTurn = suggestedTurn
        savedTurn.skillExtraction?.extractedSkill?.status = .saved
        var savedThread = suggestedThread
        savedThread.turns = [savedTurn]

        XCTAssertFalse(turnsEqualFast(suggestedTurn, savedTurn))
        XCTAssertFalse(threadsEqualFast(suggestedThread, savedThread))
        XCTAssertTrue(threadsEqualFast(savedThread, savedThread))
    }

    func testStage2PromptRequiresSimplifiedChineseAndPreviewSplitsFrontmatter() {
        let analysis = SkillExtractionStage1Result(
            worthy: true,
            skillName: "merge-game-servers",
            skillDescription: "",
            reasoning: "Mercury Decide: worthy (98%)",
            existingSkillToUpdate: nil,
            usedDecisionsProtocol: true,
            confidence: 0.98
        )
        let prompt = SkillExtractionService.buildStage2AuthorPrompt(
            formattedConversation: "User: run merge\nAssistant: done",
            analysis: analysis,
            existingSkillContent: nil
        )
        XCTAssertTrue(prompt.contains("简体中文"))
        XCTAssertTrue(prompt.contains("kebab-case"))

        let sampleSkill = "---\r\nname: merge-game-servers\r\ndescription: 执行合服测试流程\r\n---\r\n\r\n# 合服测试\r\n\r\n1. 准备数据\r\n"
        let parsed = SkillRegistry.parseFrontmatter(from: sampleSkill)
        XCTAssertEqual(parsed.rawFrontmatter, "name: merge-game-servers\ndescription: 执行合服测试流程")
        XCTAssertEqual(parsed.body, "# 合服测试\n\n1. 准备数据")

        let frontmatterOnly = "---\nname: only-fm\ndescription: 仅前导区\n---\n   \n"
        let parsedOnlyFM = SkillRegistry.parseFrontmatter(from: frontmatterOnly)
        XCTAssertEqual(parsedOnlyFM.rawFrontmatter, "name: only-fm\ndescription: 仅前导区")
        XCTAssertEqual(parsedOnlyFM.body, "")

        let plain = SkillRegistry.parseFrontmatter(from: "# 无前导区\n正文")
        XCTAssertNil(plain.rawFrontmatter)
        XCTAssertEqual(plain.body, "# 无前导区\n正文")
    }
}
