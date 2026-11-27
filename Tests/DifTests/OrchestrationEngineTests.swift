import Foundation
import XCTest
@testable import DifKit

final class OrchestrationEngineTests: XCTestCase {
    private var tempRoot: URL!
    private var threadsDir: URL!
    private var checkpointsDir: URL!
    private var repoDir: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-orch-tests-\(UUID().uuidString)", isDirectory: true)
        threadsDir = tempRoot.appendingPathComponent("threads", isDirectory: true)
        checkpointsDir = tempRoot.appendingPathComponent("checkpoints", isDirectory: true)
        repoDir = tempRoot.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try writeRepoFile("README.md", "# Initial\nline2\n")
        try writeRepoFile("src/App.swift", "let version = 1\n")
        try git("add", "-A")
        try git("commit", "-q", "-m", "Initial commit")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func writeRepoFile(_ relativePath: String, _ content: String) throws {
        let url = repoDir.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func readRepoFile(_ relativePath: String) throws -> String {
        let url = repoDir.appendingPathComponent(relativePath, isDirectory: false)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = [
            "-c", "user.name=Dif Tests",
            "-c", "user.email=tests@example.invalid",
            "-c", "commit.gpgsign=false",
        ] + arguments
        process.currentDirectoryURL = repoDir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func makeEngine(driver: MockProviderDriver) -> (ThreadStore, CheckpointService, OrchestrationEngine) {
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == driver.kind ? driver : nil }
        )
        return (store, checkpoints, engine)
    }

    // MARK: - ThreadStore Persistence & Reload

    func testThreadStorePersistenceFilteringAndLegacyMigration() async throws {
        let store = ThreadStore(directoryURL: threadsDir)
        let projectA = UUID()
        let projectB = UUID()
        let worktreeA = repoDir.path

        let t1 = AgentThreadRecord(
            title: "Active A",
            projectID: projectA,
            repoRootPath: repoDir.path,
            worktreePath: worktreeA,
            hasUnread: true
        )
        let t2 = AgentThreadRecord(
            title: "Pinned B",
            projectID: projectB,
            isPinned: true
        )
        let t3 = AgentThreadRecord(
            title: "Archived A",
            projectID: projectA,
            isArchived: true
        )

        try await store.save(t1)
        try await store.save(t2)
        try await store.save(t3)

        // Reload into a brand-new ThreadStore instance pointing at the same directory.
        let reloaded = ThreadStore(directoryURL: threadsDir)
        let activeAll = await reloaded.listActive()
        XCTAssertEqual(activeAll.map(\.id), [t2.id, t1.id])

        let filteredByProject = await reloaded.listThreads(includeArchived: true, projectID: projectA)
        XCTAssertEqual(Set(filteredByProject.map(\.id)), [t1.id, t3.id])

        let filteredByWorktree = await reloaded.listActive(worktreePath: worktreeA)
        XCTAssertEqual(filteredByWorktree.map(\.id), [t1.id])

        let pinned = await reloaded.listPinned()
        XCTAssertEqual(pinned.map(\.id), [t2.id])

        let readUpdated = try await reloaded.markRead(id: t1.id)
        XCTAssertEqual(readUpdated?.hasUnread, false)

        // Legacy AgentConversation snapshot migration
        let legacySnapshot = LegacyAgentConversationSnapshot(
            id: UUID(),
            projectID: projectA,
            repoRootPath: repoDir.path,
            kind: .review,
            title: "Legacy Review",
            provider: .claude,
            model: "claude-sonnet",
            toolAccess: .readOnly,
            remoteSessionID: "sess-legacy",
            turns: [
                LegacyAgentConversationSnapshot.Turn(
                    id: UUID(),
                    userPromptDisplay: "Review this",
                    fullPrompt: nil,
                    thinking: "Checking diff",
                    toolCalls: [
                        AgentToolCallRecord(id: "tc1", title: "git diff", kind: "read", input: nil, status: "completed", output: "ok"),
                    ],
                    statusNotes: ["Done"],
                    assistantText: "Looks good.",
                    status: .completed,
                    startedAt: Date(),
                    finishedAt: Date()
                ),
            ],
            createdAt: Date()
        )
        let migrated = try await reloaded.importLegacyConversation(legacySnapshot)
        XCTAssertEqual(migrated.origin, .review)
        XCTAssertEqual(migrated.providerSessionID, "sess-legacy")
        XCTAssertEqual(migrated.turns.first?.assistantMarkdown, "Looks good.")
    }

