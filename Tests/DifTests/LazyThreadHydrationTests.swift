import XCTest
@testable import DifKit

final class LazyThreadHydrationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "LazyThreadsTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeRichThread(
        id: UUID = UUID(),
        title: String,
        origin: AgentThreadOrigin = .chat,
        projectID: UUID? = nil,
        repoRootPath: String? = "/tmp/repo",
        worktreePath: String? = "/tmp/repo",
        branch: String? = "main",
        isRunning: Bool = false,
        hasUnread: Bool = false,
        isArchived: Bool = false,
        settled: Bool = false,
        turnCount: Int = 3,
        parentThreadID: UUID? = nil,
        includeSubagentItems: Bool = false,
        includePendingQuestion: Bool = false,
        queuedCount: Int = 0
    ) -> AgentThreadRecord {
        let now = Date()
        var turns: [AgentTurnRecord] = (0..<turnCount).map { idx in
            var items: [AgentTurnItem] = [
                AgentTurnItem(createdAt: now, kind: .markdown(text: "Turn \(idx) response payload"))
            ]
            if includeSubagentItems && idx == 0 {
                items.append(AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "sub-1",
                        title: "Researcher",
                        role: "researcher",
                        agentType: "explore",
                        modelID: "claude-sonnet",
                        status: .completed,
                        prompt: "Inspect files",
                        resultText: "Done",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: "child-sess-1",
                        usage: nil,
                        durationMs: 1200
                    )
                ))
                items.append(AgentTurnItem(
                    createdAt: now,
                    kind: .subagent(
                        id: "sub-2",
                        title: "Verifier",
                        role: "verifier",
                        agentType: "verify",
                        modelID: "claude-sonnet",
                        status: .running,
                        prompt: "Verify build",
                        resultText: nil,
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: "child-sess-2",
                        usage: nil,
                        durationMs: nil
                    )
                ))
            }
            if includePendingQuestion && idx == turnCount - 1 {
                items.append(AgentTurnItem(
                    createdAt: now,
                    kind: .runtimeRequest(
                        requestID: "req-q1",
                        title: "Pick an option",
                        detail: nil,
                        questions: [
                            UserInputQuestion(
                                id: "q1",
                                header: "Mode",
                                question: "Choose mode",
                                options: [UserInputQuestion.Option(label: "Fast", description: "Fast mode")]
                            )
                        ],
                        resolution: nil
                    )
                ))
            }
            let status: AgentTurnStatus = (includePendingQuestion && idx == turnCount - 1)
                ? .waitingApproval
                : (isRunning && idx == turnCount - 1 ? .running : .completed)
            return AgentTurnRecord(
                userMessage: "Prompt \(idx)",
                items: items,
                assistantMarkdown: "Turn \(idx) response payload",
                status: status,
                startedAt: now,
                finishedAt: status.isActive ? nil : now
            )
        }
        if turns.isEmpty && isRunning {
            turns.append(AgentTurnRecord(userMessage: "Running", status: .running, startedAt: now))
        }
        let queued: [QueuedThreadMessage] = (0..<queuedCount).map { idx in
            QueuedThreadMessage(text: "Queued \(idx)")
        }
        let subMeta: AgentSubagentMetadata? = origin == .subagent
            ? AgentSubagentMetadata(
                providerSubagentID: "provider-sub-\(id.uuidString.prefix(6))",
                childSessionID: "session-\(id.uuidString.prefix(6))",
                status: isRunning ? .running : .completed
            )
            : nil

        return AgentThreadRecord(
            id: id,
            title: title,
            origin: origin,
            projectID: projectID,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath,
            branch: branch,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .plan,
            turns: turns,
            queuedMessages: queued,
            isPinned: false,
            isArchived: isArchived,
            hasUnread: hasUnread,
            isRunning: isRunning,
            latestTurnStatus: turns.last?.status,
            createdAt: now.addingTimeInterval(-3600),
            updatedAt: now,
            settledOverride: settled ? .settled : nil,
            settledAt: settled ? now : nil,
            parentThreadID: parentThreadID,
            subagentMetadata: subMeta,
            personaID: "soul-engineer",
            hasCustomTitle: true,
            titleNeedsRefinement: false
        )
    }

    // MARK: - 1. Legacy v1 index.json Migration & Zero-Decode Cold Start

    func testLegacyV1IndexMigratesOnceThenColdStartsWithZeroFullDecodes() async throws {
        let dir = try makeTempDir(prefix: "LegacyV1Index")
        let projectID = UUID()
        let activeThread = makeRichThread(
            title: "Active With Subagents",
            projectID: projectID,
            hasUnread: true,
            settled: false,
            turnCount: 4,
            includeSubagentItems: true,
            includePendingQuestion: true
        )
        let settledThread = makeRichThread(
            title: "Historical Settled",
            projectID: projectID,
            settled: true,
            turnCount: 6
        )
        let childThread = makeRichThread(
            title: "Subagent Worker",
            origin: .subagent,
            projectID: projectID,
            settled: true,
            turnCount: 2,
            parentThreadID: activeThread.id
        )

        let encoder = SharedJSONCodecs.makeEncoder(iso8601Dates: true, outputFormatting: [.sortedKeys])
        for record in [activeThread, settledThread, childThread] {
            let data = try encoder.encode(record)
            try data.write(to: dir.appendingPathComponent("\(record.id.uuidString).json"), options: .atomic)
        }

        // Write a genuine v1 index.json lacking v2 fields (no schemaVersion, settledOverride, subagentCount, pendingInputKind, etc.)
        struct LegacyV1Entry: Codable {
            var id: UUID
            var title: String
            var origin: AgentThreadOrigin
            var projectID: UUID?
            var repoRootPath: String?
            var worktreePath: String?
            var isPinned: Bool
            var isArchived: Bool
            var hasUnread: Bool
            var isRunning: Bool
            var latestTurnStatus: AgentTurnStatus?
            var turnCount: Int
            var createdAt: Date
            var updatedAt: Date
            var scheduledTaskID: UUID?
            var parentThreadID: UUID?
            var needsRecoveryCheck: Bool?
        }
        struct LegacyV1Envelope: Codable {
            var version: Int
            var entries: [LegacyV1Entry]
        }
        let legacyEnvelope = LegacyV1Envelope(
            version: 1,
            entries: [activeThread, settledThread, childThread].map { r in
                LegacyV1Entry(
                    id: r.id,
                    title: r.title,
                    origin: r.origin,
                    projectID: r.projectID,
                    repoRootPath: r.repoRootPath,
                    worktreePath: r.worktreePath,
                    isPinned: r.isPinned,
                    isArchived: r.isArchived,
                    hasUnread: r.hasUnread,
                    isRunning: r.isRunning,
                    latestTurnStatus: r.latestTurnStatus,
                    turnCount: r.turns.count,
                    createdAt: r.createdAt,
                    updatedAt: r.updatedAt,
                    scheduledTaskID: r.scheduledTaskID,
                    parentThreadID: r.parentThreadID,
                    needsRecoveryCheck: r.hasUnsettledRuntimeState
                )
            }
        )
        try encoder.encode(legacyEnvelope).write(to: dir.appendingPathComponent("index.json"), options: .atomic)

        // Launch 1: migrates v1 -> v2 once without populating LRU record cache
        let migratingStore = ThreadStore(directoryURL: dir)
        let migratedEntries = await migratingStore.indexEntries(includeArchived: true)
        XCTAssertEqual(migratedEntries.count, 3)
        let cachedAfterMigration = await migratingStore.cachedRecordCount
        XCTAssertEqual(cachedAfterMigration, 0, "Migration must not populate LRU cache with full records")
        let migratedMap = Dictionary(uniqueKeysWithValues: migratedEntries.map { ($0.id, $0) })
        XCTAssertEqual(migratedMap[activeThread.id]?.schemaVersion, ThreadIndexEntry.currentSchemaVersion)
        XCTAssertEqual(migratedMap[activeThread.id]?.isSettled, false)
        XCTAssertEqual(migratedMap[activeThread.id]?.subagentCount, 2)
        XCTAssertEqual(migratedMap[activeThread.id]?.activeSubagentCount, 1)
        XCTAssertEqual(migratedMap[activeThread.id]?.pendingInputKind, .question)
        XCTAssertEqual(migratedMap[settledThread.id]?.isSettled, true)
        XCTAssertEqual(migratedMap[childThread.id]?.providerSubagentID, childThread.subagentMetadata?.providerSubagentID)

        // Launch 2: cold start reads ONLY v2 index.json with ZERO <uuid>.json full decodes
        let coldStore = ThreadStore(directoryURL: dir)
        let stubs = await coldStore.listThreadStubs(includeArchived: true)
        let coldDecodes = await coldStore.fullRecordDecodeCount
        let coldCached = await coldStore.cachedRecordCount
        XCTAssertEqual(stubs.count, 3)
        XCTAssertEqual(coldDecodes, 0, "Cold start listing stubs must decode zero <uuid>.json files")
        XCTAssertEqual(coldCached, 0)

        let stubByID = Dictionary(uniqueKeysWithValues: stubs.map { ($0.id, $0) })
        let activeStub = try XCTUnwrap(stubByID[activeThread.id])
        XCTAssertFalse(activeStub.isBodyHydrated)
        XCTAssertTrue(activeStub.turns.isEmpty)
        XCTAssertEqual(activeStub.persistedTurnCount, 4)
        XCTAssertTrue(activeStub.hasPersistedTurns)
        XCTAssertEqual(activeStub.pendingInputKind, .question)
        XCTAssertEqual(activeStub.subagentCounts.total, 2)
        XCTAssertEqual(activeStub.subagentCounts.active, 1)
        XCTAssertEqual(SidebarThreadSummary(from: activeStub), SidebarThreadSummary(from: activeThread))

        let settledStub = try XCTUnwrap(stubByID[settledThread.id])
        XCTAssertTrue(settledStub.isSettled)
        XCTAssertEqual(SidebarThreadSummary(from: settledStub), SidebarThreadSummary(from: settledThread))
    }

    // MARK: - 2. Data Safety Guard: Stubs Never Overwrite Persisted History

    func testSavingUnhydratedStubThrowsAndPreservesFullDiskTurns() async throws {
        let dir = try makeTempDir(prefix: "StubWriteGuard")
        let store = ThreadStore(directoryURL: dir)
        let original = makeRichThread(title: "Important History", settled: false, turnCount: 5)
        try await store.save(original)

        let coldStore = ThreadStore(directoryURL: dir)
        let stub = try XCTUnwrap(await coldStore.listThreadStubs(includeArchived: true).first)
        XCTAssertFalse(stub.isBodyHydrated)
        XCTAssertTrue(stub.turns.isEmpty)

        do {
            try await coldStore.save(stub)
            XCTFail("Expected ThreadStore.save to reject unhydrated stub")
        } catch let error as ThreadStoreError {
            XCTAssertEqual(error, .cannotPersistUnhydratedStub(original.id))
        }

        // Verify disk turns remain completely intact
        let verifyStore = ThreadStore(directoryURL: dir)
        let reloaded = try XCTUnwrap(await verifyStore.thread(id: original.id))
        XCTAssertTrue(reloaded.isBodyHydrated)
        XCTAssertEqual(reloaded.turns.count, 5)
        XCTAssertEqual(reloaded.turns.first?.userMessage, "Prompt 0")
        XCTAssertEqual(reloaded.turns.last?.userMessage, "Prompt 4")

        // OrchestrationEngine metadata mutations always load full record before saving
        let ckpt = CheckpointService(storageRootURL: try makeTempDir(prefix: "Ckpt"))
        let engine = OrchestrationEngine(threadStore: verifyStore, checkpointService: ckpt)
        let renamed = try await engine.execute(.renameThread(threadID: original.id, title: "Renamed Safely", isManual: true))
        XCTAssertEqual(renamed?.title, "Renamed Safely")
        XCTAssertEqual(renamed?.turns.count, 5)
        XCTAssertEqual(renamed?.isBodyHydrated, true)
    }

    // MARK: - 3. On-Demand Hydration & ViewModel Integration

    @MainActor
    func testViewModelTriggersHydrationOnSelectionSideChatAndSubagentPreview() async throws {
        let dir = try makeTempDir(prefix: "VMHydrate")
        let store = ThreadStore(directoryURL: dir)
        let parent = makeRichThread(title: "Parent", settled: false, turnCount: 2, includeSubagentItems: true)
        let settled = makeRichThread(title: "Settled", settled: true, turnCount: 3)
        let sideChat = makeRichThread(title: "Side", origin: .sideChat, settled: false, turnCount: 1, parentThreadID: parent.id)
        try await store.save(parent)
        try await store.save(settled)
        try await store.save(sideChat)

        let coldStore = ThreadStore(directoryURL: dir)
        let stubs = await coldStore.listThreadStubs(includeArchived: true)
        let vm = AgentWorkspaceViewModel()
        var hydratedRequests: [UUID] = []
        vm.onHydrateThread = { id in
            hydratedRequests.append(id)
        }
        vm.threads = stubs

        XCTAssertEqual(vm.sidebarActiveThreads.map(\.id), [parent.id])
        XCTAssertEqual(vm.sidebarSettledThreads.map(\.id), [settled.id])
        // 2 indexed subagents + 1 persisted non-empty side chat nested under `parent`.
        XCTAssertEqual(vm.sidebarActiveThreads.first?.subagentCount, 3)

        vm.selectRealThread(settled.id)
        XCTAssertTrue(hydratedRequests.contains(settled.id))

        // On-demand hydration replaces stub cleanly and threadsEqualFast detects stub -> hydrated transition
        let hydratedSettled = try XCTUnwrap(await coldStore.thread(id: settled.id))
        let stubBefore = try XCTUnwrap(vm.thread(forID: settled.id))
        XCTAssertFalse(threadsEqualFast(stubBefore, hydratedSettled))
        if let idx = vm.threads.firstIndex(where: { $0.id == settled.id }) {
            vm.threads[idx] = hydratedSettled
        }
        XCTAssertEqual(vm.thread(forID: settled.id)?.isBodyHydrated, true)
        XCTAssertEqual(vm.thread(forID: settled.id)?.turns.count, 3)

        // Side chat activation requests both side chat and parent hydration
        hydratedRequests.removeAll()
        vm.activeSideChatThreadID = sideChat.id
        XCTAssertTrue(hydratedRequests.contains(sideChat.id))
        XCTAssertTrue(hydratedRequests.contains(parent.id))
    }

    // MARK: - 4. Settled Intermediate Cleanup Marker Prevents Repeated Full Decodes

    func testSettledCleanupMarkerPreventsRepeatedFullDecodingAcrossRestarts() async throws {
        let root = try makeTempDir(prefix: "SettledMarker")
        let threadsDir = root.appendingPathComponent("threads", isDirectory: true)
        let ckptDir = root.appendingPathComponent("checkpoints", isDirectory: true)

        let seedStore = ThreadStore(directoryURL: threadsDir)
        let activeThread = makeRichThread(title: "Active Thread", settled: false, turnCount: 4)
        let settledA = makeRichThread(title: "Settled A", settled: true, turnCount: 5)
        let settledB = makeRichThread(title: "Settled B", settled: true, turnCount: 3)
        try await seedStore.save(activeThread)
        try await seedStore.save(settledA)
        try await seedStore.save(settledB)

        // Pass 1 on fresh store: decodes ONLY the 2 uncleaned settled threads, never the active thread
        let store1 = ThreadStore(directoryURL: threadsDir)
        let engine1 = OrchestrationEngine(threadStore: store1, checkpointService: CheckpointService(storageRootURL: ckptDir))
        _ = await engine1.cleanupIntermediateFilesForAllSettledThreads()
        let pass1Decodes = await store1.fullRecordDecodeCount
        XCTAssertEqual(pass1Decodes, 2, "Only the 2 uncleaned settled threads should be decoded")

        // Pass 2 on a cold store: all settled threads are already marked cleaned -> ZERO decodes
        let store2 = ThreadStore(directoryURL: threadsDir)
        let engine2 = OrchestrationEngine(threadStore: store2, checkpointService: CheckpointService(storageRootURL: ckptDir))
        _ = await engine2.cleanupIntermediateFilesForAllSettledThreads()
        let pass2Decodes = await store2.fullRecordDecodeCount
        XCTAssertEqual(pass2Decodes, 0, "Subsequent launch maintenance must decode zero already-cleaned settled threads")

        // Metadata-only rename on an already-cleaned settled thread preserves intermediateFilesCleaned == true
        _ = try await engine2.execute(.renameThread(threadID: settledA.id, title: "Settled A Renamed", isManual: true))
        let store3 = ThreadStore(directoryURL: threadsDir)
        let engine3 = OrchestrationEngine(threadStore: store3, checkpointService: CheckpointService(storageRootURL: ckptDir))
        _ = await engine3.cleanupIntermediateFilesForAllSettledThreads()
        let pass3Decodes = await store3.fullRecordDecodeCount
        XCTAssertEqual(pass3Decodes, 0, "Renaming a cleaned settled thread must keep it marked cleaned")
    }

    // MARK: - 5. Attachment Preflight & Zero-Copy Byte Scanner

    func testAttachmentPreflightAndZeroCopyScanner() async throws {
        let root = try makeTempDir(prefix: "AttachmentScan")
        let threadsDir = root.appendingPathComponent("threads", isDirectory: true)
        let attachmentsDir = root.appendingPathComponent("agent-attachments", isDirectory: true)
        let draftFile = root.appendingPathComponent("drafts.json")
        try FileManager.default.createDirectory(at: threadsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)

        let now = Date()
        // Empty attachments dir -> skip scan
        XCTAssertFalse(AppStore.hasOrphanAttachmentCandidates(
            in: attachmentsDir,
            excluding: [],
            graceInterval: 3600,
            now: now
        ))

        // Only fresh file within grace window -> skip scan
        let freshFile = attachmentsDir.appendingPathComponent("fresh.png")
        try Data([1, 2, 3]).write(to: freshFile)
        XCTAssertFalse(AppStore.hasOrphanAttachmentCandidates(
            in: attachmentsDir,
            excluding: [],
            graceInterval: 3600,
            now: now
        ))

        // Old file already referenced in memory -> skip scan
        let inMemOldFile = attachmentsDir.appendingPathComponent("in-memory.png")
        try Data([1, 2, 3]).write(to: inMemOldFile)
        let oldDate = now.addingTimeInterval(-7200)
        try FileManager.default.setAttributes(
            [.creationDate: oldDate, .modificationDate: oldDate],
            ofItemAtPath: inMemOldFile.path
        )
        XCTAssertFalse(AppStore.hasOrphanAttachmentCandidates(
            in: attachmentsDir,
            excluding: [inMemOldFile.path],
            graceInterval: 3600,
            now: now
        ))

        // Unreferenced old file -> preflight returns true
        let orphanOldFile = attachmentsDir.appendingPathComponent("orphan.png")
        try Data([1, 2, 3]).write(to: orphanOldFile)
        try FileManager.default.setAttributes(
            [.creationDate: oldDate, .modificationDate: oldDate],
            ofItemAtPath: orphanOldFile.path
        )
        XCTAssertTrue(AppStore.hasOrphanAttachmentCandidates(
            in: attachmentsDir,
            excluding: [inMemOldFile.path],
            graceInterval: 3600,
            now: now
        ))

        // Zero-copy scanner extracts plain, JSON-escaped, and draft paths while ignoring traversal attempts
        let threadJSON = """
        {"path1":"/Users/test/agent-attachments/plain-img.png","path2":"\\/Users\\/test\\/agent-attachments\\/escaped-img.jpg","bad":"/Users/test/agent-attachments/..secret.png"}
        """
        let draftJSON = """
        {"draft":"/Users/test/agent-attachments/draft-img.webp"}
        """
        try Data(threadJSON.utf8).write(to: threadsDir.appendingPathComponent("\(UUID().uuidString).json"))
        try Data(draftJSON.utf8).write(to: draftFile)

        let scanned = await AppStore.scanPersistedAttachmentPathsOffMain(
            threadsDirectory: threadsDir,
            draftFileURL: draftFile,
            attachmentsDirectory: attachmentsDir
        )
        let base = attachmentsDir.standardizedFileURL.path
        XCTAssertEqual(scanned, Set([
            base + "/plain-img.png",
            base + "/escaped-img.jpg",
            base + "/draft-img.webp",
        ]))
    }
}
