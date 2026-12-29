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
        let steeredThread = await engine.thread(id: thread.id)
        let steerItems = steeredThread?.turns.first?.items ?? []
        XCTAssertTrue(steerItems.contains { item in
            if case .userSteerMessage(let text, _, _, _) = item.kind {
                return text == "Focus on tests"
            }
            return false
        })
        XCTAssertFalse(steerItems.contains { item in
            if case .statusNote(let text, _) = item.kind {
                return text.hasPrefix("Steered:")
            }
            return false
        })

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

    func testRollbackFromNoEditTurnAggregatesAndRevertsSubsequentTurnChanges() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 2 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("turn 2 file\n".utf8).write(to: repoDir.appendingPathComponent("turn2-only.txt"))
            } else if prompt == "Turn 3 mutation" {
                try Data("let version = 3\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("turn 3 file\n".utf8).write(to: repoDir.appendingPathComponent("turn3-only.txt"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "No-Edit Turn Rollback Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 question only", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 3 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 3
        }

        let afterThreeTurns = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn1ID = afterThreeTurns.turns[0].id
        XCTAssertTrue(afterThreeTurns.turns[0].changedFiles.isEmpty)

        let scope = try XCTUnwrap(afterThreeTurns.rollbackScope(forTurnID: turn1ID))
        XCTAssertTrue(scope.canRollbackFiles)
        XCTAssertTrue(scope.includesSubsequentTurnChanges)
        XCTAssertEqual(
            Set(scope.affectedFiles.map(\.path)),
            Set(["src/App.swift", "turn2-only.txt", "turn3-only.txt"])
        )

        let target = try XCTUnwrap(RollbackFilesSheetTarget(
            thread: afterThreeTurns,
            turnID: turn1ID,
            repoRootPath: repoDir.path,
            rollbackConversationToo: true
        ))
        XCTAssertEqual(target.turnNumber, 1)
        XCTAssertTrue(target.includesSubsequentTurnChanges)
        XCTAssertEqual(
            Set(target.files.map(\.path)),
            Set(["src/App.swift", "turn2-only.txt", "turn3-only.txt"])
        )

        let rolledBack = try XCTUnwrap(try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn1ID,
            filesOnly: false
        )))
        XCTAssertTrue(rolledBack.turns.isEmpty)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("turn2-only.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("turn3-only.txt").path))
    }

    func testRollbackFromNoEditTurnWithMissingCheckpointFallsForwardToNextTurnSnapshot() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 2 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("added in turn 2\n".utf8).write(to: repoDir.appendingPathComponent("after-missing-ckpt.txt"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Missing Turn1 Checkpoint Rollback Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 no edits", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let afterTurn1 = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn1ID = afterTurn1.turns[0].id
        // Simulate Turn 1 checkpoint missing on disk (e.g. external turn, pruned, or previously settled)
        await checkpoints.deleteCheckpoint(threadID: thread.id, turnID: turn1ID)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let afterTurn2 = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn2ID = afterTurn2.turns[1].id
        XCTAssertEqual(afterTurn2.rollbackCheckpointCandidateTurnIDs(forTurnID: turn1ID), [turn1ID, turn2ID])

        let rolledBack = try XCTUnwrap(try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn1ID,
            filesOnly: false
        )))
        XCTAssertTrue(rolledBack.turns.isEmpty)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("after-missing-ckpt.txt").path))
    }

    func testRollbackScopeDoesNotBorrowLaterCheckpointWhenTargetTurnHasEditsWithoutCheckpoint() {
        let turn1 = AgentTurnRecord(
            id: UUID(),
            userMessage: "Turn 1 edited without checkpoint",
            checkpointID: nil,
            status: .completed,
            changedFiles: [TurnChangedFile(path: "a.swift", statusCode: "M", additions: 1, deletions: 0)]
        )
        let turn2 = AgentTurnRecord(
            id: UUID(),
            userMessage: "Turn 2 edited with checkpoint",
            checkpointID: UUID(),
            status: .completed,
            changedFiles: [TurnChangedFile(path: "b.swift", statusCode: "A", additions: 3, deletions: 0)]
        )
        let thread = AgentThreadRecord(
            id: UUID(),
            title: "Scope Guard",
            turns: [turn1, turn2]
        )

        let turn1Scope = thread.rollbackScope(forTurnID: turn1.id)
        XCTAssertEqual(turn1Scope?.checkpointCandidateTurnIDs, [turn1.id])
        XCTAssertEqual(turn1Scope?.canRollbackFiles, false)

        let turn2Scope = thread.rollbackScope(forTurnID: turn2.id)
        XCTAssertEqual(turn2Scope?.checkpointCandidateTurnIDs, [turn2.id])
        XCTAssertEqual(turn2Scope?.canRollbackFiles, true)
    }

    func testRollbackFromNoEditTurnFilesOnlyKeepsConversationAndClearsChanges() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 2 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
                try Data("turn 2 file\n".utf8).write(to: repoDir.appendingPathComponent("turn2-files-only.txt"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Files-Only No-Edit Turn Rollback",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 question", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let beforeRollback = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn1ID = beforeRollback.turns[0].id
        XCTAssertTrue(beforeRollback.canRollbackFiles(fromTurnID: turn1ID))

        let rolledBack = try XCTUnwrap(try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn1ID,
            filesOnly: true
        )))
        XCTAssertEqual(rolledBack.turns.count, 2)
        XCTAssertTrue(rolledBack.turns[0].changedFiles.isEmpty)
        XCTAssertTrue(rolledBack.turns[1].changedFiles.isEmpty)
        XCTAssertFalse(rolledBack.canRollbackFiles(fromTurnID: turn1ID))
        XCTAssertNil(RollbackFilesSheetTarget(
            thread: rolledBack,
            turnID: turn1ID,
            repoRootPath: repoDir.path,
            rollbackConversationToo: false
        ))
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("turn2-files-only.txt").path))
    }

    func testRollbackDoesNotFallbackToDifferentRepoAfterWorktreeRebind() async throws {
        let repoB = tempRoot.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let runGitInB: ([String]) throws -> Void = { args in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Git.executable)
            process.arguments = [
                "-c", "user.name=Dif Tests",
                "-c", "user.email=tests@example.invalid",
                "-c", "commit.gpgsign=false",
            ] + args
            process.currentDirectoryURL = repoB
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try runGitInB(["init", "-q", "-b", "main"])
        try Data("let b = 1\n".utf8).write(to: repoB.appendingPathComponent("B.swift"))
        try runGitInB(["add", "-A"])
        try runGitInB(["commit", "-q", "-m", "Initial B"])

        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { prompt in
            if prompt == "Turn 2 edit in B" {
                try Data("let b = 2\n".utf8).write(to: repoB.appendingPathComponent("B.swift"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Worktree Rebind Guard Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 in repo A", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        // User makes a local edit in repo A after Turn 1; it must never be touched after rebinding to repo B.
        try writeRepoFile("src/App.swift", "let version = 999 // user work in repo A\n")

        _ = try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: repoB.path,
            worktreePath: repoB.path
        ))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 edit in B", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let afterTwoTurns = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn1ID = afterTwoTurns.turns[0].id
        let turn2ID = afterTwoTurns.turns[1].id

        // Delete Turn 2's checkpoint in repo B so only Turn 1's repo A snapshot remains.
        await checkpoints.deleteCheckpoint(threadID: thread.id, turnID: turn2ID)

        do {
            _ = try await engine.execute(.rollbackCheckpoint(
                threadID: thread.id,
                turnID: turn1ID,
                filesOnly: true
            ))
            XCTFail("Expected rollback to fail instead of falling back to repo A snapshot")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1ID))
        }

        // Repo A must remain completely untouched, and repo B retains its file since rollback aborted safely.
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 999 // user work in repo A\n")
        XCTAssertEqual(try String(contentsOf: repoB.appendingPathComponent("B.swift"), encoding: .utf8), "let b = 2\n")
    }

    func testRollbackFromNoEditTurnSkipsUnrestorableSnapshotToNextTurn() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 2 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Unrestorable Snapshot Skip Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 no edits", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1ID = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0].id
        // Corrupt Turn 1 snapshot on disk with a non-existent tree OID and reload via fresh checkpoint service cache.
        let snapFile = checkpointsDir
            .appendingPathComponent(thread.id.uuidString, isDirectory: true)
            .appendingPathComponent(turn1ID.uuidString, isDirectory: true)
            .appendingPathComponent("snapshot.json", isDirectory: false)
        let originalData = try Data(contentsOf: snapFile)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: originalData) as? [String: Any])
        json["treeOID"] = "0000000000000000000000000000000000000000"
        let corruptedData = try JSONSerialization.data(withJSONObject: json)
        // Clear in-memory LRU entry first, then write the corrupted snapshot back to disk.
        await checkpoints.deleteCheckpoint(threadID: thread.id, turnID: turn1ID)
        try FileManager.default.createDirectory(at: snapFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try corruptedData.write(to: snapFile)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let rolledBack = try XCTUnwrap(try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn1ID,
            filesOnly: true
        )))
        XCTAssertEqual(rolledBack.turns.count, 2)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
    }

    func testCanRollbackFilesByTurnIndexMatchesScopeAndStopsAtInterveningEdits() {
        let editA = [TurnChangedFile(path: "a.swift", statusCode: "M", additions: 1, deletions: 0)]
        let editB = [TurnChangedFile(path: "b.swift", statusCode: "A", additions: 2, deletions: 0)]

        // Chain: T0(no-edit, no-ckpt) -> T1(edit, no-ckpt) -> T2(no-edit, ckpt) -> T3(edit, ckpt) -> T4(no-edit, ckpt)
        let turns: [AgentTurnRecord] = [
            AgentTurnRecord(id: UUID(), userMessage: "T0", checkpointID: nil, status: .completed, changedFiles: []),
            AgentTurnRecord(id: UUID(), userMessage: "T1", checkpointID: nil, status: .completed, changedFiles: editA),
            AgentTurnRecord(id: UUID(), userMessage: "T2", checkpointID: UUID(), status: .completed, changedFiles: []),
            AgentTurnRecord(id: UUID(), userMessage: "T3", checkpointID: UUID(), status: .completed, changedFiles: editB),
            AgentTurnRecord(id: UUID(), userMessage: "T4", checkpointID: UUID(), status: .completed, changedFiles: []),
        ]
        let thread = AgentThreadRecord(id: UUID(), title: "Chain Guard", turns: turns)

        let expected = [false, false, true, true, false]
        XCTAssertEqual(thread.canRollbackFilesByTurnIndex(), expected)
        for (idx, turn) in turns.enumerated() {
            XCTAssertEqual(thread.canRollbackFiles(atTurnIndex: idx), expected[idx])
            XCTAssertEqual(thread.canRollbackFiles(fromTurnID: turn.id), expected[idx])
            XCTAssertEqual(thread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, expected[idx])
        }
        // T0 must stop scanning at T1 (which has edits without checkpoint) and never borrow T2/T3.
        XCTAssertEqual(thread.rollbackCheckpointCandidateTurnIDs(forTurnID: turns[0].id), [turns[0].id, turns[1].id])
        XCTAssertNil(RollbackFilesSheetTarget(thread: thread, turnID: turns[0].id, repoRootPath: nil, rollbackConversationToo: false))
        XCTAssertNil(RollbackFilesSheetTarget(thread: thread, turnID: turns[4].id, repoRootPath: nil, rollbackConversationToo: false))
        XCTAssertNotNil(RollbackFilesSheetTarget(thread: thread, turnID: turns[2].id, repoRootPath: nil, rollbackConversationToo: false))
    }

    func testFilesOnlyRollbackInvalidatesStaleSubsequentCheckpointsAndPreventsResurrection() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            switch prompt {
            case "Turn 2 edit v2":
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
            case "Turn 3 edit v3":
                try Data("let version = 3\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
            case "Turn 4 edit other":
                try Data("other file\n".utf8).write(to: repoDir.appendingPathComponent("other.txt"))
            default:
                break
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Stale Checkpoint Resurrection Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        for (index, prompt) in ["Turn 1 no edits", "Turn 2 edit v2", "Turn 3 edit v3"].enumerated() {
            _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: prompt, attachments: [], mode: .startImmediately))
            try await waitUntil {
                let t = await engine.thread(id: thread.id)
                return t?.isRunning == false && t?.turns.count == index + 1
            }
        }

        let afterThree = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn2ID = afterThree.turns[1].id
        let turn3ID = afterThree.turns[2].id

        // Roll back Turn 2 filesOnly: restores App.swift to v1 and invalidates Turn 2 & Turn 3 stale checkpoints.
        let afterFilesOnly = try XCTUnwrap(try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn2ID,
            filesOnly: true
        )))
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
        XCTAssertNil(afterFilesOnly.turns[1].checkpointID)
        XCTAssertNil(afterFilesOnly.turns[2].checkpointID)
        let snap2After = await checkpoints.snapshot(threadID: thread.id, turnID: turn2ID)
        let snap3After = await checkpoints.snapshot(threadID: thread.id, turnID: turn3ID)
        XCTAssertNil(snap2After)
        XCTAssertNil(snap3After)

        // Turn 4 edits only other.txt. Rolling back from Turn 3 must use Turn 4's fresh checkpoint,
        // never resurrecting Turn 2's reverted v2 change to src/App.swift.
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 4 edit other", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 4
        }

        let afterTurn3Rollback = try XCTUnwrap(try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn3ID,
            filesOnly: true
        )))
        XCTAssertEqual(afterTurn3Rollback.turns.count, 4)
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("other.txt").path))
    }

    func testRollbackRefusesFallbackWhenExplicitWorkspaceIsNonGitOrDeleted() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Non-Git Rebind Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 in repo A", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1ID = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0].id
        try writeRepoFile("src/App.swift", "let version = 888 // local work in repo A\n")

        let nonGitDir = tempRoot.appendingPathComponent("plain-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: nonGitDir, withIntermediateDirectories: true)
        let reboundNonGit = try XCTUnwrap(try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: nonGitDir.path,
            worktreePath: nonGitDir.path
        )))
        XCTAssertNil(reboundNonGit.turns[0].checkpointID)

        do {
            _ = try await engine.execute(.rollbackCheckpoint(threadID: thread.id, turnID: turn1ID, filesOnly: true))
            XCTFail("Expected rollback to fail when rebound to a non-Git directory")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1ID))
        }
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 888 // local work in repo A\n")

        let deletedDir = tempRoot.appendingPathComponent("deleted-worktree", isDirectory: true)
        _ = try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: deletedDir.path,
            worktreePath: deletedDir.path
        ))
        do {
            _ = try await engine.execute(.rollbackCheckpoint(threadID: thread.id, turnID: turn1ID, filesOnly: true))
            XCTFail("Expected rollback to fail when rebound to a missing worktree")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1ID))
        }
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 888 // local work in repo A\n")
    }

    func testRollbackThrowsCheckpointNotFoundWhenAllCandidateSnapshotsAreUnrestorable() async throws {
        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 2 mutation" {
                try Data("let version = 2\n".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "All Corrupt Snapshots Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 no edits", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 mutation", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let afterTwo = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn1ID = afterTwo.turns[0].id
        let turn2ID = afterTwo.turns[1].id

        for turnID in [turn1ID, turn2ID] {
            let snapFile = checkpointsDir
                .appendingPathComponent(thread.id.uuidString, isDirectory: true)
                .appendingPathComponent(turnID.uuidString, isDirectory: true)
                .appendingPathComponent("snapshot.json", isDirectory: false)
            let originalData = try Data(contentsOf: snapFile)
            var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: originalData) as? [String: Any])
            json["treeOID"] = "0000000000000000000000000000000000000000"
            let corruptedData = try JSONSerialization.data(withJSONObject: json)
            await checkpoints.deleteCheckpoint(threadID: thread.id, turnID: turnID)
            try FileManager.default.createDirectory(at: snapFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try corruptedData.write(to: snapFile)
        }

        do {
            _ = try await engine.execute(.rollbackCheckpoint(threadID: thread.id, turnID: turn1ID, filesOnly: true))
            XCTFail("Expected checkpointNotFound when all candidate snapshots are unrestorable")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1ID))
        }
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 2\n")
    }

    func testTurnChangedFileMergeOrderedCancelsAddedThenDeletedAndKeepsScopeInSync() {
        let addedTmp = TurnChangedFile(path: "tmp.txt", statusCode: "A", additions: 5, deletions: 0, isUntracked: true)
        let modifiedTmp = TurnChangedFile(path: "tmp.txt", statusCode: "M", additions: 2, deletions: 1)
        let deletedTmp = TurnChangedFile(path: "tmp.txt", statusCode: "D", additions: 0, deletions: 6)
        let readdedTmp = TurnChangedFile(path: "tmp.txt", statusCode: "A", additions: 3, deletions: 0, isUntracked: true)

        XCTAssertTrue(TurnChangedFile.mergeOrdered([addedTmp, deletedTmp]).isEmpty)
        XCTAssertTrue(TurnChangedFile.mergeOrdered([addedTmp, modifiedTmp, deletedTmp]).isEmpty)
        XCTAssertEqual(TurnChangedFile.mergeOrdered([addedTmp, deletedTmp, readdedTmp]).map(\.statusCode), ["A"])

        // Pre-existing file deleted then re-added then deleted again remains "D".
        let delExisting = TurnChangedFile(path: "old.swift", statusCode: "D", additions: 0, deletions: 10)
        let addExisting = TurnChangedFile(path: "old.swift", statusCode: "A", additions: 8, deletions: 0)
        XCTAssertEqual(TurnChangedFile.mergeOrdered([delExisting, addExisting]).map(\.statusCode), ["M"])
        XCTAssertEqual(TurnChangedFile.mergeOrdered([delExisting, addExisting, delExisting]).map(\.statusCode), ["D"])

        let t0 = AgentTurnRecord(id: UUID(), userMessage: "T0", checkpointID: UUID(), status: .completed, changedFiles: [])
        let t1 = AgentTurnRecord(id: UUID(), userMessage: "T1", checkpointID: UUID(), status: .completed, changedFiles: [addedTmp])
        let t2 = AgentTurnRecord(id: UUID(), userMessage: "T2", checkpointID: UUID(), status: .completed, changedFiles: [deletedTmp])
        let thread = AgentThreadRecord(id: UUID(), title: "Cancel Test", turns: [t0, t1, t2])

        let expected = [false, false, true]
        XCTAssertEqual(thread.canRollbackFilesByTurnIndex(), expected)
        for (idx, turn) in thread.turns.enumerated() {
            XCTAssertEqual(thread.canRollbackFiles(atTurnIndex: idx), expected[idx])
            XCTAssertEqual(thread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, expected[idx])
        }

        // Pre-existing deletion without prior addition stays on fast path and matches rollbackScope.
        let editA = TurnChangedFile(path: "a.swift", statusCode: "M", additions: 1, deletions: 0)
        let preDelThread = AgentThreadRecord(
            id: UUID(),
            title: "Preexisting Delete + Cancelled Subsequent",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "P0", checkpointID: UUID(), status: .completed, changedFiles: [delExisting]),
                AgentTurnRecord(id: UUID(), userMessage: "P1", checkpointID: UUID(), status: .completed, changedFiles: [editA]),
                AgentTurnRecord(id: UUID(), userMessage: "P2", checkpointID: UUID(), status: .completed, changedFiles: []),
            ]
        )
        let preDelExpected = [true, true, false]
        XCTAssertEqual(preDelThread.canRollbackFilesByTurnIndex(), preDelExpected)
        for (idx, turn) in preDelThread.turns.enumerated() {
            XCTAssertEqual(preDelThread.canRollbackFiles(atTurnIndex: idx), preDelExpected[idx])
            XCTAssertEqual(preDelThread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, preDelExpected[idx])
        }

        // D -> A -> D on same path: idx 0 net is D (true), idx 1 net is empty (false), idx 2 net is D (true).
        let dadThread = AgentThreadRecord(
            id: UUID(),
            title: "DAD Chain",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "D0", checkpointID: UUID(), status: .completed, changedFiles: [delExisting]),
                AgentTurnRecord(id: UUID(), userMessage: "A1", checkpointID: UUID(), status: .completed, changedFiles: [addExisting]),
                AgentTurnRecord(id: UUID(), userMessage: "D2", checkpointID: UUID(), status: .completed, changedFiles: [delExisting]),
            ]
        )
        let dadExpected = [true, false, true]
        XCTAssertEqual(dadThread.canRollbackFilesByTurnIndex(), dadExpected)
        for (idx, turn) in dadThread.turns.enumerated() {
            XCTAssertEqual(dadThread.canRollbackFiles(atTurnIndex: idx), dadExpected[idx])
            XCTAssertEqual(dadThread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, dadExpected[idx])
        }

        // Subsequent turns that completely cancel out do not mark Turn 1 as including subsequent changes.
        let netSingleThread = AgentThreadRecord(
            id: UUID(),
            title: "Net Single Turn",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "E0", checkpointID: UUID(), status: .completed, changedFiles: [editA]),
                AgentTurnRecord(id: UUID(), userMessage: "A1", checkpointID: UUID(), status: .completed, changedFiles: [addedTmp]),
                AgentTurnRecord(id: UUID(), userMessage: "D2", checkpointID: UUID(), status: .completed, changedFiles: [deletedTmp]),
            ]
        )
        let netSingleScope = netSingleThread.rollbackScope(forTurnID: netSingleThread.turns[0].id)
        XCTAssertEqual(netSingleScope?.affectedFiles, [editA])
        XCTAssertEqual(netSingleScope?.includesSubsequentTurnChanges, false)
    }

    func testWorktreeRoundTripRebindDeletesDiskCheckpointsAndPreventsResurrection() async throws {
        let repoB = tempRoot.appendingPathComponent("repo-roundtrip-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let runGitInB: ([String]) throws -> Void = { args in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Git.executable)
            process.arguments = [
                "-c", "user.name=Dif Tests",
                "-c", "user.email=tests@example.invalid",
                "-c", "commit.gpgsign=false",
            ] + args
            process.currentDirectoryURL = repoB
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try runGitInB(["init", "-q", "-b", "main"])
        try Data("let b = 1\n".utf8).write(to: repoB.appendingPathComponent("B.swift"))
        try runGitInB(["add", "-A"])
        try runGitInB(["commit", "-q", "-m", "Initial B"])

        let session = MockProviderSession(provider: .agy)
        session.onSendMutation = { [repoDir = self.repoDir!] prompt in
            if prompt == "Turn 2 edit other in A" {
                try Data("other file\n".utf8).write(to: repoDir.appendingPathComponent("other-after-return.txt"))
            }
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Round-Trip Worktree Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 no edits in A", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1ID = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0].id

        // Switch A -> B: both metadata and disk checkpoint for Turn 1 must be cleared.
        let afterSwitchToB = try XCTUnwrap(try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: repoB.path,
            worktreePath: repoB.path
        )))
        XCTAssertNil(afterSwitchToB.turns[0].checkpointID)
        let snap1AfterSwitchToB = await checkpoints.snapshot(threadID: thread.id, turnID: turn1ID)
        XCTAssertNil(snap1AfterSwitchToB)

        // User performs local work in repo A while thread is bound to repo B.
        try writeRepoFile("src/App.swift", "let version = 999 // local work in A\n")

        // Switch B -> A and run Turn 2 editing an unrelated file.
        _ = try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path
        ))
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2 edit other in A", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        // Rolling back from Turn 1 must use Turn 2's fresh snapshot (preserving local work in App.swift),
        // never resurrecting Turn 1's pre-switch snapshot from before the B detour.
        _ = try await engine.execute(.rollbackCheckpoint(
            threadID: thread.id,
            turnID: turn1ID,
            filesOnly: true
        ))
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 999 // local work in A\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("other-after-return.txt").path))
    }

    func testEmptyWorktreePathNormalizationAndMetadataWorktreeSwitchInvalidateCheckpoints() async throws {
        let otherDir = tempRoot.appendingPathComponent("other-workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Empty Worktree Path Normalization",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: "",
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1 = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0]
        XCTAssertNotNil(turn1.checkpointID)

        // Re-binding with empty worktreePath and the same repoRootPath is not a workspace switch.
        let sameWorkspace = try XCTUnwrap(try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: "   "
        )))
        XCTAssertNil(sameWorkspace.worktreePath)
        XCTAssertEqual(sameWorkspace.turns[0].checkpointID, turn1.checkpointID)

        // Switching via updateThreadMetadata(updateWorktreePath: true) clears metadata and disk snapshot.
        let metadataSwitched = try XCTUnwrap(try await engine.execute(.updateThreadMetadata(
            threadID: thread.id,
            title: nil,
            updateBranch: false,
            branch: nil,
            updateWorktreePath: true,
            worktreePath: otherDir.path
        )))
        XCTAssertNil(metadataSwitched.turns[0].checkpointID)
        let snapAfterMetadataSwitch = await checkpoints.snapshot(threadID: thread.id, turnID: turn1.id)
        XCTAssertNil(snapAfterMetadataSwitch)

        // Switching via setThreadWorktree with empty worktreePath to a different repoRootPath also clears.
        _ = try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: ""
        ))
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        let turn2 = try XCTUnwrap(await engine.thread(id: thread.id)).turns[1]
        XCTAssertNotNil(turn2.checkpointID)

        let switchedViaEmptyWorktree = try XCTUnwrap(try await engine.execute(.setThreadWorktree(
            threadID: thread.id,
            projectID: nil,
            repoRootPath: otherDir.path,
            worktreePath: ""
        )))
        XCTAssertNil(switchedViaEmptyWorktree.turns[1].checkpointID)
        let snap2AfterSwitch = await checkpoints.snapshot(threadID: thread.id, turnID: turn2.id)
        XCTAssertNil(snap2AfterSwitch)
    }

    func testUpdateThreadMetadataRejectsWorktreeSwitchWhileRunningButAllowsTitleAndSamePath() async throws {
        let otherDir = tempRoot.appendingPathComponent("busy-switch-other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let session = MockProviderSession(provider: .agy)
        session.holdPromptGate = true
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Busy Metadata Switch Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Running turn", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == true && t?.turns.count == 1
        }

        // Switching to a different worktree while running must throw threadBusy and leave state untouched.
        do {
            _ = try await engine.execute(.updateThreadMetadata(
                threadID: thread.id,
                title: "Should Not Apply",
                updateBranch: false,
                branch: nil,
                updateWorktreePath: true,
                worktreePath: otherDir.path
            ))
            XCTFail("Expected threadBusy when switching worktree via updateThreadMetadata during active run")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .threadBusy(thread.id))
        }

        // Updating title or passing the same canonical worktree path while running remains allowed.
        let renamedWhileRunning = try XCTUnwrap(try await engine.execute(.updateThreadMetadata(
            threadID: thread.id,
            title: "Renamed During Run",
            updateBranch: false,
            branch: nil,
            updateWorktreePath: true,
            worktreePath: repoDir.path
        )))
        XCTAssertEqual(renamedWhileRunning.title, "Renamed During Run")
        XCTAssertEqual(renamedWhileRunning.worktreePath, repoDir.path)

        session.releaseCurrentPrompt()
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1ID = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0].id

        let switchedAfterIdle = try XCTUnwrap(try await engine.execute(.updateThreadMetadata(
            threadID: thread.id,
            title: nil,
            updateBranch: false,
            branch: nil,
            updateWorktreePath: true,
            worktreePath: otherDir.path
        )))
        XCTAssertEqual(switchedAfterIdle.worktreePath, otherDir.path)
        XCTAssertNil(switchedAfterIdle.providerSessionID)
        XCTAssertEqual(switchedAfterIdle.pendingSessionRebuildReason, "worktree_changed")
        XCTAssertNil(switchedAfterIdle.turns[0].checkpointID)
        let deletedSnap = await checkpoints.snapshot(threadID: thread.id, turnID: turn1ID)
        XCTAssertNil(deletedSnap)
    }

    func testResolveRollbackSnapshotRejectsRetainedCrossRepoSnapshotAndMissingGitRoot() async throws {
        let repoB = tempRoot.appendingPathComponent("repo-retained-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let runGitInB: ([String]) throws -> Void = { args in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Git.executable)
            process.arguments = [
                "-c", "user.name=Dif Tests",
                "-c", "user.email=tests@example.invalid",
                "-c", "commit.gpgsign=false",
            ] + args
            process.currentDirectoryURL = repoB
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try runGitInB(["init", "-q", "-b", "main"])
        try Data("let b = 1\n".utf8).write(to: repoB.appendingPathComponent("B.swift"))
        try runGitInB(["add", "-A"])
        try runGitInB(["commit", "-q", "-m", "Initial B"])

        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, checkpoints, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Retained Snapshot Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1 in A", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1 = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0]
        XCTAssertNotNil(turn1.checkpointID)
        try writeRepoFile("src/App.swift", "let version = 777 // preserve repo A\n")

        // Mutate persisted store directly so Turn 1 retains its repo A checkpointID & disk snapshot while pointing to repo B.
        _ = try await store.mutate(id: thread.id) { record in
            record.repoRootPath = repoB.path
            record.worktreePath = repoB.path
        }
        let retainedSnap = await checkpoints.snapshot(threadID: thread.id, turnID: turn1.id)
        XCTAssertNotNil(retainedSnap)

        do {
            _ = try await engine.execute(.rollbackCheckpoint(threadID: thread.id, turnID: turn1.id, filesOnly: true))
            XCTFail("Expected matchesExpectedRoot guard to reject cross-repo snapshot")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1.id))
        }
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 777 // preserve repo A\n")

        // Point thread to a missing directory while Turn 1 still retains checkpointID and disk snapshot.
        let missingDir = tempRoot.appendingPathComponent("vanished-worktree", isDirectory: true)
        _ = try await store.mutate(id: thread.id) { record in
            record.repoRootPath = missingDir.path
            record.worktreePath = missingDir.path
        }
        do {
            _ = try await engine.execute(.rollbackCheckpoint(threadID: thread.id, turnID: turn1.id, filesOnly: true))
            XCTFail("Expected explicit-workspace guard to reject rollback when bound directory is missing")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1.id))
        }
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 777 // preserve repo A\n")
    }

    func testInitialUnboundThreadRebindInvalidatesHistoricalCheckpoints() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, checkpoints, engine) = makeEngine(driver: driver)

        let threadID = UUID()
        let turn1ID = UUID()
        let snap = try await checkpoints.capture(threadID: threadID, turnID: turn1ID, repoRoot: repoDir)
        let record = AgentThreadRecord(
            id: threadID,
            title: "Unbound Thread",
            repoRootPath: nil,
            worktreePath: nil,
            turns: [
                AgentTurnRecord(
                    id: turn1ID,
                    userMessage: "Turn 1",
                    checkpointID: snap.id,
                    status: .completed,
                    changedFiles: []
                )
            ]
        )
        try await store.save(record)

        let rebound = try XCTUnwrap(try await engine.execute(.setThreadWorktree(
            threadID: threadID,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path
        )))
        XCTAssertNil(rebound.turns[0].checkpointID)
        let snapAfterBind = await checkpoints.snapshot(threadID: threadID, turnID: turn1ID)
        XCTAssertNil(snapAfterBind)
    }

    func testMergeOrderedPropagatesRenameChainsAndMatchesFastRollbackFlags() {
        let addA = TurnChangedFile(path: "a.txt", statusCode: "A", additions: 4, deletions: 0, isUntracked: true)
        let renameAB = TurnChangedFile(path: "b.txt", oldPath: "a.txt", statusCode: "R", additions: 1, deletions: 0)
        let renameBC = TurnChangedFile(path: "c.txt", oldPath: "b.txt", statusCode: "R", additions: 0, deletions: 0)
        let renameBA = TurnChangedFile(path: "a.txt", oldPath: "b.txt", statusCode: "R", additions: 2, deletions: 1)
        let delB = TurnChangedFile(path: "b.txt", statusCode: "D", additions: 0, deletions: 5)
        let modA = TurnChangedFile(path: "a.txt", statusCode: "M", additions: 3, deletions: 1)
        let modKeep = TurnChangedFile(path: "keep.swift", statusCode: "M", additions: 1, deletions: 0)

        // A(a) -> R(a->b) -> D(b) cancels completely.
        XCTAssertTrue(TurnChangedFile.mergeOrdered([addA, renameAB, delB]).isEmpty)

        // R(a->b) -> R(b->c) preserves original oldPath "a.txt".
        let chained = TurnChangedFile.mergeOrdered([renameAB, renameBC])
        XCTAssertEqual(chained.count, 1)
        XCTAssertEqual(chained[0].path, "c.txt")
        XCTAssertEqual(chained[0].oldPath, "a.txt")
        XCTAssertEqual(chained[0].statusCode, "R")

        // R(a->b) -> R(b->a) collapses back to M(a) with nil oldPath.
        let roundTrip = TurnChangedFile.mergeOrdered([renameAB, renameBA])
        XCTAssertEqual(roundTrip.count, 1)
        XCTAssertEqual(roundTrip[0].path, "a.txt")
        XCTAssertNil(roundTrip[0].oldPath)
        XCTAssertEqual(roundTrip[0].statusCode, "M")

        // M(a) -> R(a->b) merges into R(oldPath: a, path: b).
        let modThenRename = TurnChangedFile.mergeOrdered([modA, renameAB])
        XCTAssertEqual(modThenRename.count, 1)
        XCTAssertEqual(modThenRename[0].path, "b.txt")
        XCTAssertEqual(modThenRename[0].oldPath, "a.txt")
        XCTAssertEqual(modThenRename[0].statusCode, "R")
        XCTAssertEqual(modThenRename[0].additions, 4)

        // Cancel-at-tail with rename chain: T0(no-edit), T1(A a), T2(R a->b), T3(D b)
        let tailCancelThread = AgentThreadRecord(
            id: UUID(),
            title: "Rename Tail Cancel",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "T0", checkpointID: UUID(), status: .completed, changedFiles: []),
                AgentTurnRecord(id: UUID(), userMessage: "T1", checkpointID: UUID(), status: .completed, changedFiles: [addA]),
                AgentTurnRecord(id: UUID(), userMessage: "T2", checkpointID: UUID(), status: .completed, changedFiles: [renameAB]),
                AgentTurnRecord(id: UUID(), userMessage: "T3", checkpointID: UUID(), status: .completed, changedFiles: [delB]),
            ]
        )
        let expectedTail = [false, false, true, true]
        XCTAssertEqual(tailCancelThread.canRollbackFilesByTurnIndex(), expectedTail)
        for (idx, turn) in tailCancelThread.turns.enumerated() {
            XCTAssertEqual(tailCancelThread.canRollbackFiles(atTurnIndex: idx), expectedTail[idx])
            XCTAssertEqual(tailCancelThread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, expectedTail[idx])
        }

        // Cancel followed by surviving edit: fast-path pruning must still match rollbackScope for every turn.
        let postCancelEditThread = AgentThreadRecord(
            id: UUID(),
            title: "Post Cancel Edit",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "T0", checkpointID: nil, status: .completed, changedFiles: []),
                AgentTurnRecord(id: UUID(), userMessage: "T1", checkpointID: UUID(), status: .completed, changedFiles: [addA]),
                AgentTurnRecord(id: UUID(), userMessage: "T2", checkpointID: UUID(), status: .completed, changedFiles: [renameAB]),
                AgentTurnRecord(id: UUID(), userMessage: "T3", checkpointID: nil, status: .completed, changedFiles: [delB]),
                AgentTurnRecord(id: UUID(), userMessage: "T4", checkpointID: UUID(), status: .completed, changedFiles: [modKeep]),
            ]
        )
        let expectedPost = [true, true, true, false, true]
        XCTAssertEqual(postCancelEditThread.canRollbackFilesByTurnIndex(), expectedPost)
        for (idx, turn) in postCancelEditThread.turns.enumerated() {
            XCTAssertEqual(postCancelEditThread.canRollbackFiles(atTurnIndex: idx), expectedPost[idx])
            XCTAssertEqual(postCancelEditThread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, expectedPost[idx])
        }
    }

    func testMergeOrderedPreservesExistingFileOverwrittenByAddedRenameAndReducesRenamedDeletion() {
        let addA = TurnChangedFile(path: "a.txt", statusCode: "A", additions: 4, deletions: 0, fromTreeOID: "t0", toTreeOID: "t1", isUntracked: true)
        let modB = TurnChangedFile(path: "b.txt", statusCode: "M", additions: 2, deletions: 1, fromTreeOID: "t0", toTreeOID: "t1")
        let renameAB = TurnChangedFile(path: "b.txt", oldPath: "a.txt", statusCode: "R", additions: 1, deletions: 0, fromTreeOID: "t1", toTreeOID: "t2")
        let delB = TurnChangedFile(path: "b.txt", statusCode: "D", additions: 0, deletions: 5, fromTreeOID: "t2", toTreeOID: "t3")

        // Pre-existing b.txt modified, overwritten by newly added a.txt renamed to b.txt, then deleted -> must remain D(b.txt).
        let overwrittenThenDeleted = TurnChangedFile.mergeOrdered([addA, modB, renameAB, delB])
        XCTAssertEqual(overwrittenThenDeleted.count, 1)
        XCTAssertEqual(overwrittenThenDeleted[0].path, "b.txt")
        XCTAssertEqual(overwrittenThenDeleted[0].statusCode, "D")
        XCTAssertFalse(overwrittenThenDeleted[0].isUntracked)

        let overwriteThread = AgentThreadRecord(
            id: UUID(),
            title: "Overwrite Existing Then Delete",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "T0", checkpointID: UUID(), status: .completed, changedFiles: [addA, modB]),
                AgentTurnRecord(id: UUID(), userMessage: "T1", checkpointID: UUID(), status: .completed, changedFiles: [renameAB]),
                AgentTurnRecord(id: UUID(), userMessage: "T2", checkpointID: UUID(), status: .completed, changedFiles: [delB]),
            ]
        )
        XCTAssertEqual(overwriteThread.canRollbackFilesByTurnIndex(), [true, true, true])
        for (idx, turn) in overwriteThread.turns.enumerated() {
            XCTAssertEqual(overwriteThread.canRollbackFiles(atTurnIndex: idx), true)
            XCTAssertEqual(overwriteThread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, true)
        }

        // Pre-existing a.txt renamed to b.txt then b.txt deleted -> reduces to D(a.txt).
        let renamedThenDeleted = TurnChangedFile.mergeOrdered([renameAB, delB])
        XCTAssertEqual(renamedThenDeleted.count, 1)
        XCTAssertEqual(renamedThenDeleted[0].path, "a.txt")
        XCTAssertNil(renamedThenDeleted[0].oldPath)
        XCTAssertEqual(renamedThenDeleted[0].statusCode, "D")

        // Pre-existing a.txt renamed to b.txt, a.txt recreated, then b.txt deleted -> reduces to M(a.txt) with latest toTreeOID (including nil live working tree).
        let recreatedA = TurnChangedFile(path: "a.txt", statusCode: "A", additions: 7, deletions: 0, fromTreeOID: "t2", toTreeOID: "t2b", isUntracked: true)
        let renamedRecreatedDeleted = TurnChangedFile.mergeOrdered([renameAB, recreatedA, delB])
        XCTAssertEqual(renamedRecreatedDeleted.count, 1)
        XCTAssertEqual(renamedRecreatedDeleted[0].path, "a.txt")
        XCTAssertNil(renamedRecreatedDeleted[0].oldPath)
        XCTAssertEqual(renamedRecreatedDeleted[0].statusCode, "M")
        XCTAssertEqual(renamedRecreatedDeleted[0].toTreeOID, "t3")
        XCTAssertFalse(renamedRecreatedDeleted[0].isUntracked)

        let liveDelB = TurnChangedFile(path: "b.txt", statusCode: "D", additions: 0, deletions: 5, fromTreeOID: "t2", toTreeOID: nil)
        let renamedRecreatedLiveDeleted = TurnChangedFile.mergeOrdered([renameAB, recreatedA, liveDelB])
        XCTAssertEqual(renamedRecreatedLiveDeleted.count, 1)
        XCTAssertEqual(renamedRecreatedLiveDeleted[0].statusCode, "M")
        XCTAssertNil(renamedRecreatedLiveDeleted[0].toTreeOID)

        // R(x -> b) overwritten by R(a -> b) preserves deleted x.txt alongside R(a -> b).
        let renameXB = TurnChangedFile(path: "b.txt", oldPath: "x.txt", statusCode: "R", additions: 1, deletions: 0, fromTreeOID: "t0", toTreeOID: "t1")
        let overwriteRename = TurnChangedFile.mergeOrdered([renameXB, renameAB])
        XCTAssertEqual(overwriteRename.count, 2)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: overwriteRename.map { ($0.path, $0.statusCode) }), ["b.txt": "R", "x.txt": "D"])
        XCTAssertEqual(overwriteRename.first(where: { $0.path == "b.txt" })?.oldPath, "a.txt")

        // Pre-existing M(a) + M(b) -> R(a -> b) -> D(b) preserves both deleted pre-existing files [D(a), D(b)].
        let modA = TurnChangedFile(path: "a.txt", statusCode: "M", additions: 1, deletions: 0, fromTreeOID: "t0", toTreeOID: "t1")
        let bothExistingMovedAndDeleted = TurnChangedFile.mergeOrdered([modA, modB, renameAB, delB])
        XCTAssertEqual(bothExistingMovedAndDeleted.count, 2)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: bothExistingMovedAndDeleted.map { ($0.path, $0.statusCode) }), ["a.txt": "D", "b.txt": "D"])

        // Deterministic randomized equivalence guard between canRollbackFilesByTurnIndex, canRollbackFiles(atTurnIndex:), and rollbackScope.
        var rng: UInt64 = 0xDEADBEEF_CAFEBABE
        func nextInt(_ upper: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(upper))
        }
        let samplePaths = ["a.txt", "b.txt", "c.txt", "d.txt"]
        let sampleCodes = ["A", "M", "D", "R"]
        for trial in 0..<200 {
            let turnCount = 1 + nextInt(8)
            var turns: [AgentTurnRecord] = []
            for t in 0..<turnCount {
                let fileCount = nextInt(4)
                var files: [TurnChangedFile] = []
                for _ in 0..<fileCount {
                    let code = sampleCodes[nextInt(sampleCodes.count)]
                    let path = samplePaths[nextInt(samplePaths.count)]
                    if code == "R" {
                        let oldPath = samplePaths[nextInt(samplePaths.count)]
                        if oldPath != path {
                            files.append(TurnChangedFile(path: path, oldPath: oldPath, statusCode: "R", additions: 1, deletions: 0))
                        }
                    } else {
                        files.append(TurnChangedFile(path: path, statusCode: code, additions: 1, deletions: 0, isUntracked: code == "A"))
                    }
                }
                let ckpt: UUID? = nextInt(3) == 0 ? nil : UUID()
                turns.append(AgentTurnRecord(id: UUID(), userMessage: "T\(t)", checkpointID: ckpt, status: .completed, changedFiles: files))
            }
            let randomThread = AgentThreadRecord(id: UUID(), title: "Random \(trial)", turns: turns)
            let batchFlags = randomThread.canRollbackFilesByTurnIndex()
            for idx in turns.indices {
                let expectedFlag = randomThread.rollbackScope(atTurnIndex: idx)?.canRollbackFiles ?? false
                XCTAssertEqual(batchFlags[idx], expectedFlag, "Mismatch at trial \(trial) idx \(idx)")
                XCTAssertEqual(randomThread.canRollbackFiles(atTurnIndex: idx), expectedFlag, "Single mismatch at trial \(trial) idx \(idx)")
            }
        }

        // Surviving edit before a tail add-then-delete cancellation stays fast-path true for earlier turns.
        let modKeep = TurnChangedFile(path: "keep.swift", statusCode: "M", additions: 1, deletions: 0)
        let addTmp = TurnChangedFile(path: "tmp.txt", statusCode: "A", additions: 2, deletions: 0, isUntracked: true)
        let delTmp = TurnChangedFile(path: "tmp.txt", statusCode: "D", additions: 0, deletions: 2)
        let tailCancelAfterSurvivingThread = AgentThreadRecord(
            id: UUID(),
            title: "Surviving Before Tail Cancel",
            turns: [
                AgentTurnRecord(id: UUID(), userMessage: "T0", checkpointID: UUID(), status: .completed, changedFiles: []),
                AgentTurnRecord(id: UUID(), userMessage: "T1", checkpointID: UUID(), status: .completed, changedFiles: [modKeep]),
                AgentTurnRecord(id: UUID(), userMessage: "T2", checkpointID: UUID(), status: .completed, changedFiles: [addTmp]),
                AgentTurnRecord(id: UUID(), userMessage: "T3", checkpointID: UUID(), status: .completed, changedFiles: [delTmp]),
                AgentTurnRecord(id: UUID(), userMessage: "T4", checkpointID: UUID(), status: .completed, changedFiles: []),
            ]
        )
        let expectedSurviving = [true, true, false, true, false]
        XCTAssertEqual(tailCancelAfterSurvivingThread.canRollbackFilesByTurnIndex(), expectedSurviving)
        for (idx, turn) in tailCancelAfterSurvivingThread.turns.enumerated() {
            XCTAssertEqual(tailCancelAfterSurvivingThread.canRollbackFiles(atTurnIndex: idx), expectedSurviving[idx])
            XCTAssertEqual(tailCancelAfterSurvivingThread.rollbackScope(forTurnID: turn.id)?.canRollbackFiles, expectedSurviving[idx])
        }
    }

    func testUpdateThreadMetadataRejectsBindingUnboundRunningThreadToWorktree() async throws {
        let otherDir = tempRoot.appendingPathComponent("unbound-busy-other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let session = MockProviderSession(provider: .agy)
        session.holdPromptGate = true
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Unbound Busy Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Running unbound", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == true && t?.turns.count == 1
        }

        do {
            _ = try await engine.execute(.updateThreadMetadata(
                threadID: thread.id,
                title: "Should Not Mutate",
                updateBranch: false,
                branch: nil,
                updateWorktreePath: true,
                worktreePath: otherDir.path
            ))
            XCTFail("Expected threadBusy when binding an unbound running thread to a worktree")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .threadBusy(thread.id))
        }

        let duringRun = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(duringRun.title, "Unbound Busy Guard")
        XCTAssertNil(duringRun.worktreePath)

        session.releaseCurrentPrompt()
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
    }

    func testCheckpointIsRestorableReturnsFalseWhenUntrackedBackupFileIsMissing() async throws {
        let untrackedFile = repoDir.appendingPathComponent("preexisting-untracked.txt")
        try Data("untracked content\n".utf8).write(to: untrackedFile)

        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let threadID = UUID()
        let turnID = UUID()
        let snapshot = try await checkpoints.capture(threadID: threadID, turnID: turnID, repoRoot: repoDir)
        let restorableBefore = await checkpoints.isRestorable(snapshot)
        XCTAssertTrue(restorableBefore)

        let backupFile = checkpointsDir
            .appendingPathComponent(threadID.uuidString, isDirectory: true)
            .appendingPathComponent(turnID.uuidString, isDirectory: true)
            .appendingPathComponent("untracked", isDirectory: true)
            .appendingPathComponent("preexisting-untracked.txt", isDirectory: false)
        try FileManager.default.removeItem(at: backupFile)

        let restorableAfter = await checkpoints.isRestorable(snapshot)
        XCTAssertFalse(restorableAfter)
    }

    func testCheckpointIsRestorableHandlesCorruptManifestAndRelativeSymlinkBackup() async throws {
        // Relative/dangling symlink must be treated as restorable (lstat, not stat) and restored verbatim.
        let symlinkURL = repoDir.appendingPathComponent("relative-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: "../nonexistent-relative-target")

        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let threadID = UUID()
        let turnID = UUID()
        let snapshot = try await checkpoints.capture(threadID: threadID, turnID: turnID, repoRoot: repoDir)
        let restorableSymlink = await checkpoints.isRestorable(snapshot)
        XCTAssertTrue(restorableSymlink)

        // Remove symlink and verify rollback restores the symlink cleanly.
        try FileManager.default.removeItem(at: symlinkURL)
        try await checkpoints.rollback(checkpoint: snapshot)
        let restoredTarget = try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path)
        XCTAssertEqual(restoredTarget, "../nonexistent-relative-target")

        // Corrupting untracked-manifest.json must fail both isRestorable and rollback (never deleting untracked files).
        let manifestPath = try XCTUnwrap(snapshot.untrackedPatchPath)
        try Data("{not valid json".utf8).write(to: URL(fileURLWithPath: manifestPath))
        let restorableCorrupt = await checkpoints.isRestorable(snapshot)
        XCTAssertFalse(restorableCorrupt)
        do {
            try await checkpoints.rollback(checkpoint: snapshot)
            XCTFail("Expected rollback to fail when untracked manifest is corrupted")
        } catch is CheckpointService.Failure {
            // Expected failure
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path), "../nonexistent-relative-target")
    }

    func testUpdateThreadMetadataClearsStaleBranchOnWorktreeSwitchAndPrunesStaleCheckpointsOnFailedRollback() async throws {
        let otherDir = tempRoot.appendingPathComponent("branch-clear-other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, checkpoints, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Branch & Prune Guard",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1ID = try XCTUnwrap(await engine.thread(id: thread.id)).turns[0].id

        // Delete Turn 1 checkpoint on disk while metadata still has checkpointID; rollback should fail AND self-heal checkpointID.
        await checkpoints.deleteCheckpoint(threadID: thread.id, turnID: turn1ID)
        do {
            _ = try await engine.execute(.rollbackCheckpoint(threadID: thread.id, turnID: turn1ID, filesOnly: true))
            XCTFail("Expected checkpointNotFound")
        } catch let error as OrchestrationError {
            XCTAssertEqual(error, .checkpointNotFound(turn1ID))
        }
        let healed = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertNil(healed.turns[0].checkpointID)

        // Set a branch name, then switch worktreePath without updateBranch -> stale branch must be cleared.
        _ = try await engine.execute(.updateThreadMetadata(
            threadID: thread.id,
            title: nil,
            updateBranch: true,
            branch: "old-feature-branch",
            updateWorktreePath: false,
            worktreePath: nil
        ))
        let switched = try XCTUnwrap(try await engine.execute(.updateThreadMetadata(
            threadID: thread.id,
            title: nil,
            updateBranch: false,
            branch: nil,
            updateWorktreePath: true,
            worktreePath: otherDir.path
        )))
        XCTAssertNil(switched.branch)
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

        // Setting parent persona to noneID preserves "__none__" and propagates to new side chats.
        let updatedNone = try await engine.execute(.setThreadPersona(threadID: parent.id, personaID: AgentPersonaDefinition.noneID))
        XCTAssertEqual(updatedNone?.personaID, AgentPersonaDefinition.noneID)
        let noneSide = try await engine.createSideChatThread(
            parentThreadID: parent.id,
            quote: "none check",
            personaID: nil
        )
        XCTAssertEqual(noneSide.personaID, AgentPersonaDefinition.noneID)
    }

    func testSteerFallbackQueuesWhenBusyAndStartsImmediatelyWhenCompletedConcurrently() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Steer Fallback Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        // 1. Steer rejected while Turn 1 is still active -> queued cleanly and drained after Turn 1 finishes.
        session.holdPromptGate = true
        session.steerHandler = { _ in
            throw ProviderDriverError.protocolError(.agy, detail: "Steer busy")
        }
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Initial turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await session.startedPrompts.count == 1 }

        let queuedFallback = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Queued after steer decline",
            attachments: [],
            mode: .steerActive
        ))
        XCTAssertEqual(queuedFallback?.queuedMessages.map(\.text), ["Queued after steer decline"])

        session.holdPromptGate = false
        session.releaseCurrentPrompt()
        try await waitUntil {
            let current = await engine.thread(id: thread.id)
            return current?.isRunning == false && current?.turns.count == 2
        }
        let rawAfterDrain = await engine.thread(id: thread.id)
        let afterDrain = try XCTUnwrap(rawAfterDrain)
        XCTAssertEqual(afterDrain.turns.map(\.userMessage), ["Initial turn", "Queued after steer decline"])
        XCTAssertTrue(afterDrain.queuedMessages.isEmpty)

        // 2. Steer fails because the active turn finishes concurrently -> starts a fresh turn immediately.
        session.holdPromptGate = true
        session.steerHandler = { [weak session, weak engine] _ in
            session?.holdPromptGate = false
            session?.releaseCurrentPrompt()
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                if await engine?.thread(id: thread.id)?.isRunning == false { break }
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            throw ProviderDriverError.protocolError(.agy, detail: "Turn already completed")
        }
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Race turn 3",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await session.startedPrompts.count == 3 }

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Continuation turn 4",
            attachments: [],
            mode: .steerActive
        ))
        try await waitUntil {
            let current = await engine.thread(id: thread.id)
            return current?.isRunning == false && current?.turns.count == 4
        }
        let rawAfterRace = await engine.thread(id: thread.id)
        let afterRace = try XCTUnwrap(rawAfterRace)
        XCTAssertEqual(afterRace.turns.last?.userMessage, "Continuation turn 4")
        XCTAssertTrue(afterRace.queuedMessages.isEmpty)

        // 3. startImmediately while a turn is active queues behind the active turn instead of throwing threadBusy.
        session.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Active turn 5",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await session.startedPrompts.count == 5 }

        let queuedStart = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Queued turn 6 via startImmediately",
            attachments: [],
            mode: .startImmediately
        ))
        XCTAssertEqual(queuedStart?.queuedMessages.map(\.text), ["Queued turn 6 via startImmediately"])

        session.holdPromptGate = false
        session.releaseCurrentPrompt()
        try await waitUntil {
            let current = await engine.thread(id: thread.id)
            return current?.isRunning == false && current?.turns.count == 6
        }
        let afterStartQueue = await engine.thread(id: thread.id)
        XCTAssertEqual(afterStartQueue?.turns.last?.userMessage, "Queued turn 6 via startImmediately")
        XCTAssertTrue(afterStartQueue?.queuedMessages.isEmpty == true)
    }

    func testBusyDispatchPreservesQueuedModelSelectionAndSwitchesProviderOnDequeue() async throws {
        let agySession = MockProviderSession(provider: .agy)
        let agyDriver = MockProviderDriver(kind: .agy, session: agySession)
        let codexSession = MockProviderSession(provider: .codex)
        let codexDriver = MockProviderDriver(kind: .codex, session: codexSession)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Cross-provider Queue",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        agySession.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Run on agy",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await agySession.startedPrompts.count == 1 }

        let targetSelection = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")
        let afterQueue = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Follow up on codex",
            attachments: [],
            mode: .queueAfterActive,
            modelSelection: targetSelection
        ))
        XCTAssertEqual(afterQueue?.modelSelection.provider, .agy)
        XCTAssertEqual(afterQueue?.queuedMessages.first?.modelSelection, targetSelection)

        agySession.holdPromptGate = false
        agySession.releaseCurrentPrompt()
        try await waitUntil {
            let current = await engine.thread(id: thread.id)
            return current?.isRunning == false && current?.turns.count == 2
        }

        let codexPrompts = await codexSession.startedPrompts
        XCTAssertEqual(codexPrompts.count, 1)
        let finishedThread = await engine.thread(id: thread.id)
        XCTAssertEqual(finishedThread?.modelSelection, targetSelection)
        XCTAssertEqual(finishedThread?.providerInstanceID, "codex-default")
        XCTAssertEqual(finishedThread?.turns.last?.modelSelection, targetSelection)
        XCTAssertTrue(finishedThread?.queuedMessages.isEmpty == true)
    }

    func testRuntimeQuestionResolutionCompletesOpenQuestionToolCallAndSuppressesDuplicateTimelineCard() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)
        session.engineBridge = engine
        session.emitQuestionRequest = true

        let rawThread = try await engine.execute(.createThread(
            id: nil,
            title: "Question Tool Sync",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(rawThread)

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Ask me a choice",
            attachments: [],
            mode: .startImmediately
        ))

        try await waitUntil {
            await engine.thread(id: thread.id)?.latestTurnStatus == .waitingApproval
        }

        let rawWaiting = await engine.thread(id: thread.id)
        let waiting = try XCTUnwrap(rawWaiting)
        let waitingTurn = try XCTUnwrap(waiting.turns.first)

        // While ask_question is pending, timeline grouping hides the redundant raw JSON "Run ask_question" box.
        let pendingSegments = AlmaTimelineSegment.group(waitingTurn.items, isTurnActive: true)
        let hasVisibleAskTool = pendingSegments.contains { seg in
            if case let .item(it) = seg, case let .toolCall(_, title, _, _, _, _, _, _) = it.kind {
                return title.lowercased().contains("ask_question")
            }
            return false
        }
        XCTAssertFalse(hasVisibleAskTool)

        // Resolve with custom "Other" answer (no preset chosen) -> finishes ask_question tool call & continues turn!
        _ = try await engine.execute(.resolveRuntimeRequest(
            threadID: thread.id,
            requestID: "q-ask-1",
            resolution: RuntimeRequestResolution(
                decision: .submitAnswers,
                answers: ["q-single": ["Custom Answer"], "q-multi": ["Custom Multi"]]
            )
        ))

        try await waitUntil {
            await engine.thread(id: thread.id)?.isRunning == false
        }

        let rawFinal = await engine.thread(id: thread.id)
        let final = try XCTUnwrap(rawFinal)
        let finalTurn = try XCTUnwrap(final.turns.first)
        let askToolStatus: ToolCallStatus? = finalTurn.items.compactMap {
            if case let .toolCall(id, _, _, _, _, status, _, _) = $0.kind, id == "tc-ask-1" {
                return status
            }
            return nil
        }.first
        XCTAssertEqual(askToolStatus, .outputAvailable)
        let resolvedReq: RuntimeRequestResolution? = finalTurn.items.compactMap {
            if case let .runtimeRequest(id, _, _, _, res) = $0.kind, id == "q-ask-1" {
                return res
            }
            return nil
        }.first ?? nil
        XCTAssertEqual(resolvedReq?.decision, .submitAnswers)
        XCTAssertEqual(resolvedReq?.answers["q-single"], ["Custom Answer"])
    }

    func testSubagentChildThreadCreationTranscriptSyncAndTitlePropagation() async throws {
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-subagent-orch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let threadStore = ThreadStore(directoryURL: storeDir)
        let session = MockProviderSession(provider: .agy)
        session.customDeltaEmitter = { onDelta in
            onDelta(.toolCallStarted(id: "call_inv_1", title: "Running invoke_subagent", kind: "other", input: "{}", segmentKey: "other"))
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "call_inv_1",
                parentToolCallID: "call_inv_1",
                childSessionID: "b0e5d3d9-9137-4f86-ab6d-3b058b051812",
                title: "HelloWorld 测试助手",
                role: "HelloWorld 测试助手",
                agentType: "self",
                modelID: "gemini-4-hydrogen-high",
                status: .running,
                prompt: "请直接回复 helloworld"
            )))
            let snap = SubagentChildSnapshot(
                items: [
                    AgentTurnItem(kind: .thinking(text: "Replying directly as asked.", isStreaming: false, durationSeconds: 0.4)),
                    AgentTurnItem(kind: .toolCall(id: "c-tool-1", title: "send_message", kind: "other", input: "{}", output: "sent", status: .outputAvailable, segmentKey: "other", durationMs: 120)),
                    AgentTurnItem(kind: .markdown(text: "helloworld")),
                ],
                assistantMarkdown: "helloworld",
                thinkingText: "Replying directly as asked.",
                prompt: "请直接回复 helloworld",
                modelID: "gemini-4-hydrogen-high",
                usage: MessageTraceUsage(inputTokens: 1600, outputTokens: 13, cachedInputTokens: 400, totalTokens: 2013, toolCallsCount: 1, stepsCount: 1, durationMs: 1200),
                statusOverride: .completed,
                resultText: "helloworld"
            )
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "call_inv_1",
                parentToolCallID: "call_inv_1",
                childSessionID: "b0e5d3d9-9137-4f86-ab6d-3b058b051812",
                title: "HelloWorld 测试助手",
                role: "HelloWorld 测试助手",
                agentType: "self",
                modelID: "gemini-4-hydrogen-high",
                status: .completed,
                prompt: "请直接回复 helloworld",
                resultText: "helloworld",
                usage: snap.usage,
                durationMs: 1200
            )))
            onDelta(.subagentChildEvent(
                subagentID: "call_inv_1",
                childSessionID: "b0e5d3d9-9137-4f86-ab6d-3b058b051812",
                event: .snapshot(snap)
            ))
        }

        let driver = MockProviderDriver(kind: .agy, session: session)
        let engine = OrchestrationEngine(
            threadStore: threadStore,
            driverLookup: { _ in driver }
        )
        let collector = EventCollector()
        let stream = await engine.eventStream(for: nil)
        let listenTask = Task {
            for await event in stream { await collector.append(event) }
        }
        defer { listenTask.cancel() }

        let parent = try await engine.execute(.createThread(
            id: nil,
            title: "Main Session",
            origin: .chat,
            projectID: nil,
            repoRootPath: "/tmp",
            worktreePath: "/tmp",
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen-high"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let parentID = try XCTUnwrap(parent?.id)

        _ = try await engine.execute(.dispatchMessage(
            threadID: parentID,
            text: "Start subagent",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            guard let t = await engine.thread(id: parentID) else { return false }
            return !t.isRunning && !(t.subagentEntries.isEmpty)
        }

        let rawUpdatedParent = await engine.thread(id: parentID)
        let updatedParent = try XCTUnwrap(rawUpdatedParent)
        let entries = updatedParent.subagentEntries
        XCTAssertEqual(entries.count, 1)
        let entry = entries[0]
        XCTAssertEqual(entry.status, .completed)
        XCTAssertEqual(entry.resultText, "helloworld")
        XCTAssertEqual(entry.childSessionID, "b0e5d3d9-9137-4f86-ab6d-3b058b051812")
        let childID = try XCTUnwrap(entry.childThreadID)

        // Provisional raw `invoke_subagent` toolCall item must not duplicate alongside the .subagent card.
        let parentItems = updatedParent.turns.first?.items ?? []
        XCTAssertFalse(parentItems.contains { if case .toolCall(let tid, _, _, _, _, _, _, _) = $0.kind { return tid == "call_inv_1" }; return false })

        // Verify persisted child `.subagent` thread holds full conversation items.
        let rawChildThread = await engine.thread(id: childID)
        let childThread = try XCTUnwrap(rawChildThread)
        XCTAssertEqual(childThread.origin, .subagent)
        XCTAssertEqual(childThread.parentThreadID, parentID)
        XCTAssertFalse(childThread.isRunning)
        XCTAssertEqual(childThread.turns.count, 1)
        XCTAssertEqual(childThread.turns[0].userMessage, "请直接回复 helloworld")
        XCTAssertEqual(childThread.turns[0].assistantMarkdown, "helloworld")
        XCTAssertTrue(childThread.turns[0].items.contains { if case .thinking = $0.kind { return true }; return false })
        XCTAssertTrue(childThread.turns[0].items.contains { if case .toolCall(let tid, _, _, _, _, _, _, _) = $0.kind { return tid == "c-tool-1" }; return false })

        // Generated title update on child thread must propagate automatically to parent turn's `.subagent` card.
        try await engine.applyGeneratedThreadTitle(
            id: childID,
            title: "HelloWorld 输出验证",
            isManual: false,
            needsRefinement: false
        )
        let rawRenamedChild = await engine.thread(id: childID)
        let renamedChild = try XCTUnwrap(rawRenamedChild)
        XCTAssertEqual(renamedChild.title, "HelloWorld 输出验证")
        let rawParentAfterRename = await engine.thread(id: parentID)
        let parentAfterRename = try XCTUnwrap(rawParentAfterRename)
        XCTAssertEqual(parentAfterRename.subagentEntries.first?.title, "HelloWorld 输出验证")

        // Verify ViewModel visibility filtering & Cmd+W navigation from child `.subagent` back to `parent`.
        await MainActor.run {
            let vm = AgentWorkspaceViewModel()
            vm.threads = [parentAfterRename, renamedChild]
            vm.selectedThreadID = parentID
            XCTAssertEqual(vm.visibleThreads.map(\.id), [parentID])
            XCTAssertEqual(vm.unsettledThreads.map(\.id), [parentID])

            var selectedCallbackID: UUID?
            vm.onSelectThread = { selectedCallbackID = $0 }
            vm.selectedThreadID = childID
            XCTAssertTrue(vm.visibleThreads.contains(where: { $0.id == childID }))
            let outcome = vm.closeActiveSession()
            XCTAssertEqual(outcome, .closedSideChat)
            XCTAssertEqual(selectedCallbackID, parentID)
        }
    }

    func testAnyConversationSurfaceInteractionClearsUnreadDotAndMonitorBoundsFilter() async throws {
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-unread-click-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let threadStore = ThreadStore(directoryURL: storeDir)
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let engine = OrchestrationEngine(threadStore: threadStore, driverLookup: { _ in driver })

        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Unread Clear Session",
            origin: .chat,
            projectID: nil,
            repoRootPath: "/tmp",
            worktreePath: "/tmp",
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-4-hydrogen-high"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))
        let threadID = try XCTUnwrap(created?.id)
        _ = try await engine.execute(.dispatchMessage(
            threadID: threadID,
            text: "Run quick task",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            guard let t = await engine.thread(id: threadID) else { return false }
            return !t.isRunning
        }

        let rawFinished = await engine.thread(id: threadID)
        let finished = try XCTUnwrap(rawFinished)
        XCTAssertTrue(finished.hasUnread)

        await MainActor.run {
            var markedIDs: [UUID] = []
            let vm = AgentWorkspaceViewModel()
            vm.threads = [finished]
            vm.selectedThreadID = threadID
            vm.onMarkThreadRead = { id in
                markedIDs.append(id)
                if let idx = vm.threads.firstIndex(where: { $0.id == id }) {
                    vm.threads[idx].hasUnread = false
                }
            }
            vm.acknowledgeActiveThreadInteraction()
            XCTAssertEqual(markedIDs, [threadID])
            XCTAssertFalse(vm.threads[0].hasUnread)

            // Verify AppKit local click monitor geometry & side-button guards.
            let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
            XCTAssertTrue(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: 120, y: 240), bounds: bounds, sameWindow: true, isHidden: false))
            XCTAssertTrue(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: 120, y: 240), bounds: bounds, sameWindow: true, isHidden: false, buttonNumber: 2))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: 120, y: 240), bounds: bounds, sameWindow: true, isHidden: false, buttonNumber: 3))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: 120, y: 240), bounds: bounds, sameWindow: true, isHidden: false, buttonNumber: 4))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: 120, y: 240), bounds: bounds, sameWindow: false, isHidden: false))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: -5, y: 240), bounds: bounds, sameWindow: true, isHidden: false))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTrigger(locationInView: CGPoint(x: 120, y: 240), bounds: bounds, sameWindow: true, isHidden: true))

            // Verify AppKit local scroll monitor geometry, delta, and momentum guards.
            XCTAssertTrue(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: 120, y: 240),
                bounds: bounds,
                sameWindow: true,
                isHidden: false,
                deltaX: 0,
                deltaY: -2.0,
                isMomentum: false
            ))
            XCTAssertTrue(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: 120, y: 240),
                bounds: bounds,
                sameWindow: true,
                isHidden: false,
                deltaX: 1.5,
                deltaY: 0,
                isMomentum: false
            ))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: 120, y: 240),
                bounds: bounds,
                sameWindow: true,
                isHidden: false,
                deltaX: 0,
                deltaY: 0,
                isMomentum: false
            ))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: 120, y: 240),
                bounds: bounds,
                sameWindow: true,
                isHidden: false,
                deltaX: 0,
                deltaY: -4.0,
                isMomentum: true
            ))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: 120, y: 240),
                bounds: bounds,
                sameWindow: false,
                isHidden: false,
                deltaX: 0,
                deltaY: -2.0,
                isMomentum: false
            ))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: -5, y: 240),
                bounds: bounds,
                sameWindow: true,
                isHidden: false,
                deltaX: 0,
                deltaY: -2.0,
                isMomentum: false
            ))
            XCTAssertFalse(AgentSurfaceClickMonitorNSView.shouldTriggerScroll(
                locationInView: CGPoint(x: 120, y: 240),
                bounds: bounds,
                sameWindow: true,
                isHidden: true,
                deltaX: 0,
                deltaY: -2.0,
                isMomentum: false
            ))
        }

        let cleared = try await engine.markThreadRead(id: threadID)
        XCTAssertEqual(cleared?.hasUnread, false)
    }

    func testRecoverInterruptedRunsClearsOrphanedRunningStateAndAllowsImmediateDispatchAfterRestart() async throws {
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-orphan-recover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let persistedStore = ThreadStore(directoryURL: storeDir)
        let activeTurn = AgentTurnRecord(
            userMessage: "Analyze repo",
            interactionMode: .default,
            runtimeMode: .fullAccess,
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            items: [
                AgentTurnItem(kind: .thinking(text: "Halfway thought", isStreaming: true, durationSeconds: nil)),
                AgentTurnItem(kind: .toolCall(
                    id: "t-orphan",
                    title: "Read Foo.swift",
                    kind: "read",
                    input: nil,
                    output: nil,
                    status: .inputStreaming,
                    segmentKey: nil,
                    durationMs: nil
                )),
                AgentTurnItem(kind: .subagent(
                    id: "sub-orphan",
                    title: "Helper",
                    role: "Helper",
                    agentType: "self",
                    modelID: nil,
                    status: .running,
                    prompt: "Check",
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: nil,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: nil
                )),
                AgentTurnItem(kind: .runtimeRequest(
                    requestID: "req-orphan",
                    title: "Question",
                    detail: nil,
                    questions: [UserInputQuestion(id: "q1", question: "Pick one")],
                    resolution: nil
                )),
            ],
            status: .running,
            startedAt: Date().addingTimeInterval(-30)
        )
        let crashedThread1 = AgentThreadRecord(
            title: "Crashed Thread 1",
            repoRootPath: "/tmp",
            worktreePath: "/tmp",
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            turns: [activeTurn],
            isRunning: true,
            latestTurnStatus: .running
        )
        let crashedThread2 = AgentThreadRecord(
            title: "Crashed Thread 2",
            repoRootPath: "/tmp",
            worktreePath: "/tmp",
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            turns: [
                AgentTurnRecord(
                    userMessage: "Old crashed turn",
                    interactionMode: .default,
                    runtimeMode: .fullAccess,
                    modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
                    status: .running
                ),
            ],
            isRunning: true,
            latestTurnStatus: .running
        )
        try await persistedStore.save(crashedThread1)
        try await persistedStore.save(crashedThread2)

        // Fresh Store + Engine simulates app relaunch.
        let restartedStore = ThreadStore(directoryURL: storeDir)
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let engine = OrchestrationEngine(threadStore: restartedStore, driverLookup: { _ in driver })

        // Verify direct dispatch recovers an orphaned `isRunning` thread automatically even before bootstrap sweep.
        let dispatched = try await engine.execute(.dispatchMessage(
            threadID: crashedThread2.id,
            text: "Continue now",
            attachments: [],
            mode: .steerActive
        ))
        XCTAssertEqual(dispatched?.turns.count, 2)
        XCTAssertEqual(dispatched?.turns[0].status, .cancelled)
        try await waitUntil {
            guard let t = await engine.thread(id: crashedThread2.id) else { return false }
            return !t.isRunning && t.turns.last?.status == .completed
        }

        // Verify startup sweep clears remaining orphaned running thread and finalizes open items.
        let recovered = await engine.recoverInterruptedRuns()
        XCTAssertEqual(recovered.map(\.id), [crashedThread1.id])

        let rawT1 = await engine.thread(id: crashedThread1.id)
        let t1 = try XCTUnwrap(rawT1)
        XCTAssertFalse(t1.isRunning)
        XCTAssertEqual(t1.latestTurnStatus, .cancelled)
        XCTAssertEqual(t1.turns[0].status, .cancelled)
        XCTAssertTrue(t1.turns[0].items.contains {
            if case .thinking(_, let streaming, _) = $0.kind { return !streaming }
            return false
        })
        XCTAssertTrue(t1.turns[0].items.contains {
            if case .toolCall(let id, _, _, _, _, let st, _, _) = $0.kind, id == "t-orphan" { return st == .cancelled }
            return false
        })
        XCTAssertTrue(t1.turns[0].items.contains {
            if case .subagent(let id, _, _, _, _, let st, _, _, _, _, _, _, _) = $0.kind, id == "sub-orphan" { return st == .cancelled }
            return false
        })
        XCTAssertTrue(t1.turns[0].items.contains {
            if case .runtimeRequest(let id, _, _, _, let res) = $0.kind, id == "req-orphan" { return res?.decision == .cancel }
            return false
        })
    }

    func testQuestionPromptAndDraftSurviveEngineRestartAndContinueOnSubmit() async throws {
        let store1 = ThreadStore(directoryURL: threadsDir)
        let questions = [
            UserInputQuestion(
                id: "q1",
                header: "Mode",
                question: "Which mode?",
                isMultiSelect: false,
                options: [
                    UserInputQuestion.Option(id: "opt_a", label: "Alpha"),
                    UserInputQuestion.Option(id: "opt_b", label: "Beta"),
                ]
            ),
            UserInputQuestion(
                id: "q2",
                header: "Notes",
                question: "Extra notes?",
                isMultiSelect: false,
                options: [],
                allowCustomAnswer: true
            ),
        ]
        let reqItem = AgentTurnItem(kind: .runtimeRequest(
            requestID: "req-q-1",
            title: "Project choices",
            detail: nil,
            questions: questions,
            resolution: nil
        ))
        let toolItem = AgentTurnItem(kind: .toolCall(
            id: "tc-q-1",
            title: "Run ask_question",
            kind: "other",
            input: "{}",
            output: nil,
            status: .permissionRequested,
            segmentKey: "other",
            durationMs: nil
        ))
        let draft = RuntimeRequestDraft(
            selectedOptions: ["q1": ["opt_b"]],
            freeTextAnswers: ["q2": "ship with tests"],
            activeCustomOtherIDs: ["q2"],
            currentQuestionIndex: 1
        )
        let waitingThread = AgentThreadRecord(
            title: "Question Thread",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            providerSessionID: "sess-q-1",
            modelSelection: ModelSelection(provider: .claude, modelID: "mock-model"),
            turns: [AgentTurnRecord(
                userMessage: "Help configure project",
                items: [toolItem, reqItem],
                status: .waitingApproval
            )],
            isRunning: true,
            latestTurnStatus: .waitingApproval,
            questionDraftsByRequestID: ["req-q-1": draft]
        )

        let cancelThread = AgentThreadRecord(
            title: "Question Cancel Thread",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            providerSessionID: "sess-q-2",
            modelSelection: ModelSelection(provider: .claude, modelID: "mock-model"),
            turns: [AgentTurnRecord(
                userMessage: "Cancelable question",
                items: [AgentTurnItem(kind: .runtimeRequest(
                    requestID: "req-q-2",
                    title: "Confirm",
                    detail: nil,
                    questions: questions,
                    resolution: nil
                ))],
                status: .waitingApproval
            )],
            isRunning: false,
            latestTurnStatus: .waitingApproval,
            questionDraftsByRequestID: ["req-q-2": draft]
        )

        try await store1.save(waitingThread)
        try await store1.save(cancelThread)

        let session = MockProviderSession(provider: .claude)
        let driver = MockProviderDriver(kind: .claude, session: session)
        let (_, _, engine2) = makeEngine(driver: driver)

        let recovery = await engine2.recoverAndResumeInterruptedRuns()
        XCTAssertTrue(recovery.autoResumeCandidates.isEmpty, "Waiting-question threads should stay in question stage instead of auto-resuming")

        let restoredWaiting = await engine2.thread(id: waitingThread.id)
        let waiting = try XCTUnwrap(restoredWaiting)
        XCTAssertFalse(waiting.isRunning)
        XCTAssertEqual(waiting.latestTurnStatus, .waitingApproval)
        XCTAssertEqual(waiting.pendingInputKind, .question)
        XCTAssertEqual(waiting.activePendingInteractiveQuestion?.requestID, "req-q-1")
        XCTAssertEqual(waiting.questionDraftsByRequestID["req-q-1"], draft)

        // Updating draft via engine works & clearing works upon interrupt.
        let updatedDraft = RuntimeRequestDraft(
            selectedOptions: ["q1": ["opt_a"]],
            freeTextAnswers: ["q2": "revised draft"],
            activeCustomOtherIDs: ["q2"],
            currentQuestionIndex: 0
        )
        await engine2.updateQuestionDraft(threadID: cancelThread.id, requestID: "req-q-2", draft: updatedDraft)
        let updatedDraftRecord = await engine2.thread(id: cancelThread.id)
        let loadedUpdatedDraft = updatedDraftRecord?.questionDraftsByRequestID["req-q-2"]
        XCTAssertEqual(loadedUpdatedDraft, updatedDraft)

        // Interrupting a preserved question cancels the waiting turn and clears its draft.
        let interrupted = try await engine2.execute(.interruptRun(threadID: cancelThread.id, clearQueue: false))
        let interruptedRecord = try XCTUnwrap(interrupted)
        XCTAssertEqual(interruptedRecord.latestTurnStatus, .cancelled)
        XCTAssertTrue(interruptedRecord.questionDraftsByRequestID.isEmpty)
        XCTAssertNil(interruptedRecord.activePendingInteractiveQuestion)

        // Submitting answers after restart settles the paused turn, clears drafts, and resumes session.
        _ = try await engine2.execute(.resolveRuntimeRequest(
            threadID: waitingThread.id,
            requestID: "req-q-1",
            resolution: RuntimeRequestResolution(
                decision: .submitAnswers,
                answers: ["q1": ["opt_b"], "q2": ["ship with tests"]]
            )
        ))

        try await waitUntil {
            guard let t = await engine2.thread(id: waitingThread.id) else { return false }
            return !t.isRunning && t.turns.count == 2 && t.turns[1].status == .completed
        }

        let finalWaitingFetched = await engine2.thread(id: waitingThread.id)
        let finalWaiting = try XCTUnwrap(finalWaitingFetched)
        XCTAssertTrue(finalWaiting.questionDraftsByRequestID.isEmpty)
        XCTAssertEqual(finalWaiting.turns[0].status, .completed)
        XCTAssertEqual(finalWaiting.turns[1].status, .completed)
        XCTAssertTrue(finalWaiting.turns[1].fullPrompt?.contains("Beta") == true)
        XCTAssertTrue(finalWaiting.turns[1].fullPrompt?.contains("ship with tests") == true)
        XCTAssertEqual(driver.startedResumeSessionIDs, ["sess-q-1"])
    }

    func testRecoverAndResumeInterruptedRunningThreadAndCrashLoopGuard() async throws {
        let store1 = ThreadStore(directoryURL: threadsDir)

        let runningThread = AgentThreadRecord(
            title: "Active Task",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            providerSessionID: "sess-run-1",
            modelSelection: ModelSelection(provider: .claude, modelID: "mock-model"),
            turns: [AgentTurnRecord(
                userMessage: "Implement feature X",
                assistantMarkdown: "Started reading files...",
                status: .running
            )],
            isRunning: true,
            latestTurnStatus: .running
        )

        let subagentThread = AgentThreadRecord(
            title: "Child Subagent",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            providerSessionID: "sess-sub-1",
            modelSelection: ModelSelection(provider: .claude, modelID: "mock-model"),
            turns: [AgentTurnRecord(
                userMessage: "Search files",
                status: .running
            )],
            isRunning: true,
            latestTurnStatus: .running,
            parentThreadID: runningThread.id,
            subagentMetadata: AgentSubagentMetadata(
                providerSubagentID: "sub-orphan-1",
                childSessionID: "sess-sub-1",
                role: "Codebase Researcher",
                status: .running,
                startedAt: Date().addingTimeInterval(-30)
            )
        )

        let repeatedCrashThread = AgentThreadRecord(
            title: "Crash Loop Guard",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            providerSessionID: "sess-loop-1",
            modelSelection: ModelSelection(provider: .claude, modelID: "mock-model"),
            turns: [
                AgentTurnRecord(userMessage: "Trigger crash", status: .cancelled),
                AgentTurnRecord(
                    userMessage: "Automatically continuing interrupted task",
                    fullPrompt: "Original request",
                    status: .running,
                    isAutoResumeContinuation: true
                ),
            ],
            isRunning: true,
            latestTurnStatus: .running
        )

        try await store1.save(runningThread)
        try await store1.save(subagentThread)
        try await store1.save(repeatedCrashThread)

        let session = MockProviderSession(provider: .claude)
        let driver = MockProviderDriver(kind: .claude, session: session)
        let (_, _, engine2) = makeEngine(driver: driver)

        let result = await engine2.recoverAndResumeInterruptedRuns()
        XCTAssertEqual(result.autoResumeCandidates.map(\.threadID), [runningThread.id])

        try await waitUntil {
            guard let t = await engine2.thread(id: runningThread.id) else { return false }
            return !t.isRunning && t.turns.count == 2 && t.turns[1].status == .completed
        }

        let finishedRunningFetched = await engine2.thread(id: runningThread.id)
        let finishedRunning = try XCTUnwrap(finishedRunningFetched)
        XCTAssertEqual(finishedRunning.turns[0].status, .cancelled)
        XCTAssertEqual(finishedRunning.turns[1].status, .completed)
        XCTAssertTrue(finishedRunning.turns[1].isAutoResumeContinuation)
        XCTAssertTrue(finishedRunning.turns[1].fullPrompt?.contains("Implement feature X") == true)
        XCTAssertEqual(driver.startedResumeSessionIDs, ["sess-run-1"])

        let settledSubFetched = await engine2.thread(id: subagentThread.id)
        let settledSub = try XCTUnwrap(settledSubFetched)
        XCTAssertFalse(settledSub.isRunning)
        XCTAssertEqual(settledSub.turns.count, 1)
        XCTAssertEqual(settledSub.turns[0].status, .cancelled)
        XCTAssertEqual(settledSub.subagentMetadata?.status, .cancelled)
        XCTAssertNotNil(settledSub.subagentMetadata?.finishedAt)

        let settledLoopFetched = await engine2.thread(id: repeatedCrashThread.id)
        let settledLoop = try XCTUnwrap(settledLoopFetched)
        XCTAssertFalse(settledLoop.isRunning)
        XCTAssertEqual(settledLoop.turns.count, 2, "Crash-loop guard must avoid auto-resuming zero-progress continuation")
        XCTAssertEqual(settledLoop.turns[1].status, .cancelled)
    }

    func testSettlingParentThreadCascadesToAllDescendantSubagents() async throws {
        let driver = MockProviderDriver(kind: .claude, session: MockProviderSession(provider: .claude))
        let (store, _, engine) = makeEngine(driver: driver)
        let parent = AgentThreadRecord(
            title: "Parent Session",
            origin: .chat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(userMessage: "Build feature", assistantMarkdown: "Done", status: .completed)],
            hasUnread: true,
            isRunning: false,
            latestTurnStatus: .completed
        )
        let completedChild = AgentThreadRecord(
            title: "Subagent Completed",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(userMessage: "Research", assistantMarkdown: "Found", status: .completed)],
            hasUnread: true,
            isRunning: false,
            latestTurnStatus: .completed,
            parentThreadID: parent.id,
            subagentMetadata: AgentSubagentMetadata(providerSubagentID: "sub-1", status: .completed)
        )
        let failedChild = AgentThreadRecord(
            title: "Subagent Failed",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(userMessage: "Run check", status: .failed("timeout"))],
            hasUnread: false,
            isRunning: false,
            latestTurnStatus: .failed("timeout"),
            parentThreadID: parent.id,
            subagentMetadata: AgentSubagentMetadata(providerSubagentID: "sub-2", status: .failed)
        )
        let runningChild = AgentThreadRecord(
            title: "Subagent Orphaned Running",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(userMessage: "Background scan", status: .running)],
            hasUnread: true,
            isRunning: true,
            latestTurnStatus: .running,
            parentThreadID: parent.id,
            subagentMetadata: AgentSubagentMetadata(providerSubagentID: "sub-3", status: .running)
        )
        let grandChild = AgentThreadRecord(
            title: "Nested Subagent",
            origin: .subagent,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(userMessage: "Deep dive", assistantMarkdown: "OK", status: .completed)],
            hasUnread: false,
            isRunning: false,
            latestTurnStatus: .completed,
            parentThreadID: completedChild.id,
            subagentMetadata: AgentSubagentMetadata(providerSubagentID: "sub-nested", status: .completed)
        )
        let sideChat = AgentThreadRecord(
            title: "Side Chat",
            origin: .sideChat,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            turns: [AgentTurnRecord(userMessage: "Side Q", assistantMarkdown: "Side A", status: .completed)],
            hasUnread: false,
            isRunning: false,
            latestTurnStatus: .completed,
            parentThreadID: parent.id
        )

        for record in [parent, completedChild, failedChild, runningChild, grandChild, sideChat] {
            try await store.save(record)
        }

        let settledParentRaw = try await engine.execute(.setThreadSettled(threadID: parent.id, settled: true))
        let settledParent = try XCTUnwrap(settledParentRaw)
        XCTAssertTrue(settledParent.isSettled)

        for childID in [completedChild.id, failedChild.id, runningChild.id, grandChild.id] {
            let childFetched = await engine.thread(id: childID)
            let child = try XCTUnwrap(childFetched)
            XCTAssertTrue(child.isSettled, "Descendant subagent \(child.title) must be settled when parent settles")
            XCTAssertEqual(child.settledOverride, .settled)
            XCTAssertFalse(child.isRunning)
            XCTAssertFalse(child.hasUnread)
            XCTAssertFalse(child.subagentMetadata?.status.isActive ?? false)
        }

        let sideFetched = await engine.thread(id: sideChat.id)
        XCTAssertFalse(try XCTUnwrap(sideFetched).isSettled, "Side chat should not be implicitly settled with subagents")

        // Reopening parent as active must not revive historical subagents back into active mobile list.
        let reopenedRaw = try await engine.execute(.setThreadSettled(threadID: parent.id, settled: false))
        XCTAssertFalse(try XCTUnwrap(reopenedRaw).isSettled)
        let stillSettledChild = await engine.thread(id: completedChild.id)
        XCTAssertTrue(try XCTUnwrap(stillSettledChild).isSettled)

        // Mobile `thread.settle` (.settleThread) must also mark parent and descendants settled.
        let mobileSettledRaw = try await engine.execute(.settleThread(threadID: parent.id))
        XCTAssertTrue(try XCTUnwrap(mobileSettledRaw).isSettled)
        let childAfterMobileSettle = await engine.thread(id: grandChild.id)
        XCTAssertTrue(try XCTUnwrap(childAfterMobileSettle).isSettled)
    }

    func testFinalizeTurnCancelsStillActiveSubagentChildThreads() async throws {
        let session = MockProviderSession(provider: .claude)
        session.customDeltaEmitter = { onDelta in
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "call_sub_unfinished",
                childSessionID: "sess-sub-unfinished",
                title: "Background Researcher",
                role: "Researcher",
                status: .running,
                prompt: "Inspect files"
            )))
            onDelta(.messageDelta("Parent finished without waiting for subagent."))
        }
        let driver = MockProviderDriver(kind: .claude, session: session)
        let (_, _, engine) = makeEngine(driver: driver)

        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Parent Turn Finalize",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .claude, modelID: "mock-model"),
            runtimeMode: .readOnly,
            interactionMode: .default
        ))
        let parent = try XCTUnwrap(created)

        _ = try await engine.execute(.dispatchMessage(
            threadID: parent.id,
            text: "Run research",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: parent.id)?.isRunning == false }

        let allThreads = await engine.listThreads(includeArchived: true)
        let child = try XCTUnwrap(allThreads.first(where: { $0.origin == .subagent && $0.parentThreadID == parent.id }))
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(child.subagentMetadata?.status, .cancelled)
        XCTAssertNotNil(child.subagentMetadata?.finishedAt)
        XCTAssertEqual(child.turns.first?.status, .cancelled)
    }

    func testTaskStepsPersistenceAndPerTurnReset() async throws {
        let session = MockProviderSession(provider: .agy)
        let emitStepsForTurn = LockedTurnCounter()
        session.customDeltaEmitter = { onDelta in
            let turnIndex = emitStepsForTurn.next()
            if turnIndex == 1 {
                onDelta(.taskStepsUpdated([
                    AgentTaskStep(id: "0:Inspect", title: "Inspect", status: .inProgress),
                    AgentTaskStep(id: "1:Verify", title: "Verify", status: .pending),
                ]))
                onDelta(.taskStepsUpdated([
                    AgentTaskStep(id: "0:Inspect", title: "Inspect", status: .done),
                    AgentTaskStep(id: "1:Verify", title: "Verify", status: .done),
                ]))
                onDelta(.messageDelta("Turn 1 complete"))
            } else {
                onDelta(.messageDelta("Turn 2 without steps"))
            }
        }

        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, _, engine) = makeEngine(driver: driver)
        let thread = try await engine.execute(.createThread(
            id: nil,
            title: "Task Steps Thread",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))!

        try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "First prompt",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            guard let latest = await engine.thread(id: thread.id) else { return false }
            return !latest.isRunning && latest.turns.count == 1
        }

        let rawAfterTurn1 = await engine.thread(id: thread.id)
        let afterTurn1 = try XCTUnwrap(rawAfterTurn1)
        XCTAssertEqual(afterTurn1.currentTurnTaskSteps.map(\.title), ["Inspect", "Verify"])
        XCTAssertEqual(afterTurn1.currentTurnTaskSteps.map(\.status), [.done, .done])
        XCTAssertFalse(afterTurn1.turns[0].items.contains {
            if case .toolCall(_, let title, _, _, _, _, _, _) = $0.kind {
                return title.lowercased().contains("update_steps")
            }
            return false
        })

        // Verify persisted ThreadStore reload preserves `taskSteps` and backward-compatible decoding works without `taskSteps`.
        try await store.flush(id: thread.id)
        let reloadedStore = ThreadStore(directoryURL: threadsDir)
        let rawReloaded = await reloadedStore.thread(id: thread.id)
        let reloaded = try XCTUnwrap(rawReloaded)
        XCTAssertEqual(reloaded.turns[0].taskSteps, afterTurn1.turns[0].taskSteps)

        // Verify backward-compatible decoding works when persisted turn JSON lacks `taskSteps`.
        let sampleTurn = AgentTurnRecord(userMessage: "Legacy", status: .completed)
        let encodedSample = try JSONEncoder().encode(sampleTurn)
        var jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedSample) as? [String: Any])
        jsonObject.removeValue(forKey: "taskSteps")
        let legacyTurnJSON = try JSONSerialization.data(withJSONObject: jsonObject)
        let decodedLegacyTurn = try JSONDecoder().decode(AgentTurnRecord.self, from: legacyTurnJSON)
        XCTAssertEqual(decodedLegacyTurn.taskSteps, [])

        // Starting Turn 2 without emitting `update_steps` resets `currentTurnTaskSteps` cleanly while keeping Turn 1's history.
        try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Second prompt",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            guard let latest = await engine.thread(id: thread.id) else { return false }
            return !latest.isRunning && latest.turns.count == 2
        }

        let rawAfterTurn2 = await engine.thread(id: thread.id)
        let afterTurn2 = try XCTUnwrap(rawAfterTurn2)
        XCTAssertEqual(afterTurn2.turns[0].taskSteps.count, 2)
        XCTAssertEqual(afterTurn2.turns[1].taskSteps, [])
        XCTAssertEqual(afterTurn2.currentTurnTaskSteps, [])

        // Legacy `AgentConversation` also applies `.taskStepsUpdated`.
        await MainActor.run {
            let conv = AgentConversation(
                projectID: UUID(),
                repoRoot: repoDir,
                kind: .review,
                title: "Review",
                provider: .agy,
                model: "mock-model",
                toolAccess: .readOnly,
                initialUserPromptDisplay: "Review"
            )
            let turnID = conv.turns[0].id
            let steps = [AgentTaskStep(title: "Scan diff", status: .inProgress)]
            conv.apply(.taskStepsUpdated(steps), toTurnID: turnID)
            XCTAssertEqual(conv.turns[0].taskSteps, steps)
        }
    }

    func testSwarmBoardStateFinalizesOnTurnFinishRecoverySettleAndViewModel() async throws {
        let session = MockProviderSession(provider: .agy)
        let staleBoard = SwarmBoardState(
            swarmID: "swarm-1",
            title: "Swarm Session",
            members: [
                SwarmMemberSnapshot(
                    name: "coordinator",
                    role: "coordinator",
                    phase: "RUNNING",
                    desiredState: "RUNNING",
                    wakeMode: "mentions",
                    killed: false
                ),
                SwarmMemberSnapshot(
                    name: "worker-1",
                    role: "worker",
                    phase: "RUNNING",
                    desiredState: "RUNNING",
                    wakeMode: "working",
                    killed: false
                ),
                SwarmMemberSnapshot(
                    name: "worker-2",
                    role: "worker",
                    phase: "KILLED",
                    desiredState: "KILLED",
                    killed: true
                ),
            ]
        )
        session.customDeltaEmitter = { onDelta in
            onDelta(.swarmBoardUpdated(staleBoard))
            onDelta(.messageDelta("All done"))
        }

        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, _, engine) = makeEngine(driver: driver)
        let thread = try await engine.execute(.createThread(
            id: nil,
            title: "Swarm Host",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))!

        try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Run swarm",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            guard let latest = await engine.thread(id: thread.id) else { return false }
            return !latest.isRunning && latest.turns.count == 1
        }

        let rawFinished = await engine.thread(id: thread.id)
        let finished = try XCTUnwrap(rawFinished)
        let finishedBoard = try XCTUnwrap(finished.swarmBoardState)
        XCTAssertFalse(finishedBoard.hasActiveWorkers)
        XCTAssertFalse(finishedBoard.needsFinalization)
        XCTAssertFalse(finishedBoard.isRunning(in: finished))
        XCTAssertEqual(finishedBoard.members.first(where: { $0.name == "worker-1" })?.phase, "STOPPED")
        XCTAssertTrue(finishedBoard.members.first(where: { $0.name == "worker-2" })?.killed == true)

        // Historical completed thread on disk with stale unfinalized `swarmBoardState` is settled by `recoverInterruptedRuns`
        // without injecting an interruption note.
        let historicalID = UUID()
        let historicalTurn = AgentTurnRecord(
            userMessage: "Historical prompt",
            assistantMarkdown: "Historical response",
            status: .completed,
            finishedAt: Date()
        )
        let historicalThread = AgentThreadRecord(
            id: historicalID,
            title: "Historical Swarm",
            turns: [historicalTurn],
            isRunning: false,
            latestTurnStatus: .completed,
            swarmBoardState: staleBoard
        )
        try await store.save(historicalThread)
        let recovery = await engine.recoverInterruptedRuns(prepareAutoResume: true)
        XCTAssertTrue(recovery.autoResumeCandidates.isEmpty)
        let rawRecovered = await engine.thread(id: historicalID)
        let recoveredHistorical = try XCTUnwrap(rawRecovered)
        XCTAssertEqual(recoveredHistorical.turns.count, 1)
        XCTAssertEqual(recoveredHistorical.turns[0].status, .completed)
        XCTAssertFalse(recoveredHistorical.turns[0].items.contains {
            if case .statusNote = $0.kind { return true }
            return false
        })
        let recoveredBoard = try XCTUnwrap(recoveredHistorical.swarmBoardState)
        XCTAssertFalse(recoveredBoard.hasActiveWorkers)
        XCTAssertFalse(recoveredBoard.needsFinalization)

        // `ThreadStore.settle` also finalizes any stale `swarmBoardState`.
        let settleID = UUID()
        try await store.save(AgentThreadRecord(
            id: settleID,
            title: "Settle Swarm",
            turns: [historicalTurn],
            isRunning: false,
            latestTurnStatus: .completed,
            swarmBoardState: staleBoard
        ))
        let rawSettled = try await store.settle(id: settleID)
        let settled = try XCTUnwrap(rawSettled)
        let settledBoard = try XCTUnwrap(settled.swarmBoardState)
        XCTAssertFalse(settledBoard.needsFinalization)

        // UI ViewModel `effectiveSwarmBoardState(for:)` normalizes stale ended/historical snapshots immediately.
        await MainActor.run {
            let vm = AgentWorkspaceViewModel()
            vm.threads = [historicalThread]
            let effective = vm.effectiveSwarmBoardState(for: historicalThread)
            XCTAssertNotNil(effective)
            XCTAssertFalse(effective?.hasActiveWorkers ?? true)
            XCTAssertFalse(effective?.isRunning(in: historicalThread) ?? true)
        }
    }

    // MARK: - Storage Lazy LRU, Flush Isolation, Write Amplification, Draft Monotonicity & Fast Equality

    func testThreadStoreLazyLoadLRUFlushIsolationAndSettleCleanup() async throws {
        // 1. Seed 5 threads on disk, then open a fresh store with LRU cap = 2
        let seedStore = ThreadStore(directoryURL: threadsDir)
        var ids: [UUID] = []
        for i in 0..<5 {
            let rec = AgentThreadRecord(title: "Thread \(i)", repoRootPath: repoDir.path, worktreePath: repoDir.path)
            ids.append(rec.id)
            try await seedStore.save(rec)
        }

        let lazyStore = ThreadStore(directoryURL: threadsDir, maxCachedRecords: 2)
        let entries = await lazyStore.indexEntries(includeArchived: true)
        XCTAssertEqual(entries.count, 5)
        let cachedAfterIndex = await lazyStore.cachedRecordCount
        XCTAssertEqual(cachedAfterIndex, 0, "Index query must not decode thread JSON files")

        // Load 3 threads -> LRU keeps at most 2 idle records
        _ = await lazyStore.thread(id: ids[0])
        _ = await lazyStore.thread(id: ids[1])
        _ = await lazyStore.thread(id: ids[2])
        let cachedAfterThree = await lazyStore.cachedRecordCount
        XCTAssertEqual(cachedAfterThree, 2)
        let stillCached0 = await lazyStore.isRecordCached(id: ids[0])
        XCTAssertFalse(stillCached0)

        // Running & dirty records must never be evicted
        _ = try await lazyStore.mutate(id: ids[1], persistPolicy: .debounced) { rec in
            rec.isRunning = true
            rec.updatedAt = Date()
        }
        _ = try await lazyStore.mutate(id: ids[2], persistPolicy: .debounced) { rec in
            rec.title = "Dirty B"
            rec.updatedAt = Date()
        }
        _ = await lazyStore.thread(id: ids[3])
        _ = await lazyStore.thread(id: ids[4])
        let cachedRunning = await lazyStore.isRecordCached(id: ids[1])
        let cachedDirty = await lazyStore.isRecordCached(id: ids[2])
        XCTAssertTrue(cachedRunning)
        XCTAssertTrue(cachedDirty)

        // 2. Flushing thread A must NOT cancel the debounced timer for dirty thread B
        try await lazyStore.flush(id: ids[1])
        try await Task.sleep(nanoseconds: 400_000_000)
        let verifyStore = ThreadStore(directoryURL: threadsDir)
        let reloadedB = await verifyStore.thread(id: ids[2])
        XCTAssertEqual(reloadedB?.title, "Dirty B")

        // 3. Debounced updates without summary changes skip rewriting index.json
        let indexURL = threadsDir.appendingPathComponent("index.json")
        let beforeIndexMtime = (try? FileManager.default.attributesOfItem(atPath: indexURL.path)[.modificationDate] as? Date) ?? .distantPast
        try await Task.sleep(nanoseconds: 50_000_000)
        _ = try await verifyStore.mutate(id: ids[3], persistPolicy: .debounced) { rec in
            rec.updatedAt = Date()
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        let afterIndexMtime = (try? FileManager.default.attributesOfItem(atPath: indexURL.path)[.modificationDate] as? Date) ?? .distantFuture
        XCTAssertEqual(beforeIndexMtime, afterIndexMtime)

        // 4. ThreadStore.settle cleans active thinking/toolCall/subagent/runtimeRequest & question drafts
        let activeTurn = AgentTurnRecord(
            userMessage: "Work",
            items: [
                AgentTurnItem(kind: .thinking(text: "thinking...", isStreaming: true, durationSeconds: nil)),
                AgentTurnItem(kind: .toolCall(id: "t1", title: "Run", kind: "execute", input: "echo 1", output: nil, status: .inputAvailable, segmentKey: "execute", durationMs: nil)),
                AgentTurnItem(kind: .subagent(id: "sub-1", title: "Helper", role: "worker", agentType: nil, modelID: nil, status: .running, prompt: nil, resultText: nil, errorMessage: nil, childThreadID: nil, childSessionID: nil, usage: nil, durationMs: nil)),
                AgentTurnItem(kind: .runtimeRequest(requestID: "req-1", title: "Ask", detail: nil, questions: [], resolution: nil)),
            ],
            status: .running
        )
        let dirtyThread = AgentThreadRecord(
            title: "Active Settle",
            turns: [activeTurn],
            isRunning: true,
            latestTurnStatus: .running,
            questionDraftsByRequestID: ["req-1": RuntimeRequestDraft(selectedOptions: ["q": ["a"]])]
        )
        try await verifyStore.save(dirtyThread)
        let settled = try XCTUnwrap(try await verifyStore.settle(id: dirtyThread.id))
        XCTAssertFalse(settled.isRunning)
        XCTAssertTrue(settled.questionDraftsByRequestID.isEmpty)
        XCTAssertEqual(settled.turns[0].status, .interrupted)
        XCTAssertFalse(settled.turns[0].hasActiveItems)
    }

    func testSubagentStreamingDebouncesChildDiskWrites() async throws {
        let session = MockProviderSession(provider: .agy)
        session.customDeltaEmitter = { onDelta in
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "sub-stream-1", childSessionID: "sess-sub-1", title: "Stream Helper", role: "worker", status: .running
            )))
            onDelta(.subagentChildEvent(
                subagentID: "sub-stream-1",
                childSessionID: "sess-sub-1",
                event: .thinkingDelta("start")
            ))
            for i in 0..<50 {
                onDelta(.subagentChildEvent(
                    subagentID: "sub-stream-1",
                    childSessionID: "sess-sub-1",
                    event: .messageDelta("chunk-\(i) ")
                ))
            }
            onDelta(.subagentChildEvent(
                subagentID: "sub-stream-1",
                childSessionID: "sess-sub-1",
                event: .turnCompleted(stopReason: "end_turn")
            ))
            onDelta(.subagentUpdated(SubagentUpdatePayload(
                subagentID: "sub-stream-1", childSessionID: "sess-sub-1", title: "Stream Helper", role: "worker", status: .completed, resultText: "done"
            )))
        }
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, _, engine) = makeEngine(driver: driver)
        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Subagent Host",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Spawn helper",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let parentAfter = try XCTUnwrap(await engine.thread(id: thread.id))
        let childID = try XCTUnwrap(parentAfter.subagentEntries.first(where: { $0.id == "sub-stream-1" })?.childThreadID)
        try await store.flush(id: nil)
        let child = try XCTUnwrap(await engine.thread(id: childID))
        XCTAssertFalse(child.isRunning)
        XCTAssertTrue(child.turns.last?.assistantMarkdown.contains("chunk-49") ?? false)
    }

    func testQueuedMessagePreservedOnStartFailureAndManualTitleProtected() async throws {
        let session = MockProviderSession(provider: .agy)
        session.holdPromptGate = true
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, _, engine) = makeEngine(driver: driver)

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Original",
            origin: .chat,
            projectID: UUID(),
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        // Manual title must not be overwritten by background automatic title generation
        _ = try await engine.execute(.renameThread(threadID: thread.id, title: "User Chosen Name", isManual: true))
        let afterAuto = try await engine.applyGeneratedThreadTitle(
            id: thread.id,
            title: "Auto Generated Override",
            isManual: false,
            needsRefinement: false
        )
        XCTAssertEqual(afterAuto.title, "User Chosen Name")
        XCTAssertTrue(afterAuto.hasCustomTitle)

        // Start turn 1, queue turn 2, then break worktreePath before releasing turn 1 so queued launch fails
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Turn 1",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == true }

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Queued Must Survive",
            attachments: [],
            mode: .queueAfterActive
        ))
        _ = try await store.mutate(id: thread.id, persistPolicy: .immediate) { rec in
            rec.worktreePath = "/nonexistent/path/\(UUID().uuidString)"
            rec.repoRootPath = rec.worktreePath
        }
        session.holdPromptGate = false
        session.releaseCurrentPrompt()
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let finalThread = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(finalThread.queuedMessages.map(\.text), ["Queued Must Survive"])
    }

    func testTurnsEqualFastAndThreadsEqualFastDetectEveryFieldMutation() {
        let baseTurn = AgentTurnRecord(
            userMessage: "Prompt",
            fullPrompt: "Full",
            assistantMarkdown: "Answer",
            status: .completed
        )
        XCTAssertTrue(turnsEqualFast(baseTurn, baseTurn))

        let turnMutations: [(String, (inout AgentTurnRecord) -> Void)] = [
            ("id", { $0.id = UUID() }),
            ("clientMessageID", { $0.clientMessageID = "cm-1" }),
            ("userMessage", { $0.userMessage = "Changed" }),
            ("fullPrompt", { $0.fullPrompt = "Changed Full" }),
            ("composerContext", { $0.composerContext = .object(["k": .string("v")]) }),
            ("attachments", { $0.attachments = [ChatAttachment(kind: .file, name: "a.txt", path: "/tmp/a.txt")] }),
            ("interactionMode", { $0.interactionMode = .plan }),
            ("runtimeMode", { $0.runtimeMode = .fullAccess }),
            ("modelSelection", { $0.modelSelection = ModelSelection(provider: .codex, modelID: "gpt-5") }),
            ("providerSessionID", { $0.providerSessionID = "ps-1" }),
            ("handover", { $0.handover = TurnHandoverInfo(kind: .modelSwitch, fromProvider: .agy, toProvider: .codex) }),
            ("items", { $0.items = [AgentTurnItem(kind: .markdown(text: "hi"))] }),
            ("assistantMarkdown", { $0.assistantMarkdown = "Changed Answer" }),
            ("thinkingText", { $0.thinkingText = "Thought" }),
            ("thinkingDurationSeconds", { $0.thinkingDurationSeconds = 2.0 }),
            ("status", { $0.status = .failed("err") }),
            ("startedAt", { $0.startedAt = Date(timeIntervalSince1970: 100) }),
            ("finishedAt", { $0.finishedAt = Date(timeIntervalSince1970: 102) }),
            ("checkpointID", { $0.checkpointID = UUID() }),
            ("changedFiles", { $0.changedFiles = [TurnChangedFile(path: "a.swift", statusCode: "M")] }),
            ("trace", { $0.trace = MessageTraceUsage(inputTokens: 42) }),
            ("taskSteps", { $0.taskSteps = [AgentTaskStep(title: "step")] }),
            ("isAutoResumeContinuation", { $0.isAutoResumeContinuation = true }),
            ("providerTurnID", { $0.providerTurnID = "pt-1" }),
            ("providerAssistantMessageID", { $0.providerAssistantMessageID = "pam-1" }),
        ]
        for (name, mutate) in turnMutations {
            var copy = baseTurn
            mutate(&copy)
            XCTAssertFalse(turnsEqualFast(baseTurn, copy), "turnsEqualFast missed \(name)")
        }

        let baseThread = AgentThreadRecord(title: "Base", turns: [baseTurn])
        XCTAssertTrue(threadsEqualFast(baseThread, baseThread))

        let threadMutations: [(String, (inout AgentThreadRecord) -> Void)] = [
            ("id", { $0.id = UUID() }),
            ("title", { $0.title = "Other" }),
            ("origin", { $0.origin = .sideChat }),
            ("projectID", { $0.projectID = UUID() }),
            ("repoRootPath", { $0.repoRootPath = "/tmp/r" }),
            ("worktreePath", { $0.worktreePath = "/tmp/w" }),
            ("branch", { $0.branch = "feat" }),
            ("providerSessionID", { $0.providerSessionID = "sess-1" }),
            ("providerInstanceID", { $0.providerInstanceID = "inst-1" }),
            ("modelSelection", { $0.modelSelection = ModelSelection(provider: .codex, modelID: "gpt-5") }),
            ("runtimeMode", { $0.runtimeMode = .fullAccess }),
            ("interactionMode", { $0.interactionMode = .plan }),
            ("turns", { $0.turns[0].providerTurnID = "changed-turn-id" }),
            ("queuedMessages", { $0.queuedMessages = [QueuedThreadMessage(text: "q")] }),
            ("isPinned", { $0.isPinned = true }),
            ("pinnedAt", { $0.pinnedAt = Date(timeIntervalSince1970: 54) }),
            ("isArchived", { $0.isArchived = true }),
            ("hasUnread", { $0.hasUnread = true }),
            ("isRunning", { $0.isRunning = true }),
            ("latestTurnStatus", { $0.latestTurnStatus = .running }),
            ("createdAt", { $0.createdAt = Date(timeIntervalSince1970: 50) }),
            ("updatedAt", { $0.updatedAt = Date(timeIntervalSince1970: 51) }),
            ("scheduledTaskID", { $0.scheduledTaskID = UUID() }),
            ("settledOverride", { $0.settledOverride = .settled }),
            ("settledAt", { $0.settledAt = Date(timeIntervalSince1970: 52) }),
            ("unsettledAt", { $0.unsettledAt = Date(timeIntervalSince1970: 53) }),
            ("parentThreadID", { $0.parentThreadID = UUID() }),
            ("sideChatSourceQuote", { $0.sideChatSourceQuote = "quote" }),
            ("subagentMetadata", { $0.subagentMetadata = AgentSubagentMetadata(providerSubagentID: "s1", role: "worker") }),
            ("personaID", { $0.personaID = "architect" }),
            ("hasCustomTitle", { $0.hasCustomTitle = true }),
            ("titleNeedsRefinement", { $0.titleNeedsRefinement = true }),
            ("questionDraftsByRequestID", { $0.questionDraftsByRequestID = ["r": RuntimeRequestDraft(selectedOptions: ["q": ["x"]])] }),
            ("pendingSessionRebuildReason", { $0.pendingSessionRebuildReason = "rewind" }),
            ("stashedProviderSession", { $0.stashedProviderSession = AgentThreadRecord.StashedProviderSession(provider: .agy, providerSessionID: "stash-1") }),
            ("sideChatForkBoundaryTurnCount", { $0.sideChatForkBoundaryTurnCount = 2 }),
            ("sideChatUsedNativeFork", { $0.sideChatUsedNativeFork = true }),
            ("pendingNativeRollbackAssistantMessageID", { $0.pendingNativeRollbackAssistantMessageID = "m-1" }),
            ("pendingForkSourceSessionID", { $0.pendingForkSourceSessionID = "fork-src-1" }),
            ("pendingForkResumeAtMessageID", { $0.pendingForkResumeAtMessageID = "fork-asst-1" }),
            ("forkedFromThreadID", { $0.forkedFromThreadID = UUID() }),
            ("forkedFromTurnID", { $0.forkedFromTurnID = UUID() }),
            ("usedNativeFork", { $0.usedNativeFork = true }),
            ("swarmBoardState", { $0.swarmBoardState = SwarmBoardState(swarmID: "sw-1", title: "Board") }),
            ("reviewMetadata", { $0.reviewMetadata = AgentReviewThreadMetadata(targetKind: "workingTree") }),
            ("groupingMetadata", { $0.groupingMetadata = AgentGroupingThreadMetadata(sourceKind: "workingTree") }),
        ]
        for (name, mutate) in threadMutations {
            var copy = baseThread
            mutate(&copy)
            XCTAssertFalse(threadsEqualFast(baseThread, copy), "threadsEqualFast missed \(name)")
        }
    }

    @MainActor
    func testAgentDraftStorageMonotonicWritesNeverResurrectDeletedDraft() async throws {
        let storageURL = tempRoot.appendingPathComponent("drafts.json")
        let storage = AgentDraftStorage(fileURL: storageURL)

        let now = Date()
        let draft = AgentDraftThread(
            id: UUID(),
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            createNewWorktree: false,
            draftText: "Temporary draft",
            pendingAttachments: [],
            modelSelection: ModelSelection(),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            createdAt: now,
            updatedAt: now
        )
        let stateWithDraft = PersistedAgentDraftState(draftThreads: [draft], activeDraftID: draft.id)
        let emptyState = PersistedAgentDraftState(draftThreads: [], activeDraftID: nil)

        // Schedule a debounced write, then immediately delete/overwrite before debounce fires
        storage.scheduleSave(stateWithDraft, delaySeconds: 0.06)
        storage.saveImmediately(emptyState)
        try await Task.sleep(nanoseconds: 150_000_000)

        let reloaded = AgentDraftStorage(fileURL: storageURL).load()
        XCTAssertTrue(reloaded.draftThreads.isEmpty)
        XCTAssertNil(reloaded.activeDraftID)
    }

    func testCheckpointServiceDeduplicationRetentionAndReadOnlyGitIndex() async throws {
        let checkpoints = CheckpointService(
            storageRootURL: checkpointsDir,
            maxUntrackedFileBytes: 1024,
            maxUntrackedTurnTotalBytes: 2048,
            maxRetainedCheckpointsPerThread: 2
        )
        let threadID = UUID()

        // Stage a tracked modification in the real git index BEFORE checkpointing & rolling back
        try writeRepoFile("README.md", "# Staged Change\n")
        try git("add", "README.md")
        let indexBefore = try Data(contentsOf: repoDir.appendingPathComponent(".git/index"))

        // Create an identical small untracked file & an oversized untracked file (>1024B)
        try writeRepoFile("notes.txt", "same untracked payload\n")
        try writeRepoFile("huge.bin", String(repeating: "X", count: 2000))

        let snap1 = try await checkpoints.capture(threadID: threadID, turnID: UUID(), repoRoot: repoDir)
        let manifest1 = try String(
            contentsOf: checkpointsDir.appendingPathComponent("\(threadID.uuidString)/\(snap1.turnID.uuidString)/untracked-manifest.json"),
            encoding: .utf8
        )
        XCTAssertTrue(manifest1.contains("notes.txt"))
        XCTAssertTrue(manifest1.contains("huge.bin"))
        XCTAssertTrue(manifest1.contains("skippedUntrackedFiles"))

        // Second capture with identical `notes.txt` shares content blob via hard link
        let snap2 = try await checkpoints.capture(threadID: threadID, turnID: UUID(), repoRoot: repoDir)
        let p1 = checkpointsDir.appendingPathComponent("\(threadID.uuidString)/\(snap1.turnID.uuidString)/untracked/notes.txt").path
        let p2 = checkpointsDir.appendingPathComponent("\(threadID.uuidString)/\(snap2.turnID.uuidString)/untracked/notes.txt").path
        let ino1 = (try FileManager.default.attributesOfItem(atPath: p1)[.systemFileNumber] as? NSNumber)?.uint64Value
        let ino2 = (try FileManager.default.attributesOfItem(atPath: p2)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(ino1, ino2)

        // Third capture triggers retention cap (maxRetainedCheckpointsPerThread = 2)
        let snap3 = try await checkpoints.capture(threadID: threadID, turnID: UUID(), repoRoot: repoDir)
        let threadDirContents = try FileManager.default.contentsOfDirectory(
            at: checkpointsDir.appendingPathComponent(threadID.uuidString),
            includingPropertiesForKeys: nil
        )
        XCTAssertLessThanOrEqual(threadDirContents.count, 2)

        // Create new untracked file & modify working tree, then rollback -> must NOT touch real .git/index or delete skipped huge.bin
        try writeRepoFile("ephemeral.txt", "remove me")
        try writeRepoFile("src/App.swift", "let version = 999\n")
        try await checkpoints.rollback(checkpoint: snap3)
        let indexAfter = try Data(contentsOf: repoDir.appendingPathComponent(".git/index"))
        XCTAssertEqual(indexBefore, indexAfter, "Checkpoint rollback must never modify real .git/index")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("ephemeral.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("huge.bin").path))
        XCTAssertEqual(try readRepoFile("src/App.swift"), "let version = 1\n")
    }

    func testExternalManagedReviewAndGroupingTurnsStreamCleanupAndProviderDeletion() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (store, _, engine) = makeEngine(driver: driver)
        let projectID = UUID()
        let groupSessionID = UUID()
        let groupID = UUID()

        let reviewMeta = AgentReviewThreadMetadata(
            targetKind: "group",
            groupID: groupID,
            sessionID: groupSessionID,
            reviewScopeTitle: "Auth Group",
            reviewPromptName: "Auto Review",
            reviewFileCount: 1,
            reviewChangedFiles: ["src/App.swift"]
        )
        let reviewTurn = try await engine.beginExternalManagedTurn(
            title: "Review: Auth Group",
            origin: .review,
            projectID: projectID,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            runtimeMode: .readOnly,
            userMessage: "Review Auth Group",
            reviewMetadata: reviewMeta
        )
        XCTAssertTrue(reviewTurn.record.isRunning)

        // Review threads allow switching runtimeMode, while grouping threads stay locked to `.readOnly`.
        _ = try await engine.execute(.setRuntimeMode(threadID: reviewTurn.record.id, runtimeMode: .fullAccess))
        let updatedReviewRecord = await engine.thread(id: reviewTurn.record.id)
        XCTAssertEqual(updatedReviewRecord?.runtimeMode, .fullAccess)
        _ = try await engine.execute(.setRuntimeMode(threadID: reviewTurn.record.id, runtimeMode: .readOnly))
        let restoredReviewRecord = await engine.thread(id: reviewTurn.record.id)
        XCTAssertEqual(restoredReviewRecord?.runtimeMode, .readOnly)

        await engine.applyExternalStreamEvent(.sessionStarted("agy-rev-1"), threadID: reviewTurn.record.id, turnID: reviewTurn.turnID)
        await engine.applyExternalStreamEvent(.thinkingDelta("Inspecting diff"), threadID: reviewTurn.record.id, turnID: reviewTurn.turnID)
        await engine.applyExternalStreamEvent(.messageDelta("draft"), threadID: reviewTurn.record.id, turnID: reviewTurn.turnID)

        var completedMeta = reviewMeta
        completedMeta.reportFilePath = "/tmp/review-report.md"
        await engine.finishExternalManagedTurn(
            threadID: reviewTurn.record.id,
            turnID: reviewTurn.turnID,
            status: .completed,
            finalMarkdown: "# Final Review\n\n- Finding 1",
            sessionID: "agy-rev-1",
            statusNote: "Saved review report: review-report.md",
            reviewMetadata: completedMeta
        )

        let finished = await engine.thread(id: reviewTurn.record.id)
        XCTAssertEqual(finished?.isRunning, false)
        XCTAssertEqual(finished?.latestTurnStatus, .completed)
        XCTAssertEqual(finished?.providerSessionID, "agy-rev-1")
        XCTAssertEqual(finished?.turns.last?.assistantMarkdown, "# Final Review\n\n- Finding 1")

        let ref = SessionReference(thread: try XCTUnwrap(finished))
        XCTAssertEqual(ref.kind, .reviewReport)
        XCTAssertEqual(ref.reportFilePath, "/tmp/review-report.md")

        let groupingMeta = AgentGroupingThreadMetadata(sourceKind: "workingTree", sessionID: groupSessionID)
        let groupingTurn = try await engine.beginExternalManagedTurn(
            title: "AI Grouping",
            origin: .grouping,
            projectID: projectID,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            branch: "main",
            modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
            runtimeMode: .readOnly,
            userMessage: "Group working tree",
            groupingMetadata: groupingMeta
        )
        _ = try await engine.execute(.setRuntimeMode(threadID: groupingTurn.record.id, runtimeMode: .fullAccess))
        let lockedGroupingRecord = await engine.thread(id: groupingTurn.record.id)
        XCTAssertEqual(lockedGroupingRecord?.runtimeMode, .readOnly)
        await engine.applyExternalStreamEvent(.sessionStarted("agy-grp-1"), threadID: groupingTurn.record.id, turnID: groupingTurn.turnID)
        await engine.finishExternalManagedTurn(
            threadID: groupingTurn.record.id,
            turnID: groupingTurn.turnID,
            status: .completed,
            finalMarkdown: "1. **Auth Group**",
            sessionID: "agy-grp-1",
            groupingMetadata: groupingMeta
        )

        let deletedIDs = await engine.deleteReadOnlyContextThreads { record in
            record.reviewMetadata?.sessionID == groupSessionID
                || record.groupingMetadata?.sessionID == groupSessionID
        }
        XCTAssertEqual(Set(deletedIDs), Set([reviewTurn.record.id, groupingTurn.record.id]))
        let remainingReview = await store.thread(id: reviewTurn.record.id)
        let remainingGrouping = await store.thread(id: groupingTurn.record.id)
        XCTAssertNil(remainingReview)
        XCTAssertNil(remainingGrouping)
        XCTAssertEqual(Set(driver.deletedSessionIDs), Set(["agy-rev-1", "agy-grp-1"]))
    }

    func testDeletingReviewThreadDeletesManagedReportOnly() async throws {
        let session = MockProviderSession(provider: .agy)
        let driver = MockProviderDriver(kind: .agy, session: session)
        let (_, _, engine) = makeEngine(driver: driver)
        let fm = FileManager.default

        let reportsDir = AICodeReviewer.defaultReportsDirectory(for: repoDir)
        try fm.createDirectory(at: reportsDir, withIntermediateDirectories: true)
        let managedReport = reportsDir.appendingPathComponent("review-\(UUID().uuidString).md")
        try Data("# Review".utf8).write(to: managedReport)
        let outsideReport = repoDir.appendingPathComponent("user-notes.md")
        try Data("# Mine".utf8).write(to: outsideReport)

        func makeReviewThread(reportPath: String) async throws -> UUID {
            let meta = AgentReviewThreadMetadata(targetKind: "workingTree", reviewChangedFiles: ["src/App.swift"])
            let turn = try await engine.beginExternalManagedTurn(
                title: "Review",
                origin: .review,
                projectID: UUID(),
                repoRootPath: repoDir.path,
                worktreePath: repoDir.path,
                branch: "main",
                modelSelection: ModelSelection(provider: .agy, modelID: "mock-model"),
                runtimeMode: .readOnly,
                userMessage: "Review",
                reviewMetadata: meta
            )
            var done = meta
            done.reportFilePath = reportPath
            await engine.finishExternalManagedTurn(
                threadID: turn.record.id,
                turnID: turn.turnID,
                status: .completed,
                finalMarkdown: "# Review",
                reviewMetadata: done
            )
            return turn.record.id
        }

        // Manual deletion (sidebar) removes the managed report.
        let manualID = try await makeReviewThread(reportPath: managedReport.standardizedFileURL.path)
        _ = try await engine.execute(.deleteThread(threadID: manualID))
        XCTAssertFalse(fm.fileExists(atPath: managedReport.path))

        // A report path outside DiffCode's reports folder is never touched.
        let outsideID = try await makeReviewThread(reportPath: outsideReport.path)
        _ = await engine.deleteReadOnlyContextThreads { $0.id == outsideID }
        let remaining = await engine.thread(id: outsideID)
        XCTAssertNil(remaining)
        XCTAssertTrue(fm.fileExists(atPath: outsideReport.path))
    }

    func testBoundedEventChannelCoalescesHighFrequencyDeltasWithoutDroppingText() async throws {
        let threadA = UUID()
        let threadB = UUID()
        let turnA = UUID()
        let turnB = UUID()
        let channel = BoundedEventChannel(capacity: 16, onTerminate: {})

        // Burst 1,500 single-token thinking & message chunks interleaved across two threads before draining.
        var expectedThinkingA = ""
        var expectedMessageA = ""
        for i in 0..<750 {
            let chunk = "T\(i)-"
            expectedThinkingA += chunk
            channel.yield(.turnDelta(threadID: threadA, turnID: turnA, delta: .thinkingDelta(chunk)))
            if i % 200 == 0 {
                channel.yield(.turnDelta(threadID: threadB, turnID: turnB, delta: .messageDelta("B\(i) ")))
            }
        }
        channel.yield(.turnDelta(threadID: threadA, turnID: turnA, delta: .thinkingFinished(durationSeconds: 1.5)))
        channel.yield(.turnDelta(threadID: threadA, turnID: turnA, delta: .toolCallStarted(id: "tc-1", title: "Bash", kind: "execute", input: "ls", segmentKey: "execute")))
        for i in 0..<750 {
            let chunk = "M\(i)-"
            expectedMessageA += chunk
            channel.yield(.turnDelta(threadID: threadA, turnID: turnA, delta: .messageDelta(chunk)))
        }
        // Interleave a second thinking segment after the message segment: must NOT coalesce across `.messageDelta`.
        channel.yield(.turnDelta(threadID: threadA, turnID: turnA, delta: .thinkingDelta("after-msg")))
        channel.finish()

        var drained: [OrchestrationEvent] = []
        while let ev = await channel.next() {
            drained.append(ev)
        }

        let threadADeltas: [ProviderStreamDelta] = drained.compactMap { ev in
            if case .turnDelta(threadA, turnA, let delta) = ev { return delta }
            return nil
        }
        XCTAssertEqual(threadADeltas.count, 5)
        XCTAssertEqual(threadADeltas[0], .thinkingDelta(expectedThinkingA))
        XCTAssertEqual(threadADeltas[1], .thinkingFinished(durationSeconds: 1.5))
        XCTAssertEqual(threadADeltas[2], .toolCallStarted(id: "tc-1", title: "Bash", kind: "execute", input: "ls", segmentKey: "execute"))
        XCTAssertEqual(threadADeltas[3], .messageDelta(expectedMessageA))
        XCTAssertEqual(threadADeltas[4], .thinkingDelta("after-msg"))

        let threadBDeltas: [ProviderStreamDelta] = drained.compactMap { ev in
            if case .turnDelta(threadB, turnB, let delta) = ev { return delta }
            return nil
        }
        XCTAssertEqual(threadBDeltas, [.messageDelta("B0 B200 B400 B600 ")])
    }

    func testBoundedEventChannelEvictsSupersededUpdatesBeforeTextAndPreservesToolFields() async throws {
        let threadID = UUID()
        let turnID = UUID()
        let channel = BoundedEventChannel(capacity: 16, onTerminate: {})

        channel.yield(.turnDelta(threadID: threadID, turnID: turnID, delta: .messageDelta("keep-prefix")))
        channel.yield(.turnDelta(threadID: threadID, turnID: turnID, delta: .toolCallStarted(id: "tc-1", title: "Run", kind: "execute", input: nil, segmentKey: "execute")))
        channel.yield(.turnDelta(threadID: threadID, turnID: turnID, delta: .toolCallUpdated(id: "tc-1", title: "Run ls", status: .inputAvailable, input: "ls -la", output: nil)))
        for i in 0..<24 {
            channel.yield(.turnDelta(threadID: threadID, turnID: turnID, delta: .usageUpdated(MessageTraceUsage(inputTokens: i + 1))))
            channel.yield(.turnDelta(threadID: threadID, turnID: turnID, delta: .toolCallUpdated(id: "tc-1", title: nil, status: .inputAvailable, input: nil, output: "line-\(i)")))
        }
        channel.yield(.turnDelta(threadID: threadID, turnID: turnID, delta: .toolCallUpdated(id: "tc-1", title: nil, status: .outputAvailable, input: nil, output: "done")))
        let finishedTurn = AgentTurnRecord(id: turnID, userMessage: "go", status: .completed)
        channel.yield(.turnFinished(threadID: threadID, turn: finishedTurn))
        channel.finish()

        var drained: [OrchestrationEvent] = []
        while let ev = await channel.next() {
            drained.append(ev)
        }

        var reconstructed = AgentTurnRecord(id: turnID, userMessage: "go", status: .running)
        for ev in drained {
            if case .turnDelta(threadID, turnID, let delta) = ev {
                _ = reconstructed.apply(delta: delta)
            }
        }
        XCTAssertTrue(reconstructed.items.contains {
            if case .markdown("keep-prefix") = $0.kind { return true }
            return false
        })
        XCTAssertTrue(reconstructed.items.contains {
            if case let .toolCall(id, title, _, input, output, status, _, _) = $0.kind {
                return id == "tc-1" && title == "Run ls" && status == .outputAvailable && input == "ls -la" && output == "done"
            }
            return false
        })
        XCTAssertTrue(drained.contains {
            if case .turnFinished(threadID, let turn) = $0 { return turn.id == turnID }
            return false
        })
    }

    func testSwitchingToAnotherProviderAndBackBeforeSendingDoesNotTriggerHandover() async throws {
        let agySession = MockProviderSession(provider: .agy)
        let agyDriver = MockProviderDriver(kind: .agy, session: agySession)
        let codexSession = MockProviderSession(provider: .codex)
        let codexDriver = MockProviderDriver(kind: .codex, session: codexSession)
        let claudeSession = MockProviderSession(provider: .claude)
        let claudeDriver = MockProviderDriver(kind: .claude, session: claudeSession)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                case .claude: return claudeDriver
                default: return nil
                }
            }
        )

        let agyModel1 = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon")
        let agyModel2 = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-hydrogen-high")
        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")
        let claudeModel = ModelSelection(provider: .claude, instanceID: "claude-default", modelID: "claude-sonnet-4-6")

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Toggle Back",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: agyModel1,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))

        // Turn 1 on agyModel1
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "First turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }
        let turn1SessionID = agySession.sessionID

        // Toggle agy -> codex -> claude -> agy (nothing sent in between)
        let afterCodex = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel)))
        XCTAssertNil(afterCodex.providerSessionID)
        XCTAssertEqual(afterCodex.pendingSessionRebuildReason, "provider_switch")

        _ = try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: claudeModel))

        let afterBackToAgy = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: agyModel1)))
        XCTAssertEqual(afterBackToAgy.providerSessionID, turn1SessionID)
        XCTAssertNil(afterBackToAgy.pendingSessionRebuildReason)
        let closeCountBeforeTurn2 = await agySession.closeCallCount
        XCTAssertEqual(closeCountBeforeTurn2, 0)

        // Turn 2 on agyModel1 must reuse the existing live session without handover or portable context injection
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Second turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }

        let afterTurn2 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertNil(afterTurn2.turns[1].handover)
        XCTAssertEqual(afterTurn2.turns[1].providerSessionID, turn1SessionID)
        XCTAssertEqual(agyDriver.startedResumeSessionIDs.count, 1)
        let promptsOnAgy = await agySession.startedPrompts
        XCTAssertEqual(promptsOnAgy.count, 2)
        XCTAssertEqual(promptsOnAgy[1], "Second turn")

        // Toggling away and back to a DIFFERENT model on the SAME provider/instance triggers only .modelSwitch (not session handover)
        _ = try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel))
        let backDifferentModel = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: agyModel2)))
        XCTAssertEqual(backDifferentModel.providerSessionID, turn1SessionID)
        XCTAssertNil(backDifferentModel.pendingSessionRebuildReason)

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Third turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 3
        }
        let afterTurn3 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(afterTurn3.turns[2].handover?.kind, .modelSwitch)
        XCTAssertEqual(afterTurn3.turns[2].handover?.fromModelID, "gemini-4-neon")
        XCTAssertEqual(afterTurn3.turns[2].handover?.toModelID, "gemini-4-hydrogen-high")

        // Real cross-provider switch (sending on codex) closes the parked agy session and triggers handover
        _ = try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel))
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Fourth turn on codex",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 4
        }
        let afterTurn4 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(afterTurn4.turns[3].handover?.kind, .providerAndModelSwitch)
        XCTAssertEqual(afterTurn4.turns[3].handover?.reason, "provider_switch")
        let closeCountAfterTurn4 = await agySession.closeCallCount
        XCTAssertEqual(closeCountAfterTurn4, 1)
    }

    func testToggleBackAfterRestartAndNonSwitchRebuildPreservation() async throws {
        let agySession = MockProviderSession(provider: .agy)
        let agyDriver = MockProviderDriver(kind: .agy, session: agySession)
        let codexSession = MockProviderSession(provider: .codex)
        let codexDriver = MockProviderDriver(kind: .codex, session: codexSession)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)

        let engine1 = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let agyModel = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon")
        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")

        let thread = try XCTUnwrap(try await engine1.execute(.createThread(
            id: nil,
            title: "Restart Toggle",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: agyModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine1.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Turn 1",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine1.thread(id: thread.id)?.isRunning == false }

        // Toggle to codex, then simulate restart with a fresh OrchestrationEngine (no suspendedSessions in memory)
        _ = try await engine1.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel))

        let engine2 = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )
        let restored = try XCTUnwrap(try await engine2.execute(.setModelSelection(threadID: thread.id, modelSelection: agyModel)))
        XCTAssertEqual(restored.providerSessionID, agySession.sessionID)
        XCTAssertNil(restored.pendingSessionRebuildReason)

        _ = try await engine2.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Turn 2 after restart",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine2.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        let afterTurn2 = try XCTUnwrap(await engine2.thread(id: thread.id))
        XCTAssertNil(afterTurn2.turns[1].handover)
        XCTAssertEqual(agyDriver.startedResumeSessionIDs.last ?? nil, agySession.sessionID)

        // Switching away and back must NOT clear a non-switch rebuild reason like worktree_changed
        let otherDir = tempRoot.appendingPathComponent("other-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        _ = try await engine2.execute(.updateThreadMetadata(
            threadID: thread.id,
            title: nil,
            updateBranch: false,
            branch: nil,
            updateWorktreePath: true,
            worktreePath: otherDir.path
        ))
        _ = try await engine2.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel))
        let backAfterWorktree = try XCTUnwrap(try await engine2.execute(.setModelSelection(threadID: thread.id, modelSelection: agyModel)))
        XCTAssertNil(backAfterWorktree.providerSessionID)
        XCTAssertEqual(backAfterWorktree.pendingSessionRebuildReason, "worktree_changed")
    }

    func testNativeForkAndRollbackPreservesNewSessionIDAcrossToggleBack() async throws {
        let agySession = MockProviderSession(provider: .agy, sessionID: "sess-source")
        let forkedSession = MockProviderSession(provider: .agy, sessionID: "sess-forked")
        let agyDriver = MockProviderDriver(kind: .agy, session: agySession)
        agyDriver.nativeCapabilitiesOverride = ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: false,
            supportsNativeRollback: true,
            supportsForkWhileRunning: false
        )
        agyDriver.forkedSession = forkedSession
        let codexSession = MockProviderSession(provider: .codex, sessionID: "sess-codex")
        let codexDriver = MockProviderDriver(kind: .codex, session: codexSession)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let agyModel = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon")
        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")

        let source = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Native Fork Source",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: agyModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: source.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: source.id)?.isRunning == false }

        let forked = try XCTUnwrap(try await engine.execute(.forkThread(
            sourceThreadID: source.id,
            upToTurnID: nil,
            newWorktreePath: nil
        )))
        XCTAssertEqual(forked.providerSessionID, "sess-forked")
        XCTAssertEqual(forked.turns.last?.providerSessionID, "sess-source")

        // Toggle away and back after fork -> must restore "sess-forked", NOT "sess-source"
        let forkedOnCodex = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: forked.id, modelSelection: codexModel)))
        XCTAssertNil(forkedOnCodex.providerSessionID)
        XCTAssertEqual(forkedOnCodex.stashedProviderSession?.providerSessionID, "sess-forked")

        // Even across simulated restart while toggled to codex
        let engineAfterRestart = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )
        let forkedBack = try XCTUnwrap(try await engineAfterRestart.execute(.setModelSelection(threadID: forked.id, modelSelection: agyModel)))
        XCTAssertEqual(forkedBack.providerSessionID, "sess-forked")
        XCTAssertNil(forkedBack.pendingSessionRebuildReason)

        // Now test native rollback (.deferredResumeAt):
        _ = try await engineAfterRestart.execute(.dispatchMessage(threadID: forkedBack.id, text: "Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engineAfterRestart.thread(id: forkedBack.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        agyDriver.rollbackOutcome = .deferredResumeAt(sessionID: "sess-rolled", resumeAtMessageID: "asst-msg-1")
        let rolledBack = try XCTUnwrap(try await engineAfterRestart.execute(.rewindThread(
            threadID: forkedBack.id,
            upToTurnID: forkedBack.turns[1].id
        )))
        XCTAssertEqual(rolledBack.providerSessionID, "sess-rolled")
        XCTAssertEqual(rolledBack.pendingNativeRollbackAssistantMessageID, "asst-msg-1")

        // Toggle away -> stashes both sess-rolled and asst-msg-1 and clears them from active record
        let rolledOnCodex = try XCTUnwrap(try await engineAfterRestart.execute(.setModelSelection(threadID: forkedBack.id, modelSelection: codexModel)))
        XCTAssertNil(rolledOnCodex.providerSessionID)
        XCTAssertNil(rolledOnCodex.pendingNativeRollbackAssistantMessageID)

        // Toggle back -> restores BOTH sess-rolled and asst-msg-1
        let rolledBackToAgy = try XCTUnwrap(try await engineAfterRestart.execute(.setModelSelection(threadID: forkedBack.id, modelSelection: agyModel)))
        XCTAssertEqual(rolledBackToAgy.providerSessionID, "sess-rolled")
        XCTAssertEqual(rolledBackToAgy.pendingNativeRollbackAssistantMessageID, "asst-msg-1")

        // Toggle away again and ACTUALLY send on codex -> must inject portable history and NOT pass asst-msg-1 to codex
        _ = try await engineAfterRestart.execute(.setModelSelection(threadID: forkedBack.id, modelSelection: codexModel))
        _ = try await engineAfterRestart.execute(.dispatchMessage(threadID: forkedBack.id, text: "Send on codex", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engineAfterRestart.thread(id: forkedBack.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        XCTAssertEqual(codexDriver.startedResumeAtMessageIDs.last ?? "unexpected", nil)
        let codexPrompts = await codexSession.startedPrompts
        XCTAssertTrue(codexPrompts.last?.contains("Turn 1") == true)
    }

    func testResetProviderSessionsIsolatesSuspendedSessionFromActiveOtherProvider() async throws {
        let agySession = MockProviderSession(provider: .agy, sessionID: "sess-agy")
        let agyDriver = MockProviderDriver(kind: .agy, session: agySession)
        let codexSession = MockProviderSession(provider: .codex, sessionID: "sess-codex")
        let codexDriver = MockProviderDriver(kind: .codex, session: codexSession)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let agyModel = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon")
        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Reset Isolation",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: agyModel,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "On agy", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        // Park agy, switch to codex, and start a running turn on codex
        _ = try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel))
        codexSession.holdPromptGate = true
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Running on codex", attachments: [], mode: .startImmediately))
        try await waitUntil { await codexSession.startedPrompts.count == 1 }

        // Resetting .agy must NOT interrupt or close the active .codex run
        _ = await engine.resetProviderSessions(for: .agy, instanceID: "agy-default")
        let duringRun = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertTrue(duringRun.isRunning)
        let codexClosesDuring = await codexSession.closeCallCount
        XCTAssertEqual(codexClosesDuring, 0)

        codexSession.holdPromptGate = false
        codexSession.releaseCurrentPrompt()
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }
    }

    func testDispatchRestoreCrossInstanceAndEmptySessionIDLiveReuse() async throws {
        let agySession = MockProviderSession(provider: .agy, sessionID: "")
        let agyDriver = MockProviderDriver(kind: .agy, session: agySession)
        let codexSession = MockProviderSession(provider: .codex, sessionID: "sess-codex")
        let codexDriver = MockProviderDriver(kind: .codex, session: codexSession)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in
                switch kind {
                case .agy: return agyDriver
                case .codex: return codexDriver
                default: return nil
                }
            }
        )

        let agyDefault = ModelSelection(provider: .agy, instanceID: "agy-default", modelID: "gemini-4-neon")
        let agyCustom = ModelSelection(provider: .agy, instanceID: "agy-work", modelID: "gemini-4-neon")
        let codexModel = ModelSelection(provider: .codex, instanceID: "codex-default", modelID: "gpt-5.4")

        let thread = try XCTUnwrap(try await engine.execute(.createThread(
            id: nil,
            title: "Empty Session & Dispatch Restore",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: agyDefault,
            runtimeMode: .fullAccess,
            interactionMode: .default
        )))
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 1
        }

        // 1) Toggle to codex, then restore via direct dispatchMessage(modelSelection: agyDefault)
        _ = try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: codexModel))
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Turn 2 direct restore",
            attachments: [],
            mode: .startImmediately,
            modelSelection: agyDefault
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 2
        }
        let afterT2 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertNil(afterT2.turns[1].handover)
        let promptsAfterT2 = await agySession.startedPrompts
        XCTAssertEqual(promptsAfterT2, ["Turn 1", "Turn 2 direct restore"])

        // 2) Same-provider cross-instance toggle & toggle-back (agy-default -> agy-work -> agy-default)
        let onCustom = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: agyCustom)))
        XCTAssertEqual(onCustom.pendingSessionRebuildReason, "provider_switch")
        let backDefault = try XCTUnwrap(try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: agyDefault)))
        XCTAssertNil(backDefault.pendingSessionRebuildReason)

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Turn 3 after instance toggle",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 3
        }
        let afterT3 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertNil(afterT3.turns[2].handover)

        // 3) Real cross-instance switch (agy-default -> agy-work + send) triggers handover
        _ = try await engine.execute(.setModelSelection(threadID: thread.id, modelSelection: agyCustom))
        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Turn 4 on custom instance",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            let t = await engine.thread(id: thread.id)
            return t?.isRunning == false && t?.turns.count == 4
        }
        let afterT4 = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(afterT4.turns[3].handover?.kind, .providerAndModelSwitch)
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
    var nativeCapabilitiesOverride: ProviderNativeCapabilities = .none
    var forkedSession: MockProviderSession?
    var rollbackOutcome: ProviderNativeRollbackOutcome = .unsupported
    private let lock = NSLock()
    private var _startedResumeSessionIDs: [String?] = []
    private var _startedResumeAtMessageIDs: [String?] = []
    private var _deletedSessionIDs: [String] = []

    var nativeCapabilities: ProviderNativeCapabilities { nativeCapabilitiesOverride }

    var startedResumeSessionIDs: [String?] {
        lock.withLock { _startedResumeSessionIDs }
    }

    var startedResumeAtMessageIDs: [String?] {
        lock.withLock { _startedResumeAtMessageIDs }
    }

    var deletedSessionIDs: [String] {
        lock.withLock { _deletedSessionIDs }
    }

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
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            resumeAtMessageID: nil,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        lock.withLock {
            _startedResumeSessionIDs.append(resumeSessionID)
            _startedResumeAtMessageIDs.append(resumeAtMessageID)
        }
        return session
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
        forkedSession
    }

    func rollbackSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sessionID: String,
        beforeTurnID: String?,
        upToAssistantMessageID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeRollbackOutcome {
        rollbackOutcome
    }

    func deleteSession(config: ProviderInstanceConfig, sessionID: String, childSessionIDs: [String]) async {
        lock.withLock {
            _deletedSessionIDs.append(sessionID)
            _deletedSessionIDs.append(contentsOf: childSessionIDs)
        }
    }
}