    // MARK: - Queued Messages, Steer, Reorder, Interrupt & Event Stream

    func testQueuedDispatchSteerReorderInterruptAndEventBroadcast() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let createdThread = try await engine.execute(.createThread(
            id: nil,
            title: "Queue Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(createdThread)

        let stream = await engine.eventStream(for: thread.id)
        let collector = EventCollector()
        let listenTask = Task {
            for await event in stream {
                await collector.append(event)
            }
        }

        session.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "First turn",
            attachments: [],
            mode: .startImmediately
        ))

        try await waitUntil { await session.startedPrompts.count == 1 }

        // Steer active turn
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Focus on tests",
            attachments: [],
            mode: .steerActive
        ))
        let steered = await session.steeredPrompts
        XCTAssertEqual(steered, ["Focus on tests"])

        // Queue two follow-up messages, edit, reorder, remove one
        let rawAfterQ1 = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Queued A",
            attachments: [],
            mode: .queueAfterActive
        ))
        let afterQ1 = try XCTUnwrap(rawAfterQ1)
        let q1ID = try XCTUnwrap(afterQ1.queuedMessages.first?.id)

        let rawAfterQ2 = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Queued B",
            attachments: [],
            mode: .queueAfterActive
        ))
        let afterQ2 = try XCTUnwrap(rawAfterQ2)
        let q2ID = try XCTUnwrap(afterQ2.queuedMessages.last?.id)

        _ = try await engine.execute(.editQueuedMessage(threadID: thread.id, messageID: q1ID, text: "Queued A Edited"))
        let rawReordered = try await engine.execute(.reorderQueuedMessage(threadID: thread.id, messageID: q2ID, toIndex: 0))
        let reordered = try XCTUnwrap(rawReordered)
        XCTAssertEqual(reordered.queuedMessages.map(\.text), ["Queued B", "Queued A Edited"])

        _ = try await engine.execute(.removeQueuedMessage(threadID: thread.id, messageID: q1ID))

        // Release first turn -> should auto-dequeue "Queued B" and run it!
        session.holdPromptGate = false
        session.releaseCurrentPrompt()

        try await waitUntil { await session.startedPrompts.count == 2 }
        try await waitUntil {
            let current = await engine.thread(id: thread.id)
            return current?.isRunning == false && current?.turns.count == 2
        }

        let rawFinalThread = await engine.thread(id: thread.id)
        let finalThread = try XCTUnwrap(rawFinalThread)
        XCTAssertEqual(finalThread.turns.map(\.userMessage), ["First turn", "Queued B"])
        XCTAssertTrue(finalThread.queuedMessages.isEmpty)
        XCTAssertEqual(finalThread.turns[0].status, .completed)
        XCTAssertEqual(finalThread.turns[1].status, .completed)

        // Now test interruptRun(clearQueue: true)
        session.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Interruptible turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await session.startedPrompts.count == 3 }
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Should be cleared",
            attachments: [],
            mode: .queueAfterActive
        ))
        let rawInterrupted = try await engine.execute(.interruptRun(threadID: thread.id, clearQueue: true))
        let interrupted = try XCTUnwrap(rawInterrupted)
        XCTAssertFalse(interrupted.isRunning)
        XCTAssertTrue(interrupted.queuedMessages.isEmpty)
        XCTAssertEqual(interrupted.turns.last?.status, .cancelled)

        listenTask.cancel()
        let recordedEvents = await collector.events
        XCTAssertTrue(recordedEvents.contains { if case .turnStarted = $0 { return true }; return false })
        XCTAssertTrue(recordedEvents.contains { if case .turnFinished = $0 { return true }; return false })
    }

    // MARK: - CheckedContinuation Runtime Request Resolution

    func testCheckedContinuationPermissionAndUserInputResolution() async throws {
        let session = MockProviderSession(provider: .claude)
        session.emitPermissionRequest = true
        let driver = MockProviderDriver(kind: .claude, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        session.engineBridge = engine

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Permission Test",
            origin: .t3Connect,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .claude),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Run tool needing approval",
            attachments: [],
            mode: .startImmediately
        ))

        try await waitUntil {
            guard let t = await engine.thread(id: thread.id) else { return false }
            return t.latestTurnStatus == .waitingApproval
        }

        // Resolve from another concurrent task (simulating desktop UI or t3-connect client)
        let resolution = RuntimeRequestResolution(decision: .allowOnce, resolvedByClientID: "iphone-client")
        let rawUpdated = try await engine.execute(.resolveRuntimeRequest(
            threadID: thread.id,
            requestID: "perm-1",
            resolution: resolution
        ))
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertNotNil(updated)

        try await waitUntil {
            guard let t = await engine.thread(id: thread.id) else { return false }
            return !t.isRunning && t.latestTurnStatus == .completed
        }

        let rawCompleted = await engine.thread(id: thread.id)
        let completed = try XCTUnwrap(rawCompleted)
        let resolvedItem = completed.turns.first?.items.first {
            if case .runtimeRequest(let id, _, _, _, let res) = $0.kind {
                return id == "perm-1" && res?.decision == .allowOnce
            }
            return false
        }
        XCTAssertNotNil(resolvedItem)
        let forwardedDecision = await session.lastPermissionDecision
        XCTAssertEqual(forwardedDecision, .allowOnce)
    }

    // MARK: - Fork Thread

    func testForkThreadCopiesUpToTurnAndBindsNewWorktree() async throws {
        let session = MockProviderSession(provider: .codex)
        let driver = MockProviderDriver(kind: .codex, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawSource = try await engine.execute(.createThread(
            id: nil,
            title: "Source",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .codex),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let source = try XCTUnwrap(rawSource)

        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: source.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let rawRefreshedSource = await engine.thread(id: source.id)
        let refreshedSource = try XCTUnwrap(rawRefreshedSource)
        let firstTurnID = refreshedSource.turns[0].id
        let altWorktree = tempRoot.appendingPathComponent("alt-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: altWorktree, withIntermediateDirectories: true)

        let rawForked = try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: firstTurnID,
            newWorktreePath: altWorktree.path
        ))
        let forked = try XCTUnwrap(rawForked)

        XCTAssertEqual(forked.turns.count, 1)
        XCTAssertEqual(forked.turns[0].id, firstTurnID)
        XCTAssertEqual(forked.worktreePath, altWorktree.path)
        XCTAssertNil(forked.providerSessionID)
    }

    // MARK: - CheckpointService Temp-Index Snapshot & FilesOnly vs Full Rollback

    func testCheckpointTempIndexPreservesRealIndexAndSupportsFilesOnlyAndFullRollback() async throws {
        // Prepare a pre-existing staged change + pre-existing untracked file before Turn 1
        try writeRepoFile("README.md", "# Staged by user\n")
        try git("add", "README.md")
        try writeRepoFile("notes-preexisting.txt", "keep me\n")

        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 1 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("agent created 1\n".utf8).write(to: repoDir.appendingPathComponent("agent1.txt"))
            } else if prompt == "Turn 2 mutation" {
                try Data("let version = 3\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("modified by turn 2\n".utf8).write(to: repoDir.appendingPathComponent("notes-preexisting.txt"))
                try Data("agent created 2\n".utf8).write(to: repoDir.appendingPathComponent("agent2.txt"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Checkpoint Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        // Run Turn 1
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        // User's staged README.md in real index must still be staged (not polluted with agent1.txt or notes-preexisting.txt)
        let stagedAfterCapture = try await Git.runString(["diff", "--cached", "--name-only"], in: repoDir)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(stagedAfterCapture, ["README.md"])

        // Run Turn 2
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let rawAfterTwoTurns = await engine.thread(id: thread.id)
        let afterTwoTurns = try XCTUnwrap(rawAfterTwoTurns)
        let turn2ID = afterTwoTurns.turns[1].id
        let turn1ID = afterTwoTurns.turns[0].id

        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 3\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("agent2.txt").path))

        // Rollback Turn 2 with filesOnly = true: restores files to pre-Turn-2 state while keeping both turns
        let rawFilesOnly = try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn2ID,
            filesOnly: true
        ))
        let filesOnlyResult = try XCTUnwrap(rawFilesOnly)
        XCTAssertEqual(filesOnlyResult.turns.count, 2)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 2\n")
        XCTAssertEqual(try readRepoFile("notes-preexisting.txt"), "keep me\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("agent1.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("agent2.txt").path))

        // Full rollback to Turn 1 (filesOnly = false): restores files to pre-Turn-1 state AND truncates turns from Turn 1 onward
        let rawFullRollback = try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn1ID,
            filesOnly: false
        ))
        let fullRollbackResult = try XCTUnwrap(rawFullRollback)
        XCTAssertTrue(fullRollbackResult.turns.isEmpty)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
        XCTAssertEqual(try readRepoFile("README.md"), "# Staged by user\n")
        XCTAssertEqual(try readRepoFile("notes-preexisting.txt"), "keep me\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("agent1.txt").path))
    }

    // MARK: - Restart Active & AppStore Guard

    func testRestartActiveInterruptsAndStartsReplacementTurn() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Restart Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        session.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Slow first turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await session.startedPrompts.count == 1 }

        session.holdPromptGate = false
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Replacement turn",
            attachments: [],
            mode: .restartActive
        ))

        try await waitUntil {
            let current = await engine.thread(id: thread.id)
            return current?.isRunning == false && current?.turns.count == 2
        }

        let rawFinal = await engine.thread(id: thread.id)
        let final = try XCTUnwrap(rawFinal)
        XCTAssertEqual(final.turns[0].status, .cancelled)
        XCTAssertEqual(final.turns[1].status, .completed)
        XCTAssertEqual(final.turns[1].userMessage, "Replacement turn")
    }

    func testDispatchBlockedInAppStoreEdition() async throws {
        let previousEdition = AppEnvironment.edition
        AppEnvironment.edition = .appStore
        defer { AppEnvironment.edition = previousEdition }

        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "AppStore Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .readOnly,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        do {
            _ = try await engine.execute(.dispatchMessage(
                threadID: thread.id,
                text: "Should fail",
                attachments: [],
                mode: .startImmediately
            ))
            XCTFail("Expected unsupportedInAppStore error")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .unsupportedInAppStore)
        }
    }

    // MARK: - Telemetry Merge, TTFT, Settled State, Rewind & ChangedFiles

    func testFirstTokenLatencyAndUsageMergePreservesContextWindow() async throws {
        let session = MockProviderSession(provider: .agy)
        session.customUsageSequence = [
            MessageTraceUsage(contextWindowTokens: 1_048_576, usedContextTokens: 9_811),
            MessageTraceUsage(inputTokens: 9_000, outputTokens: 500, cachedInputTokens: 6_000, totalTokens: 9_500),
        ]
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Telemetry Merge",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-neon"),
            runtimeMode: .readOnly,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Check telemetry",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let rawFinalThread = await engine.thread(id: thread.id)
        let finalThread = try XCTUnwrap(rawFinalThread)
        let trace = try XCTUnwrap(finalThread.turns.first?.trace)
        XCTAssertNotNil(trace.firstTokenLatencyMs)
        XCTAssertEqual(trace.usedContextTokens, 9_811)
        XCTAssertEqual(trace.contextWindowTokens, 1_048_576)
        XCTAssertEqual(trace.inputTokens, 9_000)
        XCTAssertEqual(trace.outputTokens, 500)
        XCTAssertEqual(trace.cachedInputTokens, 6_000)
        XCTAssertEqual(trace.totalTokens, 9_500)
        let ctxUsage = try XCTUnwrap(finalThread.latestContextUsage)
        XCTAssertEqual(ctxUsage.used, 9_811)
        XCTAssertEqual(ctxUsage.limit, 1_048_576)
    }

    func testSetThreadSettledAutoUnsettleAndPersona() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Settle Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .readOnly,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(created)

        _ = try await engine.execute(.setThreadPersona(threadID: thread.id, personaID: "architect"))
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        // Even while unread, settling clears hasUnread and marks thread settled.
        let rawSettled = try await engine.execute(.setThreadSettled(threadID: thread.id, settled: true))
        let settled = try XCTUnwrap(rawSettled)
        XCTAssertTrue(settled.isSettled)
        XCTAssertFalse(settled.hasUnread)
        XCTAssertNotNil(settled.settledAt)
        XCTAssertEqual(settled.personaID, "architect")

        // Starting a new turn automatically unsettles the thread.
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }
        let rawAfterTurn2 = await engine.thread(id: thread.id)
        let afterTurn2 = try XCTUnwrap(rawAfterTurn2)
        XCTAssertEqual(afterTurn2.settledOverride, .active)
        XCTAssertFalse(afterTurn2.isSettled)
        XCTAssertNotNil(afterTurn2.unsettledAt)
    }

    func testRewindThreadConversationOnlyAndChangedFilesStats() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 1 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("agent created 1\n".utf8).write(to: repoDir.appendingPathComponent("agent1.txt"))
            } else if prompt == "Turn 2 mutation" {
                try Data("let version = 3\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("agent created 2\nline two\n".utf8).write(to: repoDir.appendingPathComponent("agent2.txt"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let rawCreated = try await engine.execute(.createThread(
            id: nil,
            title: "Rewind & ChangedFiles",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawCreated)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let rawAfterTurn1 = await engine.thread(id: thread.id)
        let afterTurn1 = try XCTUnwrap(rawAfterTurn1)
        let turn1Files = afterTurn1.turns[0].changedFiles
        XCTAssertEqual(Set(turn1Files.map(\.path)), ["agent1.txt", "src/App.swift"])
        let turn1Untracked = try XCTUnwrap(turn1Files.first(where: { $0.path == "agent1.txt" }))
        XCTAssertTrue(turn1Untracked.isUntracked)
        XCTAssertEqual(turn1Untracked.statusCode, "A")
        XCTAssertEqual(turn1Untracked.additions, 1)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let rawAfterTurn2 = await engine.thread(id: thread.id)
        let afterTurn2 = try XCTUnwrap(rawAfterTurn2)
        let turn1Frozen = afterTurn2.turns[0].changedFiles
        XCTAssertNotNil(turn1Frozen.first(where: { $0.path == "src/App.swift" })?.toTreeOID)
        let turn1FrozenUntracked = try XCTUnwrap(turn1Frozen.first(where: { $0.path == "agent1.txt" }))
        XCTAssertNotNil(turn1FrozenUntracked.toTreeOID)
        let turn1UntrackedReq = AppStore.turnChangedFileDiffRequest(for: turn1FrozenUntracked, repoRoot: repoDir)
        if case .commit(let hash, let parent) = turn1UntrackedReq.source {
            XCTAssertEqual(hash, turn1FrozenUntracked.toTreeOID)
            XCTAssertEqual(parent, turn1FrozenUntracked.fromTreeOID)
        } else {
            XCTFail("Expected historical untracked file with toTreeOID to use .commit diff source")
        }
        let turn1UntrackedDoc = await DiffLoader.load(turn1UntrackedReq)
        XCTAssertEqual(turn1UntrackedDoc.right.lines, ["agent created 1"])

        let turn2Files = afterTurn2.turns[1].changedFiles
        XCTAssertEqual(Set(turn2Files.map(\.path)), ["agent2.txt", "src/App.swift"])
        let turn2Untracked = try XCTUnwrap(turn2Files.first(where: { $0.path == "agent2.txt" }))
        XCTAssertEqual(turn2Untracked.additions, 2)

        // Aggregate changed files across both turns against Turn 1's snapshot
        let rawSnap1 = await checkpoints.snapshot(threadID: thread.id, turnID: afterTurn2.turns[0].id)
        let snap1 = try XCTUnwrap(rawSnap1)
        let aggregate = await checkpoints.computeAggregateChangedFiles(
            for: afterTurn2.turns,
            snapshotsByTurnID: [afterTurn2.turns[0].id: snap1],
            repoRoot: repoDir
        )
        XCTAssertEqual(Set(aggregate.map(\.path)), ["agent1.txt", "agent2.txt", "src/App.swift"])

        // Conversation-only rewind to Turn 2 removes Turn 2 from thread without touching disk files!
        let turn2ID = afterTurn2.turns[1].id
        let rawRewound = try await engine.execute(.rewindThread(threadID: thread.id, upToTurnID: turn2ID))
        let rewound = try XCTUnwrap(rawRewound)
        XCTAssertEqual(rewound.turns.count, 1)
        XCTAssertNil(rewound.providerSessionID)
        XCTAssertTrue(rewound.queuedMessages.isEmpty)
        let deletedTurn2Snapshot = await checkpoints.snapshot(threadID: thread.id, turnID: turn2ID)
        XCTAssertNil(deletedTurn2Snapshot)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 3\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("agent2.txt").path))
    }

    func testMessageTraceMergingAndAppStoreApplyDeltaPreservesFields() {
        var turn = AgentTurnRecord(userMessage: "Stream telemetry")
        AppStore.applyDelta(.messageDelta("Hello"), to: &turn)
        XCTAssertNotNil(turn.trace?.firstTokenLatencyMs)
        let capturedTTFT = turn.trace?.firstTokenLatencyMs

        AppStore.applyDelta(
            .usageUpdated(MessageTraceUsage(contextWindowTokens: 1_048_576, usedContextTokens: 9_811)),
            to: &turn
        )
        AppStore.applyDelta(
            .usageUpdated(MessageTraceUsage(inputTokens: 9_000, outputTokens: 500, cachedInputTokens: 6_000, totalTokens: 9_500)),
            to: &turn
        )

        XCTAssertEqual(turn.trace?.firstTokenLatencyMs, capturedTTFT)
        XCTAssertEqual(turn.trace?.contextWindowTokens, 1_048_576)
        XCTAssertEqual(turn.trace?.usedContextTokens, 9_811)
        XCTAssertEqual(turn.trace?.inputTokens, 9_000)
        XCTAssertEqual(turn.trace?.outputTokens, 500)
        XCTAssertEqual(turn.trace?.cachedInputTokens, 6_000)
        XCTAssertEqual(turn.trace?.totalTokens, 9_500)
    }

    // MARK: - Context Envelope & SideChat Inheritance

    func testPromptContextEnvelopeAndSideChatInheritance() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawParent = try await engine.execute(.createThread(
            id: nil,
            title: "Parent",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let parent = try XCTUnwrap(rawParent)
        _ = try await engine.execute(.setThreadPersona(threadID: parent.id, personaID: "architect"))

        let wrapped = AgentPromptContextEnvelope.wrap(
            context: "# Persona: Architect\nVerify diffs.",
            userMessage: "Check Store.swift"
        )
        _ = try await engine.execute(.dispatchMessage(
            threadID: parent.id,
            text: wrapped,
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: parent.id)?.isRunning == false }

        let rawUpdatedParent = await engine.thread(id: parent.id)
        let updatedParent = try XCTUnwrap(rawUpdatedParent)
        let turn = try XCTUnwrap(updatedParent.turns.first)
        XCTAssertEqual(turn.userMessage, "Check Store.swift")
        XCTAssertFalse(turn.userMessage.contains(AgentPromptContextEnvelope.startTag))
        let fullPrompt = try XCTUnwrap(turn.fullPrompt)
        XCTAssertTrue(fullPrompt.contains("# Persona: Architect"))
        XCTAssertTrue(fullPrompt.contains("Check Store.swift"))
        XCTAssertFalse(fullPrompt.contains(AgentPromptContextEnvelope.startTag))
        XCTAssertFalse(fullPrompt.contains(AgentPromptContextEnvelope.endTag))
        let sent = await session.startedPrompts
        XCTAssertEqual(sent.first, fullPrompt)

        let side = try await engine.createSideChatThread(
            parentThreadID: parent.id,
            quote: "func syncViewer()",
            personaID: nil
        )
        XCTAssertEqual(side.origin, .sideChat)
        XCTAssertEqual(side.parentThreadID, parent.id)
        XCTAssertEqual(side.sideChatSourceQuote, "func syncViewer()")
        XCTAssertEqual(side.repoRootPath, repoDir.path)
        XCTAssertEqual(side.worktreePath, repoDir.path)
        XCTAssertEqual(side.modelSelection, parent.modelSelection)
        XCTAssertEqual(side.personaID, "architect")
    }

    // MARK: - Helpers

    private func waitUntil(
        timeoutSeconds: TimeInterval = 5.0,
        condition: @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for async condition")
    }
}

