import Foundation
import XCTest
@testable import DifKit

final class ThreadForkNativeTests: XCTestCase {
    private var tempRoot: URL!
    private var threadsDir: URL!
    private var checkpointsDir: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-fork-tests-\(UUID().uuidString)", isDirectory: true)
        threadsDir = tempRoot.appendingPathComponent("threads", isDirectory: true)
        checkpointsDir = tempRoot.appendingPathComponent("checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: threadsDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - 1. Boundary Turn Resolution After Provider Switch

    func testForkThreadResolvesProviderModelInstanceAndSessionFromBoundaryTurnAfterSwitch() async throws {
        let codexSourceSession = ForkMockSession(provider: .codex, sessionID: "codex-src-1", turnID: "codex-turn-1")
        let codexForkedSession = ForkMockSession(provider: .codex, sessionID: "codex-fork-1")
        let codexDriver = ForkMockDriver(
            kind: .codex,
            session: codexSourceSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in .session(codexForkedSession) }
        )

        let claudeSourceSession = ForkMockSession(provider: .claude, sessionID: "claude-src-2", assistantMessageID: "claude-asst-2")
        let claudeDriver = ForkMockDriver(
            kind: .claude,
            session: claudeSourceSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { src, resumeAt, _ in
                .deferredResumeFork(sourceSessionID: src, resumeAtMessageID: resumeAt)
            }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .codex: return codexDriver
                case .claude: return claudeDriver
                default: return nil
                }
            }
        )

        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-work", modelID: "gpt-5.4")
        let claudeModel = ModelSelection(provider: .claude, instanceID: "claude-personal", modelID: "claude-sonnet-4-6")

        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Switched Thread",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: codexModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        // Turn 1 on Codex
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "First on Codex", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: source.id)
            return t?.isRunning == false && t?.turns.count == 1
        }

        // Switch mid-thread to Claude and run Turn 2
        _ = try await engine.execute(.setModelSelection(threadID: source.id, modelSelection: claudeModel))
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Second on Claude", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: source.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let refreshedSource = try XCTUnwrap(await engine.thread(id: source.id))
        XCTAssertEqual(refreshedSource.modelSelection, claudeModel)
        XCTAssertEqual(refreshedSource.providerSessionID, "claude-src-2")

        // Fork from Turn 1 (Codex) even though source thread is now on Claude!
        let turn1ID = refreshedSource.turns[0].id
        let forked = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: turn1ID,
            newWorktreePath: nil
        )))

        XCTAssertEqual(forked.modelSelection, codexModel)
        XCTAssertEqual(forked.providerInstanceID, "codex-work")
        XCTAssertEqual(forked.providerSessionID, "codex-fork-1")
        XCTAssertEqual(forked.usedNativeFork, true)
        XCTAssertNil(forked.pendingSessionRebuildReason)
        XCTAssertEqual(codexDriver.forkCalls.count, 1)
        XCTAssertEqual(codexDriver.forkCalls.first?.sourceSessionID, "codex-src-1")
        XCTAssertEqual(codexDriver.forkCalls.first?.boundaryTurnID, "codex-turn-1")
        XCTAssertEqual(claudeDriver.forkCalls.count, 0)
    }

    // MARK: - 2. Boundary & Busy Gating + Portable Fallback

    func testForkThreadGatesNativeForkFromTurnAndBusySourceWithPortableFallback() async throws {
        // Provider supports native fork ONLY from head (not from earlier turn, not while running)
        let agySource = ForkMockSession(provider: .agy, sessionID: "agy-src-1")
        let agyFork = ForkMockSession(provider: .agy, sessionID: "agy-fork-1")
        let agyDriver = ForkMockDriver(
            kind: .agy,
            session: agySource,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: false,
                supportsNativeRollback: false,
                supportsForkWhileRunning: false
            ),
            forkOutcomeProvider: { _, _, _ in .session(agyFork) }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? agyDriver : nil }
        )

        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Boundary Gate",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-neon"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Keep secret ALPHA-42", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Later turn SECRET-LEAK", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: source.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let refreshed = try XCTUnwrap(await engine.thread(id: source.id))
        let turn1ID = refreshed.turns[0].id

        // 1) Earlier-turn fork on supportsNativeForkFromTurn=false MUST NOT call native fork!
        let earlierFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: turn1ID,
            newWorktreePath: nil
        )))
        XCTAssertEqual(agyDriver.forkCalls.count, 0)
        XCTAssertNil(earlierFork.providerSessionID)
        XCTAssertEqual(earlierFork.pendingSessionRebuildReason, "fork")
        XCTAssertEqual(earlierFork.usedNativeFork, false)

        // Sending first turn on portable fork must inject PortableContextHandoff ("fork") and NOT leak Turn 2
        _ = try await engine.execute(.dispatchMessage(threadID: earlierFork.id, text: "Continue from Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: earlierFork.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        let sentPrompt = try XCTUnwrap(await agySource.startedPrompts.last)
        XCTAssertTrue(sentPrompt.contains("# Portable Conversation Context (fork)"))
        XCTAssertTrue(sentPrompt.contains("ALPHA-42"))
        XCTAssertFalse(sentPrompt.contains("SECRET-LEAK"))
        let forkedAfterTurn = try XCTUnwrap(await engine.thread(id: earlierFork.id))
        XCTAssertEqual(forkedAfterTurn.turns.last?.handover?.kind, .sessionRebuilt)
        XCTAssertEqual(forkedAfterTurn.turns.last?.handover?.reason, "fork")

        // 2) Busy gating: while Turn 3 is running, supportsForkWhileRunning=false MUST fall back to portable fork
        agySource.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Running Turn 3", attachments: [], mode: .startImmediately))
        try await waitUntil { await agySource.startedPrompts.contains("Running Turn 3") }

        let busyFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(agyDriver.forkCalls.count, 0)
        XCTAssertNil(busyFork.providerSessionID)
        XCTAssertEqual(busyFork.pendingSessionRebuildReason, "fork")
        XCTAssertEqual(busyFork.usedNativeFork, false)
        XCTAssertEqual(busyFork.turns.last?.status, .cancelled)

        agySource.holdPromptGate = false
        agySource.releaseCurrentPrompt()
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        // 3) Head fork when idle succeeds natively
        let idleHeadFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(agyDriver.forkCalls.count, 1)
        XCTAssertEqual(idleHeadFork.providerSessionID, "agy-fork-1")
        XCTAssertNil(idleHeadFork.pendingSessionRebuildReason)
        XCTAssertEqual(idleHeadFork.usedNativeFork, true)
    }

    // MARK: - 3. Claude Deferred Native Fork Persistence Across Restart & Provider Toggle

    func testClaudeDeferredForkPersistsAcrossRestartAndToggleAndResolvesCleanly() async throws {
        let claudeSourceSession = ForkMockSession(provider: .claude, sessionID: "claude-src-1", assistantMessageID: "asst-msg-1")
        let claudeForkedFirstTurnSession = ForkMockSession(provider: .claude, sessionID: "claude-fork-new-1")
        let claudeDriver = ForkMockDriver(
            kind: .claude,
            session: claudeSourceSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { src, resumeAt, _ in
                .deferredResumeFork(sourceSessionID: src, resumeAtMessageID: resumeAt)
            },
            deferredSessionProvider: { _, _, _ in claudeForkedFirstTurnSession }
        )
        let codexDriver = ForkMockDriver(
            kind: .codex,
            session: ForkMockSession(provider: .codex, sessionID: "codex-unused"),
            capabilities: .none
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .claude: return claudeDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let claudeModel = ModelSelection(provider: .claude, instanceID: "claude-default", modelID: "claude-sonnet-4-6")
        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")

        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Claude Source",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: claudeModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Turn 1 on Claude", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        claudeSourceSession.assistantMessageID = "asst-msg-2"
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Turn 2 on Claude", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: source.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let refreshed = try XCTUnwrap(await engine.thread(id: source.id))
        let forked = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: refreshed.turns[0].id,
            newWorktreePath: nil
        )))

        // Must NOT store sourceSessionID in providerSessionID!
        XCTAssertNil(forked.providerSessionID)
        XCTAssertEqual(forked.pendingForkSourceSessionID, "claude-src-1")
        XCTAssertEqual(forked.pendingForkResumeAtMessageID, "asst-msg-1")
        XCTAssertNil(forked.pendingSessionRebuildReason)
        XCTAssertEqual(forked.usedNativeFork, true)

        // Simulate provider toggle away to Codex and back to Claude across an engine restart!
        let toggledCodex = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: forked.id, modelSelection: codexModel)))
        XCTAssertNil(toggledCodex.pendingForkSourceSessionID)
        XCTAssertEqual(toggledCodex.stashedProviderSession?.pendingForkSourceSessionID, "claude-src-1")
        XCTAssertEqual(toggledCodex.stashedProviderSession?.pendingForkResumeAtMessageID, "asst-msg-1")

        let engineAfterRestart = OrchestrationEngine(
            threadStore: ThreadStore(directoryURL: threadsDir),
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .claude: return claudeDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )
        let toggledBack = try XCTUnwrap(try await engineAfterRestart.execute(.setModelSelection(threadID: forked.id, modelSelection: claudeModel)))
        XCTAssertEqual(toggledBack.pendingForkSourceSessionID, "claude-src-1")
        XCTAssertEqual(toggledBack.pendingForkResumeAtMessageID, "asst-msg-1")
        XCTAssertNil(toggledBack.pendingSessionRebuildReason)

        // First turn on forked thread must invoke deferred forkSession (with resumeAt) and NOT inject portable history!
        _ = try await engineAfterRestart.execute(.dispatchMessage(threadID: forked.id, text: "Branch question", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engineAfterRestart.thread(id: forked.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        XCTAssertEqual(claudeDriver.deferredForkExecutions.count, 1)
        XCTAssertEqual(claudeDriver.deferredForkExecutions.first?.sourceSessionID, "claude-src-1")
        XCTAssertEqual(claudeDriver.deferredForkExecutions.first?.resumeAtMessageID, "asst-msg-1")
        let sentPrompt = try XCTUnwrap(await claudeForkedFirstTurnSession.startedPrompts.last)
        XCTAssertEqual(sentPrompt, "Branch question")

        let completedFork = try XCTUnwrap(await engineAfterRestart.thread(id: forked.id))
        XCTAssertEqual(completedFork.providerSessionID, "claude-fork-new-1")
        XCTAssertNil(completedFork.pendingForkSourceSessionID)
        XCTAssertNil(completedFork.pendingForkResumeAtMessageID)
        XCTAssertNil(completedFork.turns.last?.handover)
    }

    // MARK: - 4. Real Driver Capabilities & Protocol Builders

    func testRealDriverCapabilitiesAndForkHelpers() async throws {
        let codex = CodexDriver(searchPaths: [])
        XCTAssertTrue(codex.nativeCapabilities.supportsNativeFork)
        XCTAssertTrue(codex.nativeCapabilities.supportsNativeForkFromTurn)
        XCTAssertTrue(codex.nativeCapabilities.supportsForkWhileRunning)
        let codexParams = CodexDriver.makeThreadForkParams(
            sourceThreadID: "thr-1",
            cwd: tempRoot,
            model: "gpt-5.4",
            runtimeMode: .fullAccess,
            lastTurnID: "turn-9"
        )
        XCTAssertEqual(codexParams["threadId"]?.stringValue, "thr-1")
        XCTAssertEqual(codexParams["excludeTurns"]?.boolValue, true)
        XCTAssertEqual(codexParams["lastTurnId"]?.stringValue, "turn-9")

        let claude = ClaudeDriver(searchPaths: [])
        XCTAssertTrue(claude.nativeCapabilities.supportsNativeFork)
        XCTAssertTrue(claude.nativeCapabilities.supportsNativeForkFromTurn)
        XCTAssertTrue(claude.nativeCapabilities.supportsForkWhileRunning)
        let claudeArgs = ClaudeDriver.buildTurnArguments(
            resumeSessionID: "cl-src",
            forkSession: true,
            resumeSessionAt: "asst-42",
            interactionMode: .default,
            runtimeMode: .fullAccess,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet-4-6")
        )
        XCTAssertTrue(claudeArgs.contains("--resume"))
        XCTAssertTrue(claudeArgs.contains("--fork-session"))
        XCTAssertTrue(claudeArgs.contains("--resume-session-at"))
        XCTAssertTrue(claudeArgs.contains("asst-42"))

        // Claude stream-json session must keep sessionID empty while forkOnFirstTurn is pending
        let pendingClaudeSession = ClaudeSession(
            executable: "/usr/bin/false",
            customArguments: [],
            environment: [:],
            cwd: tempRoot,
            initialSessionID: "parent-claude-id",
            forkOnFirstTurn: true,
            resumeSessionAt: "asst-42",
            initialRuntimeMode: .fullAccess,
            initialModelSelection: nil
        )
        XCTAssertEqual(pendingClaudeSession.sessionID, "")

        // Claude earlier-turn fork without assistant cursor falls back to .unsupported
        let claudeMissingCursorOutcome = try await claude.forkThreadSession(
            config: ProviderInstanceConfig(id: "claude-default", kind: .claude, label: "Claude", executablePath: "/bin/echo"),
            cwd: tempRoot,
            sourceSessionID: "cl-src",
            boundaryTurnID: nil,
            boundaryAssistantMessageID: nil,
            nextUserMessageID: nil,
            isForkingFromEarlierTurn: true,
            turnsAfterBoundaryCount: 1,
            runtimeMode: .fullAccess,
            modelSelection: nil
        )
        if case .unsupported = claudeMissingCursorOutcome {
            // expected
        } else {
            XCTFail("Expected .unsupported when Claude earlier-turn fork lacks assistant cursor")
        }

        let openCode = OpenCodeDriver(searchPaths: [])
        XCTAssertTrue(openCode.nativeCapabilities.supportsNativeFork)
        XCTAssertTrue(openCode.nativeCapabilities.supportsNativeForkFromTurn)
        XCTAssertFalse(openCode.nativeCapabilities.supportsForkWhileRunning)
        let ocMissingBoundaryOutcome = try await openCode.forkThreadSession(
            config: ProviderInstanceConfig(id: "opencode-default", kind: .opencode, label: "OpenCode"),
            cwd: tempRoot,
            sourceSessionID: "oc-src",
            boundaryTurnID: "msg-1",
            boundaryAssistantMessageID: nil,
            nextUserMessageID: nil,
            isForkingFromEarlierTurn: true,
            turnsAfterBoundaryCount: 1,
            runtimeMode: .fullAccess,
            modelSelection: nil
        )
        if case .unsupported = ocMissingBoundaryOutcome {
            // expected
        } else {
            XCTFail("Expected .unsupported when OpenCode earlier-turn fork lacks nextUserMessageID")
        }

        let pi = PiRPCDriver(searchPaths: [])
        XCTAssertTrue(pi.nativeCapabilities.supportsNativeFork)
        XCTAssertFalse(pi.nativeCapabilities.supportsNativeForkFromTurn)
        XCTAssertFalse(pi.nativeCapabilities.supportsForkWhileRunning)

        let agy = AntigravityDriver(baseSupportDirectory: tempRoot, userHome: tempRoot.path)
        XCTAssertTrue(agy.nativeCapabilities.supportsNativeFork)
        XCTAssertFalse(agy.nativeCapabilities.supportsNativeForkFromTurn)
        XCTAssertFalse(agy.nativeCapabilities.supportsForkWhileRunning)

        let kiro = GenericACPDriver(kind: .kiro, searchPaths: [])
        XCTAssertTrue(kiro.nativeCapabilities.supportsNativeFork)
        XCTAssertFalse(kiro.nativeCapabilities.supportsNativeForkFromTurn)
        XCTAssertFalse(kiro.nativeCapabilities.supportsForkWhileRunning)

        let openAI = OpenAICompatibleAPIDriver()
        XCTAssertFalse(openAI.nativeCapabilities.supportsNativeFork)
        let anthropic = AnthropicAPIDriver()
        XCTAssertFalse(anthropic.nativeCapabilities.supportsNativeFork)
    }

    // MARK: - 5. Lineage Metadata, Legacy JSON Codable & Delete Protection

    func testForkLineageMetadataLegacyCodableAndDeleteDoesNotDeleteParentSession() async throws {
        // Legacy JSON missing all new fork fields must decode cleanly
        let legacyID = UUID()
        let legacyJSON = """
        {
          "id": "\(legacyID.uuidString)",
          "title": "Legacy Thread",
          "createdAt": 1000,
          "updatedAt": 1000
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AgentThreadRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.forkedFromThreadID)
        XCTAssertNil(decodedLegacy.forkedFromTurnID)
        XCTAssertNil(decodedLegacy.usedNativeFork)
        XCTAssertNil(decodedLegacy.pendingForkSourceSessionID)
        XCTAssertNil(decodedLegacy.pendingForkResumeAtMessageID)

        let sourceSession = ForkMockSession(provider: .codex, sessionID: "parent-codex-sid", turnID: "t1")
        let forkSession = ForkMockSession(provider: .codex, sessionID: "child-codex-sid")
        let driver = ForkMockDriver(
            kind: .codex,
            session: sourceSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in .session(forkSession) }
        )
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? driver : nil }
        )

        var source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Parent",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        let sourceID = source.id
        source = try await engine.execute(.setThreadPersona(threadID: sourceID, personaID: "architect")) ?? source
        source = try await engine.execute(.setCLIControlMode(threadID: sourceID, mode: .enabled)) ?? source

        _ = try await engine.execute(.dispatchMessage(threadID: sourceID, text: "Parent turn", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: sourceID)?.isRunning == false }

        let parentAfterTurn = try XCTUnwrap(await engine.thread(id: source.id))
        let forked = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(forked.origin, .chat)
        XCTAssertEqual(forked.personaID, "architect")
        XCTAssertEqual(forked.cliControlMode, .enabled)
        XCTAssertEqual(forked.projectID, source.projectID)
        XCTAssertEqual(forked.forkedFromThreadID, source.id)
        XCTAssertEqual(forked.forkedFromTurnID, parentAfterTurn.turns.last?.id)
        XCTAssertEqual(forked.usedNativeFork, true)

        // Deleting the forked thread must delete "child-codex-sid" ONLY and NEVER delete "parent-codex-sid"!
        _ = try await engine.execute(.deleteThread(threadID: forked.id))
        XCTAssertEqual(driver.deletedSessionIDs, ["child-codex-sid"])
    }

    // MARK: - 6. Fork-of-Fork Session Priority, Rebuild Reason Gate & Bounded Cursors

    func testForkOfForkPrefersCurrentSessionIDOverInheritedTurnAndRespectsPendingRebuildReason() async throws {
        let parentSession = ForkMockSession(provider: .codex, sessionID: "codex-parent", turnID: "t-parent")
        let fork1Session = ForkMockSession(provider: .codex, sessionID: "codex-fork-1")
        let fork2Session = ForkMockSession(provider: .codex, sessionID: "codex-fork-2")
        let forkCounter = LockedCounter()
        let codexDriver = ForkMockDriver(
            kind: .codex,
            session: parentSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in
                let idx = forkCounter.increment()
                return .session(idx == 1 ? fork1Session : fork2Session)
            }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? codexDriver : nil }
        )

        let codexModel = ModelSelection(provider: .codex, modelID: "gpt-5.4")
        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Grandparent",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: codexModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        // First fork inherits Turn 1 (whose turn.providerSessionID is still "codex-parent")
        // while fork1.providerSessionID is "codex-fork-1".
        let fork1 = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(fork1.providerSessionID, "codex-fork-1")
        XCTAssertEqual(fork1.turns.last?.providerSessionID, "codex-parent")

        // Second fork (fork-of-fork) must prefer fork1.providerSessionID ("codex-fork-1"), NOT inherited "codex-parent".
        let fork2 = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: fork1.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(codexDriver.forkCalls.count, 2)
        XCTAssertEqual(codexDriver.forkCalls.last?.sourceSessionID, "codex-fork-1")
        XCTAssertEqual(fork2.providerSessionID, "codex-fork-2")
        XCTAssertEqual(fork2.usedNativeFork, true)

        // Thread with pendingSessionRebuildReason != nil MUST disable native fork even if boundary turn has a session ID.
        var invalidated = fork1
        invalidated.id = UUID()
        invalidated.providerSessionID = nil
        invalidated.pendingSessionRebuildReason = "fork"
        try await store.save(invalidated)

        let portableChild = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: invalidated.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(codexDriver.forkCalls.count, 2)
        XCTAssertEqual(portableChild.usedNativeFork, false)
        XCTAssertEqual(portableChild.pendingSessionRebuildReason, "fork")
        XCTAssertNil(portableChild.providerSessionID)

        // Thread with pendingNativeRollbackAssistantMessageID must treat head fork as bounded (effectiveNeedsBoundary = true).
        var rolledBack = fork1
        rolledBack.id = UUID()
        rolledBack.providerSessionID = "codex-rolledback"
        rolledBack.pendingNativeRollbackAssistantMessageID = "asst-rb-cursor"
        try await store.save(rolledBack)

        _ = try await engine.execute(.forkThread(
            sourceThreadID: rolledBack.id,
            upToTurnID: nil,
            newWorktreePath: nil
        ))
        XCTAssertEqual(codexDriver.forkCalls.count, 3)
        XCTAssertEqual(codexDriver.forkCalls.last?.sourceSessionID, "codex-rolledback")
        XCTAssertEqual(codexDriver.forkCalls.last?.isForkingFromEarlierTurn, true)
        XCTAssertEqual(codexDriver.forkCalls.last?.boundaryAssistantMessageID, "asst-rb-cursor")
    }

    // MARK: - 7. Deferred Fork First-Turn Failure / Nil ForkSession Preservation & Retry

    func testDeferredForkFailureAndNilForkSessionPreservePendingStateForRetry() async throws {
        let claudeSource = ForkMockSession(provider: .claude, sessionID: "claude-src-1", assistantMessageID: "asst-1")
        let failingSession = ForkMockSession(
            provider: .claude,
            sessionID: "",
            emitSessionStarted: false,
            failPromptError: ProviderDriverError.transportClosed(.claude, "Simulated disconnect before session ID")
        )
        let retrySuccessSession = ForkMockSession(provider: .claude, sessionID: "claude-fork-retry-1")
        let deferredAttempt = LockedCounter()

        let claudeDriver = ForkMockDriver(
            kind: .claude,
            session: claudeSource,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { src, resumeAt, _ in
                .deferredResumeFork(sourceSessionID: src, resumeAtMessageID: resumeAt)
            },
            deferredSessionProvider: { _, _, _ in
                let attempt = deferredAttempt.increment()
                switch attempt {
                case 1:
                    // Attempt 1: driver.forkSession returns nil -> MUST fail instead of creating blank session!
                    return nil
                case 2:
                    // Attempt 2: sendPrompt fails before emitting new session ID -> MUST restore pending fork state!
                    return failingSession
                default:
                    // Attempt 3: succeeds cleanly
                    return retrySuccessSession
                }
            }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .claude ? claudeDriver : nil }
        )

        let claudeModel = ModelSelection(provider: .claude, modelID: "claude-sonnet-4-6")
        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Claude Retry Source",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: claudeModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Initial turn", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        let forked = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(forked.pendingForkSourceSessionID, "claude-src-1")
        XCTAssertEqual(forked.pendingForkResumeAtMessageID, "asst-1")

        // Attempt 1: driver.forkSession returns nil
        _ = try await engine.execute(.dispatchMessage(threadID: forked.id, text: "First attempt", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: forked.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        let afterNilAttempt = try XCTUnwrap(await engine.thread(id: forked.id))
        XCTAssertTrue(afterNilAttempt.turns.last?.status.isFailed == true)
        XCTAssertNil(afterNilAttempt.providerSessionID)
        XCTAssertEqual(afterNilAttempt.pendingForkSourceSessionID, "claude-src-1")
        XCTAssertEqual(afterNilAttempt.pendingForkResumeAtMessageID, "asst-1")
        let sourcePromptsAfterNil = await claudeSource.startedPrompts
        XCTAssertEqual(sourcePromptsAfterNil, ["Initial turn"])

        // Attempt 2: sendPrompt fails before emitting new session ID
        _ = try await engine.execute(.dispatchMessage(threadID: forked.id, text: "Second attempt", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: forked.id)
            return t?.isRunning == false && t?.turns.count == 3
        }
        let afterPromptFail = try XCTUnwrap(await engine.thread(id: forked.id))
        XCTAssertTrue(afterPromptFail.turns.last?.status.isFailed == true)
        XCTAssertNil(afterPromptFail.providerSessionID)
        XCTAssertEqual(afterPromptFail.pendingForkSourceSessionID, "claude-src-1")
        XCTAssertEqual(afterPromptFail.pendingForkResumeAtMessageID, "asst-1")

        // Attempt 3: succeeds natively without portable context injection
        _ = try await engine.execute(.dispatchMessage(threadID: forked.id, text: "Third attempt", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: forked.id)
            return t?.isRunning == false && t?.turns.count == 4
        }
        let afterSuccess = try XCTUnwrap(await engine.thread(id: forked.id))
        XCTAssertEqual(afterSuccess.turns.last?.status, .completed)
        XCTAssertEqual(afterSuccess.providerSessionID, "claude-fork-retry-1")
        XCTAssertNil(afterSuccess.pendingForkSourceSessionID)
        XCTAssertNil(afterSuccess.pendingForkResumeAtMessageID)
        XCTAssertEqual(claudeDriver.deferredForkExecutions.count, 3)
        let finalPrompt = try XCTUnwrap(await retrySuccessSession.startedPrompts.last)
        XCTAssertEqual(finalPrompt, "Third attempt")
    }

    // MARK: - 8. Cross-Worktree Fork Fallback & Branch Preservation

    func testCrossWorktreeForkDisablesNativeForkAndClearsBranchWhileSameWorktreePreservesBranch() async throws {
        let sourceSession = ForkMockSession(provider: .codex, sessionID: "codex-wt-src", turnID: "t1")
        let forkSession = ForkMockSession(provider: .codex, sessionID: "codex-wt-fork")
        let driver = ForkMockDriver(
            kind: .codex,
            session: sourceSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in .session(forkSession) }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? driver : nil }
        )

        let otherWorktree = tempRoot.appendingPathComponent("other-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: otherWorktree, withIntermediateDirectories: true)

        var source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Worktree Thread",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        source.branch = "feature/keep-branch"
        try await store.save(source)
        let sourceID = source.id

        _ = try await engine.execute(.dispatchMessage(threadID: sourceID, text: "Hello", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: sourceID)?.isRunning == false }

        // Same effective worktree path must keep native fork AND preserve branch.
        let samePathFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: sourceID,
            upToTurnID: nil,
            newWorktreePath: tempRoot.path
        )))
        XCTAssertEqual(driver.forkCalls.count, 1)
        XCTAssertEqual(samePathFork.usedNativeFork, true)
        XCTAssertEqual(samePathFork.branch, "feature/keep-branch")
        XCTAssertNil(samePathFork.pendingSessionRebuildReason)

        // Different worktree path must disable native fork, set portable "fork" rebuild, and clear branch.
        let crossWorktreeFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: sourceID,
            upToTurnID: nil,
            newWorktreePath: otherWorktree.path
        )))
        XCTAssertEqual(driver.forkCalls.count, 1)
        XCTAssertEqual(crossWorktreeFork.usedNativeFork, false)
        XCTAssertNil(crossWorktreeFork.providerSessionID)
        XCTAssertEqual(crossWorktreeFork.pendingSessionRebuildReason, "fork")
        XCTAssertNil(crossWorktreeFork.branch)
        XCTAssertEqual(crossWorktreeFork.worktreePath, otherWorktree.path)
    }

    // MARK: - 9. Active Boundary Turn Fallback, Claude Missing ResumeAt & ACP Running Gate

    func testActiveBoundaryTurnForcesPortableForkAndClaudeMissingResumeAtAndACPRunningGate() async throws {
        let codexSource = ForkMockSession(provider: .codex, sessionID: "codex-live-src", turnID: "t1")
        let codexFork = ForkMockSession(provider: .codex, sessionID: "codex-live-fork")
        let codexDriver = ForkMockDriver(
            kind: .codex,
            session: codexSource,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in .session(codexFork) }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? codexDriver : nil }
        )

        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Running Source",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Completed Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }
        let turn1ID = try XCTUnwrap(await engine.thread(id: source.id)?.turns.first?.id)

        // Start Turn 2 and hold it in flight.
        codexSource.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "In-flight Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil { await codexSource.startedPrompts.contains("In-flight Turn 2") }

        // Forking at head while boundary Turn 2 is active MUST force portable fallback even on supportsForkWhileRunning=true!
        let activeHeadFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(codexDriver.forkCalls.count, 0)
        XCTAssertEqual(activeHeadFork.usedNativeFork, false)
        XCTAssertEqual(activeHeadFork.pendingSessionRebuildReason, "fork")
        XCTAssertNil(activeHeadFork.providerSessionID)

        // Forking from completed earlier Turn 1 while Turn 2 is running succeeds natively with isSourceRunning=true.
        let earlierWhileRunningFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: turn1ID,
            newWorktreePath: nil
        )))
        XCTAssertEqual(codexDriver.forkCalls.count, 1)
        XCTAssertEqual(codexDriver.forkCalls.first?.isSourceRunning, true)
        XCTAssertEqual(earlierWhileRunningFork.usedNativeFork, true)
        XCTAssertEqual(earlierWhileRunningFork.providerSessionID, "codex-live-fork")

        codexSource.holdPromptGate = false
        codexSource.releaseCurrentPrompt()
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        // Real ClaudeDriver (.streamJson): head fork WITHOUT boundaryAssistantMessageID MUST return .unsupported!
        let realClaude = ClaudeDriver(searchPaths: [])
        let claudeHeadMissingResumeAt = try await realClaude.forkThreadSession(
            config: ProviderInstanceConfig(id: "claude-default", kind: .claude, label: "Claude", executablePath: "/bin/echo"),
            cwd: tempRoot,
            sourceSessionID: "cl-src",
            boundaryTurnID: nil,
            boundaryAssistantMessageID: nil,
            nextUserMessageID: nil,
            isForkingFromEarlierTurn: false,
            turnsAfterBoundaryCount: 0,
            isSourceRunning: false,
            runtimeMode: .fullAccess,
            modelSelection: nil
        )
        if case .unsupported = claudeHeadMissingResumeAt {
            // expected
        } else {
            XCTFail("Expected .unsupported when Claude streamJson head fork lacks boundaryAssistantMessageID")
        }

        // Real ClaudeDriver & CodexDriver (.acp): running source MUST return .unsupported!
        let fakeClaudeACP = tempRoot.appendingPathComponent("claude-agent-acp")
        let fakeCodexACP = tempRoot.appendingPathComponent("codex-acp")
        for url in [fakeClaudeACP, fakeCodexACP] {
            try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let claudeACPRunning = try await realClaude.forkThreadSession(
            config: ProviderInstanceConfig(id: "claude-acp", kind: .claude, label: "Claude ACP", executablePath: fakeClaudeACP.path),
            cwd: tempRoot,
            sourceSessionID: "cl-acp-src",
            boundaryTurnID: nil,
            boundaryAssistantMessageID: "asst-1",
            nextUserMessageID: nil,
            isForkingFromEarlierTurn: false,
            turnsAfterBoundaryCount: 0,
            isSourceRunning: true,
            runtimeMode: .fullAccess,
            modelSelection: nil
        )
        if case .unsupported = claudeACPRunning {
            // expected
        } else {
            XCTFail("Expected .unsupported when Claude ACP forks a running source")
        }

        let realCodex = CodexDriver(searchPaths: [])
        let codexACPRunning = try await realCodex.forkThreadSession(
            config: ProviderInstanceConfig(id: "codex-acp", kind: .codex, label: "Codex ACP", executablePath: fakeCodexACP.path),
            cwd: tempRoot,
            sourceSessionID: "cx-acp-src",
            boundaryTurnID: "t1",
            boundaryAssistantMessageID: nil,
            nextUserMessageID: nil,
            isForkingFromEarlierTurn: false,
            turnsAfterBoundaryCount: 0,
            isSourceRunning: true,
            runtimeMode: .fullAccess,
            modelSelection: nil
        )
        if case .unsupported = codexACPRunning {
            // expected
        } else {
            XCTFail("Expected .unsupported when Codex ACP forks a running source")
        }
    }

    // MARK: - 10. Parent Deletion Protection for Pending/Stashed Child Forks & Rewind ForkedFromTurnID Update

    func testParentDeleteProtectsPendingAndStashedChildForksAndRewindUpdatesForkedFromTurnID() async throws {
        let claudeSource = ForkMockSession(provider: .claude, sessionID: "claude-parent-sid", assistantMessageID: "asst-1")
        let claudeDriver = ForkMockDriver(
            kind: .claude,
            session: claudeSource,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { src, resumeAt, _ in
                .deferredResumeFork(sourceSessionID: src, resumeAtMessageID: resumeAt)
            }
        )
        let codexDriver = ForkMockDriver(
            kind: .codex,
            session: ForkMockSession(provider: .codex, sessionID: "codex-unused"),
            capabilities: .none
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .claude: return claudeDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let claudeModel = ModelSelection(provider: .claude, modelID: "claude-sonnet-4-6")
        let codexModel = ModelSelection(provider: .codex, modelID: "gpt-5.4")
        let parent = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Parent Claude",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: claudeModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: parent.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: parent.id)?.isRunning == false }
        claudeSource.assistantMessageID = "asst-2"
        _ = try await engine.execute(.dispatchMessage(threadID: parent.id, text: "Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: parent.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        // Child A holds direct pendingForkSourceSessionID; Child B stashes it after toggling to Codex.
        let childA = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: parent.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        let childB = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: parent.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        _ = try await engine.execute(.setModelSelection(threadID: childB.id, modelSelection: codexModel))

        // Verify ThreadIndexEntry persists pendingForkSourceSessionID.
        let entries = await store.indexEntries(includeArchived: true)
        XCTAssertEqual(entries.first(where: { $0.id == childA.id })?.pendingForkSourceSessionID, "claude-parent-sid")

        // Delete Parent while Child A & Child B remain -> "claude-parent-sid" MUST NOT be deleted!
        _ = try await engine.execute(.deleteThread(threadID: parent.id))
        XCTAssertFalse(claudeDriver.deletedSessionIDs.contains("claude-parent-sid"))

        // Rewind Child A into its inherited turns -> forkedFromTurnID must track the remaining inherited turn ID.
        let childATurn1ID = childA.turns[0].id
        let childATurn2ID = childA.turns[1].id
        XCTAssertEqual(childA.forkedFromTurnID, childATurn2ID)

        let afterRewindToTurn2 = try XCTUnwrap(try await engine.execute(.rewindThread(
            threadID: childA.id,
            upToTurnID: childATurn2ID
        )))
        XCTAssertEqual(afterRewindToTurn2.turns.count, 1)
        XCTAssertEqual(afterRewindToTurn2.forkedFromTurnID, childATurn1ID)

        let afterRewindToTurn1 = try XCTUnwrap(try await engine.execute(.rewindThread(
            threadID: childA.id,
            upToTurnID: childATurn1ID
        )))
        XCTAssertTrue(afterRewindToTurn1.turns.isEmpty)
        XCTAssertNil(afterRewindToTurn1.forkedFromTurnID)
    }

    // MARK: - 11. resolveRestorableProviderSession Boundary & Same-Session-ID Rejection

    func testResolveRestorableProviderSessionStopsAtForkedFromTurnIDAndSameSessionIDRejected() async throws {
        let model = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")
        let inheritedTurn = AgentTurnRecord(
            id: UUID(),
            userMessage: "Inherited",
            modelSelection: model,
            providerSessionID: "parent-session-id",
            status: .completed
        )
        let failedPostForkTurn = AgentTurnRecord(
            id: UUID(),
            userMessage: "Failed post-fork",
            modelSelection: model,
            providerSessionID: nil,
            status: .failed("boom")
        )
        let forkedRecord = AgentThreadRecord(
            id: UUID(),
            title: "Forked",
            modelSelection: model,
            turns: [inheritedTurn, failedPostForkTurn],
            forkedFromThreadID: UUID(),
            forkedFromTurnID: inheritedTurn.id
        )
        let resolved = forkedRecord.resolveRestorableProviderSession(for: model)
        XCTAssertNil(resolved.providerSessionID)
        XCTAssertFalse(resolved.canRestore)

        // Native fork returning identical sessionID == sourceSessionID must be rejected and closed.
        let sameIDSource = ForkMockSession(provider: .codex, sessionID: "same-sid", turnID: "t1")
        let badForkSession = ForkMockSession(provider: .codex, sessionID: "same-sid")
        let driver = ForkMockDriver(
            kind: .codex,
            session: sameIDSource,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in .session(badForkSession) }
        )
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? driver : nil }
        )
        let src = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Same ID Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            modelSelection: model,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: src.id, text: "Ping", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: src.id)?.isRunning == false }

        let rejectedFork = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: src.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(rejectedFork.usedNativeFork, false)
        XCTAssertNil(rejectedFork.providerSessionID)
        XCTAssertEqual(rejectedFork.pendingSessionRebuildReason, "fork")
    }

    func testEarlierTurnForkAfterRebuildWorktreeChangeOrInheritedSessionFallsBackToPortable() async throws {
        let forkSession = ForkMockSession(provider: .codex, sessionID: "codex-fork-unexpected")
        let driver = ForkMockDriver(
            kind: .codex,
            session: forkSession,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            forkOutcomeProvider: { _, _, _ in .session(forkSession) }
        )

        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .codex ? driver : nil }
        )
        let model = ModelSelection(provider: .codex, modelID: "gpt-5.4")

        // Scenario A1: worktree_changed rebuild on Turn 2 -> forking earlier Turn 1 must NOT fork stale old-cwd session
        var turn1 = AgentTurnRecord(
            id: UUID(),
            userMessage: "t1",
            modelSelection: model,
            providerSessionID: "codex-old-wt",
            assistantMarkdown: "a1",
            status: .completed,
            startedAt: Date(),
            finishedAt: Date()
        )
        turn1.providerTurnID = "pt-1"
        var turn2 = AgentTurnRecord(
            id: UUID(),
            userMessage: "t2",
            modelSelection: model,
            providerSessionID: "codex-new-wt",
            handover: TurnHandoverInfo(
                kind: .sessionRebuilt,
                fromProvider: .codex,
                fromModelID: "gpt-5.4",
                toProvider: .codex,
                toModelID: "gpt-5.4",
                reason: "worktree_changed"
            ),
            assistantMarkdown: "a2",
            status: .completed,
            startedAt: Date(),
            finishedAt: Date()
        )
        turn2.providerTurnID = "pt-2"

        let worktreeRebuilt = AgentThreadRecord(
            id: UUID(),
            title: "Worktree Rebuilt",
            origin: .chat,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            providerSessionID: "codex-new-wt",
            modelSelection: model,
            turns: [turn1, turn2],
            latestTurnStatus: .completed,
            createdAt: Date(),
            updatedAt: Date()
        )
        try await store.save(worktreeRebuilt)

        let forkAfterWT = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: worktreeRebuilt.id,
            upToTurnID: turn1.id,
            newWorktreePath: nil
        )))
        XCTAssertEqual(forkAfterWT.usedNativeFork, false)
        XCTAssertEqual(forkAfterWT.pendingSessionRebuildReason, "fork")
        XCTAssertEqual(driver.forkCalls.count, 0)

        // Scenario A2: non-native rollback rebuild on Turn 2 -> forking earlier Turn 1 must fall back to portable
        var rollbackTurn2 = turn2
        rollbackTurn2.id = UUID()
        rollbackTurn2.providerSessionID = "codex-after-rollback"
        rollbackTurn2.handover = TurnHandoverInfo(
            kind: .sessionRebuilt,
            fromProvider: .codex,
            fromModelID: "gpt-5.4",
            toProvider: .codex,
            toModelID: "gpt-5.4",
            reason: "rollback"
        )
        let rollbackRebuilt = AgentThreadRecord(
            id: UUID(),
            title: "Rollback Rebuilt",
            origin: .chat,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            providerSessionID: "codex-after-rollback",
            modelSelection: model,
            turns: [turn1, rollbackTurn2],
            latestTurnStatus: .completed,
            createdAt: Date(),
            updatedAt: Date()
        )
        try await store.save(rollbackRebuilt)

        let forkAfterRollback = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: rollbackRebuilt.id,
            upToTurnID: turn1.id,
            newWorktreePath: nil
        )))
        XCTAssertEqual(forkAfterRollback.usedNativeFork, false)
        XCTAssertEqual(forkAfterRollback.pendingSessionRebuildReason, "fork")
        XCTAssertEqual(driver.forkCalls.count, 0)

        // Scenario B: native fork B inherited [T1(S_A), T2(S_A)] and ran T3(S_B) -> forking T1 must NOT fork parent S_A
        var inheritedT1 = turn1
        inheritedT1.id = UUID()
        inheritedT1.providerSessionID = "S_A"
        var inheritedT2 = turn1
        inheritedT2.id = UUID()
        inheritedT2.providerSessionID = "S_A"
        var ownT3 = turn1
        ownT3.id = UUID()
        ownT3.providerSessionID = "S_B"
        var forkedB = AgentThreadRecord(
            id: UUID(),
            title: "Forked B",
            origin: .chat,
            repoRootPath: tempRoot.path,
            worktreePath: tempRoot.path,
            providerSessionID: "S_B",
            modelSelection: model,
            turns: [inheritedT1, inheritedT2, ownT3],
            latestTurnStatus: .completed,
            createdAt: Date(),
            updatedAt: Date()
        )
        forkedB.forkedFromThreadID = UUID()
        forkedB.forkedFromTurnID = inheritedT2.id
        forkedB.usedNativeFork = true
        try await store.save(forkedB)

        let forkFromInherited = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: forkedB.id,
            upToTurnID: inheritedT1.id,
            newWorktreePath: nil
        )))
        XCTAssertEqual(forkFromInherited.usedNativeFork, false)
        XCTAssertEqual(forkFromInherited.pendingSessionRebuildReason, "fork")
        XCTAssertEqual(driver.forkCalls.count, 0)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 5.0,
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for async condition")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private final class ForkMockDriver: T3ProviderDriver, @unchecked Sendable {
    struct ForkCall: Sendable {
        var sourceSessionID: String
        var boundaryTurnID: String?
        var boundaryAssistantMessageID: String?
        var nextUserMessageID: String?
        var isForkingFromEarlierTurn: Bool
        var turnsAfterBoundaryCount: Int
        var isSourceRunning: Bool
    }

    struct DeferredForkExecution: Sendable {
        var sourceSessionID: String
        var resumeAtMessageID: String?
    }

    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp
    let session: ForkMockSession
    let nativeCapabilities: ProviderNativeCapabilities
    private let forkOutcomeProvider: @Sendable (String, String?, Bool) -> ProviderNativeForkOutcome
    private let deferredSessionProvider: (@Sendable (String, String?, ModelSelection?) -> (any T3ProviderSession)?)?

    private let lock = NSLock()
    private var _forkCalls: [ForkCall] = []
    private var _deferredForkExecutions: [DeferredForkExecution] = []
    private var _deletedSessionIDs: [String] = []

    var forkCalls: [ForkCall] { lock.withLock { _forkCalls } }
    var deferredForkExecutions: [DeferredForkExecution] { lock.withLock { _deferredForkExecutions } }
    var deletedSessionIDs: [String] { lock.withLock { _deletedSessionIDs } }

    init(
        kind: T3ProviderKind,
        session: ForkMockSession,
        capabilities: ProviderNativeCapabilities,
        forkOutcomeProvider: @escaping @Sendable (String, String?, Bool) -> ProviderNativeForkOutcome = { _, _, _ in .unsupported },
        deferredSessionProvider: (@Sendable (String, String?, ModelSelection?) -> (any T3ProviderSession)?)? = nil
    ) {
        self.kind = kind
        self.session = session
        self.nativeCapabilities = capabilities
        self.forkOutcomeProvider = forkOutcomeProvider
        self.deferredSessionProvider = deferredSessionProvider
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        [ProviderModelDescriptor(id: "mock", name: "Mock", provider: kind, isDefault: true)]
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        session
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        lock.withLock {
            _deferredForkExecutions.append(DeferredForkExecution(
                sourceSessionID: sourceSessionID,
                resumeAtMessageID: boundaryAssistantMessageID
            ))
        }
        return deferredSessionProvider?(sourceSessionID, boundaryAssistantMessageID, modelSelection)
    }

    func forkThreadSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        isForkingFromEarlierTurn: Bool,
        turnsAfterBoundaryCount: Int,
        isSourceRunning: Bool,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeForkOutcome {
        lock.withLock {
            _forkCalls.append(ForkCall(
                sourceSessionID: sourceSessionID,
                boundaryTurnID: boundaryTurnID,
                boundaryAssistantMessageID: boundaryAssistantMessageID,
                nextUserMessageID: nextUserMessageID,
                isForkingFromEarlierTurn: isForkingFromEarlierTurn,
                turnsAfterBoundaryCount: turnsAfterBoundaryCount,
                isSourceRunning: isSourceRunning
            ))
        }
        return forkOutcomeProvider(sourceSessionID, boundaryAssistantMessageID, isForkingFromEarlierTurn)
    }

    func deleteSession(config: ProviderInstanceConfig, sessionID: String, childSessionIDs: [String]) async {
        lock.withLock {
            _deletedSessionIDs.append(sessionID)
            _deletedSessionIDs.append(contentsOf: childSessionIDs)
        }
    }
}

private final class ForkMockSession: T3ProviderSession, @unchecked Sendable {
    let sessionID: String
    let provider: T3ProviderKind
    private let lock = NSLock()
    private var _startedPrompts: [String] = []
    private var _assistantMessageID: String?
    private let turnID: String?
    private let emitSessionStarted: Bool
    private let failPromptError: (any Error & Sendable)?
    private var promptContinuation: CheckedContinuation<Void, Error>?
    private var _holdPromptGate = false

    var holdPromptGate: Bool {
        get { lock.withLock { _holdPromptGate } }
        set { lock.withLock { _holdPromptGate = newValue } }
    }

    var assistantMessageID: String? {
        get { lock.withLock { _assistantMessageID } }
        set { lock.withLock { _assistantMessageID = newValue } }
    }

    var startedPrompts: [String] {
        get async { lock.withLock { _startedPrompts } }
    }

    init(
        provider: T3ProviderKind,
        sessionID: String,
        turnID: String? = nil,
        assistantMessageID: String? = nil,
        emitSessionStarted: Bool = true,
        failPromptError: (any Error & Sendable)? = nil
    ) {
        self.provider = provider
        self.sessionID = sessionID
        self.turnID = turnID
        self._assistantMessageID = assistantMessageID
        self.emitSessionStarted = emitSessionStarted
        self.failPromptError = failPromptError
    }

    func releaseCurrentPrompt() {
        lock.withLock {
            promptContinuation?.resume()
            promptContinuation = nil
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        lock.withLock { _startedPrompts.append(prompt) }
        if emitSessionStarted && !sessionID.isEmpty {
            onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
        }
        let asstID = assistantMessageID
        if turnID != nil || asstID != nil {
            onDelta(.turnCursor(turnID: turnID, assistantMessageID: asstID))
        }
        if holdPromptGate {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock { promptContinuation = cont }
            }
        }
        if let failPromptError {
            throw failPromptError
        }
        onDelta(.messageDelta("Reply to: \(prompt)"))
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {}
    func interrupt() async throws { releaseCurrentPrompt() }
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async { releaseCurrentPrompt() }
}