private final class MockProviderSession: T3ProviderSession, @unchecked Sendable {
    let sessionID: String
    let provider: T3ProviderKind

    private let lock = NSLock()
    private var _startedPrompts: [String] = []
    private var _steeredPrompts: [String] = []
    private var _lastPermissionDecision: RuntimeRequestDecision?
    private var _closeCallCount: Int = 0
    private var promptContinuation: CheckedContinuation<Void, Error>?

    var holdPromptGate = false
    var emitPermissionRequest = false
    var emitQuestionRequest = false
    weak var engineBridge: OrchestrationEngine?
    var onSendMutation: (@Sendable (String) throws -> Void)?
    var customUsageSequence: [MessageTraceUsage]?
    var customDeltaEmitter: (@Sendable (@Sendable (ProviderStreamDelta) -> Void) -> Void)?
    var steerHandler: (@Sendable (String) async throws -> Void)?

    init(provider: T3ProviderKind, sessionID: String? = nil) {
        self.provider = provider
        self.sessionID = sessionID ?? "mock-session-\(UUID().uuidString)"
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

    var closeCallCount: Int {
        get async { lock.withLock { _closeCallCount } }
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

        if emitQuestionRequest, let engine = engineBridge {
            let threads = await engine.listThreads(includeArchived: true)
            if let threadID = threads.first?.id {
                onDelta(.toolCallStarted(id: "tc-ask-1", title: "Run ask_question", kind: "other", input: "{}", segmentKey: "other"))
                onDelta(.userInputRequested(
                    id: "q-ask-1",
                    title: "Question",
                    questions: [
                        UserInputQuestion(id: "q-single", header: "Mode", question: "Single?", isMultiSelect: false, options: [UserInputQuestion.Option(label: "A")]),
                        UserInputQuestion(id: "q-multi", header: "Targets", question: "Multi?", isMultiSelect: true, options: [UserInputQuestion.Option(label: "X"), UserInputQuestion.Option(label: "Y")]),
                    ]
                ))
                _ = await engine.awaitRuntimeRequestResolution(threadID: threadID, requestID: "q-ask-1")
            }
        }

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

        if let customDeltaEmitter {
            customDeltaEmitter(onDelta)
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
        if let steerHandler {
            try await steerHandler(prompt)
        }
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

    func close() async {
        lock.withLock { _closeCallCount += 1 }
    }
}

private final class LockedTurnCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
