import Foundation
import XCTest
@testable import DifKit

final class SessionLifecycleAndCleanupTests: XCTestCase {
    private let fm = FileManager.default
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = fm.temporaryDirectory
            .appendingPathComponent("dif-session-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: tempRoot)
    }

    // MARK: - Antigravity Auth Detection & Disk Cleanup

    func testAntigravityDetectsAuthRequiredMarkers() {
        XCTAssertTrue(AntigravityDriver.detectsAuthRequired(in: "[-32000] auth_required"))
        XCTAssertTrue(AntigravityDriver.detectsAuthRequired(in: "Silent sign-in failed; session requests fail with auth_required"))
        XCTAssertTrue(AntigravityDriver.detectsAuthRequired(in: "keyringAuth: failed to get oauth params: unknown auth method:"))
        XCTAssertTrue(AntigravityDriver.detectsAuthRequired(in: "\(AntigravityDriver.authBrowserMarker) https://accounts.google.com"))
        XCTAssertFalse(AntigravityDriver.detectsAuthRequired(in: "[-32602] Invalid params"))
        XCTAssertFalse(AntigravityDriver.detectsAuthRequired(in: ""))
    }

    func testAntigravityIntermediateCleanupAndFullDelete() throws {
        let appData = tempRoot.appendingPathComponent("antigravity-acp", isDirectory: true)
        let rootID = "conv-root-\(UUID().uuidString)"
        let childID = "conv-child-\(UUID().uuidString)"
        let swarmID = "conv-swarm-\(UUID().uuidString)"
        let keepID = "conv-keep-\(UUID().uuidString)"

        // Create conversations, annotations, and brain directories
        let convDir = appData.appendingPathComponent("conversations", isDirectory: true)
        let annDir = appData.appendingPathComponent("annotations", isDirectory: true)
        let brainDir = appData.appendingPathComponent("brain", isDirectory: true)
        try fm.createDirectory(at: convDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: annDir, withIntermediateDirectories: true)

        for id in [rootID, childID, swarmID, keepID] {
            try Data("db".utf8).write(to: convDir.appendingPathComponent("\(id).db"))
            try Data("wal".utf8).write(to: convDir.appendingPathComponent("\(id).db-wal"))
            try Data("pbtxt".utf8).write(to: annDir.appendingPathComponent("\(id).pbtxt"))
            try fm.createDirectory(at: brainDir.appendingPathComponent(id, isDirectory: true), withIntermediateDirectories: true)
        }

        // Link childID via subagents/*.json and swarmID via swarm/members.json inside root brain
        let subagentsDir = brainDir
            .appendingPathComponent(rootID, isDirectory: true)
            .appendingPathComponent(".system_generated/subagents", isDirectory: true)
        let swarmDir = brainDir
            .appendingPathComponent(rootID, isDirectory: true)
            .appendingPathComponent(".system_generated/swarm", isDirectory: true)
        try fm.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: swarmDir, withIntermediateDirectories: true)
        try Data("{\"conversationId\":\"\(childID)\"}".utf8)
            .write(to: subagentsDir.appendingPathComponent("\(childID).json"))
        try Data("{\"members\":[{\"name\":\"worker-1\",\"conversationId\":\"\(swarmID)\"}]}".utf8)
            .write(to: swarmDir.appendingPathComponent("members.json"))

        // 1. Intermediate cleanup (settled): removes brain/ for root + children, keeps conversations & annotations
        AntigravityDriver.cleanupIntermediateFiles(in: appData, sessionIDs: [rootID])
        XCTAssertFalse(fm.fileExists(atPath: brainDir.appendingPathComponent(rootID).path))
        XCTAssertFalse(fm.fileExists(atPath: brainDir.appendingPathComponent(childID).path))
        XCTAssertFalse(fm.fileExists(atPath: brainDir.appendingPathComponent(swarmID).path))
        XCTAssertTrue(fm.fileExists(atPath: brainDir.appendingPathComponent(keepID).path))
        XCTAssertTrue(fm.fileExists(atPath: convDir.appendingPathComponent("\(rootID).db").path))
        XCTAssertTrue(fm.fileExists(atPath: annDir.appendingPathComponent("\(rootID).pbtxt").path))