// MARK: - Mocks

private actor EventCollector {
    var events: [OrchestrationEvent] = []
    func append(_ event: OrchestrationEvent) { events.append(event) }
}

private final class MockProviderDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp
    let session: MockProviderSession

    init(kind: T3ProviderKind, session: MockProviderSession) {
        self.kind = kind
        self.session = session
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        [ProviderModelDescriptor(id: "mock-model", name: "Mock Model", provider: kind, isDefault: true)]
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
}

private final class MockProviderSession: T3ProviderSession, @unchecked Sendable {
    let sessionID: String = "mock-session-\(UUID().uuidString)"
    let provider: T3ProviderKind

    private let lock = NSLock()
    private var _startedPrompts: [String] = []
    private var _steeredPrompts: [String] = []
    private var _lastPermissionDecision: RuntimeRequestDecision?
    private var promptContinuation: CheckedContinuation<Void, Error>?

    var holdPromptGate = false
    var emitPermissionRequest = false
    weak var engineBridge: OrchestrationEngine?
    var onSendMutation: (@Sendable (String) throws -> Void)?
    var customUsageSequence: [MessageTraceUsage]?

    init(provider: T3ProviderKind) {
        self.provider = provider
    }

    var startedPrompts: [String] {
        get async { lock.withLock { _startedPrompts } }
    }