        // 2. Full delete: removes conversations & annotations for root + passed child IDs, keeps unrelated keepID
        AntigravityDriver.deleteSessionFiles(in: appData, sessionIDs: [rootID, childID, swarmID])
        for id in [rootID, childID, swarmID] {
            XCTAssertFalse(fm.fileExists(atPath: convDir.appendingPathComponent("\(id).db").path))
            XCTAssertFalse(fm.fileExists(atPath: convDir.appendingPathComponent("\(id).db-wal").path))
            XCTAssertFalse(fm.fileExists(atPath: annDir.appendingPathComponent("\(id).pbtxt").path))
        }
        XCTAssertTrue(fm.fileExists(atPath: convDir.appendingPathComponent("\(keepID).db").path))
        XCTAssertTrue(fm.fileExists(atPath: annDir.appendingPathComponent("\(keepID).pbtxt").path))
    }

    // MARK: - Codex & Claude Disk Session Deletion

    func testCodexAndClaudeSessionDiskDeletion() throws {
        // Codex
        let codexHome = tempRoot.appendingPathComponent("codex-home", isDirectory: true)
        let targetCodexID = UUID().uuidString.lowercased()
        let keepCodexID = UUID().uuidString.lowercased()
        let nestedDir = codexHome.appendingPathComponent("sessions/2026/12/02", isDirectory: true)
        let archivedDir = codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archivedDir, withIntermediateDirectories: true)

        let targetRollout = nestedDir.appendingPathComponent("rollout-2026-12-02T09-00-00-\(targetCodexID).jsonl.zst")
        let targetArchived = archivedDir.appendingPathComponent("rollout-2026-12-02T08-00-00-\(targetCodexID).jsonl")
        let keepRollout = nestedDir.appendingPathComponent("rollout-2026-12-02T09-01-00-\(keepCodexID).jsonl.zst")
        try Data("a".utf8).write(to: targetRollout)
        try Data("b".utf8).write(to: targetArchived)
        try Data("c".utf8).write(to: keepRollout)

        CodexDriver.deleteSessionRolloutFiles(in: codexHome, sessionIDs: [targetCodexID])
        XCTAssertFalse(fm.fileExists(atPath: targetRollout.path))
        XCTAssertFalse(fm.fileExists(atPath: targetArchived.path))
        XCTAssertTrue(fm.fileExists(atPath: keepRollout.path))

        // Claude
        let claudeHome = tempRoot.appendingPathComponent("claude-home", isDirectory: true)
        let projectDir = claudeHome.appendingPathComponent("projects/-Users-test-repo", isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let targetClaudeID = UUID().uuidString.lowercased()
        let keepClaudeID = UUID().uuidString.lowercased()
        let targetJSONL = projectDir.appendingPathComponent("\(targetClaudeID).jsonl")
        let targetSubdir = projectDir.appendingPathComponent(targetClaudeID, isDirectory: true)
        let keepJSONL = projectDir.appendingPathComponent("\(keepClaudeID).jsonl")
        try Data("x".utf8).write(to: targetJSONL)
        try fm.createDirectory(at: targetSubdir, withIntermediateDirectories: true)
        try Data("y".utf8).write(to: keepJSONL)

        ClaudeDriver.deleteSessionFiles(in: claudeHome, sessionIDs: [targetClaudeID])
        XCTAssertFalse(fm.fileExists(atPath: targetJSONL.path))
        XCTAssertFalse(fm.fileExists(atPath: targetSubdir.path))
        XCTAssertTrue(fm.fileExists(atPath: keepJSONL.path))
    }

    // MARK: - Managed Scratch Workspace Guard

    func testManagedScratchWorkspaceValidation() {
        let validScratch = fm.temporaryDirectory.appendingPathComponent("dif-scratch-12345678", isDirectory: true).path
        XCTAssertNotNil(OrchestrationEngine.managedScratchWorkspaceURL(for: validScratch))
        XCTAssertNotNil(OrchestrationEngine.managedScratchWorkspaceURL(for: "/tmp/dif-scratch-abcdef12"))
        XCTAssertNil(OrchestrationEngine.managedScratchWorkspaceURL(for: "/Users/example/dif-scratch-abcdef12"))
        XCTAssertNil(OrchestrationEngine.managedScratchWorkspaceURL(for: "/tmp/other-dir"))
        XCTAssertNil(OrchestrationEngine.managedScratchWorkspaceURL(for: "/tmp/dif-scratch-"))
    }

    // MARK: - OrchestrationEngine Settle Cleanup, Cascade Delete, Reset & Steer

    func testSettleCleansIntermediateFilesAndDeleteCascadesToProvider() async throws {
        let threadsDir = tempRoot.appendingPathComponent("threads", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("checkpoints", isDirectory: true)
        let scratchDir = fm.temporaryDirectory.appendingPathComponent("dif-scratch-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratchDir) }

        let spyDriver = SpyCleanupDriver(kind: .agy)
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? spyDriver : nil }
        )

        let turnID = UUID()
        let parentID = UUID()
        let childID = UUID()

        let parent = AgentThreadRecord(
            id: parentID,
            title: "Parent Chat",
            worktreePath: scratchDir.path,
            providerSessionID: "agy-parent-sess",
            modelSelection: ModelSelection(provider: .agy, modelID: "test-model"),
            turns: [
                AgentTurnRecord(
                    id: turnID,
                    userMessage: "Hello",
                    assistantMarkdown: "Hi there",
                    checkpointID: turnID,
                    status: .completed
                ),
            ]
        )
        let child = AgentThreadRecord(
            id: childID,
            title: "Subagent",
            origin: .subagent,
            providerSessionID: "agy-child-sess",
            modelSelection: ModelSelection(provider: .agy, modelID: "test-model"),
            parentThreadID: parentID
        )
        try await store.save(parent)
        try await store.save(child)

        // Create a dummy checkpoint directory for parent
        let ckptDir = checkpointsDir.appendingPathComponent(parentID.uuidString, isDirectory: true)
        try fm.createDirectory(at: ckptDir, withIntermediateDirectories: true)
        try Data("snap".utf8).write(to: ckptDir.appendingPathComponent("snapshot.json"))

        // 1. Settle parent -> keeps conversation JSON, removes checkpoints & scratch dir, calls cleanupIntermediateFiles
        _ = try await engine.execute(.setThreadSettled(threadID: parentID, settled: true))
        let settledParent = await store.thread(id: parentID)
        XCTAssertEqual(settledParent?.isSettled, true)
        XCTAssertEqual(settledParent?.turns.first?.userMessage, "Hello")
        XCTAssertEqual(settledParent?.turns.first?.assistantMarkdown, "Hi there")
        XCTAssertNil(settledParent?.turns.first?.checkpointID)
        XCTAssertFalse(fm.fileExists(atPath: ckptDir.path))
        XCTAssertFalse(fm.fileExists(atPath: scratchDir.path))

        let cleanedCalls = await spyDriver.cleanedSessionIDs
        XCTAssertEqual(Set(cleanedCalls), Set(["agy-parent-sess", "agy-child-sess"]))
        let deletedBeforeDelete = await spyDriver.deletedSessionIDs
        XCTAssertTrue(deletedBeforeDelete.isEmpty)

        // 2. Delete parent -> deletes both parent & child records AND calls driver.deleteSession
        _ = try await engine.execute(.deleteThread(threadID: parentID))
        let deletedParent = await store.thread(id: parentID)
        let deletedChild = await store.thread(id: childID)
        XCTAssertNil(deletedParent)
        XCTAssertNil(deletedChild)
        let deletedCalls = await spyDriver.deletedSessionIDs
        XCTAssertEqual(Set(deletedCalls), Set(["agy-parent-sess", "agy-child-sess"]))
    }

    func testPromoteQueuedSteerPreservesQueueOnDeclineAndRecoversDeadSession() async throws {
        let threadsDir = tempRoot.appendingPathComponent("threads-steer", isDirectory: true)
        let checkpointsDir = tempRoot.appendingPathComponent("checkpoints-steer", isDirectory: true)
        let workDir = tempRoot.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        let driver = SpySteerDriver()
        let store = ThreadStore(directoryURL: threadsDir)
        let checkpoints = CheckpointService(storageRootURL: checkpointsDir)
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == .agy ? driver : nil }
        )

        let thread = try await engine.execute(.createThread(
            id: nil,
            title: "Steer Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: workDir.path,
            worktreePath: workDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "test"),
            runtimeMode: .fullAccess,
            interactionMode: .default
        ))!

        // Start a blocked turn
        _ = try await engine.dispatchMessage(
            threadID: thread.id,
            text: "First turn",
            attachments: [],
            mode: .startImmediately
        )
        await driver.waitUntilPromptStarted()

        // Enqueue a follow-up message
        let afterQueue = try await engine.dispatchMessage(
            threadID: thread.id,
            text: "Queued follow-up",
            attachments: [],
            mode: .queueAfterActive
        )
        let queuedID = try XCTUnwrap(afterQueue.queuedMessages.first?.id)

        // 1. Live session declines steer -> queued item stays intact!
        await driver.setSteerFailure(ProviderDriverError.protocolError(.agy, detail: "busy"))
        let declineOutcome = try await engine.promoteQueuedMessageToSteer(threadID: thread.id, messageID: queuedID)
        if case .declined = declineOutcome {
            // expected
        } else {
            XCTFail("Expected .declined, got \(declineOutcome)")
        }
        let stillQueued = await store.thread(id: thread.id)?.queuedMessages.map(\.id)
        XCTAssertEqual(stillQueued, [queuedID])

        // 2. Re-login reset tears down stuck run & closes session while preserving queued messages
        let resetCount = await engine.resetProviderSessions(for: .agy, instanceID: nil)
        XCTAssertEqual(resetCount, 1)
        let afterReset = await store.thread(id: thread.id)
        XCTAssertEqual(afterReset?.isRunning, false)
        XCTAssertEqual(afterReset?.queuedMessages.map(\.id), [queuedID])
    }

    // MARK: - Settled List Multi-Selection (Shift / Cmd)

    func testSettledThreadMultiSelectionShiftAndCommand() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let d = UUID()
        let ordered = [a, b, c, d]

        // Normal click selects single and opens
        let clickA = SettledThreadMultiSelection.handleClick(
            clickedID: a,
            orderedIDs: ordered,
            currentSelectedIDs: [],
            activeThreadID: nil,
            anchorID: nil,
            isCommandPressed: false,
            isShiftPressed: false
        )
        XCTAssertEqual(clickA.selectedIDs, [a])
        XCTAssertEqual(clickA.anchorID, a)
        XCTAssertTrue(clickA.shouldOpenClickedThread)

        // Shift-click C selects contiguous range A..C without opening
        let shiftC = SettledThreadMultiSelection.handleClick(
            clickedID: c,
            orderedIDs: ordered,
            currentSelectedIDs: clickA.selectedIDs,
            activeThreadID: a,
            anchorID: clickA.anchorID,
            isCommandPressed: false,
            isShiftPressed: true
        )
        XCTAssertEqual(shiftC.selectedIDs, [a, b, c])
        XCTAssertEqual(shiftC.anchorID, a)
        XCTAssertFalse(shiftC.shouldOpenClickedThread)

        // Cmd-click B toggles B out, leaving A and C
        let cmdB = SettledThreadMultiSelection.handleClick(
            clickedID: b,
            orderedIDs: ordered,
            currentSelectedIDs: shiftC.selectedIDs,
            activeThreadID: a,
            anchorID: shiftC.anchorID,
            isCommandPressed: true,
            isShiftPressed: false
        )
        XCTAssertEqual(cmdB.selectedIDs, [a, c])
        XCTAssertFalse(cmdB.shouldOpenClickedThread)

        // Context menu on selected row C targets [a, c] in visual order; on unselected D targets [d]
        XCTAssertEqual(
            SettledThreadMultiSelection.targetIDsForContextMenu(rowID: c, selectedIDs: cmdB.selectedIDs, orderedIDs: ordered),
            [a, c]
        )
        XCTAssertEqual(
            SettledThreadMultiSelection.targetIDsForContextMenu(rowID: d, selectedIDs: cmdB.selectedIDs, orderedIDs: ordered),
            [d]
        )
    }
}