    var steeredPrompts: [String] {
        get async { lock.withLock { _steeredPrompts } }
    }

    var lastPermissionDecision: RuntimeRequestDecision? {
        get async { lock.withLock { _lastPermissionDecision } }
    }

    func releaseCurrentPrompt() {
        lock.withLock {
            let cont = promptContinuation
            promptContinuation = nil
            cont?.resume()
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
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
        onDelta(.thinkingDelta("Reasoning..."))
        onDelta(.thinkingFinished(durationSeconds: 0.25))
        onDelta(.toolCallStarted(id: "tool-1", title: "Inspect", kind: "read", input: prompt, segmentKey: "seg-1"))

        if emitPermissionRequest, let engine = engineBridge {
            let threads = await engine.listThreads(includeArchived: true)
            if let threadID = threads.first?.id {
                onDelta(.permissionRequested(
                    id: "perm-1",
                    title: "Allow write?",
                    kind: "edit",
                    detail: "Modify file",
                    rawCommand: nil,
                    targetPaths: ["src/App.swift"]
                ))
                _ = await engine.awaitRuntimeRequestResolution(threadID: threadID, requestID: "perm-1")
            }
        }

        if holdPromptGate {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    lock.withLock {
                        if !holdPromptGate {
                            cont.resume()
                        } else {
                            promptContinuation = cont
                        }
                    }
                }
            } onCancel: {
                lock.withLock {
                    let cont = promptContinuation
                    promptContinuation = nil
                    cont?.resume(throwing: CancellationError())
                }
            }
        }

        if let onSendMutation {
            try onSendMutation(prompt)
        }

        onDelta(.toolCallUpdated(id: "tool-1", title: nil, status: .outputAvailable, input: nil, output: "ok"))
        onDelta(.messageDelta("Reply to \(prompt)"))
        if let customUsageSequence {
            for usage in customUsageSequence {
                onDelta(.usageUpdated(usage))
            }
        } else {
            onDelta(.usageUpdated(MessageTraceUsage(inputTokens: 100, outputTokens: 25, toolCallsCount: 1, stepsCount: 1)))
        }
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {
        lock.withLock { _steeredPrompts.append(prompt) }
    }

    func interrupt() async throws {
        lock.withLock {
            let cont = promptContinuation
            promptContinuation = nil
            cont?.resume(throwing: CancellationError())
        }
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        lock.withLock { _lastPermissionDecision = decision }
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}

    func updateModelSelection(_ selection: ModelSelection) async throws {}

    func close() async {}
}