private actor SpyCleanupDriver: T3ProviderDriver {
    nonisolated let kind: T3ProviderKind
    nonisolated let transportKind: ProviderTransportKind = .acp
    private(set) var cleanedSessionIDs: [String] = []
    private(set) var deletedSessionIDs: [String] = []

    init(kind: T3ProviderKind) {
        self.kind = kind
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: .acp)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        throw ProviderDriverError.sessionNotStarted(kind)
    }

    func cleanupIntermediateFiles(config: ProviderInstanceConfig, sessionID: String, childSessionIDs: [String]) async {
        cleanedSessionIDs.append(sessionID)
        cleanedSessionIDs.append(contentsOf: childSessionIDs)
    }

    func deleteSession(config: ProviderInstanceConfig, sessionID: String, childSessionIDs: [String]) async {
        deletedSessionIDs.append(sessionID)
        deletedSessionIDs.append(contentsOf: childSessionIDs)
    }
}

private actor SpySteerDriver: T3ProviderDriver {
    nonisolated let kind: T3ProviderKind = .agy
    nonisolated let transportKind: ProviderTransportKind = .acp
    private var promptStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var currentSession: SpySteerSession?

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: .agy, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: .acp)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] { [] }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        let session = SpySteerSession(onPromptStarted: { [weak self] in
            Task { await self?.markPromptStarted() }
        })
        currentSession = session
        return session
    }

    private func markPromptStarted() {
        promptStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for w in waiters { w.resume() }
    }

    func waitUntilPromptStarted() async {
        if promptStarted { return }
        await withCheckedContinuation { cont in
            startWaiters.append(cont)
        }
    }

    func setSteerFailure(_ error: Error?) async {
        await currentSession?.setSteerFailure(error)
    }
}

private actor SpySteerSession: T3ProviderSession {
    nonisolated let sessionID: String = "spy-steer-session"
    nonisolated let provider: T3ProviderKind = .agy
    private let onPromptStarted: @Sendable () -> Void
    private var steerFailure: Error?
    private var closed = false
    private var promptContinuation: CheckedContinuation<Void, Error>?

    init(onPromptStarted: @escaping @Sendable () -> Void) {
        self.onPromptStarted = onPromptStarted
    }

    var isAlive: Bool { !closed }

    func setSteerFailure(_ error: Error?) {
        steerFailure = error
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
        onPromptStarted()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                promptContinuation = cont
            }
        } onCancel: {
            Task { await self.cancelWaitingPrompt() }
        }
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    private func cancelWaitingPrompt() {
        promptContinuation?.resume(throwing: CancellationError())
        promptContinuation = nil
    }

    func steer(_ prompt: String) async throws {
        if let steerFailure {
            throw steerFailure
        }
    }

    func interrupt() async throws {
        cancelWaitingPrompt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}

    func close() async {
        closed = true
        cancelWaitingPrompt()
    }
}
