import Foundation

/// Lookup hook returning a provider driver for `T3ProviderKind`.
typealias ProviderDriverLookup = @Sendable (T3ProviderKind) async -> (any T3ProviderDriver)?

/// Lookup hook resolving `ProviderInstanceConfig` for a given provider kind and optional instance ID.
typealias ProviderConfigLookup = @Sendable (T3ProviderKind, String?) async -> ProviderInstanceConfig

/// Factory closure that starts or resumes a `T3ProviderSession` from a driver.
typealias ProviderSessionFactory = @Sendable (
    _ driver: any T3ProviderDriver,
    _ config: ProviderInstanceConfig,
    _ cwd: URL,
    _ resumeSessionID: String?,
    _ runtimeMode: RuntimeMode,
    _ modelSelection: ModelSelection?
) async throws -> any T3ProviderSession

/// Payload delivered to `DirectNotifyHook` when a turn finishes or requests user approval.
struct DirectNotifyPayload: Sendable, Equatable {
    var threadID: UUID
    var threadTitle: String
    var turnID: UUID
    var kind: DirectNotifyEventKind
    var message: String
}

/// Optional notification hook invoked by `OrchestrationEngine` on completion, failure, or approval requests.
typealias DirectNotifyHook = @Sendable (DirectNotifyPayload) async -> Void

/// Errors thrown by `OrchestrationEngine` command execution.
enum OrchestrationError: Error, LocalizedError, Equatable {
    case threadNotFound(UUID)
    case turnNotFound(UUID)
    case queuedMessageNotFound(UUID)
    case runtimeRequestNotFound(String)
    case checkpointNotFound(UUID)
    case providerUnavailable(T3ProviderKind)
    case unsupportedInAppStore
    case emptyMessage
    case threadBusy(UUID)
    case invalidWorkingDirectory(String)

    var errorDescription: String? {
        switch self {
        case .threadNotFound(let id):
            return "Thread not found: \(id.uuidString)"
        case .turnNotFound(let id):
            return "Turn not found: \(id.uuidString)"
        case .queuedMessageNotFound(let id):
            return "Queued message not found: \(id.uuidString)"
        case .runtimeRequestNotFound(let id):
            return "Pending runtime request not found: \(id)"
        case .checkpointNotFound(let turnID):
            return "Checkpoint not found for turn: \(turnID.uuidString)"
        case .providerUnavailable(let kind):
            return "Provider driver unavailable: \(kind.displayName)"
        case .unsupportedInAppStore:
            return "Live local agent execution is unavailable in the Mac App Store edition."
        case .emptyMessage:
            return "Cannot dispatch an empty message."
        case .threadBusy(let id):
            return "Thread \(id.uuidString) already has an active turn running."
        case .invalidWorkingDirectory(let path):
            return "Working directory does not exist: \(path)"
        }
    }
}

/// Bounded per-subscriber event queue that coalesces contiguous streaming deltas and caps memory while
/// preserving critical lifecycle/terminal events (`.turnStarted`, `.turnFinished`, `.runtimeRequestOpened`,
/// `.runtimeRequestResolved`, `.threadCreated`, `.threadDeleted`, `.checkpointRestored`).
final class BoundedEventChannel: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var buffer: [OrchestrationEvent] = []
    private var waitingContinuation: CheckedContinuation<OrchestrationEvent?, Never>?
    private var isFinished = false
    private var onTerminate: (@Sendable () -> Void)?

    init(capacity: Int = 4096, onTerminate: @escaping @Sendable () -> Void) {
        self.capacity = max(16, capacity)
        self.onTerminate = onTerminate
    }

    func yield(_ event: OrchestrationEvent) {
        var resumeTarget: CheckedContinuation<OrchestrationEvent?, Never>?
        lock.lock()
        if !isFinished {
            if let cont = waitingContinuation {
                waitingContinuation = nil
                resumeTarget = cont
            } else if !coalesceBufferedEventLocked(event) {
                if buffer.count >= capacity {
                    evictOneLocked()
                }
                buffer.append(event)
            }
        }
        lock.unlock()
        resumeTarget?.resume(returning: event)
    }

    func finish() {
        var resumeTarget: CheckedContinuation<OrchestrationEvent?, Never>?
        var terminateCallback: (@Sendable () -> Void)?
        lock.lock()
        if !isFinished {
            isFinished = true
            resumeTarget = waitingContinuation
            waitingContinuation = nil
            terminateCallback = onTerminate
            onTerminate = nil
        }
        lock.unlock()
        resumeTarget?.resume(returning: nil)
        terminateCallback?()
    }

    func next() async -> OrchestrationEvent? {
        if Task.isCancelled {
            finish()
            return nil
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<OrchestrationEvent?, Never>) in
                lock.lock()
                if !buffer.isEmpty {
                    let event = buffer.removeFirst()
                    lock.unlock()
                    continuation.resume(returning: event)
                    return
                }
                if isFinished {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                waitingContinuation = continuation
                lock.unlock()
            }
        } onCancel: {
            self.finish()
        }
    }

    private func coalesceBufferedEventLocked(_ event: OrchestrationEvent) -> Bool {
        // Coalesce consecutive/superseded `.threadUpdated` snapshots for the same thread when buffered.
        if case .threadUpdated(let incoming) = event,
           let prevIdx = buffer.lastIndex(where: {
               if case .threadUpdated(let existing) = $0 { return existing.id == incoming.id }
               return false
           }) {
            buffer[prevIdx] = event
            return true
        }

        // Coalesce consecutive streaming deltas for the same `(threadID, turnID)` when there is no intervening
        // event for that thread, preventing high-frequency single-token streams (e.g. CodeBuddy ACP) from
        // exhausting `capacity` and triggering mid-stream delta eviction.
        if case let .turnDelta(threadID, turnID, incomingDelta) = event {
            for idx in buffer.indices.reversed() {
                guard Self.eventThreadID(buffer[idx]) == threadID else { continue }
                if case let .turnDelta(_, prevTurnID, prevDelta) = buffer[idx],
                   prevTurnID == turnID,
                   let merged = Self.coalesceTurnDelta(prevDelta, incomingDelta) {
                    buffer[idx] = .turnDelta(threadID: threadID, turnID: turnID, delta: merged)
                    return true
                }
                break
            }
        }
        return false
    }

    private func evictOneLocked() {
        // First drop an older superseded metadata snapshot (`.usageUpdated`, `.taskStepsUpdated`, `.swarmBoardUpdated`)
        // before touching any text or tool-call deltas.
        for idx in buffer.indices {
            guard case let .turnDelta(tid, turnID, delta) = buffer[idx] else { continue }
            switch delta {
            case .usageUpdated:
                if buffer[(idx + 1)...].contains(where: {
                    if case .turnDelta(tid, turnID, .usageUpdated) = $0 { return true }
                    return false
                }) {
                    buffer.remove(at: idx)
                    return
                }
            case .taskStepsUpdated:
                if buffer[(idx + 1)...].contains(where: {
                    if case .turnDelta(tid, turnID, .taskStepsUpdated) = $0 { return true }
                    return false
                }) {
                    buffer.remove(at: idx)
                    return
                }
            case .swarmBoardUpdated:
                if buffer[(idx + 1)...].contains(where: {
                    if case .turnDelta(tid, turnID, .swarmBoardUpdated) = $0 { return true }
                    return false
                }) {
                    buffer.remove(at: idx)
                    return
                }
            default:
                break
            }
        }

        // Next merge an older non-terminal `.toolCallUpdated` into a later update for the same tool call ID,
        // preserving any earlier non-empty title/input/output fields.
        for idx in buffer.indices {
            guard case let .turnDelta(tid, turnID, .toolCallUpdated(callID, prevTitle, prevStatus, prevInput, prevOutput)) = buffer[idx],
                  !prevStatus.isTerminal,
                  let laterOffset = buffer[(idx + 1)...].firstIndex(where: {
                      if case .turnDelta(tid, turnID, .toolCallUpdated(let laterID, _, _, _, _)) = $0 {
                          return laterID == callID
                      }
                      return false
                  }),
                  case let .turnDelta(_, _, .toolCallUpdated(_, laterTitle, laterStatus, laterInput, laterOutput)) = buffer[laterOffset] else {
                continue
            }
            let mergedTitle = (laterTitle?.isEmpty == false) ? laterTitle : prevTitle
            let mergedInput = (laterInput?.isEmpty == false) ? laterInput : prevInput
            let mergedOutput = (laterOutput?.isEmpty == false) ? laterOutput : prevOutput
            buffer[laterOffset] = .turnDelta(
                threadID: tid,
                turnID: turnID,
                delta: .toolCallUpdated(
                    id: callID,
                    title: mergedTitle,
                    status: laterStatus,
                    input: mergedInput,
                    output: mergedOutput
                )
            )
            buffer.remove(at: idx)
            return
        }

        // Next prefer dropping the oldest low-priority streaming delta so lifecycle & terminal events are never lost.
        if let deltaIdx = buffer.firstIndex(where: { Self.isLowPriority($0) }) {
            buffer.remove(at: deltaIdx)
            return
        }
        // Next prefer dropping an older `.threadUpdated` snapshot before any terminal/lifecycle event.
        if let updateIdx = buffer.firstIndex(where: {
            if case .threadUpdated = $0 { return true }
            return false
        }) {
            buffer.remove(at: updateIdx)
            return
        }
        // Hard cap fallback for completely abandoned consumers.
        if !buffer.isEmpty {
            buffer.removeFirst()
        }
    }

    private static func eventThreadID(_ event: OrchestrationEvent) -> UUID {
        switch event {
        case .threadSnapshot(let record), .threadCreated(let record), .threadUpdated(let record):
            return record.id
        case .threadDeleted(let threadID):
            return threadID
        case .turnStarted(let threadID, _),
             .turnDelta(let threadID, _, _),
             .turnFinished(let threadID, _),
             .runtimeRequestOpened(let threadID, _, _, _, _, _),
             .runtimeRequestResolved(let threadID, _, _),
             .checkpointRestored(let threadID, _, _):
            return threadID
        }
    }

    private static func coalesceTurnDelta(
        _ existing: ProviderStreamDelta,
        _ incoming: ProviderStreamDelta
    ) -> ProviderStreamDelta? {
        switch (existing, incoming) {
        case (.messageDelta(let a), .messageDelta(let b)):
            return .messageDelta(a + b)
        case (.thinkingDelta(let a), .thinkingDelta(let b)):
            return .thinkingDelta(a + b)
        case (.usageUpdated, .usageUpdated(let b)):
            return .usageUpdated(b)
        case (.taskStepsUpdated, .taskStepsUpdated(let b)):
            return .taskStepsUpdated(b)
        case (.swarmBoardUpdated, .swarmBoardUpdated(let b)):
            return .swarmBoardUpdated(b)
        case let (.subagentChildEvent(idA, sidA, evA), .subagentChildEvent(idB, sidB, evB)) where idA == idB:
            let resolvedSID = sidB ?? sidA
            switch (evA, evB) {
            case (.thinkingDelta(let a), .thinkingDelta(let b)):
                return .subagentChildEvent(subagentID: idA, childSessionID: resolvedSID, event: .thinkingDelta(a + b))
            case (.messageDelta(let a), .messageDelta(let b)):
                return .subagentChildEvent(subagentID: idA, childSessionID: resolvedSID, event: .messageDelta(a + b))
            case (.usageUpdated, .usageUpdated(let b)):
                return .subagentChildEvent(subagentID: idA, childSessionID: resolvedSID, event: .usageUpdated(b))
            default:
                return nil
            }
        default:
            return nil
        }
    }

    private static func isLowPriority(_ event: OrchestrationEvent) -> Bool {
        if case .turnDelta = event {
            return true
        }
        return false
    }
}

/// Core thread, turn, queue, approval, checkpoint, and streaming event coordinator.
actor OrchestrationEngine: OrchestrationServiceProtocol {
    private struct Subscriber {
        var filterThreadID: UUID?
        var channel: BoundedEventChannel
    }

    private struct ActiveRun {
        var turnID: UUID
        var task: Task<Void, Never>
        var canonicalRepoRoot: String = ""
        var concurrentPeerThreadIDs: Set<UUID> = []
        var wasInterruptedByUser: Bool = false
        var interruptWaiterHoldsGate: Bool = false
        var thinkingStartedAt: Date?
        var firstTokenAt: Date?
        var toolCallStartTimes: [String: Date] = [:]
        var reportedStopReason: String?
        var reportedFailure: String?
    }

    private struct ExternalRun {
        var turnID: UUID
        var cancelHandler: (@Sendable () -> Void)?
        var thinkingStartedAt: Date?
        var firstTokenAt: Date?
        var toolCallStartTimes: [String: Date] = [:]
        var reportedStopReason: String?
        var reportedFailure: String?
    }

    private struct GateWaiter {
        var isFinalize: Bool
        var continuation: CheckedContinuation<Bool, Never>
    }

    private struct ThreadGateState {
        var isLocked: Bool = false
        var waiters: [GateWaiter] = []
    }

    private enum PendingRequestKind: Sendable {
        case permission
        case userInput
    }

    private struct RequestKey: Hashable, Sendable {
        var threadID: UUID
        var requestID: String
    }

    private struct SubagentChildKey: Hashable, Sendable {
        var parentThreadID: UUID
        var subagentID: String
    }

    private struct PendingRequestWaiter {
        var id: UUID
        var continuation: CheckedContinuation<RuntimeRequestResolution, Never>
    }

    private struct PendingRuntimeRequest {
        var turnID: UUID
        var kind: PendingRequestKind
        var waiters: [PendingRequestWaiter]
    }

    private let threadStore: ThreadStore
    private let checkpointService: CheckpointService
    private var driverLookup: ProviderDriverLookup
    private var configLookup: ProviderConfigLookup
    private var sessionFactory: ProviderSessionFactory
    private var directNotifyHook: DirectNotifyHook?
    typealias CLIControlEnvironmentProvider = @Sendable (UUID, UUID?) async -> [String: String]
    private var cliControlEnvironmentProvider: CLIControlEnvironmentProvider?

    private struct SuspendedSession {
        let provider: T3ProviderKind
        let instanceID: String?
        let session: any T3ProviderSession
        let providerSessionID: String?
    }

    private var activeSessions: [UUID: any T3ProviderSession] = [:]
    private var suspendedSessions: [UUID: SuspendedSession] = [:]
    private var activeRuns: [UUID: ActiveRun] = [:]
    private var activeExternalRuns: [UUID: ExternalRun] = [:]
    /// Turn IDs forcibly abandoned via `.forceReconnectThread` so a waking `finalizeTurn`
    /// exits immediately without contending on `threadGates` or clobbering a newer run.
    private var forceReconnectedTurnIDs: Set<UUID> = []

    private func isRunActive(forThreadID threadID: UUID) -> Bool {
        activeRuns[threadID] != nil || activeExternalRuns[threadID] != nil
    }

    private var allActiveRunThreadIDs: Set<UUID> {
        Set(activeRuns.keys).union(activeExternalRuns.keys)
    }
    private var threadGates: [UUID: ThreadGateState] = [:]
    private var subagentChildThreadIDs: [SubagentChildKey: UUID] = [:]
    private var subagentChildTurnIDs: [UUID: UUID] = [:]
    private var liveChangedFilesRefreshTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingRequests: [RequestKey: PendingRuntimeRequest] = [:]
    private var resolvedRequests: [RequestKey: RuntimeRequestResolution] = [:]
    private var subscribers: [UUID: Subscriber] = [:]

    init(
        threadStore: ThreadStore = .shared,
        checkpointService: CheckpointService = .shared,
        driverLookup: @escaping ProviderDriverLookup = { _ in nil },
        configLookup: @escaping ProviderConfigLookup = { kind, instanceID in
            ProviderInstanceConfig(id: instanceID ?? kind.rawValue, kind: kind)
        },
        sessionFactory: @escaping ProviderSessionFactory = { driver, config, cwd, resumeSessionID, runtimeMode, modelSelection in
            try await driver.startSession(
                config: config,
                cwd: cwd,
                resumeSessionID: resumeSessionID,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            )
        },
        directNotifyHook: DirectNotifyHook? = nil
    ) {
        self.threadStore = threadStore
        self.checkpointService = checkpointService
        self.driverLookup = driverLookup
        self.configLookup = configLookup
        self.sessionFactory = sessionFactory
        self.directNotifyHook = directNotifyHook
    }

    func setDriverLookup(_ lookup: @escaping ProviderDriverLookup) {
        self.driverLookup = lookup
    }

    func setConfigLookup(_ lookup: @escaping ProviderConfigLookup) {
        self.configLookup = lookup
    }

    func setDirectNotifyHook(_ hook: DirectNotifyHook?) {
        self.directNotifyHook = hook
    }

    func setCLIControlEnvironmentProvider(_ provider: CLIControlEnvironmentProvider?) {
        self.cliControlEnvironmentProvider = provider
    }

    /// Creates a top-level DiffCode session spawned as a child session by `spawnedByThreadID` (or standalone when `nil`).
    func createSpawnedChildThread(
        id: UUID? = nil,
        title: String?,
        projectID: UUID?,
        repoRootPath: String?,
        worktreePath: String?,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        cliControlMode: CLIControlMode = .off,
        spawnedByThreadID: UUID?
    ) async throws -> AgentThreadRecord {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty ? "New Thread" : trimmedTitle
        let now = Date()
        let record = AgentThreadRecord(
            id: id ?? UUID(),
            title: resolvedTitle,
            origin: .chat,
            projectID: projectID,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath ?? repoRootPath,
            providerInstanceID: ProviderRegistry.effectiveInstanceID(modelSelection.instanceID, for: modelSelection.provider),
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            cliControlMode: cliControlMode,
            createdAt: now,
            updatedAt: now,
            spawnedByThreadID: spawnedByThreadID,
            hasCustomTitle: !trimmedTitle.isEmpty
        )
        try await threadStore.save(record)
        broadcast(.threadCreated(record))
        return record
    }

    private func enrichConfigWithCLIEnvironment(
        _ config: ProviderInstanceConfig,
        threadID: UUID,
        projectID: UUID?
    ) async -> ProviderInstanceConfig {
        guard let provider = cliControlEnvironmentProvider else { return config }
        let extra = await provider(threadID, projectID)
        guard !extra.isEmpty else { return config }
        var updated = config
        for (key, value) in extra {
            updated.environmentOverrides[key] = value
        }
        return updated
    }

    // MARK: - OrchestrationServiceProtocol

    struct AutoResumeCandidate: Sendable, Equatable {
        var threadID: UUID
        var continuationText: String
        var interactionMode: InteractionMode
        var modelSelection: ModelSelection
    }

    struct InterruptedRecoveryResult: Sendable {
        var recovered: [AgentThreadRecord]
        var autoResumeCandidates: [AutoResumeCandidate]
    }

    /// Recovers threads left with `isRunning == true` or active turns/items after an app crash or unclean exit,
    /// while preserving unresolved interactive question prompts across restarts.
    @discardableResult
    func recoverInterruptedRuns() async -> [AgentThreadRecord] {
        await recoverInterruptedRuns(prepareAutoResume: false).recovered
    }

    /// Recovers interrupted threads and optionally prepares eligible actively-running threads for auto-continuation.
    /// Uses index pre-filtering so clean historical threads are never woken from disk on startup.
    func recoverInterruptedRuns(prepareAutoResume: Bool) async -> InterruptedRecoveryResult {
        let entries = await threadStore.indexEntries(includeArchived: true)
        var recovered: [AgentThreadRecord] = []
        var candidates: [AutoResumeCandidate] = []
        for entry in entries where !isRunActive(forThreadID: entry.id) && activeSessions[entry.id] == nil {
            let mayNeedRecovery = entry.isRunning
                || entry.latestTurnStatus?.isActive == true
                || entry.needsRecoveryCheck == true
            guard mayNeedRecovery, let thread = await threadStore.thread(id: entry.id) else { continue }
            guard Self.needsOrphanedRunRecovery(thread) else { continue }
            let candidate = prepareAutoResume ? Self.makeAutoResumeCandidate(from: thread) : nil
            if let updated = await recoverOrphanedThreadIfNeeded(
                id: thread.id,
                willAutoResume: candidate != nil
            ) {
                recovered.append(updated)
                if let candidate {
                    candidates.append(candidate)
                }
            }
        }
        return InterruptedRecoveryResult(recovered: recovered, autoResumeCandidates: candidates)
    }

    /// Launches automatic continuation turns for previously interrupted active runs after provider configs are ready.
    @discardableResult
    func resumeInterruptedThreads(_ candidates: [AutoResumeCandidate]) async -> [UUID] {
        guard !candidates.isEmpty, !AppEnvironment.isAppStore else { return [] }
        var resumed: [UUID] = []
        for candidate in candidates {
            let started = await withThreadGate(candidate.threadID) { () -> Bool in
                guard activeRuns[candidate.threadID] == nil,
                      let fresh = await threadStore.thread(id: candidate.threadID),
                      !fresh.isArchived,
                      !fresh.isRunning,
                      !Self.isAwaitingInteractiveQuestion(fresh) else {
                    return false
                }
                return (try? await startTurn(
                    on: fresh,
                    text: candidate.continuationText,
                    attachments: [],
                    interactionMode: candidate.interactionMode,
                    modelSelection: candidate.modelSelection,
                    isAutoResumeContinuation: true
                )) != nil
            }
            if started {
                resumed.append(candidate.threadID)
            }
        }
        return resumed
    }

    /// Convenience helper for headless recovery + immediate continuation (used by startup / tests).
    @discardableResult
    func recoverAndResumeInterruptedRuns() async -> InterruptedRecoveryResult {
        let result = await recoverInterruptedRuns(prepareAutoResume: true)
        _ = await resumeInterruptedThreads(result.autoResumeCandidates)
        return result
    }

    /// Persists in-progress user selections/text for an unresolved interactive question request.
    func updateQuestionDraft(threadID: UUID, requestID: String, draft: RuntimeRequestDraft) async {
        _ = try? await threadStore.mutate(id: threadID, persistPolicy: .debounced) { record in
            guard Self.hasUnresolvedRuntimeRequest(requestID, in: record) else { return }
            if draft.isEmpty {
                record.questionDraftsByRequestID.removeValue(forKey: requestID)
            } else {
                record.questionDraftsByRequestID[requestID] = draft
            }
        }
    }

    /// Syncs any pending MainActor question drafts and flushes persisted thread files before app termination.
    func syncAndFlushBeforeTermination(draftsByThreadID: [UUID: [String: RuntimeRequestDraft]]) async {
        for (threadID, drafts) in draftsByThreadID {
            _ = try? await threadStore.mutate(id: threadID, persistPolicy: .immediate) { record in
                for (requestID, draft) in drafts {
                    guard Self.hasUnresolvedRuntimeRequest(requestID, in: record) else { continue }
                    if draft.isEmpty {
                        record.questionDraftsByRequestID.removeValue(forKey: requestID)
                    } else {
                        record.questionDraftsByRequestID[requestID] = draft
                    }
                }
            }
        }
        try? await threadStore.flush()
        AgentDraftStorage.flushAllPendingWrites()
    }

    private func recoverOrphanedThreadIfNeeded(
        id threadID: UUID,
        willAutoResume: Bool = false
    ) async -> AgentThreadRecord? {
        guard activeRuns[threadID] == nil, activeSessions[threadID] == nil, activeExternalRuns[threadID] == nil else {
            return nil
        }
        let note = willAutoResume
            ? L("Previous run was interrupted when DiffCode closed; resuming automatically.", "上次运行因应用退出或崩溃而中断，正在自动继续。")
            : L("Previous run was interrupted when DiffCode closed.", "上次运行因应用退出或崩溃而中断。")
        guard let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .immediate, { record -> Bool in
            Self.settleOrphanedRunningState(in: &record, interruptionNote: note)
        }), mutation.result else {
            return nil
        }
        broadcast(.threadUpdated(mutation.record))
        return mutation.record
    }

    func listThreads(includeArchived: Bool = false) async -> [AgentThreadRecord] {
        await threadStore.listThreads(includeArchived: includeArchived)
    }

    /// Returns lightweight non-hydrated thread stubs (`isBodyHydrated == false`) directly from `index.json`
    /// without decoding `<uuid>.json` conversation payloads from disk.
    func listThreadStubs(includeArchived: Bool = false) async -> [AgentThreadRecord] {
        await threadStore.listThreadStubs(includeArchived: includeArchived)
    }

    /// Loads only the requested thread records on demand (deduplicating IDs while preserving request order).
    func threads(ids: [UUID]) async -> [AgentThreadRecord] {
        var seen = Set<UUID>()
        var results: [AgentThreadRecord] = []
        results.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            if let record = await threadStore.thread(id: id) {
                results.append(record)
            }
        }
        return results
    }

    func listThreads(
        includeArchived: Bool = false,
        projectID: UUID? = nil,
        worktreePath: String? = nil,
        pinnedOnly: Bool = false
    ) async -> [AgentThreadRecord] {
        await threadStore.listThreads(
            includeArchived: includeArchived,
            projectID: projectID,
            worktreePath: worktreePath,
            pinnedOnly: pinnedOnly
        )
    }

    func thread(id: UUID) async -> AgentThreadRecord? {
        await threadStore.thread(id: id)
    }

    struct HunkCommitPlanningContext: Sendable {
        var thread: AgentThreadRecord?
        var childThreads: [AgentThreadRecord]
        var peerThreads: [AgentThreadRecord]
        var peerChildThreadsByPeerID: [UUID: [AgentThreadRecord]]
    }

    private static func collectTransitiveDescendantIDs(
        rootID: UUID,
        explicitSeedIDs: Set<UUID>,
        directChildrenByParent: [UUID: [UUID]]
    ) -> Set<UUID> {
        var visited = explicitSeedIDs
        visited.remove(rootID)
        var queue = Array(visited)
        for childID in directChildrenByParent[rootID] ?? [] where childID != rootID {
            if visited.insert(childID).inserted {
                queue.append(childID)
            }
        }
        var idx = 0
        while idx < queue.count {
            let current = queue[idx]
            idx += 1
            for next in directChildrenByParent[current] ?? [] where next != rootID {
                if visited.insert(next).inserted {
                    queue.append(next)
                }
            }
        }
        return visited
    }

    private static func explicitSubagentChildIDs(in thread: AgentThreadRecord) -> Set<UUID> {
        var ids: Set<UUID> = []
        for turn in thread.turns {
            for item in turn.items {
                if case .subagent(_, _, _, _, _, _, _, _, _, let cid, _, _, _) = item.kind, let cid {
                    ids.insert(cid)
                }
            }
        }
        return ids
    }

    private func loadTransitiveDescendantThreads(
        for rootThread: AgentThreadRecord,
        excludingIDs: Set<UUID>,
        canonicalRepoRoot: String,
        directChildrenByParent: [UUID: [UUID]]
    ) async -> [AgentThreadRecord] {
        var descendantIDs = Self.collectTransitiveDescendantIDs(
            rootID: rootThread.id,
            explicitSeedIDs: Self.explicitSubagentChildIDs(in: rootThread),
            directChildrenByParent: directChildrenByParent
        )
        var loadedByID: [UUID: AgentThreadRecord] = [:]
        var queue = Array(descendantIDs)
        var idx = 0
        while idx < queue.count {
            let cid = queue[idx]
            idx += 1
            guard cid != rootThread.id,
                  !excludingIDs.contains(cid),
                  loadedByID[cid] == nil,
                  let child = await threadStore.thread(id: cid) else {
                continue
            }
            if child.origin != .subagent && child.spawnedByThreadID != nil {
                let sameRepo = SessionFileAttribution.belongsToCanonicalRepoRoot(
                    worktreePath: child.worktreePath,
                    repoRootPath: child.repoRootPath,
                    canonicalRepoRoot: canonicalRepoRoot
                )
                guard sameRepo else { continue }
            }
            loadedByID[cid] = child
            let nestedExplicit = Self.explicitSubagentChildIDs(in: child)
            let nestedAll = Self.collectTransitiveDescendantIDs(
                rootID: child.id,
                explicitSeedIDs: nestedExplicit,
                directChildrenByParent: directChildrenByParent
            )
            for nextID in nestedAll where nextID != rootThread.id && !excludingIDs.contains(nextID) {
                if descendantIDs.insert(nextID).inserted {
                    queue.append(nextID)
                }
            }
        }
        return Array(loadedByID.values)
    }

    /// Loads the target thread, all descendant subagent threads (transitively via BFS), recent peer threads
    /// sharing `repoURL`, and each peer thread's own descendant subagent threads for accurate hunk attribution.
    func hunkCommitPlanningContext(
        threadID: UUID,
        repoURL: URL
    ) async -> HunkCommitPlanningContext {
        guard let targetThread = await threadStore.thread(id: threadID) else {
            return HunkCommitPlanningContext(
                thread: nil,
                childThreads: [],
                peerThreads: [],
                peerChildThreadsByPeerID: [:]
            )
        }
        let canonicalRepoRoot = CanonicalPathCache.resolve(repoURL.path)
        let indexEntries = await threadStore.indexEntries(includeArchived: true)

        // Build parent -> direct children adjacency list from index entries (native subagents and CLI-spawned children).
        var directChildrenByParent: [UUID: [UUID]] = [:]
        for entry in indexEntries {
            if let parentID = entry.parentThreadID {
                directChildrenByParent[parentID, default: []].append(entry.id)
            }
            if let spawnedByID = entry.spawnedByThreadID, spawnedByID != entry.parentThreadID {
                directChildrenByParent[spawnedByID, default: []].append(entry.id)
            }
        }

        // Collect all transitive descendant thread IDs starting from `rootID` + optional explicit subagent IDs.
        func collectDescendantIDs(rootID: UUID, explicitSeedIDs: Set<UUID>) -> Set<UUID> {
            Self.collectTransitiveDescendantIDs(
                rootID: rootID,
                explicitSeedIDs: explicitSeedIDs,
                directChildrenByParent: directChildrenByParent
            )
        }

        var targetDescendantIDs = collectDescendantIDs(
            rootID: threadID,
            explicitSeedIDs: Self.explicitSubagentChildIDs(in: targetThread)
        )

        // Load target descendant threads and follow any explicit subagent IDs declared inside child turns as well.
        var loadedDescendantsByID: [UUID: AgentThreadRecord] = [:]
        var toLoad = Array(targetDescendantIDs)
        while !toLoad.isEmpty {
            let batch = toLoad
            toLoad.removeAll(keepingCapacity: true)
            for cid in batch where loadedDescendantsByID[cid] == nil {
                guard let child = await threadStore.thread(id: cid) else { continue }
                if child.origin != .subagent && child.spawnedByThreadID != nil {
                    let sameRepo = SessionFileAttribution.belongsToCanonicalRepoRoot(
                        worktreePath: child.worktreePath,
                        repoRootPath: child.repoRootPath,
                        canonicalRepoRoot: canonicalRepoRoot
                    )
                    guard sameRepo else {
                        targetDescendantIDs.remove(cid)
                        continue
                    }
                }
                loadedDescendantsByID[cid] = child
                for grandID in Self.explicitSubagentChildIDs(in: child)
                where grandID != threadID && targetDescendantIDs.insert(grandID).inserted {
                    toLoad.append(grandID)
                    for nested in collectDescendantIDs(rootID: grandID, explicitSeedIDs: [])
                    where nested != threadID && targetDescendantIDs.insert(nested).inserted {
                        toLoad.append(nested)
                    }
                }
            }
        }
        let childThreads = Array(loadedDescendantsByID.values)

        let earliestTurnStart = targetThread.turns.map(\.startedAt).min() ?? targetThread.createdAt
        let peerCutoff = earliestTurnStart.addingTimeInterval(-86_400)

        var eligibleEntries: [ThreadIndexEntry] = []
        var eligibleIDs: Set<UUID> = []
        for entry in indexEntries where entry.id != threadID && !targetDescendantIDs.contains(entry.id) {
            if entry.origin == .subagent, entry.parentThreadID != nil {
                continue
            }
            let sameRoot = SessionFileAttribution.belongsToCanonicalRepoRoot(
                worktreePath: entry.worktreePath,
                repoRootPath: entry.repoRootPath,
                canonicalRepoRoot: canonicalRepoRoot
            )
            guard sameRoot else { continue }
            guard entry.isRunning || activeRuns[entry.id] != nil || entry.updatedAt >= peerCutoff else { continue }
            eligibleEntries.append(entry)
            eligibleIDs.insert(entry.id)
        }

        let eligibleEntriesByID = Dictionary(uniqueKeysWithValues: eligibleEntries.map { ($0.id, $0) })
        let immutableEligibleIDs = eligibleIDs
        let immutableTargetDescendantIDs = targetDescendantIDs

        var primaryWithDate: [(entry: ThreadIndexEntry, effectiveDate: Date)] = []
        var secondaryEntries: [ThreadIndexEntry] = []
        for entry in eligibleEntries {
            let parentEligible = (entry.parentThreadID.map { $0 != threadID && immutableEligibleIDs.contains($0) } ?? false)
                || (entry.spawnedByThreadID.map { $0 != threadID && immutableEligibleIDs.contains($0) } ?? false)
            if parentEligible {
                secondaryEntries.append(entry)
            } else {
                var latest = entry.updatedAt
                for cid in collectDescendantIDs(rootID: entry.id, explicitSeedIDs: []) {
                    if let childEntry = eligibleEntriesByID[cid], childEntry.updatedAt > latest {
                        latest = childEntry.updatedAt
                    }
                }
                primaryWithDate.append((entry, latest))
            }
        }
        let primaryEntries = primaryWithDate
            .sorted { $0.effectiveDate > $1.effectiveDate }
            .map(\.entry)
        let sortedSecondaryEntries = secondaryEntries
            .sorted { $0.updatedAt > $1.updatedAt }

        let maxPeerCount = 24
        var peerThreads: [AgentThreadRecord] = []
        var peerChildThreadsByPeerID: [UUID: [AgentThreadRecord]] = [:]
        var coveredOrSelectedIDs: Set<UUID> = []

        for entry in primaryEntries + sortedSecondaryEntries {
            if peerThreads.count >= maxPeerCount { break }
            guard !coveredOrSelectedIDs.contains(entry.id),
                  let peer = await threadStore.thread(id: entry.id),
                  peer.parentThreadID != threadID,
                  peer.spawnedByThreadID != threadID,
                  !immutableTargetDescendantIDs.contains(peer.id) else {
                continue
            }

            let loadedPeerChildren = await loadTransitiveDescendantThreads(
                for: peer,
                excludingIDs: Set([threadID]).union(immutableTargetDescendantIDs),
                canonicalRepoRoot: canonicalRepoRoot,
                directChildrenByParent: directChildrenByParent
            )

            if peer.origin.isContextArtifactOrigin,
               (!SessionFileAttribution.threadHasPotentialEdits(peer, childThreads: loadedPeerChildren, repoRoot: repoURL)
                || SessionFileAttribution.isSourceLinkedReadOnlyReview(
                    peer,
                    childThreads: loadedPeerChildren,
                    forSourceThreadID: threadID,
                    repoRoot: repoURL
                )) {
                coveredOrSelectedIDs.insert(peer.id)
                for child in loadedPeerChildren {
                    coveredOrSelectedIDs.insert(child.id)
                }
                continue
            }

            peerThreads.append(peer)
            coveredOrSelectedIDs.insert(peer.id)
            if !loadedPeerChildren.isEmpty {
                peerChildThreadsByPeerID[peer.id] = loadedPeerChildren
                for child in loadedPeerChildren {
                    coveredOrSelectedIDs.insert(child.id)
                }
            }
        }

        return HunkCommitPlanningContext(
            thread: targetThread,
            childThreads: childThreads,
            peerThreads: peerThreads,
            peerChildThreadsByPeerID: peerChildThreadsByPeerID
        )
    }

    func activeRunThreadIDs() async -> Set<UUID>? {
        allActiveRunThreadIDs
    }

    func eventStream(for threadID: UUID? = nil) async -> AsyncStream<OrchestrationEvent> {
        let subscriberID = UUID()
        let channel = BoundedEventChannel(capacity: 4096) { [weak self] in
            Task { await self?.removeSubscriber(id: subscriberID) }
        }
        subscribers[subscriberID] = Subscriber(filterThreadID: threadID, channel: channel)
        return AsyncStream {
            await channel.next()
        } onCancel: {
            channel.finish()
        }
    }

    // MARK: - Per-Thread Serialization Gate

    private func withThreadGate<T: Sendable>(
        _ threadID: UUID,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        _ = await acquireThreadGate(threadID, isFinalize: false)
        defer { releaseThreadGate(threadID) }
        return try await operation()
    }

    /// Returns `true` if this caller owns the gate lock and must release it, or `false` if ownership
    /// was temporarily delegated by an interrupting gate holder awaiting `run.task.value`.
    private func acquireThreadGate(_ threadID: UUID, isFinalize: Bool) async -> Bool {
        if isFinalize, activeRuns[threadID]?.interruptWaiterHoldsGate == true {
            return false
        }
        var state = threadGates[threadID] ?? ThreadGateState()
        if !state.isLocked {
            state.isLocked = true
            threadGates[threadID] = state
            return true
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var current = threadGates[threadID] ?? ThreadGateState(isLocked: true)
            current.waiters.append(GateWaiter(isFinalize: isFinalize, continuation: continuation))
            threadGates[threadID] = current
        }
    }

    private func releaseThreadGate(_ threadID: UUID) {
        guard var state = threadGates[threadID] else { return }
        if !state.waiters.isEmpty {
            let next = state.waiters.removeFirst()
            threadGates[threadID] = state
            next.continuation.resume(returning: true)
        } else {
            threadGates.removeValue(forKey: threadID)
        }
    }

    /// Wakes a queued `finalizeTurn` waiter without transferring gate ownership so `handleInterruptRun`
    /// can safely `await run.task.value` while holding the thread gate.
    private func handOffWaitingFinalizeIfNeeded(for threadID: UUID) {
        guard var state = threadGates[threadID],
              let idx = state.waiters.firstIndex(where: \.isFinalize) else {
            return
        }
        let waiter = state.waiters.remove(at: idx)
        threadGates[threadID] = state
        waiter.continuation.resume(returning: false)
    }

    @discardableResult
    func execute(_ command: OrchestrationCommand) async throws -> AgentThreadRecord? {
        switch command {
        case .createThread(let id, let title, let origin, let projectID, let repoRootPath, let worktreePath, let modelSelection, let runtimeMode, let interactionMode):
            return try await handleCreateThread(
                id: id,
                title: title,
                origin: origin,
                projectID: projectID,
                repoRootPath: repoRootPath,
                worktreePath: worktreePath,
                modelSelection: modelSelection,
                runtimeMode: runtimeMode,
                interactionMode: interactionMode
            )

        case .forkThread(let sourceThreadID, let upToTurnID, let newWorktreePath):
            return try await handleForkThread(
                sourceThreadID: sourceThreadID,
                upToTurnID: upToTurnID,
                newWorktreePath: newWorktreePath
            )

        case .archiveThread(let threadID, let archived):
            return try await withThreadGate(threadID) {
                if archived {
                    if isRunActive(forThreadID: threadID) {
                        _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                    }
                    if let existing = activeSessions.removeValue(forKey: threadID) {
                        await existing.close()
                    }
                    _ = await closeSuspendedSession(for: threadID)
                }
                guard let updated = try await threadStore.archive(id: threadID, archived: archived) else {
                    throw OrchestrationError.threadNotFound(threadID)
                }
                broadcast(.threadUpdated(updated))
                return updated
            }

        case .pinThread(let threadID, let pinned):
            guard let updated = try await threadStore.pin(id: threadID, pinned: pinned) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .stowThread(let threadID, let stowed):
            guard let updated = try await threadStore.setStowed(id: threadID, stowed: stowed) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .muteThread(let threadID, let muted):
            guard let updated = try await threadStore.setMuted(id: threadID, muted: muted) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .setThreadDailyResetKeepFirstTurn(let threadID, let enabled):
            let todayKey = ThreadDailyResetPolicy.localDateKey(for: Date())
            guard let updated = try await threadStore.setDailyResetKeepFirstTurn(
                id: threadID,
                enabled: enabled,
                baselineDateKey: enabled ? todayKey : nil
            ) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .resetThreadToFirstTurn(let threadID, let recordDailyResetDateKey):
            return try await withThreadGate(threadID) {
                guard let existing = await threadStore.thread(id: threadID) else {
                    throw OrchestrationError.threadNotFound(threadID)
                }
                return try await resetThreadToFirstTurnUnlocked(
                    threadID: threadID,
                    existing: existing,
                    recordDailyResetDateKey: recordDailyResetDateKey
                )
            }

        case .renameThread(let threadID, let title, let isManual):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> Bool in
                if !isManual && record.hasCustomTitle {
                    return false
                }
                if !trimmed.isEmpty {
                    record.title = trimmed
                }
                if isManual {
                    record.hasCustomTitle = true
                }
                record.titleNeedsRefinement = false
                record.updatedAt = Date()
                return true
            }) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            if mutation.result {
                broadcast(.threadUpdated(mutation.record))
                await propagateChildSubagentTitleIfNeeded(childThread: mutation.record)
            }
            return mutation.record

        case .deleteThread(let threadID):
            try await withThreadGate(threadID) {
                try await handleDeleteThreadUnlocked(threadID: threadID)
            }
            return nil

        case .settleThread(let threadID):
            return try await withThreadGate(threadID) {
                try await handleSettleThreadUnlocked(threadID: threadID)
            }

        case .setThreadSettled(let threadID, let settled):
            if settled {
                return try await withThreadGate(threadID) {
                    try await handleSettleThreadUnlocked(threadID: threadID)
                }
            }
            let now = Date()
            let reopened = try await updateThread(id: threadID) { record in
                record.settledOverride = .active
                record.unsettledAt = now
                record.updatedAt = now
            }
            await restoreArchivedProviderConversationsIfNeeded(for: reopened)
            await cascadeUnsettleDescendantReviews(of: threadID, at: now)
            return reopened

        case .setThreadPersona(let threadID, let personaID):
            return try await updateThread(id: threadID) { record in
                record.personaID = personaID
                record.updatedAt = Date()
            }

        case .setThreadWorktree(let threadID, let projectID, let repoRootPath, let worktreePath):
            return try await withThreadGate(threadID) {
                if isRunActive(forThreadID: threadID) {
                    throw OrchestrationError.threadBusy(threadID)
                }
                let resolvedRepoRoot = Self.normalizedTrimmedPath(repoRootPath)
                let resolvedWorktree = Self.normalizedTrimmedPath(worktreePath)
                guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> Bool in
                    let previousPath = Self.normalizedEffectiveWorkspacePath(
                        worktreePath: record.worktreePath,
                        repoRootPath: record.repoRootPath
                    )
                    let nextPath = Self.normalizedEffectiveWorkspacePath(
                        worktreePath: resolvedWorktree,
                        repoRootPath: resolvedRepoRoot
                    )
                    let switchedWorkspace = Self.didEffectivePathChange(from: previousPath, to: nextPath)

                    record.projectID = projectID
                    record.repoRootPath = resolvedRepoRoot
                    record.worktreePath = resolvedWorktree
                    if switchedWorkspace {
                        Self.applyWorkspaceSwitchState(to: &record, clearBranch: true)
                    }
                    record.updatedAt = Date()
                    return switchedWorkspace
                }) else {
                    throw OrchestrationError.threadNotFound(threadID)
                }
                if mutation.result {
                    await finishWorkspaceSwitchSideEffects(forThreadID: threadID)
                }
                broadcast(.threadUpdated(mutation.record))
                return mutation.record
            }

        case .updateThreadMetadata(let threadID, let title, let updateBranch, let branch, let updateWorktreePath, let worktreePath):
            let applyMetadataUpdate: () async throws -> AgentThreadRecord = { [self] in
                let runIsActive = updateWorktreePath ? isRunActive(forThreadID: threadID) : false
                let resolvedWorktreePath = Self.normalizedTrimmedPath(worktreePath)
                guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> Bool in
                    var switchedWorkspace = false
                    if updateWorktreePath {
                        let previousPath = Self.normalizedEffectiveWorkspacePath(
                            worktreePath: record.worktreePath,
                            repoRootPath: record.repoRootPath
                        )
                        let nextPath = Self.normalizedEffectiveWorkspacePath(
                            worktreePath: resolvedWorktreePath,
                            repoRootPath: record.repoRootPath
                        )
                        switchedWorkspace = Self.didEffectivePathChange(from: previousPath, to: nextPath)
                        if switchedWorkspace && runIsActive {
                            throw OrchestrationError.threadBusy(threadID)
                        }
                    }
                    if let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                        record.title = trimmed
                        record.hasCustomTitle = true
                        record.titleNeedsRefinement = false
                    }
                    if updateBranch {
                        let trimmedBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
                        record.branch = (trimmedBranch?.isEmpty == false) ? trimmedBranch : nil
                    }
                    if updateWorktreePath {
                        record.worktreePath = resolvedWorktreePath
                        if switchedWorkspace {
                            Self.applyWorkspaceSwitchState(to: &record, clearBranch: !updateBranch)
                        }
                    }
                    record.updatedAt = Date()
                    return switchedWorkspace
                }) else {
                    throw OrchestrationError.threadNotFound(threadID)
                }
                if mutation.result {
                    await finishWorkspaceSwitchSideEffects(forThreadID: threadID)
                }
                broadcast(.threadUpdated(mutation.record))
                return mutation.record
            }
            if updateWorktreePath {
                return try await withThreadGate(threadID) {
                    try await applyMetadataUpdate()
                }
            }
            return try await applyMetadataUpdate()

        case .switchProvider(let threadID, let modelSelection):
            return try await withThreadGate(threadID) {
                try await handleSwitchProviderUnlocked(threadID: threadID, modelSelection: modelSelection)
            }

        case .dispatchMessage(let threadID, let text, let attachments, let mode, let clientMessageID, let composerContext, let modelSelection):
            return try await handleDispatchMessage(
                threadID: threadID,
                text: text,
                attachments: attachments,
                mode: mode,
                turnID: nil,
                clientMessageID: clientMessageID,
                composerContext: composerContext,
                modelSelection: modelSelection
            )

        case .interruptRun(let threadID, let clearQueue):
            return try await withThreadGate(threadID) {
                try await handleInterruptRunUnlocked(threadID: threadID, clearQueue: clearQueue)
            }

        case .stopThread(let threadID):
            return try await withThreadGate(threadID) {
                try await handleStopThreadUnlocked(threadID: threadID)
            }

        case .forceReconnectThread(let threadID):
            // Bypass `withThreadGate` intentionally: when a previous interrupt is wedged awaiting
            // a hung SSE stream, force-closing the underlying session frees the stuck task immediately.
            return try await handleForceReconnectThread(threadID: threadID)

        case .editQueuedMessage(let threadID, let messageID, let text):
            return try await handleEditQueuedMessage(threadID: threadID, messageID: messageID, text: text)

        case .reorderQueuedMessage(let threadID, let messageID, let toIndex):
            return try await handleReorderQueuedMessage(threadID: threadID, messageID: messageID, toIndex: toIndex)

        case .removeQueuedMessage(let threadID, let messageID):
            return try await handleRemoveQueuedMessage(threadID: threadID, messageID: messageID)

        case .setRuntimeMode(let threadID, let runtimeMode):
            let updatedParent = try await updateThread(id: threadID) { record in
                guard !record.origin.locksReadOnlyRuntimeMode else { return }
                record.runtimeMode = runtimeMode
                record.updatedAt = Date()
            }
            // Enforce child-session permission ceiling whenever a parent's runtimeMode is lowered.
            let allEntries = await threadStore.listThreads(includeArchived: true)
            for child in allEntries where child.spawnedByThreadID == updatedParent.id && child.runtimeMode.exceeds(updatedParent.runtimeMode) {
                _ = try? await updateThread(id: child.id) { record in
                    guard !record.origin.locksReadOnlyRuntimeMode else { return }
                    if record.runtimeMode.exceeds(updatedParent.runtimeMode) {
                        record.runtimeMode = updatedParent.runtimeMode
                        record.updatedAt = Date()
                    }
                }
            }
            return updatedParent

        case .setInteractionMode(let threadID, let interactionMode):
            return try await updateThread(id: threadID) { record in
                record.interactionMode = interactionMode
                record.updatedAt = Date()
            }

        case .setCLIControlMode(let threadID, let mode):
            let updatedParent = try await updateThread(id: threadID) { record in
                record.cliControlMode = mode
                if mode != .enabled && record.autoReviewOnFinish {
                    record.autoReviewOnFinish = false
                }
                record.updatedAt = Date()
            }
            // Enforce child-session CLI control ceiling whenever a parent lowers its `cliControlMode`.
            let allEntries = await threadStore.listThreads(includeArchived: true)
            for child in allEntries where child.spawnedByThreadID == updatedParent.id && child.cliControlMode.exceeds(mode) {
                _ = try? await updateThread(id: child.id) { record in
                    if record.cliControlMode.exceeds(mode) {
                        record.cliControlMode = mode
                        if mode != .enabled && record.autoReviewOnFinish {
                            record.autoReviewOnFinish = false
                        }
                        record.updatedAt = Date()
                    }
                }
            }
            return updatedParent

        case .setAutoReviewConfig(let threadID, let enabled, let promptPresetID):
            return try await updateThread(id: threadID) { record in
                guard record.supportsAutoReviewOnFinish else {
                    record.autoReviewOnFinish = false
                    record.autoReviewPromptPresetID = nil
                    record.updatedAt = Date()
                    return
                }
                record.autoReviewOnFinish = enabled
                record.autoReviewPromptPresetID = promptPresetID
                if enabled && record.cliControlMode != .enabled {
                    record.cliControlMode = .enabled
                }
                record.updatedAt = Date()
            }

        case .setModelSelection(let threadID, let modelSelection):
            return try await withThreadGate(threadID) {
                try await handleSetModelSelectionUnlocked(threadID: threadID, modelSelection: modelSelection)
            }

        case .resolveRuntimeRequest(let threadID, let requestID, let resolution):
            return try await handleResolveRuntimeRequest(
                threadID: threadID,
                requestID: requestID,
                resolution: resolution
            )

        case .rollbackCheckpoint(let threadID, let turnID, let filesOnly):
            return try await withThreadGate(threadID) {
                try await handleRollbackCheckpointUnlocked(
                    threadID: threadID,
                    turnID: turnID,
                    filesOnly: filesOnly
                )
            }

        case .rewindThread(let threadID, let upToTurnID):
            return try await withThreadGate(threadID) {
                try await handleRewindThreadUnlocked(threadID: threadID, upToTurnID: upToTurnID)
            }
        }
    }

    // MARK: - Runtime Request Continuation Bridge

    /// Suspends until `resolveRuntimeRequest` is called for `(threadID, requestID)` or the run/task is cancelled.
    /// Safe across desktop UI and remote `t3-connect` callers.
    func awaitRuntimeRequestResolution(threadID: UUID, requestID: String) async -> RuntimeRequestResolution {
        let key = RequestKey(threadID: threadID, requestID: requestID)
        if let alreadyResolved = resolvedRequests.removeValue(forKey: key) {
            return alreadyResolved
        }
        let hasActiveRun = activeRuns[threadID] != nil || activeExternalRuns[threadID] != nil
        if Task.isCancelled || !hasActiveRun || activeRuns[threadID]?.wasInterruptedByUser == true {
            return RuntimeRequestResolution(decision: .cancel)
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let alreadyResolved = resolvedRequests.removeValue(forKey: key) {
                    continuation.resume(returning: alreadyResolved)
                    return
                }
                let stillActive = activeRuns[threadID] != nil || activeExternalRuns[threadID] != nil
                if Task.isCancelled || !stillActive || activeRuns[threadID]?.wasInterruptedByUser == true {
                    continuation.resume(returning: RuntimeRequestResolution(decision: .cancel))
                    return
                }
                let waiter = PendingRequestWaiter(id: waiterID, continuation: continuation)
                if var pending = pendingRequests[key] {
                    pending.waiters.append(waiter)
                    pendingRequests[key] = pending
                } else {
                    let turnID = activeRuns[threadID]?.turnID ?? activeExternalRuns[threadID]?.turnID ?? UUID()
                    pendingRequests[key] = PendingRuntimeRequest(
                        turnID: turnID,
                        kind: .permission,
                        waiters: [waiter]
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelRuntimeRequestWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func cancelRuntimeRequestWaiter(key: RequestKey, waiterID: UUID) {
        guard var pending = pendingRequests[key],
              let idx = pending.waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = pending.waiters.remove(at: idx)
        if pending.waiters.isEmpty {
            pendingRequests.removeValue(forKey: key)
        } else {
            pendingRequests[key] = pending
        }
        waiter.continuation.resume(returning: RuntimeRequestResolution(decision: .cancel))
    }

    /// Applies an AI-generated or manually refined thread title while tracking whether a second-pass refinement is still needed.
    /// Automatic background titles (`isManual == false`) never overwrite a thread whose user already set a custom title.
    @discardableResult
    func applyGeneratedThreadTitle(
        id: UUID,
        title: String,
        isManual: Bool,
        needsRefinement: Bool
    ) async throws -> AgentThreadRecord {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mutation = try await threadStore.mutateReturning(id: id, { record -> Bool in
            if !isManual && record.hasCustomTitle {
                return false
            }
            if !trimmed.isEmpty {
                record.title = trimmed
            }
            if isManual {
                record.hasCustomTitle = true
                record.titleNeedsRefinement = false
            } else {
                record.titleNeedsRefinement = needsRefinement
            }
            record.updatedAt = Date()
            return true
        }) else {
            throw OrchestrationError.threadNotFound(id)
        }
        if mutation.result {
            broadcast(.threadUpdated(mutation.record))
            await propagateChildSubagentTitleIfNeeded(childThread: mutation.record)
        }
        return mutation.record
    }

    /// Finds the latest non-archived, idle `.review` thread linked to `sourceThreadID` so follow-up auto-reviews
    /// can continue inside the existing review conversation instead of spawning a new review thread each round.
    func latestReusableReviewThread(
        forSourceThreadID sourceThreadID: UUID,
        preferredReviewThreadID: UUID? = nil
    ) async -> AgentThreadRecord? {
        if let preferredReviewThreadID,
           let preferred = await threadStore.thread(id: preferredReviewThreadID),
           preferred.origin == .review,
           !preferred.isArchived,
           preferred.reviewMetadata?.sourceThreadID == sourceThreadID,
           !preferred.isRunning,
           !isRunActive(forThreadID: preferred.id) {
            return preferred
        }

        let entries = await threadStore.indexEntries(includeArchived: false)
            .filter { $0.origin == .review }
            .sorted { $0.updatedAt > $1.updatedAt }

        // Fast path: indexed `reviewSourceThreadID` matches directly without hydrating unrelated review threads.
        for entry in entries where entry.reviewSourceThreadID == sourceThreadID {
            guard !entry.isRunning, !isRunActive(forThreadID: entry.id) else { continue }
            if let full = await threadStore.thread(id: entry.id),
               full.origin == .review,
               !full.isArchived,
               full.reviewMetadata?.sourceThreadID == sourceThreadID,
               !full.isRunning,
               !isRunActive(forThreadID: full.id) {
                return full
            }
        }

        // Legacy fallback for review threads written before `reviewSourceThreadID` was added to `ThreadIndexEntry`.
        for entry in entries where entry.reviewSourceThreadID == nil {
            guard !entry.isRunning, !isRunActive(forThreadID: entry.id) else { continue }
            if let full = await threadStore.thread(id: entry.id),
               full.origin == .review,
               !full.isArchived,
               full.reviewMetadata?.sourceThreadID == sourceThreadID,
               !full.isRunning,
               !isRunActive(forThreadID: full.id) {
                return full
            }
        }
        return nil
    }

    /// Returns `true` when any non-archived `.review` thread linked to `sourceThreadID` is currently running.
    func hasRunningReviewThread(forSourceThreadID sourceThreadID: UUID) async -> Bool {
        let runningEntries = await threadStore.indexEntries(includeArchived: false)
            .filter { entry in
                entry.origin == .review && (entry.isRunning || isRunActive(forThreadID: entry.id))
            }
        for entry in runningEntries {
            if entry.reviewSourceThreadID == sourceThreadID {
                return true
            }
            if entry.reviewSourceThreadID == nil,
               let full = await threadStore.thread(id: entry.id),
               full.reviewMetadata?.sourceThreadID == sourceThreadID {
                return true
            }
        }
        return false
    }

    /// Persists the reviewed-turn watermark onto the source thread monotonically within a single
    /// `ThreadStore` actor turn (never moving backward, never clobbering concurrent streaming deltas,
    /// and avoiding redundant disk writes when unchanged). Returns the effective persisted `lastReviewedTurnID`.
    @discardableResult
    func advanceLastReviewedTurnID(_ turnID: UUID, forThreadID threadID: UUID) async -> UUID? {
        guard let mutation = try? await threadStore.mutateIfChanged(
            id: threadID,
            persistPolicy: .immediate,
            { record -> (changed: Bool, result: UUID?) in
                guard let nextIdx = record.turns.lastIndex(where: { $0.id == turnID }) else {
                    return (false, record.lastReviewedTurnID)
                }
                if let existingID = record.lastReviewedTurnID,
                   let existingIdx = record.turns.lastIndex(where: { $0.id == existingID }),
                   existingIdx >= nextIdx {
                    return (false, existingID)
                }
                record.lastReviewedTurnID = turnID
                return (true, turnID)
            }
        ) else {
            return nil
        }
        if mutation.changed {
            broadcast(.threadUpdated(mutation.record))
        }
        return mutation.result
    }

    /// Persists automatic skill extraction metadata (analysis count and optional suggested/saved skill) onto a turn.
    func updateTurnSkillExtraction(
        _ state: TurnSkillExtractionState,
        threadID: UUID,
        turnID: UUID
    ) async -> AgentThreadRecord? {
        guard let mutation = try? await threadStore.mutateIfChanged(
            id: threadID,
            persistPolicy: .immediate,
            { record -> (changed: Bool, result: AgentThreadRecord?) in
                guard let idx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                    return (false, nil)
                }
                if record.turns[idx].skillExtraction == state {
                    return (false, record)
                }
                record.turns[idx].skillExtraction = state
                return (true, record)
            }
        ) else {
            return nil
        }
        if mutation.changed {
            broadcast(.threadUpdated(mutation.record))
        }
        return mutation.result
    }

    /// Atomically updates an existing `ExtractedSkillRecord` attached to a turn (e.g. Save or Dismiss).
    func updateExtractedSkillRecord(
        threadID: UUID,
        turnID: UUID,
        transform: @Sendable (inout ExtractedSkillRecord) -> Bool
    ) async -> AgentThreadRecord? {
        guard let mutation = try? await threadStore.mutateIfChanged(
            id: threadID,
            persistPolicy: .immediate,
            { record -> (changed: Bool, result: AgentThreadRecord?) in
                guard let idx = record.turns.firstIndex(where: { $0.id == turnID }),
                      var extraction = record.turns[idx].skillExtraction,
                      var skill = extraction.extractedSkill else {
                    return (false, nil)
                }
                guard transform(&skill) else {
                    return (false, record)
                }
                extraction.extractedSkill = skill
                record.turns[idx].skillExtraction = extraction
                return (true, record)
            }
        ) else {
            return nil
        }
        if mutation.changed {
            broadcast(.threadUpdated(mutation.record))
        }
        return mutation.result
    }

    /// Returns the latest `startedAt` timestamp among completed review turns linked to `sourceThreadID`
    /// (including archived review threads). Used only as a backward-compatible fallback watermark when
    /// a legacy source thread has no valid persisted/in-memory `lastReviewedTurnID`.
    func latestCompletedReviewStartedAt(
        forSourceThreadID sourceThreadID: UUID,
        sourceProjectID: UUID? = nil,
        sourceRepoRootPath: String? = nil,
        sourceWorktreePath: String? = nil
    ) async -> Date? {
        func entryUpperBoundDate(_ entry: ThreadIndexEntry) -> Date {
            if let started = entry.latestTurnStartedAt {
                return max(entry.updatedAt, started)
            }
            return entry.updatedAt
        }
        func canonicalPath(_ raw: String?) -> String? {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: raw).standardizedFileURL.path
        }

        let sourceCanonicalWorktree = canonicalPath(sourceWorktreePath ?? sourceRepoRootPath)
        let sourceCanonicalRepo = canonicalPath(sourceRepoRootPath)

        let reviewEntries = await threadStore.indexEntries(includeArchived: true)
            .filter { $0.origin == .review && $0.turnCount > 0 }

        var latest: Date?

        // 1. Fast path: indexed entries with matching `reviewSourceThreadID`, sorted newest first.
        let indexedMatches = reviewEntries
            .filter { $0.reviewSourceThreadID == sourceThreadID }
            .sorted { entryUpperBoundDate($0) > entryUpperBoundDate($1) }

        for entry in indexedMatches {
            if let current = latest, entryUpperBoundDate(entry) <= current {
                break
            }
            if entry.latestTurnStatus == .completed, let latestStarted = entry.latestTurnStartedAt {
                if latest == nil || latestStarted > latest! {
                    latest = latestStarted
                }
                continue
            }
            if entry.turnCount <= 1, let status = entry.latestTurnStatus, status != .completed {
                continue
            }
            guard let full = await threadStore.thread(id: entry.id),
                  full.origin == .review,
                  full.reviewMetadata?.sourceThreadID == sourceThreadID else {
                continue
            }
            for turn in full.turns where turn.status == .completed {
                if latest == nil || turn.startedAt > latest! {
                    latest = turn.startedAt
                }
            }
        }

        // 2. Legacy fallback: entries with `reviewSourceThreadID == nil`, aggressively pruned by
        // project/repo/worktree metadata, turnCount, and timestamp upper bound before touching disk.
        let legacyCandidates = reviewEntries
            .filter { $0.reviewSourceThreadID == nil }
            .sorted { entryUpperBoundDate($0) > entryUpperBoundDate($1) }

        for entry in legacyCandidates {
            if let current = latest, entryUpperBoundDate(entry) <= current {
                break
            }
            if entry.turnCount <= 1, let status = entry.latestTurnStatus, status != .completed {
                continue
            }
            if let sourceProjectID, let entryProjectID = entry.projectID, entryProjectID != sourceProjectID {
                continue
            }
            if let sourceCanonicalWorktree,
               let entryWorktree = canonicalPath(entry.worktreePath ?? entry.repoRootPath),
               entryWorktree != sourceCanonicalWorktree,
               sourceCanonicalRepo.map({ entryWorktree != $0 }) ?? true {
                continue
            }
            guard let full = await threadStore.thread(id: entry.id),
                  full.origin == .review,
                  full.reviewMetadata?.sourceThreadID == sourceThreadID else {
                continue
            }
            for turn in full.turns where turn.status == .completed {
                if latest == nil || turn.startedAt > latest! {
                    latest = turn.startedAt
                }
            }
        }
        return latest
    }

    /// Creates or starts an externally driven turn (e.g., AI Code Review or AI Hunk Grouping) inside `ThreadStore`
    /// so it streams live into the Agent panel, participates in quit checks, and supports native follow-up turns.
    ///
    /// When `threadID` points to an existing thread, availability (`!isRunning`, `!isRunActive`, `!isArchived`, matching
    /// `origin`) is verified atomically inside `withThreadGate(threadID)` so concurrent active runs are never disrupted.
    /// If the target thread is unavailable:
    /// - When `fallbackToNewThreadIfUnavailable` is `true`, a brand-new thread with a fresh UUID is created instead
    ///   (using `fallbackUserMessage ?? userMessage`).
    /// - Otherwise `OrchestrationError.threadBusy` is thrown without touching the target thread.
    func beginExternalManagedTurn(
        threadID: UUID? = nil,
        title: String,
        preserveExistingTitle: Bool = false,
        fallbackToNewThreadIfUnavailable: Bool = false,
        origin: AgentThreadOrigin,
        projectID: UUID?,
        repoRootPath: String?,
        worktreePath: String?,
        branch: String?,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        cliControlMode: CLIControlMode = .off,
        userMessage: String,
        fallbackUserMessage: String? = nil,
        fullPrompt: String? = nil,
        reviewMetadata: AgentReviewThreadMetadata? = nil,
        groupingMetadata: AgentGroupingThreadMetadata? = nil,
        onCancel: (@Sendable () -> Void)? = nil
    ) async throws -> (record: AgentThreadRecord, turnID: UUID) {
        if let requestedThreadID = threadID {
            let reuseAttempt: (record: AgentThreadRecord, turnID: UUID)? = try await withThreadGate(requestedThreadID) {
                let now = Date()
                let turnID = UUID()
                let instanceID = ProviderRegistry.effectiveInstanceID(modelSelection.instanceID, for: modelSelection.provider)

                if var existing = await threadStore.thread(id: requestedThreadID) {
                    let isUnavailable = existing.isRunning
                        || isRunActive(forThreadID: requestedThreadID)
                        || existing.isArchived
                        || existing.origin != origin
                    if isUnavailable {
                        if fallbackToNewThreadIfUnavailable {
                            return nil
                        }
                        throw OrchestrationError.threadBusy(requestedThreadID)
                    }

                    // Safe to release any idle interactive/suspended provider session handle now that
                    // the thread gate confirms no run is active on `requestedThreadID`.
                    if let liveSession = activeSessions.removeValue(forKey: requestedThreadID) {
                        await liveSession.close()
                    }
                    if let suspended = suspendedSessions.removeValue(forKey: requestedThreadID) {
                        await suspended.session.close()
                    }

                    var turn = AgentTurnRecord(
                        id: turnID,
                        userMessage: userMessage,
                        fullPrompt: fullPrompt,
                        interactionMode: .default,
                        runtimeMode: runtimeMode,
                        cliControlMode: cliControlMode,
                        modelSelection: modelSelection,
                        status: .running,
                        startedAt: now
                    )
                    let previousModel = existing.modelSelection
                    let sameProvider = previousModel.sameProviderAndInstance(
                        as: modelSelection,
                        fallbackInstanceID: existing.providerInstanceID
                    )
                    if !sameProvider {
                        existing.providerSessionID = nil
                        turn.handover = TurnHandoverInfo.resolve(
                            previousModel: previousModel,
                            currentModel: modelSelection,
                            sessionWasRecreated: true,
                            rebuildReason: TurnHandoverInfo.providerSwitchReason
                        )
                    } else {
                        turn.providerSessionID = TurnHandoverInfo.normalizedNonEmpty(existing.providerSessionID)
                    }
                    if !preserveExistingTitle || existing.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        existing.title = title
                    }
                    existing.hasCustomTitle = true
                    existing.titleNeedsRefinement = false
                    existing.projectID = projectID
                    existing.repoRootPath = repoRootPath
                    existing.worktreePath = worktreePath ?? repoRootPath
                    existing.branch = branch
                    existing.providerInstanceID = instanceID
                    existing.modelSelection = modelSelection
                    existing.runtimeMode = runtimeMode
                    existing.cliControlMode = cliControlMode
                    if let reviewMetadata {
                        existing.reviewMetadata = reviewMetadata
                    }
                    if let groupingMetadata {
                        existing.groupingMetadata = groupingMetadata
                    }
                    existing.turns.append(turn)
                    existing.isRunning = true
                    existing.latestTurnStatus = .running
                    existing.settledOverride = .active
                    existing.unsettledAt = now
                    existing.updatedAt = now
                    try await threadStore.save(existing)

                    activeExternalRuns[requestedThreadID] = ExternalRun(turnID: turnID, cancelHandler: onCancel)
                    broadcast(.threadUpdated(existing))
                    broadcast(.turnStarted(threadID: requestedThreadID, turn: turn))
                    return (existing, turnID)
                }

                // Target thread no longer exists (e.g. deleted before gate acquisition).
                if fallbackToNewThreadIfUnavailable {
                    return nil
                }
                let turn = AgentTurnRecord(
                    id: turnID,
                    userMessage: userMessage,
                    fullPrompt: fullPrompt,
                    interactionMode: .default,
                    runtimeMode: runtimeMode,
                    cliControlMode: cliControlMode,
                    modelSelection: modelSelection,
                    status: .running,
                    startedAt: now
                )
                let created = AgentThreadRecord(
                    id: requestedThreadID,
                    title: title,
                    origin: origin,
                    projectID: projectID,
                    repoRootPath: repoRootPath,
                    worktreePath: worktreePath ?? repoRootPath,
                    branch: branch,
                    providerSessionID: nil,
                    providerInstanceID: instanceID,
                    modelSelection: modelSelection,
                    runtimeMode: runtimeMode,
                    interactionMode: .default,
                    cliControlMode: cliControlMode,
                    turns: [turn],
                    isRunning: true,
                    latestTurnStatus: .running,
                    createdAt: now,
                    updatedAt: now,
                    settledOverride: .active,
                    unsettledAt: now,
                    hasCustomTitle: true,
                    titleNeedsRefinement: false,
                    reviewMetadata: reviewMetadata,
                    groupingMetadata: groupingMetadata
                )
                try await threadStore.save(created)
                activeExternalRuns[requestedThreadID] = ExternalRun(turnID: turnID, cancelHandler: onCancel)
                broadcast(.threadCreated(created))
                broadcast(.turnStarted(threadID: requestedThreadID, turn: turn))
                return (created, turnID)
            }
            if let reuseAttempt {
                return reuseAttempt
            }
        }

        let newThreadID = UUID()
        return try await withThreadGate(newThreadID) {
            let now = Date()
            let turnID = UUID()
            let instanceID = ProviderRegistry.effectiveInstanceID(modelSelection.instanceID, for: modelSelection.provider)
            let turn = AgentTurnRecord(
                id: turnID,
                userMessage: (threadID != nil ? fallbackUserMessage : nil) ?? userMessage,
                fullPrompt: fullPrompt,
                interactionMode: .default,
                runtimeMode: runtimeMode,
                cliControlMode: cliControlMode,
                modelSelection: modelSelection,
                status: .running,
                startedAt: now
            )
            let created = AgentThreadRecord(
                id: newThreadID,
                title: title,
                origin: origin,
                projectID: projectID,
                repoRootPath: repoRootPath,
                worktreePath: worktreePath ?? repoRootPath,
                branch: branch,
                providerSessionID: nil,
                providerInstanceID: instanceID,
                modelSelection: modelSelection,
                runtimeMode: runtimeMode,
                interactionMode: .default,
                cliControlMode: cliControlMode,
                turns: [turn],
                isRunning: true,
                latestTurnStatus: .running,
                createdAt: now,
                updatedAt: now,
                settledOverride: .active,
                unsettledAt: now,
                hasCustomTitle: true,
                titleNeedsRefinement: false,
                reviewMetadata: reviewMetadata,
                groupingMetadata: groupingMetadata
            )
            try await threadStore.save(created)
            activeExternalRuns[newThreadID] = ExternalRun(turnID: turnID, cancelHandler: onCancel)
            broadcast(.threadCreated(created))
            broadcast(.turnStarted(threadID: newThreadID, turn: turn))
            return (created, turnID)
        }
    }

    /// Updates title, prompt context, or review/grouping metadata on an active externally managed thread turn.
    func updateExternalManagedTurnContext(
        threadID: UUID,
        turnID: UUID,
        title: String? = nil,
        userMessage: String? = nil,
        fullPrompt: String? = nil,
        reviewMetadata: AgentReviewThreadMetadata? = nil,
        groupingMetadata: AgentGroupingThreadMetadata? = nil
    ) async {
        guard let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .immediate, { record -> Bool in
            if let title, !title.isEmpty {
                record.title = title
            }
            if let reviewMetadata {
                record.reviewMetadata = reviewMetadata
            }
            if let groupingMetadata {
                record.groupingMetadata = groupingMetadata
            }
            if let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) {
                if let userMessage {
                    record.turns[turnIdx].userMessage = userMessage
                }
                if let fullPrompt {
                    record.turns[turnIdx].fullPrompt = fullPrompt
                }
            }
            record.updatedAt = Date()
            return true
        }), mutation.result else {
            return
        }
        broadcast(.threadUpdated(mutation.record))
    }

    /// Maps a legacy `AgentStreamEvent` emitted by `AICodeReviewer` / `AIHunkGrouper` into a `ProviderStreamDelta`.
    nonisolated static func providerStreamDelta(for event: AgentStreamEvent) -> ProviderStreamDelta {
        switch event {
        case .sessionStarted(let sid):
            return .sessionStarted(sessionID: sid, metadata: [:])
        case .thinkingDelta(let chunk):
            return .thinkingDelta(chunk)
        case .messageDelta(let chunk):
            return .messageDelta(chunk)
        case .toolActivity(let id, let title, let kind, let input, let status, let output):
            let normalizedStatus = ToolCallStatus.fromLegacyStreamStatus(status ?? "running")
            if normalizedStatus == .inputStreaming {
                return .toolCallStarted(id: id, title: title, kind: kind, input: input, segmentKey: nil)
            }
            return .toolCallUpdated(id: id, title: title, status: normalizedStatus, input: input, output: output)
        case .taskStepsUpdated(let steps):
            return .taskStepsUpdated(steps)
        case .statusNote(let note):
            return .statusNote(note)
        }
    }

    /// Maps a legacy `AgentStreamEvent` emitted by `AICodeReviewer` / `AIHunkGrouper` into `OrchestrationEngine`.
    func applyExternalStreamEvent(_ event: AgentStreamEvent, threadID: UUID, turnID: UUID) async {
        await applyDelta(Self.providerStreamDelta(for: event), threadID: threadID, turnID: turnID)
    }

    /// Applies a full `ProviderStreamDelta` emitted by an externally managed turn into `OrchestrationEngine`,
    /// preserving subagent, swarm board, usage, and runtime approval events.
    func applyExternalStreamDelta(_ delta: ProviderStreamDelta, threadID: UUID, turnID: UUID) async {
        await applyDelta(delta, threadID: threadID, turnID: turnID)
    }

    /// Finalizes an externally driven turn (`.completed`, `.failed`, or `.cancelled`) and persists final metadata.
    func finishExternalManagedTurn(
        threadID: UUID,
        turnID: UUID,
        status: AgentTurnStatus,
        finalMarkdown: String? = nil,
        sessionID: String? = nil,
        statusNote: String? = nil,
        reviewMetadata: AgentReviewThreadMetadata? = nil,
        groupingMetadata: AgentGroupingThreadMetadata? = nil
    ) async {
        await withThreadGate(threadID) {
            let externalRun: ExternalRun? = {
                guard let existing = activeExternalRuns[threadID], existing.turnID == turnID else {
                    return nil
                }
                return activeExternalRuns.removeValue(forKey: threadID)
            }()
            if externalRun != nil || !isRunActive(forThreadID: threadID) {
                cancelPendingRequests(for: threadID, decision: .cancel)
                pruneResolvedRequests(for: threadID)
            }
            let now = Date()
            let computedTTFT = externalRun?.firstTokenAt.map { max(0, Int($0.timeIntervalSince(externalRun?.thinkingStartedAt ?? $0) * 1000)) }
            let capturedReportedStopReason = externalRun?.reportedStopReason
            guard let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .immediate, { record -> (AgentTurnRecord, [(subagentID: String, childThreadID: UUID?)])? in
                guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                    return nil
                }
                var turn = record.turns[turnIdx]
                guard turn.status.isActive else {
                    // Already settled by user stop/cancel; still allow metadata update if any.
                    if let reviewMetadata { record.reviewMetadata = reviewMetadata }
                    if let groupingMetadata { record.groupingMetadata = groupingMetadata }
                    return nil
                }

                let activeSubagentRefs: [(subagentID: String, childThreadID: UUID?)] = turn.items.compactMap { item in
                    if case let .subagent(id, _, _, _, _, subStatus, _, _, _, childThreadID, _, _, _) = item.kind,
                       subStatus.isActive {
                        return (subagentID: id, childThreadID: childThreadID)
                    }
                    return nil
                }
                turn.cancelActiveItems(at: now)

                if let sid = TurnHandoverInfo.normalizedNonEmpty(sessionID) {
                    record.providerSessionID = sid
                    turn.providerSessionID = sid
                }
                if let statusNote, !statusNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    turn.items.append(AgentTurnItem(createdAt: now, kind: .statusNote(text: statusNote, isError: false)))
                }
                if let finalMarkdown {
                    turn.setFinalAssistantMarkdown(finalMarkdown, at: now)
                }
                if case .failed(let message) = status {
                    let alreadyHasError = turn.items.contains { item in
                        if case .error(let existing) = item.kind { return existing == message }
                        return false
                    }
                    if !alreadyHasError {
                        turn.items.append(AgentTurnItem(createdAt: now, kind: .error(message)))
                    }
                }
                let toolCallsCount = turn.countUniqueToolCalls()
                let elapsedMs = max(0, Int(now.timeIntervalSince(turn.startedAt) * 1000))
                if var trace = turn.trace {
                    if trace.toolCallsCount == 0 { trace.toolCallsCount = toolCallsCount }
                    if trace.durationMs == nil { trace.durationMs = elapsedMs }
                    if trace.stopReason == nil { trace.stopReason = capturedReportedStopReason }
                    if trace.firstTokenLatencyMs == nil { trace.firstTokenLatencyMs = computedTTFT }
                    turn.trace = trace
                } else if toolCallsCount > 0 || capturedReportedStopReason != nil || computedTTFT != nil {
                    turn.trace = MessageTraceUsage(
                        toolCallsCount: toolCallsCount,
                        stepsCount: max(1, toolCallsCount),
                        durationMs: elapsedMs,
                        stopReason: capturedReportedStopReason,
                        firstTokenLatencyMs: computedTTFT
                    )
                }
                turn.status = status
                turn.finishedAt = now

                if let reviewMetadata {
                    record.reviewMetadata = reviewMetadata
                }
                if let groupingMetadata {
                    record.groupingMetadata = groupingMetadata
                }
                if let boardState = record.swarmBoardState, boardState.needsFinalization {
                    record.swarmBoardState = boardState.finalizedForEndedSession()
                }
                record.turns[turnIdx] = turn
                record.isRunning = false
                record.latestTurnStatus = status
                record.hasUnread = status.isFailed || (status == .completed && !record.isMuted)
                if status.isFailed {
                    record.settledOverride = .active
                    record.unsettledAt = now
                }
                record.updatedAt = now
                return (turn, activeSubagentRefs)
            }), let (finishedTurn, activeSubagentRefs) = mutation.result else {
                return
            }

            if !activeSubagentRefs.isEmpty {
                await cancelStillActiveSubagents(
                    activeSubagentRefs,
                    parentThreadID: threadID,
                    at: finishedTurn.finishedAt ?? now
                )
            }

            broadcast(.turnFinished(threadID: threadID, turn: finishedTurn))
            broadcast(.threadUpdated(mutation.record))
        }
    }

    /// Deletes all persisted `.review` / `.grouping` threads matching `predicate`, including their provider-side sessions.
    @discardableResult
    func deleteReadOnlyContextThreads(matching predicate: @Sendable (AgentThreadRecord) -> Bool) async -> [UUID] {
        let entries = await threadStore.indexEntries(includeArchived: true)
        let candidateIDs = entries.filter { $0.origin.isContextArtifactOrigin }.map(\.id)
        var deleted: [UUID] = []
        for id in candidateIDs {
            guard let record = await threadStore.thread(id: id), predicate(record) else { continue }
            do {
                try await withThreadGate(id) {
                    try await handleDeleteThreadUnlocked(threadID: id)
                }
                deleted.append(id)
            } catch {
                continue
            }
        }
        return deleted
    }

    /// Marks a thread as read and emits a `.threadUpdated` event when its unread state changes.
    @discardableResult
    func markThreadRead(id: UUID) async throws -> AgentThreadRecord? {
        let previous = await threadStore.thread(id: id)
        guard let updated = try await threadStore.markRead(id: id) else { return nil }
        if previous?.hasUnread == true && !updated.hasUnread {
            broadcast(.threadUpdated(updated))
        }
        return updated
    }

    /// Creates a focused `.sideChat` child thread inheriting repo, worktree, model, runtime mode, and persona from `parentThreadID`.
    @discardableResult
    func createSideChatThread(
        id: UUID? = nil,
        parentThreadID: UUID,
        quote: String,
        personaID: String? = nil
    ) async throws -> AgentThreadRecord {
        guard let parent = await threadStore.thread(id: parentThreadID) else {
            throw OrchestrationError.threadNotFound(parentThreadID)
        }
        let compactQuote = quote
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let titleSuffix = compactQuote.isEmpty ? "" : ": \(String(compactQuote.prefix(36)))"
        let now = Date()
        let record = AgentThreadRecord(
            id: id ?? UUID(),
            title: "Side Chat\(titleSuffix)",
            origin: .sideChat,
            projectID: parent.projectID,
            repoRootPath: parent.repoRootPath,
            worktreePath: parent.worktreePath,
            providerSessionID: nil,
            providerInstanceID: parent.providerInstanceID,
            modelSelection: parent.modelSelection,
            runtimeMode: parent.runtimeMode,
            interactionMode: .default,
            createdAt: now,
            updatedAt: now,
            parentThreadID: parentThreadID,
            sideChatSourceQuote: quote,
            personaID: personaID ?? parent.personaID
        )
        try await threadStore.save(record)
        broadcast(.threadCreated(record))
        return record
    }

    // MARK: - Command Handlers

    private func handleCreateThread(
        id: UUID?,
        title: String?,
        origin: AgentThreadOrigin,
        projectID: UUID?,
        repoRootPath: String?,
        worktreePath: String?,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode
    ) async throws -> AgentThreadRecord {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty ? "New Thread" : trimmedTitle
        let now = Date()
        let record = AgentThreadRecord(
            id: id ?? UUID(),
            title: resolvedTitle,
            origin: origin,
            projectID: projectID,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath ?? repoRootPath,
            providerInstanceID: ProviderRegistry.effectiveInstanceID(modelSelection.instanceID, for: modelSelection.provider),
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            createdAt: now,
            updatedAt: now
        )
        try await threadStore.save(record)
        broadcast(.threadCreated(record))
        return record
    }

    private func handleForkThread(
        sourceThreadID: UUID,
        upToTurnID: UUID?,
        newWorktreePath: String?
    ) async throws -> AgentThreadRecord {
        guard let source = await threadStore.thread(id: sourceThreadID) else {
            throw OrchestrationError.threadNotFound(sourceThreadID)
        }

        let cutIndex: Int?
        let copiedTurns: [AgentTurnRecord]
        if let upToTurnID {
            guard let idx = source.turns.firstIndex(where: { $0.id == upToTurnID }) else {
                throw OrchestrationError.turnNotFound(upToTurnID)
            }
            cutIndex = idx
            copiedTurns = Array(source.turns[...idx])
        } else {
            cutIndex = source.turns.isEmpty ? nil : source.turns.count - 1
            copiedTurns = source.turns
        }

        let now = Date()
        let sanitizedTurns = copiedTurns.map { turn -> AgentTurnRecord in
            var copy = turn
            if copy.status.isActive || copy.hasActiveItems {
                copy.cancelActiveItems(at: now)
            }
            if copy.status.isActive {
                copy.status = .cancelled
                copy.finishedAt = copy.finishedAt ?? now
            }
            return copy
        }

        let isBoundaryTurnActive = copiedTurns.last?.status.isActive == true
        let boundaryTurn = sanitizedTurns.last
        let effectiveModelSelection = boundaryTurn?.modelSelection ?? source.modelSelection
        let effectiveProviderInstanceID: String? = {
            if let direct = TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.modelSelection?.instanceID) {
                return ProviderRegistry.effectiveInstanceID(direct, for: effectiveModelSelection.provider)
            }
            if let boundaryModel = boundaryTurn?.modelSelection {
                let matchesSource = boundaryModel.sameProviderAndInstance(
                    as: source.modelSelection,
                    fallbackInstanceID: source.providerInstanceID
                )
                return ProviderRegistry.effectiveInstanceID(
                    matchesSource ? source.providerInstanceID : nil,
                    for: boundaryModel.provider
                )
            }
            return ProviderRegistry.effectiveInstanceID(
                effectiveModelSelection.instanceID ?? source.providerInstanceID,
                for: effectiveModelSelection.provider
            )
        }()

        let isForkingFromEarlierTurn: Bool = {
            guard let cutIndex else { return false }
            return cutIndex < source.turns.count - 1
        }()
        let boundaryMatchesSourceProvider = effectiveModelSelection.sameProviderAndInstance(
            as: source.modelSelection,
            fallbackInstanceID: source.providerInstanceID
        )

        let matchingStashed: AgentThreadRecord.StashedProviderSession? = {
            guard !isForkingFromEarlierTurn,
                  let stashed = source.stashedProviderSession else {
                return nil
            }
            let stashedInstance = ProviderRegistry.effectiveInstanceID(stashed.instanceID, for: stashed.provider)
            guard stashed.provider == effectiveModelSelection.provider && stashedInstance == effectiveProviderInstanceID else {
                return nil
            }
            return stashed
        }()

        let resolvedSourceSessionID: String? = {
            if source.pendingSessionRebuildReason == "worktree_changed" {
                return nil
            }
            if !isForkingFromEarlierTurn && boundaryMatchesSourceProvider {
                if source.pendingSessionRebuildReason != nil {
                    return nil
                }
                if let sid = TurnHandoverInfo.normalizedNonEmpty(source.providerSessionID)
                    ?? TurnHandoverInfo.normalizedNonEmpty(source.pendingForkSourceSessionID) {
                    return sid
                }
                return TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.providerSessionID)
            }
            if boundaryMatchesSourceProvider,
               let rebuildReason = source.pendingSessionRebuildReason,
               rebuildReason != TurnHandoverInfo.providerSwitchReason {
                return nil
            }
            if let stashed = matchingStashed,
               let stashedSID = TurnHandoverInfo.normalizedNonEmpty(stashed.providerSessionID)
                   ?? TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID) {
                return stashedSID
            }
            if isForkingFromEarlierTurn, let cutIndex {
                // If any subsequent turn rebuilt the session for this workspace or provider/instance,
                // the session active at `cutIndex` is obsolete and must not be natively forked.
                let laterTurns = source.turns[(cutIndex + 1)...]
                let hasObsoletingRebuildAfterCut = laterTurns.contains { laterTurn in
                    guard let handover = laterTurn.handover else { return false }
                    if handover.reason == "worktree_changed" {
                        return true
                    }
                    guard handover.kind == .sessionRebuilt else { return false }
                    if let laterModel = laterTurn.modelSelection {
                        return laterModel.sameProviderAndInstance(
                            as: effectiveModelSelection,
                            fallbackInstanceID: effectiveProviderInstanceID
                        )
                    }
                    return boundaryMatchesSourceProvider
                }
                if hasObsoletingRebuildAfterCut {
                    return nil
                }

                // Never fork directly from an inherited parent session ID when cutting inside a forked thread's inherited prefix.
                if source.forkedFromThreadID != nil {
                    let inheritedBoundaryIndex: Int? = {
                        if let forkTurnID = source.forkedFromTurnID {
                            return source.turns.firstIndex(where: { $0.id == forkTurnID })
                        }
                        return nil
                    }()
                    if let inheritedBoundaryIndex, cutIndex <= inheritedBoundaryIndex {
                        return nil
                    }
                }

                // If boundary shares provider/instance with the thread's current session, reject stale earlier turn session IDs
                // (e.g. native rollback or native fork replaced `source.providerSessionID` after `cutIndex`).
                if boundaryMatchesSourceProvider,
                   let currentSourceSID = TurnHandoverInfo.normalizedNonEmpty(source.providerSessionID)
                       ?? TurnHandoverInfo.normalizedNonEmpty(source.pendingForkSourceSessionID),
                   let direct = TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.providerSessionID),
                   direct != currentSourceSID {
                    return nil
                }
            }
            if let direct = TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.providerSessionID) {
                return direct
            }
            if let boundaryModel = boundaryTurn?.modelSelection {
                if boundaryModel.sameProviderAndInstance(
                    as: source.modelSelection,
                    fallbackInstanceID: source.providerInstanceID
                ),
                   source.pendingSessionRebuildReason == nil,
                   let sid = TurnHandoverInfo.normalizedNonEmpty(source.providerSessionID)
                    ?? TurnHandoverInfo.normalizedNonEmpty(source.pendingForkSourceSessionID) {
                    return sid
                }
                for turn in sanitizedTurns.reversed() {
                    if let tm = turn.modelSelection,
                       !tm.sameProviderAndInstance(
                           as: effectiveModelSelection,
                           fallbackInstanceID: effectiveProviderInstanceID
                       ) {
                        break
                    }
                    if let sid = TurnHandoverInfo.normalizedNonEmpty(turn.providerSessionID) {
                        return sid
                    }
                    if let handover = turn.handover, handover.kind != .modelSwitch {
                        break
                    }
                }
                return nil
            }
            guard source.pendingSessionRebuildReason == nil else {
                return nil
            }
            return TurnHandoverInfo.normalizedNonEmpty(source.providerSessionID)
                ?? TurnHandoverInfo.normalizedNonEmpty(source.pendingForkSourceSessionID)
        }()

        let hasActiveTurn = isRunActive(forThreadID: sourceThreadID)
            || source.isRunning
            || source.turns.contains(where: { $0.status.isActive })

        let sourceHasPendingBoundedCursor: Bool = {
            if !isForkingFromEarlierTurn && boundaryMatchesSourceProvider {
                return TurnHandoverInfo.normalizedNonEmpty(source.pendingForkSourceSessionID) != nil
                    || TurnHandoverInfo.normalizedNonEmpty(source.pendingNativeRollbackAssistantMessageID) != nil
            }
            if let stashed = matchingStashed {
                return TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID) != nil
                    || TurnHandoverInfo.normalizedNonEmpty(stashed.pendingNativeRollbackAssistantMessageID) != nil
            }
            return false
        }()
        let effectiveNeedsBoundary = isForkingFromEarlierTurn || sourceHasPendingBoundedCursor

        let laterTurnsOnSourceSession: [AgentTurnRecord] = {
            guard isForkingFromEarlierTurn,
                  let cutIndex,
                  let sourceSID = resolvedSourceSessionID else {
                return []
            }
            var collected: [AgentTurnRecord] = []
            for turn in source.turns[(cutIndex + 1)...] {
                if let tm = turn.modelSelection,
                   !tm.sameProviderAndInstance(
                       as: effectiveModelSelection,
                       fallbackInstanceID: effectiveProviderInstanceID
                   ) {
                    break
                }
                if let turnSID = TurnHandoverInfo.normalizedNonEmpty(turn.providerSessionID) {
                    if turnSID != sourceSID {
                        break
                    }
                    collected.append(turn)
                } else if let handover = turn.handover, handover.kind != .modelSwitch {
                    break
                } else {
                    collected.append(turn)
                }
            }
            return collected
        }()

        let resolvedNewWorktree = TurnHandoverInfo.normalizedNonEmpty(newWorktreePath)
        let targetWorktreePath = resolvedNewWorktree ?? source.worktreePath
        let sourceEffectiveWorkspacePath = Self.normalizedEffectiveWorkspacePath(
            worktreePath: source.worktreePath,
            repoRootPath: source.repoRootPath
        )
        let targetEffectiveWorkspacePath = Self.normalizedEffectiveWorkspacePath(
            worktreePath: targetWorktreePath,
            repoRootPath: source.repoRootPath
        )
        let didWorkspacePathChange = Self.didEffectivePathChange(
            from: sourceEffectiveWorkspacePath,
            to: targetEffectiveWorkspacePath
        )

        let forkedThreadID = UUID()
        var forkedSessionID: String?
        var activeForkedSession: (any T3ProviderSession)?
        var pendingForkSourceSessionID: String?
        var pendingForkResumeAtMessageID: String?
        var usedNativeFork = false

        if !sanitizedTurns.isEmpty,
           !isBoundaryTurnActive,
           !didWorkspacePathChange,
           let sourceSessionID = resolvedSourceSessionID,
           let driver = await driverLookup(effectiveModelSelection.provider),
           driver.nativeCapabilities.supportsNativeFork {
            let caps = driver.nativeCapabilities
            let boundaryTurnID = TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.providerTurnID)
            let boundaryAssistantID: String? = {
                if sourceHasPendingBoundedCursor {
                    return TurnHandoverInfo.normalizedNonEmpty(source.pendingForkResumeAtMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(source.pendingNativeRollbackAssistantMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(matchingStashed?.pendingForkResumeAtMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(matchingStashed?.pendingNativeRollbackAssistantMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.providerAssistantMessageID)
                }
                if let direct = TurnHandoverInfo.normalizedNonEmpty(boundaryTurn?.providerAssistantMessageID) {
                    return direct
                }
                if !isForkingFromEarlierTurn && boundaryMatchesSourceProvider {
                    return TurnHandoverInfo.normalizedNonEmpty(source.pendingNativeRollbackAssistantMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(source.pendingForkResumeAtMessageID)
                }
                if let stashed = matchingStashed {
                    return TurnHandoverInfo.normalizedNonEmpty(stashed.pendingNativeRollbackAssistantMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkResumeAtMessageID)
                }
                return nil
            }()
            let passesTurnBoundaryGate: Bool = {
                guard effectiveNeedsBoundary else { return true }
                guard caps.supportsNativeForkFromTurn else { return false }
                if sourceHasPendingBoundedCursor {
                    return boundaryAssistantID != nil || boundaryTurnID != nil
                }
                return true
            }()
            let passesBusyGate = !hasActiveTurn
                || (caps.supportsForkWhileRunning && (!effectiveNeedsBoundary || caps.supportsNativeForkFromTurn))

            if passesTurnBoundaryGate && passesBusyGate {
                let nextUserMessageID: String? = {
                    guard isForkingFromEarlierTurn else { return nil }
                    return TurnHandoverInfo.normalizedNonEmpty(laterTurnsOnSourceSession.first?.providerTurnID)
                }()
                let baseConfig = await configLookup(effectiveModelSelection.provider, effectiveProviderInstanceID)
                let config = await enrichConfigWithCLIEnvironment(baseConfig, threadID: forkedThreadID, projectID: source.projectID)
                let cwd: URL = {
                    if let targetEffectiveWorkspacePath {
                        return URL(fileURLWithPath: targetEffectiveWorkspacePath, isDirectory: true)
                    }
                    return (try? resolveWorkingDirectory(for: source))
                        ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                }()
                if let outcome = try? await driver.forkThreadSession(
                    config: config,
                    cwd: cwd,
                    sourceSessionID: sourceSessionID,
                    boundaryTurnID: boundaryTurnID,
                    boundaryAssistantMessageID: boundaryAssistantID,
                    nextUserMessageID: nextUserMessageID,
                    isForkingFromEarlierTurn: effectiveNeedsBoundary,
                    turnsAfterBoundaryCount: laterTurnsOnSourceSession.count,
                    isSourceRunning: hasActiveTurn,
                    runtimeMode: source.runtimeMode,
                    modelSelection: effectiveModelSelection
                ) {
                    switch outcome {
                    case .session(let forkedSession):
                        let sid = forkedSession.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !sid.isEmpty && sid != sourceSessionID {
                            forkedSessionID = sid
                            activeForkedSession = forkedSession
                            usedNativeFork = true
                        } else {
                            await forkedSession.close()
                        }
                    case .deferredResumeFork(let deferredSourceSID, let resumeAtMsgID):
                        let cleanSID = deferredSourceSID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanSID.isEmpty {
                            pendingForkSourceSessionID = cleanSID
                            pendingForkResumeAtMessageID = TurnHandoverInfo.normalizedNonEmpty(resumeAtMsgID)
                            usedNativeFork = true
                        }
                    case .unsupported:
                        break
                    }
                }
            }
        }

        guard await threadStore.thread(id: sourceThreadID) != nil else {
            await activeForkedSession?.close()
            throw OrchestrationError.threadNotFound(sourceThreadID)
        }

        let forked = AgentThreadRecord(
            id: forkedThreadID,
            title: "\(source.title) (Fork)",
            origin: .chat,
            projectID: source.projectID,
            repoRootPath: source.repoRootPath,
            worktreePath: targetWorktreePath,
            branch: didWorkspacePathChange ? nil : source.branch,
            providerSessionID: forkedSessionID,
            providerInstanceID: effectiveProviderInstanceID,
            modelSelection: effectiveModelSelection,
            runtimeMode: source.runtimeMode,
            interactionMode: source.interactionMode,
            cliControlMode: source.cliControlMode,
            turns: sanitizedTurns,
            queuedMessages: [],
            isPinned: false,
            isArchived: false,
            hasUnread: false,
            isRunning: false,
            latestTurnStatus: sanitizedTurns.last?.status,
            createdAt: now,
            updatedAt: now,
            personaID: source.personaID,
            pendingSessionRebuildReason: (sanitizedTurns.isEmpty || usedNativeFork) ? nil : "fork",
            forkedFromThreadID: source.id,
            forkedFromTurnID: boundaryTurn?.id,
            usedNativeFork: sanitizedTurns.isEmpty ? nil : usedNativeFork,
            pendingForkSourceSessionID: pendingForkSourceSessionID,
            pendingForkResumeAtMessageID: pendingForkResumeAtMessageID
        )
        do {
            try await threadStore.save(forked)
        } catch {
            await activeForkedSession?.close()
            throw error
        }
        if let activeForkedSession {
            activeSessions[forked.id] = activeForkedSession
        }
        broadcast(.threadCreated(forked))
        return forked
    }

    private struct ProviderSessionCleanupGroup: Sendable {
        var provider: T3ProviderKind
        var instanceID: String?
        var primarySessionID: String
        var childSessionIDs: [String]
    }

    /// Returns a standardized URL only when `rawPath` is a DiffCode-managed temporary scratch workspace
    /// (`dif-scratch-*` directly inside the system temporary directory). Never matches user repositories or git worktrees.
    static func managedScratchWorkspaceURL(for rawPath: String?) -> URL? {
        guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let candidate = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let name = candidate.lastPathComponent
        guard name.hasPrefix("dif-scratch-"), name.count > "dif-scratch-".count else {
            return nil
        }
        let parentPath = candidate.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        let allowedParents: Set<String> = [
            URL(fileURLWithPath: "/tmp", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path,
            URL(fileURLWithPath: "/private/tmp", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path,
            FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path,
        ]
        guard allowedParents.contains(parentPath) else {
            return nil
        }
        return candidate
    }

    private func handleSettleThreadUnlocked(threadID: UUID) async throws -> AgentThreadRecord {
        guard await threadStore.thread(id: threadID) != nil else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        if isRunActive(forThreadID: threadID) {
            _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
        }
        if let existing = activeSessions.removeValue(forKey: threadID) {
            await existing.close()
        }
        let now = Date()
        let updated = try await updateThread(id: threadID) { record in
            _ = record.settleActiveState(markSettled: true, at: now)
            for idx in record.turns.indices where record.turns[idx].checkpointID != nil {
                record.turns[idx].checkpointID = nil
            }
            record.updatedAt = now
        }
        let settledChildren = await cascadeSettleDescendantSubagents(of: threadID, at: now)
        let allRecords = [updated] + settledChildren
        _ = await cleanupIntermediateFiles(forSettledRecords: allRecords)
        await threadStore.markIntermediateFilesCleaned(
            ids: Set(allRecords.map(\.id)),
            providerConversationArchived: true
        )
        return updated
    }

    /// Compacts historical settled thread payloads into compressed `.json.zlib` files, builds `search-index.zlib`,
    /// cleans up intermediate temporary files, and archives managed Antigravity settled conversation databases.
    /// Already-processed settled threads are flagged in `index.json` so subsequent launches skip them with zero full decodes.
    @discardableResult
    func cleanupIntermediateFilesForAllSettledThreads() async -> Int {
        let compactStats = await threadStore.compactPendingSettledThreads()
        let entries = await threadStore.indexEntries(includeArchived: true)
        let pendingEntries = entries.filter {
            $0.isSettled && ($0.intermediateFilesCleaned != true || $0.providerConversationArchived != true)
        }
        guard !pendingEntries.isEmpty else { return compactStats.compressedCount }

        var settledRecords: [AgentThreadRecord] = []
        settledRecords.reserveCapacity(pendingEntries.count)
        for entry in pendingEntries {
            guard let record = await threadStore.thread(id: entry.id), record.isSettled else {
                continue
            }
            if record.turns.contains(where: { $0.checkpointID != nil }) {
                if let cleaned = try? await updateThread(id: record.id, mutate: { item in
                    for idx in item.turns.indices where item.turns[idx].checkpointID != nil {
                        item.turns[idx].checkpointID = nil
                    }
                }) {
                    settledRecords.append(cleaned)
                    continue
                }
            }
            settledRecords.append(record)
        }
        guard !settledRecords.isEmpty else { return compactStats.compressedCount }
        let cleanedCount = await cleanupIntermediateFiles(forSettledRecords: settledRecords)
        await threadStore.markIntermediateFilesCleaned(
            ids: Set(settledRecords.map(\.id)),
            providerConversationArchived: true
        )
        return compactStats.compressedCount + cleanedCount
    }

    /// Returns lightweight persisted thread index entries without decoding full conversation payloads.
    func threadIndexEntries(includeArchived: Bool = true) async -> [ThreadIndexEntry] {
        await threadStore.indexEntries(includeArchived: includeArchived)
    }

    /// Returns lightweight persisted thread index entries directly from `index.json` without decoding `<uuid>.json` files.
    func listIndexEntries(includeArchived: Bool = false) async -> [ThreadIndexEntry] {
        await threadStore.listIndexEntries(includeArchived: includeArchived)
    }

    /// Returns the full-text search snapshot (`index entries` + lazily loaded compressed `search-index.zlib` documents).
    func threadSearchSnapshot(
        includeChildThreads: Bool = false
    ) async -> (entries: [ThreadIndexEntry], documentsByID: [UUID: ThreadSearchDocument]) {
        await threadStore.searchSnapshot(includeChildThreads: includeChildThreads)
    }

    /// Runs expired checkpoint pruning and orphan blob GC on demand, excluding threads with active runs
    /// and clearing dangling `checkpointID` references on pruned threads.
    @discardableResult
    func pruneExpiredCheckpointsOnDemand() async -> Int {
        let removedThreadIDs = await checkpointService.pruneExpiredCheckpointsOnDemand(
            excludingThreadIDs: allActiveRunThreadIDs
        )
        for tid in removedThreadIDs {
            await withThreadGate(tid) {
                guard !isRunActive(forThreadID: tid),
                      let record = await threadStore.thread(id: tid),
                      record.turns.contains(where: { $0.checkpointID != nil }) else {
                    return
                }
                _ = try? await updateThread(id: tid) { item in
                    for idx in item.turns.indices where item.turns[idx].checkpointID != nil {
                        item.turns[idx].checkpointID = nil
                    }
                }
            }
        }
        return removedThreadIDs.count
    }

    /// Associates `threadID` with `scheduledTaskID` so scheduled runs can be tracked, retained with a rolling cap,
    /// and optionally cleaned up when the scheduled task is deleted.
    func setScheduledTaskID(_ taskID: UUID, forThreadID threadID: UUID) async {
        _ = try? await updateThread(id: threadID) { record in
            record.scheduledTaskID = taskID
        }
    }

    /// Retains at most `keepingNewest` unpinned, non-running threads created by `taskID`, deleting older ones
    /// cleanly (including their checkpoints, scratch dirs, and provider sessions).
    @discardableResult
    func pruneScheduledTaskThreads(
        taskID: UUID,
        keepingNewest: Int = 30,
        excludingThreadID: UUID? = nil
    ) async -> Int {
        let cap = max(1, keepingNewest)
        let entries = await threadStore.indexEntries(includeArchived: true)
        let eligible = entries
            .filter { entry in
                entry.scheduledTaskID == taskID
                    && entry.origin == .scheduledTask
                    && !entry.isPinned
                    && !entry.isRunning
                    && entry.id != excludingThreadID
            }
            .sorted { $0.updatedAt > $1.updatedAt }
        let reserve = excludingThreadID == nil ? cap : max(0, cap - 1)
        guard eligible.count > reserve else { return 0 }
        var removed = 0
        for stale in eligible.dropFirst(reserve) {
            let deleted = await withThreadGate(stale.id) { () -> Bool in
                guard !isRunActive(forThreadID: stale.id),
                      let fresh = await threadStore.thread(id: stale.id),
                      !fresh.isRunning,
                      !fresh.isPinned,
                      fresh.scheduledTaskID == taskID,
                      fresh.origin == .scheduledTask else {
                    return false
                }
                return (try? await handleDeleteThreadUnlocked(threadID: stale.id)) != nil
            }
            if deleted {
                removed += 1
            }
        }
        return removed
    }

    /// Deletes a single discarded scratch directory (`/tmp/dif-scratch-*`) only when no persisted thread
    /// and no active draft still references it.
    @discardableResult
    func cleanupDiscardedScratchWorkspaceIfUnused(
        path: String,
        activeDraftPaths: Set<String>
    ) async -> Bool {
        guard let url = Self.managedScratchWorkspaceURL(for: path) else { return false }
        let normalizedActiveDrafts = Set(activeDraftPaths.compactMap { Self.managedScratchWorkspaceURL(for: $0)?.path })
        guard !normalizedActiveDrafts.contains(url.path) else { return false }
        let entries = await threadStore.indexEntries(includeArchived: true)
        for entry in entries {
            for raw in [entry.worktreePath, entry.repoRootPath] {
                if let used = Self.managedScratchWorkspaceURL(for: raw), used.path == url.path {
                    return false
                }
            }
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }
        return (try? fm.removeItem(at: url)) != nil
    }

    /// Scans `/tmp/dif-scratch-*` and removes orphaned directories older than `minAgeSeconds` that are
    /// referenced by neither any persisted thread nor any active draft.
    @discardableResult
    func cleanupUnreferencedScratchWorkspaces(
        activeDraftPaths: Set<String>,
        minAgeSeconds: TimeInterval = 3600,
        scratchParentDirectory: URL? = nil
    ) async -> Int {
        var referenced = Set<String>()
        for raw in activeDraftPaths {
            let url = URL(fileURLWithPath: raw, isDirectory: true)
            referenced.insert(url.standardizedFileURL.path)
            referenced.insert(url.standardizedFileURL.resolvingSymlinksInPath().path)
        }
        let entries = await threadStore.indexEntries(includeArchived: true)
        for entry in entries {
            for raw in [entry.worktreePath, entry.repoRootPath] {
                if let raw, !raw.isEmpty {
                    let url = URL(fileURLWithPath: raw, isDirectory: true)
                    referenced.insert(url.standardizedFileURL.path)
                    referenced.insert(url.standardizedFileURL.resolvingSymlinksInPath().path)
                }
            }
        }
        let parent = scratchParentDirectory ?? URL(fileURLWithPath: "/tmp", isDirectory: true)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        let cutoff = Date().addingTimeInterval(-max(0, minAgeSeconds))
        var removed = 0
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix("dif-scratch-"), name.count > "dif-scratch-".count else { continue }
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey])
            guard values?.isDirectory == true else { continue }
            let resolvedPath = item.standardizedFileURL.resolvingSymlinksInPath().path
            if referenced.contains(resolvedPath) || referenced.contains(item.standardizedFileURL.path) {
                continue
            }
            guard let latest = [values?.contentModificationDate, values?.creationDate].compactMap({ $0 }).max(),
                  latest < cutoff else {
                continue
            }
            if (try? fm.removeItem(at: item)) != nil {
                removed += 1
            }
        }
        return removed
    }

    @discardableResult
    private func cleanupIntermediateFiles(forSettledRecords records: [AgentThreadRecord]) async -> Int {
        guard !records.isEmpty else { return 0 }
        let threadIDs = Set(records.map(\.id))
        var cleanedCount = 0

        for record in records {
            if let existing = activeSessions.removeValue(forKey: record.id) {
                await existing.close()
                cleanedCount += 1
            }
            if await closeSuspendedSession(for: record.id) {
                cleanedCount += 1
            }
            if await checkpointService.deleteCheckpoints(forThreadID: record.id) {
                cleanedCount += 1
            }
        }

        let scratchCandidates = collectScratchWorkspaceURLs(from: records)
        cleanedCount += await removeUnsharedScratchWorkspaces(
            scratchCandidates,
            excludingThreadIDs: threadIDs,
            onlyKeepNonSettled: true
        )

        // Collect provider session IDs belonging to any non-settled or currently active thread so we never archive
        // an in-use provider conversation database.
        let allIndexEntries = await threadStore.indexEntries(includeArchived: true)
        var protectedSessionIDs = Set<String>()
        for entry in allIndexEntries where !entry.isSettled || isRunActive(forThreadID: entry.id) || activeSessions[entry.id] != nil || suspendedSessions[entry.id] != nil {
            if let sid = entry.providerThreadID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                protectedSessionIDs.insert(sid)
            }
            if let childSID = entry.childSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !childSID.isEmpty {
                protectedSessionIDs.insert(childSID)
            }
        }
        for (_, suspended) in suspendedSessions {
            if let sid = TurnHandoverInfo.normalizedNonEmpty(suspended.providerSessionID) {
                protectedSessionIDs.insert(sid)
            }
        }

        // Isolate provider intermediate cleanup per thread family so unrelated threads never share a
        // single primarySessionID (which would cross-write Antigravity `.dif-descendants.json` manifests).
        let families = Self.groupSettledRecordsByFamily(records)
        for family in families {
            let sessionGroups = Self.collectProviderSessionCleanupGroups(from: family)
            for group in sessionGroups {
                guard let driver = await driverLookup(group.provider) else { continue }
                let config = await configLookup(group.provider, group.instanceID)
                var preExistingBrainDirs: [URL] = []
                if let agyDriver = driver as? AntigravityDriver {
                    let appDataDir = agyDriver.profileDirectory(for: config)
                        .appendingPathComponent("antigravity-acp", isDirectory: true)
                    let rootIDs = [group.primarySessionID] + group.childSessionIDs
                    let allIDs = AntigravityDriver.collectDescendantConversationIDs(in: appDataDir, rootIDs: rootIDs)
                    let brainRoot = appDataDir.appendingPathComponent("brain", isDirectory: true)
                    preExistingBrainDirs = allIDs
                        .map { brainRoot.appendingPathComponent($0, isDirectory: true) }
                        .filter { FileManager.default.fileExists(atPath: $0.path) }
                }
                await driver.cleanupIntermediateFiles(
                    config: config,
                    sessionID: group.primarySessionID,
                    childSessionIDs: group.childSessionIDs
                )
                if !preExistingBrainDirs.isEmpty {
                    cleanedCount += preExistingBrainDirs.filter { !FileManager.default.fileExists(atPath: $0.path) }.count
                }
                if let agyDriver = driver as? AntigravityDriver {
                    cleanedCount += await agyDriver.archiveSettledConversations(
                        config: config,
                        sessionID: group.primarySessionID,
                        childSessionIDs: group.childSessionIDs,
                        excludingSessionIDs: protectedSessionIDs
                    )
                }
            }
        }
        return cleanedCount
    }

    private func restoreArchivedProviderConversationsIfNeeded(for record: AgentThreadRecord) async {
        let sessionGroups = Self.collectProviderSessionCleanupGroups(from: [record])
        for group in sessionGroups where group.provider == .agy {
            guard let driver = await driverLookup(.agy) as? AntigravityDriver else { continue }
            let config = await configLookup(.agy, group.instanceID)
            _ = await driver.restoreArchivedConversationsIfNeeded(
                config: config,
                sessionID: group.primarySessionID,
                childSessionIDs: group.childSessionIDs
            )
        }
    }

    private static func groupSettledRecordsByFamily(_ records: [AgentThreadRecord]) -> [[AgentThreadRecord]] {
        let recordsByID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        var orderedRoots: [UUID] = []
        var groupedByRoot: [UUID: [AgentThreadRecord]] = [:]

        func resolveRootID(for record: AgentThreadRecord) -> UUID {
            var current = record
            var visited: Set<UUID> = [current.id]
            while let parentID = current.parentThreadID,
                  let parent = recordsByID[parentID],
                  visited.insert(parentID).inserted {
                current = parent
            }
            return current.id
        }

        for record in records {
            let rootID = resolveRootID(for: record)
            if groupedByRoot[rootID] == nil {
                orderedRoots.append(rootID)
                groupedByRoot[rootID] = []
            }
            if record.id == rootID {
                groupedByRoot[rootID]?.insert(record, at: 0)
            } else {
                groupedByRoot[rootID]?.append(record)
            }
        }
        return orderedRoots.compactMap { groupedByRoot[$0] }
    }

    private func collectScratchWorkspaceURLs(from records: [AgentThreadRecord]) -> [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for record in records {
            for rawPath in [record.worktreePath, record.repoRootPath] {
                if let url = Self.managedScratchWorkspaceURL(for: rawPath),
                   seen.insert(url.path).inserted {
                    urls.append(url)
                }
            }
        }
        return urls
    }

    @discardableResult
    private func removeUnsharedScratchWorkspaces(
        _ candidates: [URL],
        excludingThreadIDs: Set<UUID>,
        onlyKeepNonSettled: Bool
    ) async -> Int {
        guard !candidates.isEmpty else { return 0 }
        let entries = await threadStore.indexEntries(includeArchived: true)
        var referencedPaths = Set<String>()
        for entry in entries where !excludingThreadIDs.contains(entry.id) {
            if onlyKeepNonSettled && entry.isSettled {
                continue
            }
            for rawPath in [entry.worktreePath, entry.repoRootPath] {
                if let url = Self.managedScratchWorkspaceURL(for: rawPath) {
                    referencedPaths.insert(url.path)
                }
            }
        }
        var removed = 0
        let fm = FileManager.default
        for url in candidates where !referencedPaths.contains(url.path) {
            if fm.fileExists(atPath: url.path) {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    private static func collectProviderSessionCleanupGroups(from records: [AgentThreadRecord]) -> [ProviderSessionCleanupGroup] {
        struct Key: Hashable {
            let provider: T3ProviderKind
            let instanceID: String?
        }
        var orderedKeys: [Key] = []
        var idsByKey: [Key: [String]] = [:]
        var seenByKey: [Key: Set<String>] = [:]
        var rawInstanceByKey: [Key: String?] = [:]

        func appendSessionID(_ raw: String?, provider: T3ProviderKind, instanceID: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return
            }
            let effective = ProviderRegistry.effectiveInstanceID(instanceID, for: provider)
            let key = Key(provider: provider, instanceID: effective)
            if idsByKey[key] == nil {
                orderedKeys.append(key)
                idsByKey[key] = []
                seenByKey[key] = []
                rawInstanceByKey[key] = effective
            }
            if seenByKey[key]?.insert(trimmed).inserted == true {
                idsByKey[key]?.append(trimmed)
            }
        }

        for record in records {
            let defaultProvider = record.modelSelection.provider
            let defaultInstanceID = record.providerInstanceID ?? record.modelSelection.instanceID
            appendSessionID(record.providerSessionID, provider: defaultProvider, instanceID: defaultInstanceID)
            let turnsStartIdx: Int = {
                guard record.forkedFromThreadID != nil else { return 0 }
                if let boundaryID = record.forkedFromTurnID,
                   let idx = record.turns.firstIndex(where: { $0.id == boundaryID }) {
                    return idx + 1
                }
                return 0
            }()
            for turn in record.turns[turnsStartIdx...] {
                let turnProvider = turn.modelSelection?.provider ?? defaultProvider
                let turnInstanceID = turn.modelSelection?.instanceID ?? defaultInstanceID
                appendSessionID(turn.providerSessionID, provider: turnProvider, instanceID: turnInstanceID)
                for item in turn.items {
                    if case let .subagent(_, _, _, _, _, _, _, _, _, _, childSessionID, _, _) = item.kind {
                        appendSessionID(childSessionID, provider: turnProvider, instanceID: turnInstanceID)
                    }
                }
            }
            if let board = record.swarmBoardState {
                for member in board.members {
                    appendSessionID(member.conversationID, provider: defaultProvider, instanceID: defaultInstanceID)
                }
            }
        }

        return orderedKeys.compactMap { key -> ProviderSessionCleanupGroup? in
            guard let ids = idsByKey[key], let first = ids.first else { return nil }
            return ProviderSessionCleanupGroup(
                provider: key.provider,
                instanceID: rawInstanceByKey[key] ?? nil,
                primarySessionID: first,
                childSessionIDs: Array(ids.dropFirst())
            )
        }
    }

    private func handleDeleteThreadUnlocked(threadID: UUID) async throws {
        let rootRecord = await threadStore.thread(id: threadID)
        let childIDs = await descendantChildThreadIDs(of: threadID, includeSideChats: true)
        var recordsToClean: [AgentThreadRecord] = []
        if let rootRecord {
            recordsToClean.append(rootRecord)
        }
        for childID in childIDs {
            if let childRecord = await threadStore.thread(id: childID) {
                recordsToClean.append(childRecord)
            }
        }

        let allThreadIDs = [threadID] + childIDs
        let allThreadIDSet = Set(allThreadIDs)

        // Stop active runs and close sessions for the root thread and all descendant child threads.
        for id in allThreadIDs {
            if activeRuns[id] != nil || activeExternalRuns[id] != nil {
                _ = try? await handleStopThreadUnlocked(threadID: id)
            } else if let session = activeSessions.removeValue(forKey: id) {
                await session.close()
            }
            _ = await closeSuspendedSession(for: id)
            cancelPendingRequests(for: id, decision: .cancel)
            pruneResolvedRequests(for: id)
            pruneSubagentChildCache(forThreadID: id)
        }

        // Delete DiffCode records and checkpoints for descendants first, then root.
        for childID in childIDs {
            try? await threadStore.delete(id: childID)
            await checkpointService.deleteCheckpoints(forThreadID: childID)
            broadcast(.threadDeleted(threadID: childID))
        }
        try await threadStore.delete(id: threadID)
        await checkpointService.deleteCheckpoints(forThreadID: threadID)
        broadcast(.threadDeleted(threadID: threadID))

        // Clear dangling `spawnedByThreadID` and `reviewMetadata.sourceThreadID` references on any remaining
        // child sessions whose creator/source thread was deleted, promoting them cleanly to standalone top-level threads.
        let remainingThreads = await threadStore.listThreads(includeArchived: true)
        for child in remainingThreads {
            let clearsSpawner = child.spawnedByThreadID.map { allThreadIDSet.contains($0) } == true
            let clearsReviewSource = child.reviewSourceThreadID.map { allThreadIDSet.contains($0) } == true
            if clearsSpawner || clearsReviewSource {
                _ = try? await updateThread(id: child.id) { record in
                    if clearsSpawner {
                        record.spawnedByThreadID = nil
                    }
                    if clearsReviewSource {
                        record.reviewMetadata?.sourceThreadID = nil
                    }
                    record.updatedAt = Date()
                }
            }
        }

        // Delete unshared scratch temporary directories owned by the deleted threads.
        let scratchCandidates = collectScratchWorkspaceURLs(from: recordsToClean)
        await removeUnsharedScratchWorkspaces(scratchCandidates, excludingThreadIDs: allThreadIDSet, onlyKeepNonSettled: false)

        // A review report belongs to its review conversation: delete the saved `.md` along with it
        // (only files inside DiffCode's managed reports folder are touched).
        let reportPaths = recordsToClean.compactMap { $0.reviewMetadata?.reportFilePath }
        if !reportPaths.isEmpty {
            AICodeReviewer.deleteManagedReports(atPaths: reportPaths)
        }

        // Permanently delete agent-side sessions (e.g. Antigravity, Codex, Claude, OpenCode) for both settled and active threads,
        // while protecting any session IDs still referenced by remaining threads (such as a parent thread of a deleted fork
        // or a remaining forked child holding a pending/stashed deferred fork source session).
        var protectedSessionIDs = Set<String>()
        var remainingForkIDsToInspect = Set<UUID>()
        for entry in await threadStore.indexEntries(includeArchived: true) where !allThreadIDSet.contains(entry.id) {
            if let sid = TurnHandoverInfo.normalizedNonEmpty(entry.providerThreadID) {
                protectedSessionIDs.insert(sid)
            }
            if let childSID = TurnHandoverInfo.normalizedNonEmpty(entry.childSessionID) {
                protectedSessionIDs.insert(childSID)
            }
            if let pendingForkSID = TurnHandoverInfo.normalizedNonEmpty(entry.pendingForkSourceSessionID) {
                protectedSessionIDs.insert(pendingForkSID)
            }
            if let forkedFromID = entry.forkedFromThreadID {
                let isDirectChildOfDeleted = allThreadIDSet.contains(forkedFromID)
                let mayCarryStashedForkSession = entry.pendingForkSourceSessionID != nil
                    || entry.providerThreadID == nil
                    || entry.providerThreadID?.hasPrefix("pth-") == true
                if isDirectChildOfDeleted || mayCarryStashedForkSession {
                    remainingForkIDsToInspect.insert(entry.id)
                }
            }
        }
        for childID in remainingForkIDsToInspect {
            guard let child = await threadStore.thread(id: childID) else { continue }
            if let sid = TurnHandoverInfo.normalizedNonEmpty(child.providerSessionID) {
                protectedSessionIDs.insert(sid)
            }
            if let pendingSID = TurnHandoverInfo.normalizedNonEmpty(child.pendingForkSourceSessionID) {
                protectedSessionIDs.insert(pendingSID)
            }
            if let stashed = child.stashedProviderSession {
                if let stashedSID = TurnHandoverInfo.normalizedNonEmpty(stashed.providerSessionID) {
                    protectedSessionIDs.insert(stashedSID)
                }
                if let stashedPendingSID = TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID) {
                    protectedSessionIDs.insert(stashedPendingSID)
                }
            }
        }
        var checkedParentIDs = Set<UUID>()
        for record in recordsToClean {
            if let parentID = record.forkedFromThreadID,
               !allThreadIDSet.contains(parentID),
               checkedParentIDs.insert(parentID).inserted,
               let parent = await threadStore.thread(id: parentID) {
                if let sid = TurnHandoverInfo.normalizedNonEmpty(parent.providerSessionID) {
                    protectedSessionIDs.insert(sid)
                }
                if let pendingSID = TurnHandoverInfo.normalizedNonEmpty(parent.pendingForkSourceSessionID) {
                    protectedSessionIDs.insert(pendingSID)
                }
                if let stashed = parent.stashedProviderSession {
                    if let stashedSID = TurnHandoverInfo.normalizedNonEmpty(stashed.providerSessionID) {
                        protectedSessionIDs.insert(stashedSID)
                    }
                    if let stashedPendingSID = TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID) {
                        protectedSessionIDs.insert(stashedPendingSID)
                    }
                }
                for turn in parent.turns {
                    if let tSID = TurnHandoverInfo.normalizedNonEmpty(turn.providerSessionID) {
                        protectedSessionIDs.insert(tSID)
                    }
                }
            }
        }
        let sessionGroups = Self.collectProviderSessionCleanupGroups(from: recordsToClean)
        for group in sessionGroups {
            let unprotectedIDs = ([group.primarySessionID] + group.childSessionIDs).filter {
                !protectedSessionIDs.contains($0)
            }
            guard let primary = unprotectedIDs.first,
                  let driver = await driverLookup(group.provider) else { continue }
            let config = await configLookup(group.provider, group.instanceID)
            await driver.deleteSession(
                config: config,
                sessionID: primary,
                childSessionIDs: Array(unprotectedIDs.dropFirst())
            )
        }
    }

    private func pruneSubagentChildCache(forThreadID threadID: UUID) {
        var removedChildIDs: Set<UUID> = [threadID]
        subagentChildThreadIDs = subagentChildThreadIDs.filter { key, value in
            let keep = key.parentThreadID != threadID && value != threadID
            if !keep {
                removedChildIDs.insert(value)
            }
            return keep
        }
        for childID in removedChildIDs {
            subagentChildTurnIDs.removeValue(forKey: childID)
        }
    }

    private func pruneOrphanedSubagentChildCache(
        forParentThreadID parentThreadID: UUID,
        remainingTurns: [AgentTurnRecord],
        removedTurnIDs: Set<UUID> = []
    ) {
        var keptSubagentIDs: Set<String> = []
        var keptChildThreadIDs: Set<UUID> = []
        let keptTurnIDs = Set(remainingTurns.map(\.id))
        for turn in remainingTurns {
            for item in turn.items {
                if case .subagent(let subID, _, _, _, _, _, _, _, _, let childTID, _, _, _) = item.kind {
                    keptSubagentIDs.insert(subID)
                    if let childTID {
                        keptChildThreadIDs.insert(childTID)
                    }
                }
            }
        }
        var removedChildIDs: Set<UUID> = []
        subagentChildThreadIDs = subagentChildThreadIDs.filter { key, value in
            guard key.parentThreadID == parentThreadID else { return true }
            if let mappedTurnID = subagentChildTurnIDs[value], !keptTurnIDs.contains(mappedTurnID) {
                removedChildIDs.insert(value)
                return false
            }
            let keep = keptSubagentIDs.contains(key.subagentID) || keptChildThreadIDs.contains(value)
            if !keep {
                removedChildIDs.insert(value)
            }
            return keep
        }
        for childID in removedChildIDs {
            subagentChildTurnIDs.removeValue(forKey: childID)
        }
        if !removedTurnIDs.isEmpty {
            subagentChildTurnIDs = subagentChildTurnIDs.filter { !removedTurnIDs.contains($0.value) }
        }
    }

    @discardableResult
    private func closeSuspendedSession(for threadID: UUID) async -> Bool {
        guard let suspended = suspendedSessions.removeValue(forKey: threadID) else { return false }
        await suspended.session.close()
        return true
    }

    private func restoreSuspendedSessionIfMatching(
        threadID: UUID,
        provider: T3ProviderKind,
        instanceID: String?,
        modelSelection: ModelSelection
    ) async -> (restoredLiveSession: Bool, suspendedSessionID: String?) {
        guard let suspended = suspendedSessions[threadID],
              suspended.provider == provider,
              suspended.instanceID == instanceID else {
            return (false, nil)
        }
        suspendedSessions.removeValue(forKey: threadID)
        if await suspended.session.isAlive {
            if let previousActive = activeSessions.removeValue(forKey: threadID) {
                await previousActive.close()
            }
            activeSessions[threadID] = suspended.session
            try? await suspended.session.updateModelSelection(modelSelection)
            return (true, suspended.providerSessionID)
        } else {
            await suspended.session.close()
            return (false, suspended.providerSessionID)
        }
    }

    private func resolveAndApplySuspendedSessionTransition(
        threadID: UUID,
        record: AgentThreadRecord,
        targetSelection: ModelSelection,
        targetInstanceID: String?
    ) async -> AgentThreadRecord.RestorableProviderSessionResolution {
        let suspendedCandidate = suspendedSessions[threadID].flatMap { suspended -> SuspendedSession? in
            (suspended.provider == targetSelection.provider && suspended.instanceID == targetInstanceID) ? suspended : nil
        }
        let preflight = record.resolveRestorableProviderSession(
            for: targetSelection,
            suspendedSessionID: suspendedCandidate?.providerSessionID,
            hasRestoredLiveSession: suspendedCandidate != nil
        )
        guard preflight.canRestore else {
            return preflight
        }
        let restored = await restoreSuspendedSessionIfMatching(
            threadID: threadID,
            provider: targetSelection.provider,
            instanceID: targetInstanceID,
            modelSelection: targetSelection
        )
        let resolution = record.resolveRestorableProviderSession(
            for: targetSelection,
            suspendedSessionID: restored.suspendedSessionID,
            hasRestoredLiveSession: restored.restoredLiveSession
        )
        if !resolution.canRestore, restored.restoredLiveSession,
           let unwanted = activeSessions.removeValue(forKey: threadID) {
            await unwanted.close()
        }
        return resolution
    }

    private static func applyProviderSwitchMutation(
        to record: inout AgentThreadRecord,
        target: ModelSelection,
        resolution: AgentThreadRecord.RestorableProviderSessionResolution
    ) {
        if resolution.canRestore {
            record.providerSessionID = resolution.providerSessionID
            record.pendingNativeRollbackAssistantMessageID = resolution.pendingNativeRollbackAssistantMessageID
            record.pendingForkSourceSessionID = resolution.pendingForkSourceSessionID
            record.pendingForkResumeAtMessageID = resolution.pendingForkResumeAtMessageID
            if record.pendingSessionRebuildReason == TurnHandoverInfo.providerSwitchReason {
                record.pendingSessionRebuildReason = nil
            }
            record.stashedProviderSession = nil
        } else {
            if !record.turns.isEmpty,
               record.pendingSessionRebuildReason == nil,
               record.stashedProviderSession == nil {
                let currentInstanceID = ProviderRegistry.effectiveInstanceID(
                    record.providerInstanceID ?? record.modelSelection.instanceID,
                    for: record.modelSelection.provider
                )
                record.stashedProviderSession = AgentThreadRecord.StashedProviderSession(
                    provider: record.modelSelection.provider,
                    instanceID: currentInstanceID,
                    providerSessionID: TurnHandoverInfo.normalizedNonEmpty(record.providerSessionID),
                    pendingNativeRollbackAssistantMessageID: TurnHandoverInfo.normalizedNonEmpty(record.pendingNativeRollbackAssistantMessageID),
                    pendingForkSourceSessionID: TurnHandoverInfo.normalizedNonEmpty(record.pendingForkSourceSessionID),
                    pendingForkResumeAtMessageID: TurnHandoverInfo.normalizedNonEmpty(record.pendingForkResumeAtMessageID)
                )
            }
            record.providerSessionID = nil
            record.pendingNativeRollbackAssistantMessageID = nil
            record.pendingForkSourceSessionID = nil
            record.pendingForkResumeAtMessageID = nil
            if !record.turns.isEmpty && record.pendingSessionRebuildReason == nil {
                record.pendingSessionRebuildReason = TurnHandoverInfo.providerSwitchReason
            }
        }
    }

    private func handleSwitchProviderUnlocked(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
        guard let initial = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let previousInstanceID = ProviderRegistry.effectiveInstanceID(
            initial.providerInstanceID ?? initial.modelSelection.instanceID,
            for: initial.modelSelection.provider
        )
        let nextInstanceID = ProviderRegistry.effectiveInstanceID(
            modelSelection.instanceID,
            for: modelSelection.provider
        )
        let providerChanged = !initial.modelSelection.sameProviderAndInstance(
            as: modelSelection,
            fallbackInstanceID: initial.providerInstanceID
        )

        var resolution = AgentThreadRecord.RestorableProviderSessionResolution(
            providerSessionID: nil,
            pendingNativeRollbackAssistantMessageID: nil,
            canRestore: false
        )
        if providerChanged {
            if activeRuns[threadID] != nil {
                _ = try await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
            }
            if let oldSession = activeSessions.removeValue(forKey: threadID) {
                if await oldSession.isAlive {
                    // Park the live session instead of closing it immediately so switching back
                    // before sending a message resumes the original session without handover.
                    _ = await closeSuspendedSession(for: threadID)
                    suspendedSessions[threadID] = SuspendedSession(
                        provider: initial.modelSelection.provider,
                        instanceID: previousInstanceID,
                        session: oldSession,
                        providerSessionID: TurnHandoverInfo.normalizedNonEmpty(initial.providerSessionID)
                    )
                } else {
                    await oldSession.close()
                }
            }
            resolution = await resolveAndApplySuspendedSessionTransition(
                threadID: threadID,
                record: initial,
                targetSelection: modelSelection,
                targetInstanceID: nextInstanceID
            )
        } else if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(modelSelection)
        }

        let resolvedTransition = resolution
        let updated = try await updateThread(id: threadID) { record in
            if providerChanged {
                Self.applyProviderSwitchMutation(
                    to: &record,
                    target: modelSelection,
                    resolution: resolvedTransition
                )
            }
            record.modelSelection = modelSelection
            record.providerInstanceID = nextInstanceID
            record.updatedAt = Date()
        }
        if providerChanged, !updated.modelSelection.sameProviderAndInstance(as: modelSelection),
           let mismatched = activeSessions.removeValue(forKey: threadID) {
            await mismatched.close()
        }
        return updated
    }

    private func handleSetModelSelectionUnlocked(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
        guard let existing = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let existingInstanceID = ProviderRegistry.effectiveInstanceID(
            existing.providerInstanceID ?? existing.modelSelection.instanceID,
            for: existing.modelSelection.provider
        )
        let nextInstanceID = ProviderRegistry.effectiveInstanceID(
            modelSelection.instanceID,
            for: modelSelection.provider
        )
        if existing.modelSelection.provider != modelSelection.provider
            || existingInstanceID != nextInstanceID {
            return try await handleSwitchProviderUnlocked(threadID: threadID, modelSelection: modelSelection)
        }
        if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(modelSelection)
        }
        return try await updateThread(id: threadID) { record in
            record.modelSelection = modelSelection
            record.providerInstanceID = nextInstanceID
            record.updatedAt = Date()
        }
    }

    /// Direct dispatch entrypoint supporting caller-assigned `turnID` for zero-latency optimistic UI turns.
    @discardableResult
    func dispatchMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        turnID: UUID? = nil,
        clientMessageID: String? = nil,
        composerContext: JSONValue? = nil,
        modelSelection: ModelSelection? = nil,
        guestSenderName: String? = nil
    ) async throws -> AgentThreadRecord {
        try await handleDispatchMessage(
            threadID: threadID,
            text: text,
            attachments: attachments,
            mode: mode,
            turnID: turnID,
            clientMessageID: clientMessageID,
            composerContext: composerContext,
            modelSelection: modelSelection,
            guestSenderName: guestSenderName
        )
    }

    private struct PreparedTurnModelTransition: Sendable {
        var effectiveSelection: ModelSelection
        var applyModelSelectionUpdate: ModelSelection?
        var applyProviderInstanceID: String?
        var didSwitchProvider: Bool
        var restoreProviderSessionID: String?
        var restoreRollbackAssistantMessageID: String?
        var restoreForkSourceSessionID: String?
        var restoreForkResumeAtMessageID: String?
        var clearProviderSwitchRebuild: Bool
    }

    private func prepareTurnModelTransition(
        threadID: UUID,
        snapshot: AgentThreadRecord,
        requestedSelection: ModelSelection?
    ) async -> PreparedTurnModelTransition {
        guard let requestedSelection,
              snapshot.modelSelection != requestedSelection || Self.switchesProvider(from: snapshot, to: requestedSelection) else {
            return PreparedTurnModelTransition(
                effectiveSelection: snapshot.modelSelection,
                applyModelSelectionUpdate: nil,
                applyProviderInstanceID: nil,
                didSwitchProvider: false,
                restoreProviderSessionID: nil,
                restoreRollbackAssistantMessageID: nil,
                restoreForkSourceSessionID: nil,
                restoreForkResumeAtMessageID: nil,
                clearProviderSwitchRebuild: false
            )
        }

        let nextInstanceID = ProviderRegistry.effectiveInstanceID(
            requestedSelection.instanceID,
            for: requestedSelection.provider
        )
        var didSwitchProvider = false
        var restoreProviderSessionID: String? = nil
        var restoreRollbackAssistantMessageID: String? = nil
        var restoreForkSourceSessionID: String? = nil
        var restoreForkResumeAtMessageID: String? = nil
        var clearProviderSwitchRebuild = false

        if Self.switchesProvider(from: snapshot, to: requestedSelection) {
            let resolution = await resolveAndApplySuspendedSessionTransition(
                threadID: threadID,
                record: snapshot,
                targetSelection: requestedSelection,
                targetInstanceID: nextInstanceID
            )
            if resolution.canRestore {
                restoreProviderSessionID = resolution.providerSessionID
                restoreRollbackAssistantMessageID = resolution.pendingNativeRollbackAssistantMessageID
                restoreForkSourceSessionID = resolution.pendingForkSourceSessionID
                restoreForkResumeAtMessageID = resolution.pendingForkResumeAtMessageID
                clearProviderSwitchRebuild = true
            } else {
                didSwitchProvider = true
                if let oldSession = activeSessions.removeValue(forKey: threadID) {
                    await oldSession.close()
                }
                _ = await closeSuspendedSession(for: threadID)
            }
        } else if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(requestedSelection)
        }

        return PreparedTurnModelTransition(
            effectiveSelection: requestedSelection,
            applyModelSelectionUpdate: requestedSelection,
            applyProviderInstanceID: nextInstanceID,
            didSwitchProvider: didSwitchProvider,
            restoreProviderSessionID: restoreProviderSessionID,
            restoreRollbackAssistantMessageID: restoreRollbackAssistantMessageID,
            restoreForkSourceSessionID: restoreForkSourceSessionID,
            restoreForkResumeAtMessageID: restoreForkResumeAtMessageID,
            clearProviderSwitchRebuild: clearProviderSwitchRebuild
        )
    }

    private static func switchesProvider(from record: AgentThreadRecord, to requested: ModelSelection) -> Bool {
        !record.modelSelection.sameProviderAndInstance(
            as: requested,
            fallbackInstanceID: record.providerInstanceID
        )
    }

    private static func providerOrInstanceDiffers(
        from previous: ModelSelection,
        to next: ModelSelection
    ) -> Bool {
        !previous.sameProviderAndInstance(as: next)
    }

    /// Dispatches a message on behalf of a local CLI/agent caller while enforcing `maxAllowedRuntimeMode`
    /// atomically under the thread gate and persisting the ceiling onto any enqueued message.
    func dispatchAgentMessage(
        threadID: UUID,
        text: String,
        mode: MessageDispatchMode,
        modelSelection: ModelSelection? = nil,
        maxAllowedRuntimeMode: RuntimeMode? = nil
    ) async throws -> AgentThreadRecord {
        try await handleDispatchMessage(
            threadID: threadID,
            text: text,
            attachments: [],
            mode: mode,
            clientMessageID: nil,
            composerContext: nil,
            modelSelection: modelSelection,
            guestSenderName: nil,
            maxAllowedRuntimeMode: maxAllowedRuntimeMode
        )
    }

    private func enqueueQueuedMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        clientMessageID: String?,
        composerContext: JSONValue?,
        modelSelection: ModelSelection?,
        guestSenderName: String? = nil,
        maxAllowedRuntimeMode: RuntimeMode? = nil
    ) async throws -> AgentThreadRecord {
        try await updateThread(id: threadID) { record in
            let queued = QueuedThreadMessage(
                clientMessageID: clientMessageID,
                text: text,
                attachments: attachments,
                composerContext: composerContext,
                interactionMode: record.interactionMode,
                modelSelection: modelSelection ?? record.modelSelection,
                guestSenderName: guestSenderName,
                maxAllowedRuntimeMode: maxAllowedRuntimeMode
            )
            record.queuedMessages.append(queued)
            record.updatedAt = Date()
        }
    }

    enum PromoteQueuedSteerOutcome: Sendable, Equatable {
        case steered(AgentThreadRecord)
        case startedNewTurn(AgentThreadRecord)
        case declined(reason: String)
        case notFound
    }

    /// Resets and tears down active sessions and stuck runs belonging to a provider (and optional instance ID),
    /// e.g. right after re-signing in to Antigravity so stale pre-login processes and wedged turns recover immediately.
    @discardableResult
    func resetProviderSessions(for providerKind: T3ProviderKind, instanceID: String? = nil) async -> Int {
        var candidateThreadIDs = Set<UUID>()
        for (threadID, session) in activeSessions where session.provider == providerKind {
            candidateThreadIDs.insert(threadID)
        }
        for (threadID, suspended) in suspendedSessions where suspended.provider == providerKind {
            candidateThreadIDs.insert(threadID)
        }
        for threadID in activeRuns.keys {
            candidateThreadIDs.insert(threadID)
        }
        let entries = await threadStore.indexEntries(includeArchived: true)
        for entry in entries where entry.isRunning {
            candidateThreadIDs.insert(entry.id)
        }

        let targetInstanceID = instanceID.map { ProviderRegistry.effectiveInstanceID($0, for: providerKind) }
        var resetCount = 0

        for threadID in candidateThreadIDs {
            let record = await threadStore.thread(id: threadID)
            let sessionProvider = activeSessions[threadID]?.provider
            let suspendedSession = suspendedSessions[threadID]
            let threadProvider = record?.modelSelection.provider
            guard sessionProvider == providerKind || suspendedSession?.provider == providerKind || threadProvider == providerKind else {
                continue
            }
            if let targetInstanceID {
                let matchesActiveOrThread: Bool = {
                    guard sessionProvider == providerKind || threadProvider == providerKind, let record else { return false }
                    let recordInstance = ProviderRegistry.effectiveInstanceID(
                        record.providerInstanceID ?? record.modelSelection.instanceID,
                        for: providerKind
                    )
                    return recordInstance == targetInstanceID
                }()
                let matchesSuspended = suspendedSession?.provider == providerKind && suspendedSession?.instanceID == targetInstanceID
                if !matchesActiveOrThread && !matchesSuspended {
                    continue
                }
            }

            let didReset = await withThreadGate(threadID) { () -> Bool in
                var touched = false
                let fresh = await threadStore.thread(id: threadID)
                let freshActiveProvider = activeSessions[threadID]?.provider
                let freshThreadProvider = fresh?.modelSelection.provider
                let freshMatchesActive: Bool = {
                    guard freshActiveProvider == providerKind || freshThreadProvider == providerKind else {
                        return false
                    }
                    guard let targetInstanceID else { return true }
                    guard let fresh else { return freshActiveProvider == providerKind }
                    let freshInstance = ProviderRegistry.effectiveInstanceID(
                        fresh.providerInstanceID ?? fresh.modelSelection.instanceID,
                        for: providerKind
                    )
                    return freshInstance == targetInstanceID
                }()
                let freshMatchesSuspended: Bool = {
                    guard let suspended = suspendedSessions[threadID], suspended.provider == providerKind else {
                        return false
                    }
                    return targetInstanceID == nil || suspended.instanceID == targetInstanceID
                }()
                if freshMatchesSuspended {
                    if await closeSuspendedSession(for: threadID) {
                        touched = true
                    }
                }
                guard freshMatchesActive else {
                    return touched
                }
                let storedRunning = fresh?.isRunning == true
                if activeRuns[threadID] != nil || storedRunning {
                    _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                    touched = true
                }
                if let existing = activeSessions.removeValue(forKey: threadID) {
                    await existing.close()
                    touched = true
                }
                return touched
            }
            if didReset {
                resetCount += 1
            }
        }
        return resetCount
    }

    /// Stops any active runs and closes active provider sessions associated with `instanceID`
    /// (for example before deleting a provider instance profile directory).
    func stopAndCloseSessions(forProviderInstanceID instanceID: String) async {
        let trimmedTarget = instanceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else { return }

        var candidateThreadIDs = allActiveRunThreadIDs
        candidateThreadIDs.formUnion(activeSessions.keys)
        candidateThreadIDs.formUnion(suspendedSessions.keys)
        let entries = await threadStore.indexEntries(includeArchived: true)
        for entry in entries where entry.isRunning {
            candidateThreadIDs.insert(entry.id)
        }

        for tid in candidateThreadIDs {
            guard let record = await threadStore.thread(id: tid) else { continue }
            let provider = activeSessions[tid]?.provider ?? record.modelSelection.provider
            let recordInstance = ProviderRegistry.effectiveInstanceID(
                record.providerInstanceID ?? record.modelSelection.instanceID,
                for: provider
            )
            let targetInstance = ProviderRegistry.effectiveInstanceID(trimmedTarget, for: provider)
            let suspended = suspendedSessions[tid]
            let suspendedTarget = suspended.map { ProviderRegistry.effectiveInstanceID(trimmedTarget, for: $0.provider) }
            let matchesSuspended = suspended.map { $0.instanceID == suspendedTarget || $0.instanceID == trimmedTarget } ?? false
            guard recordInstance == targetInstance || recordInstance == trimmedTarget || matchesSuspended else {
                continue
            }

            await withThreadGate(tid) {
                guard let fresh = await threadStore.thread(id: tid) else {
                    if let existing = activeSessions.removeValue(forKey: tid) {
                        await existing.close()
                    }
                    _ = await closeSuspendedSession(for: tid)
                    return
                }
                let freshProvider = activeSessions[tid]?.provider ?? fresh.modelSelection.provider
                let freshInstance = ProviderRegistry.effectiveInstanceID(
                    fresh.providerInstanceID ?? fresh.modelSelection.instanceID,
                    for: freshProvider
                )
                let freshTarget = ProviderRegistry.effectiveInstanceID(trimmedTarget, for: freshProvider)
                let freshMatchesActive = freshInstance == freshTarget || freshInstance == trimmedTarget
                let freshSuspended = suspendedSessions[tid]
                let freshSuspendedTarget = freshSuspended.map { ProviderRegistry.effectiveInstanceID(trimmedTarget, for: $0.provider) }
                let freshMatchesSuspended = freshSuspended.map { $0.instanceID == freshSuspendedTarget || $0.instanceID == trimmedTarget } ?? false
                if freshMatchesSuspended {
                    _ = await closeSuspendedSession(for: tid)
                }
                guard freshMatchesActive else { return }
                if isRunActive(forThreadID: tid) || fresh.isRunning {
                    _ = try? await handleStopThreadUnlocked(threadID: tid)
                } else if let existing = activeSessions.removeValue(forKey: tid) {
                    await existing.close()
                }
            }
        }
    }

    /// Atomically promotes a queued follow-up message to steer the active turn (or start a fresh turn if idle / session dead).
    /// Unlike removing-then-dispatching, this preserves the queued item in place if the active turn declines steering.
    func promoteQueuedMessageToSteer(
        threadID: UUID,
        messageID: UUID,
        turnID explicitTurnID: UUID = UUID()
    ) async throws -> PromoteQueuedSteerOutcome {
        guard !AppEnvironment.isAppStore else {
            throw OrchestrationError.unsupportedInAppStore
        }

        enum Preparation: Sendable {
            case outcome(PromoteQueuedSteerOutcome)
            case externalSteer(session: any T3ProviderSession, item: QueuedThreadMessage, targetTurnID: UUID?)
        }

        let preparation: Preparation = try await withThreadGate(threadID) {
            guard let initial = await threadStore.thread(id: threadID) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            if activeRuns[threadID] == nil
                && activeSessions[threadID] == nil
                && activeExternalRuns[threadID] == nil
                && Self.needsOrphanedRunRecovery(initial) {
                _ = await recoverOrphanedThreadIfNeeded(id: threadID)
            }
            let current = await threadStore.thread(id: threadID) ?? initial
            guard let item = current.queuedMessages.first(where: { $0.id == messageID }) else {
                return .outcome(.notFound)
            }
            if let cap = item.maxAllowedRuntimeMode, current.runtimeMode.exceeds(cap) {
                _ = try? await updateThread(id: threadID) { record in
                    record.queuedMessages.removeAll { $0.id == messageID }
                }
                return .outcome(.declined(reason: L(
                    "Queued agent message dropped because this session's permission mode now exceeds the sender's ceiling.",
                    "排队中的代理消息已丢弃：当前会话权限已高于发送方权限上限。"
                )))
            }

            let isBusy = activeRuns[threadID] != nil || activeExternalRuns[threadID] != nil || current.isRunning
            if isBusy {
                if let session = activeSessions[threadID] {
                    if await session.isAlive {
                        if let modelSelection = item.modelSelection,
                           !Self.switchesProvider(from: current, to: modelSelection) {
                            _ = try? await handleSetModelSelectionUnlocked(threadID: threadID, modelSelection: modelSelection)
                        }
                        return .externalSteer(
                            session: session,
                            item: item,
                            targetTurnID: activeRuns[threadID]?.turnID
                        )
                    } else {
                        _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                        if let stale = activeSessions.removeValue(forKey: threadID) {
                            await stale.close()
                        }
                    }
                } else {
                    return .outcome(.declined(reason: L(
                        "The current turn is still connecting. The message remains queued.",
                        "当前回合正在建立连接，暂时无法插队，消息已保留在队列中。"
                    )))
                }
            }

            let started = try await startNewTurnFromQueuedItemUnlocked(
                threadID: threadID,
                item: item,
                turnID: explicitTurnID
            )
            return .outcome(.startedNewTurn(started))
        }

        switch preparation {
        case .outcome(let outcome):
            return outcome

        case .externalSteer(let session, let item, let targetTurnID):
            let extracted = AgentPromptContextEnvelope.extract(from: item.text, composerContext: item.composerContext)
            let cleanTrimmed = extracted.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                try await session.steer(extracted.fullPrompt ?? extracted.userMessage, attachments: item.attachments)
                let displayText = cleanTrimmed.isEmpty ? trimmed : cleanTrimmed
                let now = Date()
                let updated = try await withThreadGate(threadID) {
                    let resolvedTurnID = activeRuns[threadID]?.turnID ?? targetTurnID
                    return try await updateThread(id: threadID) { record in
                        record.queuedMessages.removeAll { $0.id == messageID }
                        if let resolvedTurnID,
                           let idx = record.turns.firstIndex(where: { $0.id == resolvedTurnID }) {
                            record.turns[idx].finalizeOpenThinking(durationSeconds: nil)
                            record.turns[idx].items.append(AgentTurnItem(
                                id: explicitTurnID,
                                createdAt: now,
                                kind: .userSteerMessage(
                                    text: displayText,
                                    fullPrompt: extracted.fullPrompt,
                                    attachments: item.attachments,
                                    timestamp: now
                                ),
                                composerContext: item.composerContext
                            ))
                            record.updatedAt = now
                        }
                    }
                }
                return .steered(updated)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let sessionAlive = await session.isAlive
                let deadSession = Self.isDeadSessionSteerError(error) || !sessionAlive
                return try await withThreadGate(threadID) {
                    let stored = await threadStore.thread(id: threadID)
                    guard let stillQueued = stored?.queuedMessages.first(where: { $0.id == messageID }) else {
                        return .notFound
                    }
                    if let stored, let cap = stillQueued.maxAllowedRuntimeMode, stored.runtimeMode.exceeds(cap) {
                        _ = try? await updateThread(id: threadID) { record in
                            record.queuedMessages.removeAll { $0.id == messageID }
                        }
                        return .declined(reason: L(
                            "Queued agent message dropped because this session's permission mode now exceeds the sender's ceiling.",
                            "排队中的代理消息已丢弃：当前会话权限已高于发送方权限上限。"
                        ))
                    }
                    let stillBusy = activeRuns[threadID] != nil || stored?.isRunning == true
                    if stillBusy && deadSession {
                        _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                        if let stale = activeSessions.removeValue(forKey: threadID) {
                            await stale.close()
                        }
                        let started = try await startNewTurnFromQueuedItemUnlocked(
                            threadID: threadID,
                            item: stillQueued,
                            turnID: explicitTurnID
                        )
                        return .startedNewTurn(started)
                    }
                    if !stillBusy {
                        let started = try await startNewTurnFromQueuedItemUnlocked(
                            threadID: threadID,
                            item: stillQueued,
                            turnID: explicitTurnID
                        )
                        return .startedNewTurn(started)
                    }
                    return .declined(reason: error.localizedDescription)
                }
            }
        }
    }

    private func startNewTurnFromQueuedItemUnlocked(
        threadID: UUID,
        item: QueuedThreadMessage,
        turnID: UUID
    ) async throws -> AgentThreadRecord {
        guard let fresh = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let transition = await prepareTurnModelTransition(
            threadID: threadID,
            snapshot: fresh,
            requestedSelection: item.modelSelection
        )
        return try await startTurn(
            on: fresh,
            text: item.text,
            attachments: item.attachments,
            composerContext: item.composerContext,
            interactionMode: item.interactionMode,
            modelSelection: transition.effectiveSelection,
            turnID: turnID,
            clientMessageID: item.clientMessageID,
            consumeQueuedMessageID: item.id,
            applyModelSelectionUpdate: transition.applyModelSelectionUpdate,
            applyProviderInstanceID: transition.applyProviderInstanceID,
            didSwitchProvider: transition.didSwitchProvider,
            restoreProviderSessionID: transition.restoreProviderSessionID,
            restoreRollbackAssistantMessageID: transition.restoreRollbackAssistantMessageID,
            restoreForkSourceSessionID: transition.restoreForkSourceSessionID,
            restoreForkResumeAtMessageID: transition.restoreForkResumeAtMessageID,
            clearProviderSwitchRebuild: transition.clearProviderSwitchRebuild
        )
    }

    private static func isDeadSessionSteerError(_ error: Error) -> Bool {
        guard let driverError = error as? ProviderDriverError else { return false }
        switch driverError {
        case .transportClosed, .authenticationRequired, .sessionNotStarted, .timedOut:
            return true
        case .unavailableInAppStore, .notInstalled, .unsupportedVersion, .configurationInvalid, .protocolError:
            return false
        }
    }

    private enum DispatchSteerPreparation: Sendable {
        case completed(AgentThreadRecord)
        case performExternalSteer(session: any T3ProviderSession, targetTurnID: UUID?)
    }

    private func handleDispatchMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        turnID explicitTurnID: UUID? = nil,
        clientMessageID: String? = nil,
        composerContext: JSONValue? = nil,
        modelSelection: ModelSelection? = nil,
        guestSenderName: String? = nil,
        maxAllowedRuntimeMode: RuntimeMode? = nil
    ) async throws -> AgentThreadRecord {
        guard !AppEnvironment.isAppStore else {
            throw OrchestrationError.unsupportedInAppStore
        }
        let extracted = AgentPromptContextEnvelope.extract(from: text, composerContext: composerContext)
        let cleanTrimmed = extracted.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTrimmed.isEmpty || !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestrationError.emptyMessage
        }

        let preparation: DispatchSteerPreparation = try await withThreadGate(threadID) {
            guard let initial = await threadStore.thread(id: threadID) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            if activeRuns[threadID] == nil
                && activeSessions[threadID] == nil
                && activeExternalRuns[threadID] == nil
                && Self.needsOrphanedRunRecovery(initial) {
                _ = await recoverOrphanedThreadIfNeeded(id: threadID)
            }

            let currentSnapshot = await threadStore.thread(id: threadID) ?? initial
            if let cap = maxAllowedRuntimeMode, currentSnapshot.runtimeMode.exceeds(cap) {
                throw LocalCLIControlError.httpError(
                    status: 403,
                    code: "permission_escalation_forbidden",
                    message: "Cannot dispatch message to session '\(threadID.uuidString)' (runtimeMode '\(currentSnapshot.runtimeMode.rawValue)') above ceiling '\(cap.rawValue)'."
                )
            }
            let isBusy = activeRuns[threadID] != nil || activeExternalRuns[threadID] != nil || currentSnapshot.isRunning

            if isBusy {
                switch mode {
                case .queueAfterActive, .startImmediately:
                    return .completed(try await enqueueQueuedMessage(
                        threadID: threadID,
                        text: text,
                        attachments: attachments,
                        clientMessageID: clientMessageID,
                        composerContext: composerContext,
                        modelSelection: modelSelection,
                        guestSenderName: guestSenderName,
                        maxAllowedRuntimeMode: maxAllowedRuntimeMode
                    ))

                case .steerActive:
                    if let session = activeSessions[threadID] {
                        if await session.isAlive {
                            if let modelSelection, !Self.switchesProvider(from: currentSnapshot, to: modelSelection) {
                                _ = try? await handleSetModelSelectionUnlocked(threadID: threadID, modelSelection: modelSelection)
                            }
                            // Release thread gate before invoking external `session.steer(...)` so concurrent turn finalization
                            // cannot deadlock if steer waits for turn completion.
                            return .performExternalSteer(session: session, targetTurnID: activeRuns[threadID]?.turnID)
                        } else {
                            // Underlying session died; tear down the stuck run/session and start fresh immediately.
                            _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                            if let stale = activeSessions.removeValue(forKey: threadID) {
                                await stale.close()
                            }
                        }
                    } else {
                        return .completed(try await enqueueQueuedMessage(
                            threadID: threadID,
                            text: text,
                            attachments: attachments,
                            clientMessageID: clientMessageID,
                            composerContext: composerContext,
                            modelSelection: modelSelection,
                            guestSenderName: guestSenderName,
                            maxAllowedRuntimeMode: maxAllowedRuntimeMode
                        ))
                    }

                case .restartActive:
                    _ = try await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                    guard activeRuns[threadID] == nil, activeExternalRuns[threadID] == nil else {
                        throw OrchestrationError.threadBusy(threadID)
                    }
                }
            }

            return .completed(try await startNewTurnAfterIdleCheck(
                threadID: threadID,
                text: text,
                attachments: attachments,
                mode: mode,
                turnID: explicitTurnID,
                clientMessageID: clientMessageID,
                composerContext: composerContext,
                modelSelection: modelSelection,
                guestSenderName: guestSenderName
            ))
        }

        switch preparation {
        case .completed(let record):
            return record

        case .performExternalSteer(let session, let targetTurnID):
            do {
                try await session.steer(extracted.fullPrompt ?? extracted.userMessage, attachments: attachments)
                let displayText = cleanTrimmed.isEmpty ? trimmed : cleanTrimmed
                let now = Date()
                return try await withThreadGate(threadID) {
                    let resolvedTurnID = activeRuns[threadID]?.turnID ?? targetTurnID
                    return try await updateThread(id: threadID) { record in
                        if let resolvedTurnID,
                           let idx = record.turns.firstIndex(where: { $0.id == resolvedTurnID }) {
                            record.turns[idx].finalizeOpenThinking(durationSeconds: nil)
                            record.turns[idx].items.append(AgentTurnItem(
                                id: explicitTurnID ?? UUID(),
                                createdAt: now,
                                kind: .userSteerMessage(
                                    text: displayText,
                                    fullPrompt: extracted.fullPrompt,
                                    attachments: attachments,
                                    timestamp: now
                                ),
                                composerContext: composerContext
                            ))
                            record.updatedAt = now
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let sessionAlive = await session.isAlive
                let deadSession = Self.isDeadSessionSteerError(error) || !sessionAlive
                // Re-acquire thread gate to inspect authoritative post-steer state atomically with `finalizeTurn`:
                // if the session is dead/disconnected, tear down the wedged run and start a fresh turn immediately;
                // if still active & healthy (steer declined), queue gracefully; if turn finished concurrently, start immediately.
                return try await withThreadGate(threadID) {
                    let stored = await threadStore.thread(id: threadID)
                    if let stored, let cap = maxAllowedRuntimeMode, stored.runtimeMode.exceeds(cap) {
                        throw LocalCLIControlError.httpError(
                            status: 403,
                            code: "permission_escalation_forbidden",
                            message: "Cannot dispatch message to session '\(threadID.uuidString)' (runtimeMode '\(stored.runtimeMode.rawValue)') above ceiling '\(cap.rawValue)'."
                        )
                    }
                    let storedRunning = stored?.isRunning == true
                    let stillBusy = activeRuns[threadID] != nil || storedRunning
                    if stillBusy && deadSession {
                        _ = try? await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
                        if let stale = activeSessions.removeValue(forKey: threadID) {
                            await stale.close()
                        }
                        return try await startNewTurnAfterIdleCheck(
                            threadID: threadID,
                            text: text,
                            attachments: attachments,
                            mode: mode,
                            turnID: explicitTurnID,
                            clientMessageID: clientMessageID,
                            composerContext: composerContext,
                            modelSelection: modelSelection,
                            guestSenderName: guestSenderName
                        )
                    }
                    if stillBusy {
                        return try await enqueueQueuedMessage(
                            threadID: threadID,
                            text: text,
                            attachments: attachments,
                            clientMessageID: clientMessageID,
                            composerContext: composerContext,
                            modelSelection: modelSelection,
                            guestSenderName: guestSenderName,
                            maxAllowedRuntimeMode: maxAllowedRuntimeMode
                        )
                    }
                    return try await startNewTurnAfterIdleCheck(
                        threadID: threadID,
                        text: text,
                        attachments: attachments,
                        mode: mode,
                        turnID: explicitTurnID,
                        clientMessageID: clientMessageID,
                        composerContext: composerContext,
                        modelSelection: modelSelection,
                        guestSenderName: guestSenderName
                    )
                }
            }
        }
    }

    private func startNewTurnAfterIdleCheck(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        turnID explicitTurnID: UUID?,
        clientMessageID: String?,
        composerContext: JSONValue?,
        modelSelection: ModelSelection?,
        guestSenderName: String? = nil
    ) async throws -> AgentThreadRecord {
        guard let currentSnapshot = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let clearPendingQuestion = Self.isAwaitingInteractiveQuestion(currentSnapshot) && mode != .queueAfterActive

        let transition = await prepareTurnModelTransition(
            threadID: threadID,
            snapshot: currentSnapshot,
            requestedSelection: modelSelection
        )

        return try await startTurn(
            on: currentSnapshot,
            text: text,
            attachments: attachments,
            composerContext: composerContext,
            interactionMode: currentSnapshot.interactionMode,
            modelSelection: transition.effectiveSelection,
            turnID: explicitTurnID,
            clientMessageID: clientMessageID,
            applyModelSelectionUpdate: transition.applyModelSelectionUpdate,
            applyProviderInstanceID: transition.applyProviderInstanceID,
            didSwitchProvider: transition.didSwitchProvider,
            restoreProviderSessionID: transition.restoreProviderSessionID,
            restoreRollbackAssistantMessageID: transition.restoreRollbackAssistantMessageID,
            restoreForkSourceSessionID: transition.restoreForkSourceSessionID,
            restoreForkResumeAtMessageID: transition.restoreForkResumeAtMessageID,
            clearProviderSwitchRebuild: transition.clearProviderSwitchRebuild,
            clearPendingQuestionBeforeStart: clearPendingQuestion,
            guestSenderName: guestSenderName
        )
    }

    private func handleInterruptRunUnlocked(threadID: UUID, clearQueue: Bool) async throws -> AgentThreadRecord {
        guard await threadStore.thread(id: threadID) != nil else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        cancelPendingRequests(for: threadID, decision: .cancel)

        var interruptedTurnID: UUID?
        if var run = activeRuns[threadID] {
            interruptedTurnID = run.turnID
            run.wasInterruptedByUser = true
            run.interruptWaiterHoldsGate = true
            activeRuns[threadID] = run
            handOffWaitingFinalizeIfNeeded(for: threadID)
            if let session = activeSessions[threadID] {
                try? await session.interrupt()
            }
            run.task.cancel()
            await run.task.value
        } else if let external = activeExternalRuns.removeValue(forKey: threadID) {
            external.cancelHandler?()
        }

        // If a concurrent `.forceReconnectThread` already abandoned `interruptedTurnID` and/or
        // a brand-new turn has already started, do not clobber the newer run or double-broadcast.
        if let interruptedTurnID,
           (forceReconnectedTurnIDs.contains(interruptedTurnID)
            || (activeRuns[threadID] != nil && activeRuns[threadID]?.turnID != interruptedTurnID)) {
            if let current = await threadStore.thread(id: threadID) {
                return current
            }
            throw OrchestrationError.threadNotFound(threadID)
        }

        guard let (updated, settledAnything) = try await threadStore.mutateReturning(id: threadID, { record -> Bool in
            let now = Date()
            let settled = record.settleActiveState(markSettled: false, at: now)
            if clearQueue && !record.queuedMessages.isEmpty {
                record.queuedMessages.removeAll()
            }
            record.updatedAt = now
            return settled
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        broadcast(.threadUpdated(updated))
        if settledAnything, let lastTurn = updated.turns.last, lastTurn.status == .cancelled {
            broadcast(.turnFinished(threadID: threadID, turn: lastTurn))
        }
        return updated
    }

    private func handleStopThreadUnlocked(threadID: UUID) async throws -> AgentThreadRecord {
        let updated = try await handleInterruptRunUnlocked(threadID: threadID, clearQueue: true)
        if let session = activeSessions.removeValue(forKey: threadID) {
            await session.close()
        }
        _ = await closeSuspendedSession(for: threadID)
        return updated
    }

    private func handleForceReconnectThread(threadID: UUID) async throws -> AgentThreadRecord {
        guard await threadStore.thread(id: threadID) != nil else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        cancelPendingRequests(for: threadID, decision: .cancel)

        let staleActiveSession = activeSessions.removeValue(forKey: threadID)
        let staleSuspendedSession = suspendedSessions.removeValue(forKey: threadID)?.session
        if staleActiveSession != nil || staleSuspendedSession != nil {
            Task {
                if let staleActiveSession {
                    await staleActiveSession.close()
                }
                if let staleSuspendedSession {
                    await staleSuspendedSession.close()
                }
            }
        }

        if let run = activeRuns.removeValue(forKey: threadID) {
            forceReconnectedTurnIDs.insert(run.turnID)
            handOffWaitingFinalizeIfNeeded(for: threadID)
            run.task.cancel()
        } else if let external = activeExternalRuns.removeValue(forKey: threadID) {
            external.cancelHandler?()
        }

        guard let (updated, settledAnything) = try await threadStore.mutateReturning(id: threadID, { record -> Bool in
            let now = Date()
            let settled = record.settleActiveState(markSettled: false, at: now)
            record.updatedAt = now
            return settled
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        broadcast(.threadUpdated(updated))
        if settledAnything, let lastTurn = updated.turns.last, lastTurn.status == .cancelled {
            broadcast(.turnFinished(threadID: threadID, turn: lastTurn))
        }
        return updated
    }

    private func handleEditQueuedMessage(threadID: UUID, messageID: UUID, text: String) async throws -> AgentThreadRecord {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OrchestrationError.emptyMessage }
        return try await updateThread(id: threadID) { record in
            guard let idx = record.queuedMessages.firstIndex(where: { $0.id == messageID }) else {
                throw OrchestrationError.queuedMessageNotFound(messageID)
            }
            record.queuedMessages[idx].text = text
            record.updatedAt = Date()
        }
    }

    private func handleReorderQueuedMessage(threadID: UUID, messageID: UUID, toIndex: Int) async throws -> AgentThreadRecord {
        return try await updateThread(id: threadID) { record in
            guard let fromIndex = record.queuedMessages.firstIndex(where: { $0.id == messageID }) else {
                throw OrchestrationError.queuedMessageNotFound(messageID)
            }
            let item = record.queuedMessages.remove(at: fromIndex)
            let clamped = max(0, min(toIndex, record.queuedMessages.count))
            record.queuedMessages.insert(item, at: clamped)
            record.updatedAt = Date()
        }
    }

    private func handleRemoveQueuedMessage(threadID: UUID, messageID: UUID) async throws -> AgentThreadRecord {
        return try await updateThread(id: threadID) { record in
            guard let idx = record.queuedMessages.firstIndex(where: { $0.id == messageID }) else {
                throw OrchestrationError.queuedMessageNotFound(messageID)
            }
            record.queuedMessages.remove(at: idx)
            record.updatedAt = Date()
        }
    }

    private struct PostRestartResolutionContinuation: Sendable {
        var title: String
        var questions: [UserInputQuestion]
        var resolution: RuntimeRequestResolution
    }

    private func handleResolveRuntimeRequest(
        threadID: UUID,
        requestID: String,
        resolution: RuntimeRequestResolution
    ) async throws -> AgentThreadRecord {
        let key = RequestKey(threadID: threadID, requestID: requestID)
        let pending = pendingRequests.removeValue(forKey: key)
        let hasPending = pending != nil
        let isLiveSession = hasPending || activeRuns[threadID] != nil || activeExternalRuns[threadID] != nil

        guard let mutation = try await threadStore.mutateReturning(id: threadID, persistPolicy: .immediate, { record -> PostRestartResolutionContinuation? in
            var foundInTurns = false
            var continuation: PostRestartResolutionContinuation?
            record.questionDraftsByRequestID.removeValue(forKey: requestID)

            for turnIdx in record.turns.indices.reversed() {
                for itemIdx in record.turns[turnIdx].items.indices {
                    if case .runtimeRequest(let id, let title, let detail, let questions, _) = record.turns[turnIdx].items[itemIdx].kind,
                       id == requestID {
                        record.turns[turnIdx].items[itemIdx].kind = .runtimeRequest(
                            requestID: id,
                            title: title,
                            detail: detail,
                            questions: questions,
                            resolution: resolution
                        )
                        let isCancelled = resolution.decision == .cancel || resolution.decision == .denyOnce || resolution.decision == .denyAlways
                        if !questions.isEmpty {
                            let summaryOutput: String = {
                                if isCancelled { return "Cancelled" }
                                let lines = questions.compactMap { q -> String? in
                                    guard let vals = resolution.answers[q.id], !vals.isEmpty else { return nil }
                                    let display = vals.map { raw in q.options.first(where: { $0.id == raw })?.label ?? raw }
                                    return "\(q.header ?? q.question): \(display.joined(separator: ", "))"
                                }
                                return lines.isEmpty ? "Submitted" : lines.joined(separator: "\n")
                            }()
                            for tcIdx in record.turns[turnIdx].items.indices {
                                if case let .toolCall(tcID, tcTitle, tcKind, tcInput, tcOutput, tcStatus, tcSeg, tcDur) = record.turns[turnIdx].items[tcIdx].kind,
                                   (tcStatus == .inputStreaming || tcStatus == .inputAvailable || tcStatus == .permissionRequested || tcStatus == .approvalRequested),
                                   Self.isQuestionToolCall(title: tcTitle, kind: tcKind) {
                                    record.turns[turnIdx].items[tcIdx].kind = .toolCall(
                                        id: tcID,
                                        title: tcTitle,
                                        kind: tcKind,
                                        input: tcInput,
                                        output: tcOutput ?? summaryOutput,
                                        status: isCancelled ? .outputDenied : .outputAvailable,
                                        segmentKey: tcSeg,
                                        durationMs: tcDur
                                    )
                                }
                            }
                        }
                        if record.turns[turnIdx].status == .waitingApproval {
                            if isLiveSession {
                                record.turns[turnIdx].status = .running
                                record.latestTurnStatus = .running
                            } else {
                                let now = Date()
                                record.isRunning = false
                                record.turns[turnIdx].finishedAt = record.turns[turnIdx].finishedAt ?? now
                                if isCancelled {
                                    record.turns[turnIdx].status = .cancelled
                                    record.latestTurnStatus = .cancelled
                                } else {
                                    record.turns[turnIdx].status = .completed
                                    record.latestTurnStatus = .completed
                                    continuation = PostRestartResolutionContinuation(
                                        title: title,
                                        questions: questions,
                                        resolution: resolution
                                    )
                                }
                            }
                        }
                        foundInTurns = true
                        break
                    }
                }
                if foundInTurns { break }
            }

            if !hasPending && !foundInTurns {
                throw OrchestrationError.runtimeRequestNotFound(requestID)
            }
            record.updatedAt = Date()
            return continuation
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let record = mutation.record
        let postRestartContinuation = mutation.result

        if let pending, !pending.waiters.isEmpty {
            for waiter in pending.waiters {
                waiter.continuation.resume(returning: resolution)
            }
        } else if isLiveSession {
            resolvedRequests[key] = resolution
        }

        if let session = activeSessions[threadID] {
            let inferredKind: PendingRequestKind = pending?.kind ?? (resolution.answers.isEmpty && resolution.decision != .submitAnswers ? .permission : .userInput)
            switch inferredKind {
            case .permission:
                try? await session.respondToPermission(requestID: requestID, decision: resolution.decision)
            case .userInput:
                try? await session.respondToUserInput(requestID: requestID, answers: resolution.answers)
            }
        }

        broadcast(.runtimeRequestResolved(threadID: threadID, requestID: requestID, resolution: resolution))
        broadcast(.threadUpdated(record))

        if let postRestartContinuation, !AppEnvironment.isAppStore {
            let promptText = Self.composePostRestartResolutionPrompt(
                title: postRestartContinuation.title,
                questions: postRestartContinuation.questions,
                resolution: postRestartContinuation.resolution
            )
            let continuationGuestName: String? = {
                guard let client = postRestartContinuation.resolution.resolvedByClientID,
                      client.hasPrefix("guest-share:") else {
                    return nil
                }
                let name = String(client.dropFirst("guest-share:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : name
            }()
            let started = await withThreadGate(threadID) { () -> AgentThreadRecord? in
                guard activeRuns[threadID] == nil,
                      let fresh = await threadStore.thread(id: threadID),
                      !fresh.isRunning else {
                    return nil
                }
                return try? await startTurn(
                    on: fresh,
                    text: promptText,
                    attachments: [],
                    interactionMode: fresh.interactionMode,
                    modelSelection: fresh.modelSelection,
                    guestSenderName: continuationGuestName
                )
            }
            if let started {
                return started
            }
        }
        return record
    }

    private static func composePostRestartResolutionPrompt(
        title: String,
        questions: [UserInputQuestion],
        resolution: RuntimeRequestResolution
    ) -> String {
        if questions.isEmpty {
            let display = L("Confirmed pending request: \(title)", "已确认待处理请求：\(title)")
            return AgentPromptContextEnvelope.wrap(
                context: "The user confirmed the previously pending permission request (\(title)) after reopening DiffCode. Continue completing the task from where it stopped.",
                userMessage: display
            )
        }

        var displayLines: [String] = []
        var providerLines: [String] = []
        for question in questions {
            guard let values = resolution.answers[question.id], !values.isEmpty else { continue }
            let labels = values.map { raw in
                question.options.first(where: { $0.id == raw })?.label ?? raw
            }
            let displayVal = question.isSecret ? "••••••" : labels.joined(separator: ", ")
            let providerVal = labels.joined(separator: ", ")
            displayLines.append("- \(question.header ?? question.question): \(displayVal)")
            providerLines.append("- \(question.question): \(providerVal)")
        }
        let header = L("Answered previous questions:", "已提交先前问题的回答：")
        let displayMessage = displayLines.isEmpty ? header : "\(header)\n" + displayLines.joined(separator: "\n")
        let providerBody = providerLines.isEmpty ? "User submitted the question form." : providerLines.joined(separator: "\n")
        return AgentPromptContextEnvelope.wrap(
            context: "DiffCode reopened while waiting on the interactive prompt \"\(title)\". The user has now answered:\n\(providerBody)\n\nContinue completing the previous task using these answers.",
            userMessage: displayMessage
        )
    }

    private static func isQuestionToolCall(title: String, kind: String?) -> Bool {
        let normKind = (kind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normKind == "ask_question" || normKind == "question" || normKind == "elicitation" {
            return true
        }
        let normTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normTitle == "ask_question"
            || normTitle == "run ask_question"
            || normTitle == "askuserquestion"
            || normTitle == "run askuserquestion"
            || normTitle == "request_user_input"
            || normTitle == "requestuserinput"
            || normTitle == "question"
    }

    private func handleRollbackCheckpointUnlocked(
        threadID: UUID,
        turnID: UUID,
        filesOnly: Bool
    ) async throws -> AgentThreadRecord {
        if activeExternalRuns[threadID] != nil {
            throw OrchestrationError.threadBusy(threadID)
        }

        guard let initialThread = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        guard initialThread.turns.contains(where: { $0.id == turnID }) else {
            throw OrchestrationError.turnNotFound(turnID)
        }
        let preResolution = await resolveRollbackCheckpointSnapshot(in: initialThread, targetTurnID: turnID)
        guard var snapshot = preResolution.snapshot else {
            await pruneStaleCheckpointMetadata(preResolution.unrestorableTurnIDs, inThreadID: threadID)
            throw OrchestrationError.checkpointNotFound(turnID)
        }

        var existing = initialThread
        if activeRuns[threadID] != nil {
            _ = try await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
            guard let refreshed = await threadStore.thread(id: threadID) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            guard refreshed.turns.contains(where: { $0.id == turnID }) else {
                throw OrchestrationError.turnNotFound(turnID)
            }
            let postResolution = await resolveRollbackCheckpointSnapshot(in: refreshed, targetTurnID: turnID)
            guard let postSnapshot = postResolution.snapshot else {
                await pruneStaleCheckpointMetadata(postResolution.unrestorableTurnIDs, inThreadID: threadID)
                throw OrchestrationError.checkpointNotFound(turnID)
            }
            existing = refreshed
            snapshot = postSnapshot
        }

        try await checkpointService.rollback(checkpoint: snapshot)

        let refreshedTargetFiles: [TurnChangedFile] = filesOnly
            ? await checkpointService.changedFiles(from: snapshot, to: nil)
            : []

        if !filesOnly {
            if let oldSession = activeSessions.removeValue(forKey: threadID) {
                await oldSession.close()
            }
            _ = await closeSuspendedSession(for: threadID)
        }

        var nativeOutcome: ProviderNativeRollbackOutcome = .unsupported
        if !filesOnly,
           let targetIdx = existing.turns.firstIndex(where: { $0.id == turnID }),
           targetIdx > 0,
           let sessionID = TurnHandoverInfo.normalizedNonEmpty(existing.providerSessionID),
           let driver = await driverLookup(existing.modelSelection.provider),
           driver.nativeCapabilities.supportsNativeRollback {
            let keptTurns = Array(existing.turns[..<targetIdx])
            let config = await configLookup(existing.modelSelection.provider, existing.providerInstanceID)
            let cwd = (try? resolveWorkingDirectory(for: existing)) ?? URL(fileURLWithPath: existing.worktreePath ?? existing.repoRootPath ?? FileManager.default.currentDirectoryPath, isDirectory: true)
            nativeOutcome = (try? await driver.rollbackSession(
                config: config,
                cwd: cwd,
                sessionID: sessionID,
                beforeTurnID: existing.turns[targetIdx].providerTurnID,
                upToAssistantMessageID: keptTurns.last?.providerAssistantMessageID,
                keptTurnCount: keptTurns.count,
                totalTurnCount: existing.turns.count,
                runtimeMode: existing.runtimeMode,
                modelSelection: existing.modelSelection
            )) ?? .unsupported
        }

        let resolvedNativeOutcome = nativeOutcome
        let resolvedSnapshotTurnID = snapshot.turnID
        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> (removedTurnIDs: [UUID], invalidatedCheckpointTurnIDs: [UUID], orphanedSubagentThreadIDs: [UUID]) in
            var removedTurnIDs: [UUID] = []
            var invalidatedCheckpointTurnIDs: [UUID] = []
            var orphanedSubagentThreadIDs: [UUID] = []
            guard let idx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                throw OrchestrationError.turnNotFound(turnID)
            }
            if !filesOnly {
                let removedTurns = Array(record.turns[idx...])
                let keptTurns = Array(record.turns[..<idx])
                removedTurnIDs = removedTurns.map(\.id)
                invalidatedCheckpointTurnIDs = removedTurnIDs
                orphanedSubagentThreadIDs = Self.collectOrphanedSubagentThreadIDs(
                    removedTurns: removedTurns,
                    keptTurns: keptTurns
                )
                record.turns = keptTurns
                Self.pruneLastReviewedTurnID(in: &record)
                record.latestTurnStatus = record.turns.last?.status
                record.isRunning = false
                record.queuedMessages.removeAll()
                Self.applyRollbackOutcome(resolvedNativeOutcome, to: &record, fallbackReason: "rollback")
            } else {
                func clearTurn(_ turnIndex: Int, invalidateCheckpoint: Bool) {
                    record.turns[turnIndex].changedFiles = []
                    if record.turns[turnIndex].rawSnapshotChangedPaths != nil {
                        record.turns[turnIndex].rawSnapshotChangedPaths = []
                    }
                    if invalidateCheckpoint {
                        record.turns[turnIndex].checkpointID = nil
                        invalidatedCheckpointTurnIDs.append(record.turns[turnIndex].id)
                    }
                }
                func clearSubsequentTurns(after baseIndex: Int, preserving preservationIndex: Int? = nil) {
                    for afterIdx in record.turns.index(after: baseIndex)..<record.turns.endIndex {
                        if let preservationIndex, afterIdx == preservationIndex {
                            record.turns[afterIdx].changedFiles = refreshedTargetFiles
                            // Residual diffs were probed with `to: nil`; keep conservative `nil` so concurrent
                            // planners do not mistake unverified untracked files for an exact post-turn snapshot.
                            record.turns[afterIdx].rawSnapshotChangedPaths = nil
                        } else {
                            clearTurn(afterIdx, invalidateCheckpoint: true)
                        }
                    }
                }

                let usedTargetTurnSnapshot = (resolvedSnapshotTurnID == record.turns[idx].id)
                let snapshotTurnIdx = record.turns.firstIndex(where: { $0.id == resolvedSnapshotTurnID })
                if usedTargetTurnSnapshot || refreshedTargetFiles.isEmpty {
                    record.turns[idx].changedFiles = refreshedTargetFiles
                    if refreshedTargetFiles.isEmpty {
                        if record.turns[idx].rawSnapshotChangedPaths != nil {
                            record.turns[idx].rawSnapshotChangedPaths = []
                        }
                    } else {
                        record.turns[idx].rawSnapshotChangedPaths = nil
                    }
                    if refreshedTargetFiles.isEmpty || !usedTargetTurnSnapshot {
                        record.turns[idx].checkpointID = nil
                        invalidatedCheckpointTurnIDs.append(record.turns[idx].id)
                    }
                    clearSubsequentTurns(after: idx)
                } else if let snapshotTurnIdx {
                    // Rollback used a forward-borrowed snapshot and residual diffs remain:
                    // keep the zero-edit target turn clean and preserve the snapshot turn for retry.
                    clearTurn(idx, invalidateCheckpoint: true)
                    clearSubsequentTurns(after: idx, preserving: snapshotTurnIdx)
                } else {
                    record.turns[idx].changedFiles = refreshedTargetFiles
                    record.turns[idx].rawSnapshotChangedPaths = nil
                    record.turns[idx].checkpointID = nil
                    invalidatedCheckpointTurnIDs.append(record.turns[idx].id)
                    clearSubsequentTurns(after: idx)
                }
            }
            record.updatedAt = Date()
            return (removedTurnIDs, invalidatedCheckpointTurnIDs, orphanedSubagentThreadIDs)
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        if !filesOnly {
            pruneOrphanedSubagentChildCache(
                forParentThreadID: threadID,
                remainingTurns: mutation.record.turns,
                removedTurnIDs: Set(mutation.result.removedTurnIDs)
            )
            await deleteOrphanedSubagentChildThreads(mutation.result.orphanedSubagentThreadIDs, parentThreadID: threadID)
        }
        for invalidatedTurnID in mutation.result.invalidatedCheckpointTurnIDs {
            await checkpointService.deleteCheckpoint(threadID: threadID, turnID: invalidatedTurnID)
        }

        broadcast(.checkpointRestored(threadID: threadID, turnID: turnID, filesOnly: filesOnly))
        broadcast(.threadUpdated(mutation.record))
        return mutation.record
    }

    /// Resolves the pre-change checkpoint snapshot for rolling back from `targetTurnID` onward.
    /// When `targetTurnID` itself made no file edits and lacks a matching restorable snapshot
    /// (for example due to a missing/pruned checkpoint or a worktree rebind before later edits),
    /// scans forward through subsequent zero-edit turns to the first matching restorable pre-turn snapshot.
    /// Never falls back to a snapshot belonging to a different repository/worktree root, and refuses
    /// rollback when an explicitly bound workspace path no longer resolves to a valid Git repository.
    private func resolveRollbackCheckpointSnapshot(
        in record: AgentThreadRecord,
        targetTurnID: UUID
    ) async -> (snapshot: CheckpointSnapshot?, unrestorableTurnIDs: [UUID]) {
        let candidateTurnIDs = record.rollbackCheckpointCandidateTurnIDs(forTurnID: targetTurnID)
        let orderedCandidates = candidateTurnIDs.isEmpty ? [targetTurnID] : candidateTurnIDs

        let hasExplicitWorkspacePath = [record.worktreePath, record.repoRootPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { !$0.isEmpty }

        let expectedCanonicalRoot: String? = await {
            guard let cwd = try? resolveWorkingDirectory(for: record, createScratchIfMissing: false),
                  let repoRoot = await Git.repositoryRoot(for: cwd) else {
                return nil
            }
            return CanonicalPathCache.resolve(repoRoot.standardizedFileURL.path)
        }()

        // If the thread is explicitly bound to a workspace directory that is missing or not a Git repo,
        // never fall back to historical checkpoints from a previously bound repository.
        if hasExplicitWorkspacePath && expectedCanonicalRoot == nil {
            return (nil, [])
        }

        let turnsByID = Dictionary(uniqueKeysWithValues: record.turns.map { ($0.id, $0) })
        var unrestorableTurnIDs: [UUID] = []
        for candidateTurnID in orderedCandidates {
            guard turnsByID[candidateTurnID]?.checkpointID != nil else {
                continue
            }
            guard let snap = await checkpointService.snapshot(threadID: record.id, turnID: candidateTurnID) else {
                unrestorableTurnIDs.append(candidateTurnID)
                continue
            }
            let matchesExpectedRoot = expectedCanonicalRoot == nil
                || CanonicalPathCache.resolve(snap.repoRootPath) == expectedCanonicalRoot
            guard matchesExpectedRoot else {
                continue
            }
            guard await checkpointService.isRestorable(snap) else {
                unrestorableTurnIDs.append(candidateTurnID)
                continue
            }
            return (snap, unrestorableTurnIDs)
        }

        return (nil, unrestorableTurnIDs)
    }

    /// Clears `checkpointID` metadata on turns whose on-disk checkpoints are confirmed missing or corrupt,
    /// so UI rollback controls converge immediately instead of repeatedly failing on click.
    private func pruneStaleCheckpointMetadata(_ turnIDs: [UUID], inThreadID threadID: UUID) async {
        guard !turnIDs.isEmpty else { return }
        let staleSet = Set(turnIDs)
        guard let mutation = try? await threadStore.mutateReturning(id: threadID, { record -> Bool in
            var changed = false
            for idx in record.turns.indices where staleSet.contains(record.turns[idx].id) {
                if record.turns[idx].checkpointID != nil {
                    record.turns[idx].checkpointID = nil
                    changed = true
                }
            }
            if changed {
                record.updatedAt = Date()
            }
            return changed
        }), mutation.result else {
            return
        }
        broadcast(.threadUpdated(mutation.record))
    }

    /// Executes a scheduled daily midnight reset for `threadID` when due and idle,
    /// keeping only the first turn without interrupting active runs, pending prompts, or queued follow-ups.
    @discardableResult
    func performScheduledDailyResetIfDue(
        threadID: UUID,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) async -> AgentThreadRecord? {
        await withThreadGate(threadID) {
            guard let existing = await threadStore.thread(id: threadID) else {
                return nil
            }
            let isBusy = activeRuns[threadID] != nil
                || activeExternalRuns[threadID] != nil
                || existing.isRunning
                || existing.latestTurnStatus == .waitingApproval
                || existing.pendingInputKind != nil
                || !existing.queuedMessages.isEmpty
            let decision = ThreadDailyResetPolicy.evaluate(
                enabled: existing.dailyResetKeepFirstTurnEnabled,
                lastResetDateKey: existing.lastDailyResetDateKey,
                isArchived: existing.isArchived,
                isSettled: existing.isSettled,
                isBusy: isBusy,
                turnCount: existing.turns.count,
                now: now,
                timeZone: timeZone
            )
            switch decision {
            case .notDue, .deferredWhileBusy:
                return nil
            case .markAlreadyClean(let todayKey), .resetToFirstTurn(let todayKey):
                return try? await resetThreadToFirstTurnUnlocked(
                    threadID: threadID,
                    existing: existing,
                    recordDailyResetDateKey: todayKey
                )
            }
        }
    }

    private func resetThreadToFirstTurnUnlocked(
        threadID: UUID,
        existing: AgentThreadRecord,
        recordDailyResetDateKey: String?
    ) async throws -> AgentThreadRecord {
        if existing.turns.count <= 1 {
            if let dateKey = recordDailyResetDateKey,
               let updated = try await threadStore.recordDailyResetDateKey(id: threadID, dateKey: dateKey) {
                broadcast(.threadUpdated(updated))
                return updated
            }
            return existing
        }
        return try await handleRewindThreadUnlocked(
            threadID: threadID,
            upToTurnID: existing.turns[1].id,
            updatingDailyResetDateKey: recordDailyResetDateKey,
            clearUnread: true
        )
    }

    private func handleRewindThreadUnlocked(
        threadID: UUID,
        upToTurnID: UUID,
        updatingDailyResetDateKey: String? = nil,
        clearUnread: Bool = false
    ) async throws -> AgentThreadRecord {
        if activeExternalRuns[threadID] != nil {
            throw OrchestrationError.threadBusy(threadID)
        }
        if activeRuns[threadID] != nil {
            _ = try await handleInterruptRunUnlocked(threadID: threadID, clearQueue: false)
        }

        if let oldSession = activeSessions.removeValue(forKey: threadID) {
            await oldSession.close()
        }
        _ = await closeSuspendedSession(for: threadID)

        var nativeOutcome: ProviderNativeRollbackOutcome = .unsupported
        if let existing = await threadStore.thread(id: threadID),
           let targetIdx = existing.turns.firstIndex(where: { $0.id == upToTurnID }),
           targetIdx > 0,
           let sessionID = TurnHandoverInfo.normalizedNonEmpty(existing.providerSessionID),
           let driver = await driverLookup(existing.modelSelection.provider),
           driver.nativeCapabilities.supportsNativeRollback {
            let keptTurns = Array(existing.turns[..<targetIdx])
            let config = await configLookup(existing.modelSelection.provider, existing.providerInstanceID)
            let cwd = (try? resolveWorkingDirectory(for: existing)) ?? URL(fileURLWithPath: existing.worktreePath ?? existing.repoRootPath ?? FileManager.default.currentDirectoryPath, isDirectory: true)
            nativeOutcome = (try? await driver.rollbackSession(
                config: config,
                cwd: cwd,
                sessionID: sessionID,
                beforeTurnID: existing.turns[targetIdx].providerTurnID,
                upToAssistantMessageID: keptTurns.last?.providerAssistantMessageID,
                keptTurnCount: keptTurns.count,
                totalTurnCount: existing.turns.count,
                runtimeMode: existing.runtimeMode,
                modelSelection: existing.modelSelection
            )) ?? .unsupported
        }

        let resolvedNativeOutcome = nativeOutcome
        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> (removedTurnIDs: [UUID], orphanedSubagentThreadIDs: [UUID]) in
            guard let idx = record.turns.firstIndex(where: { $0.id == upToTurnID }) else {
                throw OrchestrationError.turnNotFound(upToTurnID)
            }
            let removedTurns = Array(record.turns[idx...])
            let keptTurns = Array(record.turns[..<idx])
            let removedTurnIDs = removedTurns.map(\.id)
            let orphanedSubagentThreadIDs = Self.collectOrphanedSubagentThreadIDs(
                removedTurns: removedTurns,
                keptTurns: keptTurns
            )
            record.turns = keptTurns
            Self.pruneLastReviewedTurnID(in: &record)
            Self.pruneOrphanedQuestionDrafts(in: &record)
            record.latestTurnStatus = record.turns.last?.status
            record.isRunning = false
            record.queuedMessages.removeAll()
            if clearUnread {
                record.hasUnread = false
            }
            if let updatingDailyResetDateKey {
                record.lastDailyResetDateKey = updatingDailyResetDateKey
            }
            Self.applyRollbackOutcome(resolvedNativeOutcome, to: &record, fallbackReason: "rewind")
            record.updatedAt = Date()
            return (removedTurnIDs, orphanedSubagentThreadIDs)
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        pruneOrphanedSubagentChildCache(
            forParentThreadID: threadID,
            remainingTurns: mutation.record.turns,
            removedTurnIDs: Set(mutation.result.removedTurnIDs)
        )
        await deleteOrphanedSubagentChildThreads(mutation.result.orphanedSubagentThreadIDs, parentThreadID: threadID)
        for removedTurnID in mutation.result.removedTurnIDs {
            await checkpointService.deleteCheckpoint(threadID: threadID, turnID: removedTurnID)
        }

        broadcast(.threadUpdated(mutation.record))
        return mutation.record
    }

    private static func pruneLastReviewedTurnID(in record: inout AgentThreadRecord) {
        guard let reviewedID = record.lastReviewedTurnID else { return }
        if !record.turns.contains(where: { $0.id == reviewedID }) {
            record.lastReviewedTurnID = record.turns.last?.id
        }
    }

    private static func pruneOrphanedQuestionDrafts(in record: inout AgentThreadRecord) {
        guard !record.questionDraftsByRequestID.isEmpty else { return }
        var keptRequestIDs = Set<String>()
        for turn in record.turns {
            for item in turn.items {
                if case let .runtimeRequest(reqID, _, _, _, _) = item.kind {
                    keptRequestIDs.insert(reqID)
                }
            }
        }
        record.questionDraftsByRequestID = record.questionDraftsByRequestID.filter { keptRequestIDs.contains($0.key) }
    }

    private static func collectOrphanedSubagentThreadIDs(
        removedTurns: [AgentTurnRecord],
        keptTurns: [AgentTurnRecord]
    ) -> [UUID] {
        var keptIDs = Set<UUID>()
        for turn in keptTurns {
            for item in turn.items {
                if case .subagent(_, _, _, _, _, _, _, _, _, let childTID, _, _, _) = item.kind,
                   let childTID {
                    keptIDs.insert(childTID)
                }
            }
        }
        var seen = Set<UUID>()
        var orphaned: [UUID] = []
        for turn in removedTurns {
            for item in turn.items {
                if case .subagent(_, _, _, _, _, _, _, _, _, let childTID, _, _, _) = item.kind,
                   let childTID,
                   !keptIDs.contains(childTID),
                   seen.insert(childTID).inserted {
                    orphaned.append(childTID)
                }
            }
        }
        return orphaned
    }

    private func deleteOrphanedSubagentChildThreads(_ childIDs: [UUID], parentThreadID: UUID) async {
        for childID in childIDs where childID != parentThreadID {
            await withThreadGate(childID) {
                guard let child = await threadStore.thread(id: childID),
                      child.origin == .subagent,
                      child.parentThreadID == parentThreadID else {
                    return
                }
                _ = try? await handleDeleteThreadUnlocked(threadID: childID)
            }
        }
    }

    // MARK: - Turn Execution & Streaming Accumulation

    private struct PreparedTurnCheckpoint: Sendable {
        var snapshotID: UUID
        var prevTurnID: UUID?
        var frozenPrevFiles: [TurnChangedFile]?
        var frozenRawPrevPaths: [String]?
    }

    private func startTurn(
        on existingRecord: AgentThreadRecord,
        text: String,
        attachments: [ChatAttachment],
        composerContext: JSONValue? = nil,
        interactionMode: InteractionMode,
        modelSelection: ModelSelection?,
        turnID explicitTurnID: UUID? = nil,
        clientMessageID: String? = nil,
        isAutoResumeContinuation: Bool = false,
        consumeQueuedMessageID: UUID? = nil,
        applyModelSelectionUpdate: ModelSelection? = nil,
        applyProviderInstanceID: String? = nil,
        didSwitchProvider: Bool = false,
        restoreProviderSessionID: String? = nil,
        restoreRollbackAssistantMessageID: String? = nil,
        restoreForkSourceSessionID: String? = nil,
        restoreForkResumeAtMessageID: String? = nil,
        clearProviderSwitchRebuild: Bool = false,
        clearPendingQuestionBeforeStart: Bool = false,
        guestSenderName: String? = nil
    ) async throws -> AgentThreadRecord {
        guard activeRuns[existingRecord.id] == nil else {
            throw OrchestrationError.threadBusy(existingRecord.id)
        }
        let threadID = existingRecord.id
        // Once a turn actually starts, any remaining parked session from an unexecuted
        // provider toggle is no longer needed and should be closed.
        _ = await closeSuspendedSession(for: threadID)
        let effectiveModelSelection = modelSelection ?? existingRecord.modelSelection
        let hasReusableLiveSession: Bool = await {
            guard !didSwitchProvider,
                  let active = activeSessions[threadID],
                  active.provider == effectiveModelSelection.provider else {
                return false
            }
            return await active.isAlive
        }()
        let workingDirectory = try resolveWorkingDirectory(for: existingRecord)
        let turnID = explicitTurnID ?? UUID()
        let prevTurnID = existingRecord.turns.last?.id

        let resolvedComposerContext = await T3ComposerContextCodec.resolveThreadReferences(
            in: text,
            context: composerContext,
            resolveThread: { [threadStore] refThreadID in
                await threadStore.thread(id: refThreadID)
            }
        )
        var extracted = AgentPromptContextEnvelope.extract(from: text, composerContext: resolvedComposerContext)

        // Two-phase side-chat fork + portable handoff (aligned with t3code):
        // On a side-chat's very first turn, try native session fork; otherwise inject budgeted portable history.
        var sideChatForkSessionID: String?
        var sideChatActiveForkedSession: (any T3ProviderSession)?
        var sideChatForkSourceSessionID: String?
        var sideChatForkResumeAtMessageID: String?
        var sideChatForkBoundaryCount: Int?
        var sideChatUsedNativeFork: Bool?
        if existingRecord.origin == .sideChat && existingRecord.turns.isEmpty {
            let parentThread: AgentThreadRecord? = if let parentID = existingRecord.parentThreadID {
                await threadStore.thread(id: parentID)
            } else {
                nil
            }
            let forkPlan = await prepareSideChatForkAndContext(
                sideThread: existingRecord,
                parentThread: parentThread,
                effectiveModelSelection: effectiveModelSelection,
                workingDirectory: workingDirectory
            )
            sideChatForkSessionID = forkPlan.forkedSessionID
            sideChatActiveForkedSession = forkPlan.activeForkedSession
            sideChatForkSourceSessionID = forkPlan.deferredForkSourceSessionID
            sideChatForkResumeAtMessageID = forkPlan.deferredForkResumeAtMessageID
            sideChatForkBoundaryCount = forkPlan.boundaryTurnCount
            sideChatUsedNativeFork = forkPlan.usedNativeFork
            if !forkPlan.contextBlock.isEmpty {
                let basePrompt = extracted.fullPrompt ?? extracted.userMessage
                extracted.fullPrompt = "\(forkPlan.contextBlock)\n\n---\n\n\(basePrompt)"
            }
        } else if !existingRecord.turns.isEmpty {
            let effectiveProviderSessionID = restoreProviderSessionID ?? existingRecord.providerSessionID
            let effectiveForkSourceSessionID = clearProviderSwitchRebuild
                ? restoreForkSourceSessionID
                : existingRecord.pendingForkSourceSessionID
            let effectivePendingRebuildReason = clearProviderSwitchRebuild
                ? (existingRecord.pendingSessionRebuildReason == TurnHandoverInfo.providerSwitchReason ? nil : existingRecord.pendingSessionRebuildReason)
                : existingRecord.pendingSessionRebuildReason
            let lastTurnDiffers = existingRecord.turns.last?.modelSelection.map {
                !$0.sameProviderAndInstance(as: effectiveModelSelection)
            } ?? false
            let canUseReusableLiveSession = hasReusableLiveSession
                && !didSwitchProvider
                && !lastTurnDiffers
                && effectivePendingRebuildReason == nil
            let willNeedPortableRecovery: Bool = {
                let canUseNativeRollbackResume = existingRecord.pendingNativeRollbackAssistantMessageID != nil
                    && !didSwitchProvider
                    && !lastTurnDiffers
                    && effectivePendingRebuildReason == nil
                    && (TurnHandoverInfo.normalizedNonEmpty(effectiveProviderSessionID) != nil || canUseReusableLiveSession)
                let canUseDeferredNativeFork = TurnHandoverInfo.normalizedNonEmpty(effectiveForkSourceSessionID) != nil
                    && !didSwitchProvider
                    && !lastTurnDiffers
                    && effectivePendingRebuildReason == nil
                if canUseNativeRollbackResume || canUseDeferredNativeFork { return false }
                if didSwitchProvider || effectivePendingRebuildReason != nil || lastTurnDiffers { return true }
                if TurnHandoverInfo.normalizedNonEmpty(effectiveProviderSessionID) == nil && !canUseReusableLiveSession {
                    return true
                }
                return false
            }()
            if willNeedPortableRecovery {
                let reason = (didSwitchProvider || lastTurnDiffers)
                    ? TurnHandoverInfo.providerSwitchReason
                    : (effectivePendingRebuildReason ?? "session_recreated")
                let portable = PortableContextHandoff.buildPortableHistoryContext(
                    for: existingRecord,
                    turns: existingRecord.turns,
                    reason: reason
                )
                if !portable.isEmpty {
                    let basePrompt = extracted.fullPrompt ?? extracted.userMessage
                    extracted.fullPrompt = "\(portable)\n\n---\n\n\(basePrompt)"
                }
            }
        }

        let resolvedSideChatForkSessionID = sideChatForkSessionID
        let resolvedSideChatForkSourceSessionID = sideChatForkSourceSessionID
        let resolvedSideChatForkResumeAtMessageID = sideChatForkResumeAtMessageID
        let resolvedSideChatForkBoundaryCount = sideChatForkBoundaryCount
        let resolvedSideChatUsedNativeFork = sideChatUsedNativeFork
        let resolvedUserMessage = extracted.userMessage
        let normalizedGuestSender = guestSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveGuestSender = (normalizedGuestSender?.isEmpty == false) ? normalizedGuestSender : nil
        let baseFullPrompt = extracted.fullPrompt
        let resolvedFullPrompt: String?
        if let guestName = effectiveGuestSender {
            let body = baseFullPrompt ?? resolvedUserMessage
            resolvedFullPrompt = "Message from LAN shared guest (\(guestName)):\n\n\(body)"
        } else {
            resolvedFullPrompt = baseFullPrompt
        }
        let providerPrompt = resolvedFullPrompt ?? resolvedUserMessage
        struct StartTurnSnapshot: Sendable {
            let turn: AgentTurnRecord
            let resumeSessionID: String?
            let resumeAtMessageID: String?
            let forkSourceSessionID: String?
            let forkResumeAtMessageID: String?
            let hadPreviousTurn: Bool
            let previousModelSelection: ModelSelection?
            let previousSessionID: String?
            let rebuildReason: String?
            let wasSettled: Bool
        }
        let mutation: (record: AgentThreadRecord, result: StartTurnSnapshot)
        do {
            guard let committed = try await threadStore.mutateReturning(id: threadID, { record -> StartTurnSnapshot in
                guard !record.isRunning else {
                    throw OrchestrationError.threadBusy(threadID)
                }
                let wasSettled = record.settledOverride == .settled || record.isSettled
                let now = Date()
                if clearPendingQuestionBeforeStart {
                    _ = record.settleActiveState(markSettled: false, at: now)
                }
                if let applyModelSelectionUpdate {
                    record.modelSelection = applyModelSelectionUpdate
                }
                if let applyProviderInstanceID {
                    record.providerInstanceID = applyProviderInstanceID
                }
                if clearProviderSwitchRebuild {
                    record.providerSessionID = restoreProviderSessionID
                    record.pendingNativeRollbackAssistantMessageID = restoreRollbackAssistantMessageID
                    record.pendingForkSourceSessionID = restoreForkSourceSessionID
                    record.pendingForkResumeAtMessageID = restoreForkResumeAtMessageID
                    if record.pendingSessionRebuildReason == TurnHandoverInfo.providerSwitchReason {
                        record.pendingSessionRebuildReason = nil
                    }
                } else if didSwitchProvider {
                    record.providerSessionID = nil
                    record.pendingNativeRollbackAssistantMessageID = nil
                    record.pendingForkSourceSessionID = nil
                    record.pendingForkResumeAtMessageID = nil
                    if !record.turns.isEmpty && record.pendingSessionRebuildReason == nil {
                        record.pendingSessionRebuildReason = TurnHandoverInfo.providerSwitchReason
                    }
                }
                record.stashedProviderSession = nil
                if let consumeQueuedMessageID,
                   let qIdx = record.queuedMessages.firstIndex(where: { $0.id == consumeQueuedMessageID }) {
                    record.queuedMessages.remove(at: qIdx)
                }
                let previousTurn = record.turns.last
                let rebuildReason = record.pendingSessionRebuildReason
                record.pendingSessionRebuildReason = nil
                if let resolvedSideChatForkSessionID {
                    record.providerSessionID = resolvedSideChatForkSessionID
                }
                if let resolvedSideChatForkSourceSessionID {
                    record.pendingForkSourceSessionID = resolvedSideChatForkSourceSessionID
                    record.pendingForkResumeAtMessageID = resolvedSideChatForkResumeAtMessageID
                }
                if let resolvedSideChatForkBoundaryCount {
                    record.sideChatForkBoundaryTurnCount = resolvedSideChatForkBoundaryCount
                }
                if let resolvedSideChatUsedNativeFork {
                    record.sideChatUsedNativeFork = resolvedSideChatUsedNativeFork
                }
                let resumeSessionID = TurnHandoverInfo.normalizedNonEmpty(record.providerSessionID)
                let previousSessionID = TurnHandoverInfo.normalizedNonEmpty(previousTurn?.providerSessionID) ?? resumeSessionID
                let lastTurnDiffersInTurn = previousTurn?.modelSelection.map {
                    !$0.sameProviderAndInstance(as: effectiveModelSelection)
                } ?? false
                let canReuseLiveInTurn = hasReusableLiveSession && !didSwitchProvider && !lastTurnDiffersInTurn && rebuildReason == nil
                let forkSourceSessionID: String? = {
                    if let newlyResolvedSideChatFork = TurnHandoverInfo.normalizedNonEmpty(resolvedSideChatForkSourceSessionID) {
                        return newlyResolvedSideChatFork
                    }
                    if didSwitchProvider || rebuildReason != nil || lastTurnDiffersInTurn {
                        return nil
                    }
                    return TurnHandoverInfo.normalizedNonEmpty(record.pendingForkSourceSessionID)
                }()
                let forkResumeAtMessageID: String? = forkSourceSessionID == nil
                    ? nil
                    : TurnHandoverInfo.normalizedNonEmpty(record.pendingForkResumeAtMessageID)
                record.pendingForkSourceSessionID = nil
                record.pendingForkResumeAtMessageID = nil
                let willCreateFreshSession = previousTurn != nil && ((resumeSessionID == nil && forkSourceSessionID == nil && !canReuseLiveInTurn) || rebuildReason != nil)
                let resumeAtMessageID: String? = (didSwitchProvider || rebuildReason != nil || lastTurnDiffersInTurn || (resumeSessionID == nil && !canReuseLiveInTurn))
                    ? nil
                    : TurnHandoverInfo.normalizedNonEmpty(record.pendingNativeRollbackAssistantMessageID)
                record.pendingNativeRollbackAssistantMessageID = nil
                let initialHandover: TurnHandoverInfo? = previousTurn.flatMap { prev in
                    TurnHandoverInfo.resolve(
                        previousModel: prev.modelSelection,
                        currentModel: effectiveModelSelection,
                        sessionWasRecreated: willCreateFreshSession,
                        rebuildReason: rebuildReason
                    )
                }
                let turn = AgentTurnRecord(
                    id: turnID,
                    clientMessageID: clientMessageID,
                    userMessage: resolvedUserMessage,
                    fullPrompt: resolvedFullPrompt,
                    attachments: attachments,
                    composerContext: composerContext,
                    interactionMode: interactionMode,
                    runtimeMode: record.runtimeMode,
                    cliControlMode: record.cliControlMode,
                    modelSelection: effectiveModelSelection,
                    providerSessionID: willCreateFreshSession ? nil : resumeSessionID,
                    handover: initialHandover,
                    checkpointID: nil,
                    status: .running,
                    startedAt: now,
                    isAutoResumeContinuation: isAutoResumeContinuation,
                    guestSenderName: effectiveGuestSender
                )
                record.turns.append(turn)
                record.isRunning = true
                record.latestTurnStatus = .running
                record.settledOverride = .active
                record.unsettledAt = now
                record.updatedAt = now
                return StartTurnSnapshot(
                    turn: turn,
                    resumeSessionID: resumeSessionID,
                    resumeAtMessageID: resumeAtMessageID,
                    forkSourceSessionID: forkSourceSessionID,
                    forkResumeAtMessageID: forkResumeAtMessageID,
                    hadPreviousTurn: previousTurn != nil,
                    previousModelSelection: previousTurn?.modelSelection,
                    previousSessionID: previousSessionID,
                    rebuildReason: rebuildReason,
                    wasSettled: wasSettled
                )
            }) else {
                await sideChatActiveForkedSession?.close()
                throw OrchestrationError.threadNotFound(threadID)
            }
            mutation = committed
        } catch {
            await sideChatActiveForkedSession?.close()
            throw error
        }

        if let sideChatActiveForkedSession {
            if let existingSession = activeSessions.removeValue(forKey: threadID) {
                await existingSession.close()
            }
            activeSessions[threadID] = sideChatActiveForkedSession
        }

        let record = mutation.record
        let snapshot = mutation.result
        let turn = snapshot.turn
        let resumeSessionID = snapshot.resumeSessionID

        broadcast(.threadUpdated(record))
        broadcast(.turnStarted(threadID: record.id, turn: turn))
        if snapshot.wasSettled {
            await cascadeUnsettleDescendantReviews(of: threadID, at: turn.startedAt)
        }

        let runtimeMode = record.runtimeMode
        let task = Task { [weak self] in
            guard let self else { return }
            await self.executeTurnTask(
                threadID: threadID,
                turnID: turnID,
                prevTurnID: prevTurnID,
                prompt: providerPrompt,
                attachments: attachments,
                interactionMode: interactionMode,
                runtimeMode: runtimeMode,
                modelSelection: effectiveModelSelection,
                cwd: workingDirectory,
                resumeSessionID: resumeSessionID,
                resumeAtMessageID: snapshot.resumeAtMessageID,
                forkSourceSessionID: snapshot.forkSourceSessionID,
                forkResumeAtMessageID: snapshot.forkResumeAtMessageID,
                hadPreviousTurn: snapshot.hadPreviousTurn,
                previousModelSelection: snapshot.previousModelSelection,
                previousSessionID: snapshot.previousSessionID,
                rebuildReason: snapshot.rebuildReason
            )
        }
        let canonicalRunRoot: String = {
            let base = existingRecord.worktreePath ?? existingRecord.repoRootPath ?? workingDirectory.path
            return CanonicalPathCache.resolve(base)
        }()
        var peerThreadIDs: Set<UUID> = []
        for (peerID, var peerRun) in activeRuns where peerID != threadID && peerRun.canonicalRepoRoot == canonicalRunRoot {
            peerThreadIDs.insert(peerID)
            peerRun.concurrentPeerThreadIDs.insert(threadID)
            activeRuns[peerID] = peerRun
        }
        activeRuns[threadID] = ActiveRun(
            turnID: turnID,
            task: task,
            canonicalRepoRoot: canonicalRunRoot,
            concurrentPeerThreadIDs: peerThreadIDs
        )
        return record
    }

    private func captureTurnCheckpointIfGitRepo(
        threadID: UUID,
        turnID: UUID,
        prevTurnID: UUID?,
        cwd: URL
    ) async -> PreparedTurnCheckpoint? {
        guard let repoRoot = await Git.repositoryRoot(for: cwd),
              let snapshot = try? await checkpointService.capture(threadID: threadID, turnID: turnID, repoRoot: repoRoot) else {
            return nil
        }
        guard !Task.isCancelled else {
            await checkpointService.deleteCheckpoint(threadID: threadID, turnID: turnID)
            return nil
        }
        var prevTurnForFreeze: AgentTurnRecord?
        if let prevTurnID,
           let existing = await threadStore.thread(id: threadID),
           let prevTurn = existing.turns.first(where: { $0.id == prevTurnID }),
           prevTurn.changedFiles.contains(where: { $0.toTreeOID == nil }) {
            prevTurnForFreeze = prevTurn
        }
        let frozenPrevFiles: [TurnChangedFile]?
        let frozenRawPrevPaths: [String]?
        if let prevTurn = prevTurnForFreeze,
           let prevSnapshot = await checkpointService.snapshot(threadID: threadID, turnID: prevTurn.id),
           let strictFrozen = await checkpointService.strictChangedFiles(from: prevSnapshot, to: snapshot) {
            frozenRawPrevPaths = Self.collectRawSnapshotPaths(from: strictFrozen)
            frozenPrevFiles = await isolateSessionChangedFiles(
                strictFrozen,
                threadID: threadID,
                turnID: prevTurn.id,
                preSnapshot: prevSnapshot,
                activeRun: nil,
                turnEndOverride: prevTurn.finishedAt ?? Date()
            )
        } else {
            frozenPrevFiles = nil
            frozenRawPrevPaths = nil
        }
        return PreparedTurnCheckpoint(
            snapshotID: snapshot.id,
            prevTurnID: prevTurnForFreeze?.id,
            frozenPrevFiles: frozenPrevFiles,
            frozenRawPrevPaths: frozenRawPrevPaths
        )
    }

    private func executeTurnTask(
        threadID: UUID,
        turnID: UUID,
        prevTurnID: UUID?,
        prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String? = nil,
        forkSourceSessionID: String? = nil,
        forkResumeAtMessageID: String? = nil,
        hadPreviousTurn: Bool,
        previousModelSelection: ModelSelection?,
        previousSessionID: String?,
        rebuildReason: String?
    ) async {
        let (deltaStream, deltaContinuation) = AsyncStream<ProviderStreamDelta>.makeStream()
        let consumerTask = Task { [weak self] in
            guard let self else { return }
            for await delta in deltaStream {
                await self.applyDelta(delta, threadID: threadID, turnID: turnID)
            }
        }

        var finalStatus: AgentTurnStatus = .completed
        var thrownFailureMessage: String?

        do {
            // Capture the pre-turn Git checkpoint concurrently with session startup, then persist
            // session ID, handover metadata, checkpoint ID, and frozen previous-turn diff in ONE merged write.
            async let checkpointReady = captureTurnCheckpointIfGitRepo(
                threadID: threadID,
                turnID: turnID,
                prevTurnID: prevTurnID,
                cwd: cwd
            )
            let (session, reusedActiveSession) = try await obtainSession(
                threadID: threadID,
                cwd: cwd,
                resumeSessionID: resumeSessionID,
                resumeAtMessageID: resumeAtMessageID,
                forkSourceSessionID: forkSourceSessionID,
                forkResumeAtMessageID: forkResumeAtMessageID,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            )
            let preparedCheckpoint = await checkpointReady
            await persistPrePromptTurnSetup(
                threadID: threadID,
                turnID: turnID,
                actualSessionID: TurnHandoverInfo.normalizedNonEmpty(session.sessionID),
                reusedActiveSession: reusedActiveSession,
                resumeSessionID: resumeSessionID,
                hasPendingNativeFork: TurnHandoverInfo.normalizedNonEmpty(forkSourceSessionID) != nil,
                hadPreviousTurn: hadPreviousTurn,
                previousModelSelection: previousModelSelection,
                previousSessionID: previousSessionID,
                currentModelSelection: modelSelection,
                rebuildReason: rebuildReason,
                preparedCheckpoint: preparedCheckpoint
            )

            try Task.checkCancellation()

            try await session.sendPrompt(
                prompt,
                attachments: attachments,
                interactionMode: interactionMode,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            ) { delta in
                deltaContinuation.yield(delta)
            }
        } catch is CancellationError {
            finalStatus = .cancelled
        } catch {
            if Task.isCancelled || activeRuns[threadID]?.wasInterruptedByUser == true {
                finalStatus = .cancelled
            } else {
                thrownFailureMessage = error.localizedDescription
                finalStatus = .failed(error.localizedDescription)
            }
        }

        deltaContinuation.finish()
        await consumerTask.value

        await finalizeTurn(
            threadID: threadID,
            turnID: turnID,
            initialStatus: finalStatus,
            thrownFailureMessage: thrownFailureMessage,
            consumedForkSourceSessionID: forkSourceSessionID,
            consumedForkResumeAtMessageID: forkResumeAtMessageID
        )
    }

    private func persistPrePromptTurnSetup(
        threadID: UUID,
        turnID: UUID,
        actualSessionID: String?,
        reusedActiveSession: Bool,
        resumeSessionID: String?,
        hasPendingNativeFork: Bool = false,
        hadPreviousTurn: Bool,
        previousModelSelection: ModelSelection?,
        previousSessionID: String?,
        currentModelSelection: ModelSelection,
        rebuildReason: String?,
        preparedCheckpoint: PreparedTurnCheckpoint?
    ) async {
        let sessionWasRecreated: Bool = {
            guard hadPreviousTurn, !reusedActiveSession else { return false }
            if hasPendingNativeFork && rebuildReason == nil {
                return false
            }
            if TurnHandoverInfo.normalizedNonEmpty(resumeSessionID) == nil || rebuildReason != nil {
                return true
            }
            if let actualSessionID, let previousSessionID, actualSessionID != previousSessionID {
                return true
            }
            return false
        }()

        let resolvedHandover = hadPreviousTurn
            ? TurnHandoverInfo.resolve(
                previousModel: previousModelSelection,
                currentModel: currentModelSelection,
                sessionWasRecreated: sessionWasRecreated,
                rebuildReason: rebuildReason ?? (sessionWasRecreated ? "session_recreated" : nil)
            )
            : nil

        guard actualSessionID != nil || resolvedHandover != nil || hadPreviousTurn || preparedCheckpoint != nil else { return }
        if let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .immediate, { record -> Bool in
            var changed = false
            if let actualSessionID, record.providerSessionID != actualSessionID {
                record.providerSessionID = actualSessionID
                changed = true
            }
            if let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) {
                if let actualSessionID, record.turns[turnIdx].providerSessionID != actualSessionID {
                    record.turns[turnIdx].providerSessionID = actualSessionID
                    changed = true
                }
                if hadPreviousTurn, record.turns[turnIdx].handover != resolvedHandover {
                    record.turns[turnIdx].handover = resolvedHandover
                    changed = true
                }
                if let preparedCheckpoint, record.turns[turnIdx].checkpointID != preparedCheckpoint.snapshotID {
                    record.turns[turnIdx].checkpointID = preparedCheckpoint.snapshotID
                    changed = true
                }
            }
            if let preparedCheckpoint,
               let prevTurnID = preparedCheckpoint.prevTurnID,
               let frozenPrevFiles = preparedCheckpoint.frozenPrevFiles,
               let prevIdx = record.turns.firstIndex(where: { $0.id == prevTurnID }) {
                record.turns[prevIdx].changedFiles = frozenPrevFiles
                record.turns[prevIdx].rawSnapshotChangedPaths = preparedCheckpoint.frozenRawPrevPaths
                changed = true
            }
            return changed
        }), mutation.result {
            broadcast(.threadUpdated(mutation.record))
        }
    }

    nonisolated private static func applyRollbackOutcome(
        _ outcome: ProviderNativeRollbackOutcome,
        to record: inout AgentThreadRecord,
        fallbackReason: String
    ) {
        if let existingForkTurnID = record.forkedFromTurnID,
           !record.turns.contains(where: { $0.id == existingForkTurnID }) {
            record.forkedFromTurnID = record.turns.last?.id
        }
        record.pendingForkSourceSessionID = nil
        record.pendingForkResumeAtMessageID = nil
        switch outcome {
        case .succeeded(let updatedSessionID):
            record.providerSessionID = updatedSessionID
            record.pendingSessionRebuildReason = nil
            record.pendingNativeRollbackAssistantMessageID = nil
            record.stashedProviderSession = nil
        case .deferredResumeAt(let sessionID, let resumeAtMessageID):
            record.providerSessionID = sessionID
            record.pendingSessionRebuildReason = nil
            record.pendingNativeRollbackAssistantMessageID = resumeAtMessageID
            record.stashedProviderSession = nil
        case .unsupported:
            record.providerSessionID = nil
            record.pendingNativeRollbackAssistantMessageID = nil
            record.stashedProviderSession = nil
            if !record.turns.isEmpty {
                record.pendingSessionRebuildReason = fallbackReason
            }
        }
    }

    private func prepareSideChatForkAndContext(
        sideThread: AgentThreadRecord,
        parentThread: AgentThreadRecord?,
        effectiveModelSelection: ModelSelection,
        workingDirectory: URL
    ) async -> (
        forkedSessionID: String?,
        activeForkedSession: (any T3ProviderSession)?,
        deferredForkSourceSessionID: String?,
        deferredForkResumeAtMessageID: String?,
        boundaryTurnCount: Int?,
        usedNativeFork: Bool,
        contextBlock: String
    ) {
        guard let parentThread else {
            let block = PortableContextHandoff.buildSideChatContext(
                parentThread: nil,
                quote: sideThread.sideChatSourceQuote,
                forkBoundaryTurnCount: nil,
                usedNativeFork: false
            )
            return (nil, nil, nil, nil, nil, false, block)
        }

        // Identify the latest completed/settled turn boundary in parent thread (`latest_stable`).
        let stableTurns = parentThread.turns.prefix(while: { !$0.status.isActive })
        let boundaryCount = stableTurns.count
        let lastStableTurn = stableTurns.last
        let hasActiveTurnAfterBoundary = boundaryCount < parentThread.turns.count
        let parentIsRunning = hasActiveTurnAfterBoundary
            || parentThread.isRunning
            || isRunActive(forThreadID: parentThread.id)
        let referenceModel = lastStableTurn?.modelSelection ?? parentThread.modelSelection
        let sameProvider = referenceModel.provider == effectiveModelSelection.provider
        let sameInstance = ProviderRegistry.effectiveInstanceID(referenceModel.instanceID, for: referenceModel.provider)
            == ProviderRegistry.effectiveInstanceID(effectiveModelSelection.instanceID, for: effectiveModelSelection.provider)
        let boundaryMatchesParentProvider = referenceModel.sameProviderAndInstance(
            as: parentThread.modelSelection,
            fallbackInstanceID: parentThread.providerInstanceID
        )

        let parentMatchingStashed: AgentThreadRecord.StashedProviderSession? = {
            guard !hasActiveTurnAfterBoundary,
                  let stashed = parentThread.stashedProviderSession else {
                return nil
            }
            let stashedInstance = ProviderRegistry.effectiveInstanceID(stashed.instanceID, for: stashed.provider)
            let targetInstance = ProviderRegistry.effectiveInstanceID(effectiveModelSelection.instanceID, for: effectiveModelSelection.provider)
            guard stashed.provider == effectiveModelSelection.provider && stashedInstance == targetInstance else {
                return nil
            }
            return stashed
        }()

        let resolvedParentSessionID: String? = {
            if parentThread.pendingSessionRebuildReason == "worktree_changed" {
                return nil
            }
            if !hasActiveTurnAfterBoundary && boundaryMatchesParentProvider {
                if parentThread.pendingSessionRebuildReason != nil {
                    return nil
                }
                return TurnHandoverInfo.normalizedNonEmpty(parentThread.providerSessionID)
                    ?? TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingForkSourceSessionID)
                    ?? TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerSessionID)
            }
            if boundaryMatchesParentProvider,
               let rebuildReason = parentThread.pendingSessionRebuildReason,
               rebuildReason != TurnHandoverInfo.providerSwitchReason {
                return nil
            }
            if let stashed = parentMatchingStashed,
               let stashedSID = TurnHandoverInfo.normalizedNonEmpty(stashed.providerSessionID)
                   ?? TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID) {
                return stashedSID
            }
            if hasActiveTurnAfterBoundary && boundaryMatchesParentProvider {
                let currentParentSID = TurnHandoverInfo.normalizedNonEmpty(parentThread.providerSessionID)
                    ?? TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingForkSourceSessionID)
                if let direct = TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerSessionID),
                   let currentParentSID,
                   direct != currentParentSID {
                    // Active turn is running on a different session (e.g. native forked parent whose stable turn
                    // still records the ancestor session ID); do not pair old session ID with new session's turn ID.
                    return nil
                }
            }
            if let direct = TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerSessionID) {
                return direct
            }
            if boundaryMatchesParentProvider && parentThread.pendingSessionRebuildReason == nil {
                return TurnHandoverInfo.normalizedNonEmpty(parentThread.providerSessionID)
                    ?? TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingForkSourceSessionID)
            }
            return nil
        }()

        let parentHasPendingBoundedCursor: Bool = {
            if !hasActiveTurnAfterBoundary && boundaryMatchesParentProvider {
                return TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingForkSourceSessionID) != nil
                    || TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingNativeRollbackAssistantMessageID) != nil
            }
            if let stashed = parentMatchingStashed {
                return TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID) != nil
                    || TurnHandoverInfo.normalizedNonEmpty(stashed.pendingNativeRollbackAssistantMessageID) != nil
            }
            return false
        }()
        let effectiveNeedsBoundary = hasActiveTurnAfterBoundary || parentHasPendingBoundedCursor

        var forkedSessionID: String?
        var activeForkedSession: (any T3ProviderSession)?
        var deferredForkSourceSessionID: String?
        var deferredForkResumeAtMessageID: String?
        var usedNativeFork = false

        if boundaryCount > 0,
           sameProvider,
           sameInstance,
           let parentSessionID = resolvedParentSessionID,
           let driver = await driverLookup(effectiveModelSelection.provider),
           driver.nativeCapabilities.supportsNativeFork,
           (!parentIsRunning || driver.nativeCapabilities.supportsForkWhileRunning) {
            let boundaryTurnID = TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerTurnID)
            let boundaryAssistantMessageID: String? = {
                if parentHasPendingBoundedCursor {
                    if let stashed = parentMatchingStashed {
                        return TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkResumeAtMessageID)
                            ?? TurnHandoverInfo.normalizedNonEmpty(stashed.pendingNativeRollbackAssistantMessageID)
                            ?? TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerAssistantMessageID)
                    }
                    return TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingForkResumeAtMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(parentThread.pendingNativeRollbackAssistantMessageID)
                        ?? TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerAssistantMessageID)
                }
                return TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerAssistantMessageID)
            }()
            let nextUserMessageID: String? = hasActiveTurnAfterBoundary
                ? TurnHandoverInfo.normalizedNonEmpty(parentThread.turns[boundaryCount].providerTurnID)
                : nil
            let canHonorBoundary: Bool = {
                if !effectiveNeedsBoundary { return true }
                guard driver.nativeCapabilities.supportsNativeForkFromTurn else { return false }
                if parentHasPendingBoundedCursor {
                    return boundaryAssistantMessageID != nil || boundaryTurnID != nil
                }
                return boundaryTurnID != nil || boundaryAssistantMessageID != nil || nextUserMessageID != nil
            }()
            if canHonorBoundary {
                let baseConfig = await configLookup(effectiveModelSelection.provider, effectiveModelSelection.instanceID)
                let config = await enrichConfigWithCLIEnvironment(baseConfig, threadID: sideThread.id, projectID: sideThread.projectID)
                if let outcome = try? await driver.forkThreadSession(
                    config: config,
                    cwd: workingDirectory,
                    sourceSessionID: parentSessionID,
                    boundaryTurnID: boundaryTurnID,
                    boundaryAssistantMessageID: boundaryAssistantMessageID,
                    nextUserMessageID: nextUserMessageID,
                    isForkingFromEarlierTurn: effectiveNeedsBoundary,
                    turnsAfterBoundaryCount: max(0, parentThread.turns.count - boundaryCount),
                    isSourceRunning: parentIsRunning,
                    runtimeMode: sideThread.runtimeMode,
                    modelSelection: effectiveModelSelection
                ) {
                    switch outcome {
                    case .session(let forked):
                        let sid = forked.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !sid.isEmpty && sid != parentSessionID {
                            activeForkedSession = forked
                            forkedSessionID = sid
                            usedNativeFork = true
                        } else {
                            await forked.close()
                        }
                    case .deferredResumeFork(let srcSID, let resumeAtID):
                        let cleanSID = srcSID.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanSID.isEmpty {
                            deferredForkSourceSessionID = cleanSID
                            deferredForkResumeAtMessageID = TurnHandoverInfo.normalizedNonEmpty(resumeAtID)
                            usedNativeFork = true
                        }
                    case .unsupported:
                        break
                    }
                }
            }
        }

        let block = PortableContextHandoff.buildSideChatContext(
            parentThread: parentThread,
            quote: sideThread.sideChatSourceQuote,
            forkBoundaryTurnCount: boundaryCount,
            usedNativeFork: usedNativeFork
        )
        return (
            forkedSessionID,
            activeForkedSession,
            deferredForkSourceSessionID,
            deferredForkResumeAtMessageID,
            boundaryCount,
            usedNativeFork,
            block
        )
    }

    private func obtainSession(
        threadID: UUID,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String? = nil,
        forkSourceSessionID: String? = nil,
        forkResumeAtMessageID: String? = nil,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection
    ) async throws -> (session: any T3ProviderSession, reusedActiveSession: Bool) {
        if let existing = activeSessions[threadID], existing.provider == modelSelection.provider {
            if await existing.isAlive {
                return (existing, true)
            }
            activeSessions.removeValue(forKey: threadID)
            await existing.close()
        }
        if let stale = activeSessions.removeValue(forKey: threadID) {
            await stale.close()
        }
        guard let driver = await driverLookup(modelSelection.provider) else {
            throw OrchestrationError.providerUnavailable(modelSelection.provider)
        }
        let baseConfig = await configLookup(modelSelection.provider, modelSelection.instanceID)
        let threadProjectID = await threadStore.thread(id: threadID)?.projectID
        let config = await enrichConfigWithCLIEnvironment(baseConfig, threadID: threadID, projectID: threadProjectID)
        let session: any T3ProviderSession
        if let forkSourceSessionID, !forkSourceSessionID.isEmpty {
            guard let forked = try await driver.forkSession(
                config: config,
                cwd: cwd,
                sourceSessionID: forkSourceSessionID,
                boundaryTurnID: nil,
                boundaryAssistantMessageID: forkResumeAtMessageID,
                nextUserMessageID: nil,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            ) else {
                throw ProviderDriverError.protocolError(
                    modelSelection.provider,
                    detail: "Failed to initialize deferred native fork session from source session \(forkSourceSessionID)"
                )
            }
            let initialForkedSID = forked.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !initialForkedSID.isEmpty && initialForkedSID == forkSourceSessionID {
                await forked.close()
                throw ProviderDriverError.protocolError(
                    modelSelection.provider,
                    detail: "Native deferred fork returned the source session ID instead of a distinct session"
                )
            }
            session = forked
        } else if let resumeAtMessageID, !resumeAtMessageID.isEmpty {
            session = try await driver.startSession(
                config: config,
                cwd: cwd,
                resumeSessionID: resumeSessionID,
                resumeAtMessageID: resumeAtMessageID,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            )
        } else {
            session = try await sessionFactory(
                driver,
                config,
                cwd,
                resumeSessionID,
                runtimeMode,
                modelSelection
            )
        }
        activeSessions[threadID] = session
        return (session, false)
    }

    private func applyDelta(_ delta: ProviderStreamDelta, threadID: UUID, turnID: UUID) async {
        if case .subagentUpdated(let payload) = delta {
            await handleSubagentUpdated(payload, parentThreadID: threadID, parentTurnID: turnID)
            return
        }
        if case .subagentChildEvent(let subagentID, let childSessionID, let event) = delta {
            await handleSubagentChildEvent(
                subagentID: subagentID,
                childSessionID: childSessionID,
                event: event,
                parentThreadID: threadID,
                parentTurnID: turnID
            )
            return
        }

        // Pre-register runtime request kind BEFORE awaiting persistence so concurrent `awaitRuntimeRequestResolution`
        // and `resolveRuntimeRequest` never race on a missing `pendingRequests` entry.
        switch delta {
        case .permissionRequested(let id, _, _, _, _, _):
            let key = RequestKey(threadID: threadID, requestID: id)
            if resolvedRequests[key] == nil {
                if pendingRequests[key] == nil {
                    pendingRequests[key] = PendingRuntimeRequest(turnID: turnID, kind: .permission, waiters: [])
                } else {
                    pendingRequests[key]?.kind = .permission
                }
            }
        case .userInputRequested(let id, _, _):
            let key = RequestKey(threadID: threadID, requestID: id)
            if resolvedRequests[key] == nil {
                if pendingRequests[key] == nil {
                    pendingRequests[key] = PendingRuntimeRequest(turnID: turnID, kind: .userInput, waiters: [])
                } else {
                    pendingRequests[key]?.kind = .userInput
                }
            }
        default:
            break
        }

        let initialThinkingStartedAt = activeRuns[threadID]?.thinkingStartedAt ?? activeExternalRuns[threadID]?.thinkingStartedAt
        let initialFirstTokenAt = activeRuns[threadID]?.firstTokenAt ?? activeExternalRuns[threadID]?.firstTokenAt
        let toolStartTimes = activeRuns[threadID]?.toolCallStartTimes ?? activeExternalRuns[threadID]?.toolCallStartTimes ?? [:]
        let existingStopReason = activeRuns[threadID]?.reportedStopReason ?? activeExternalRuns[threadID]?.reportedStopReason

        guard let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .debounced, { record -> TurnDeltaApplicationEffect? in
            guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                return nil
            }
            let now = Date()
            var turn = record.turns[turnIdx]
            let effect = turn.apply(
                delta: delta,
                now: now,
                thinkingStartedAt: initialThinkingStartedAt,
                firstTokenAt: initialFirstTokenAt,
                toolStartTimes: toolStartTimes,
                existingStopReason: existingStopReason
            )

            switch delta {
            case .sessionStarted(let sessionID, _):
                let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    record.providerSessionID = trimmed
                    if turnIdx > 0 {
                        let prevTurn = record.turns[turnIdx - 1]
                        let isExpectedNativeForkSessionTransition: Bool = {
                            guard record.usedNativeFork == true,
                                  let forkTurnID = record.forkedFromTurnID,
                                  prevTurn.id == forkTurnID else {
                                return false
                            }
                            if let prevModel = prevTurn.modelSelection,
                               let currModel = turn.modelSelection {
                                return prevModel.sameProviderAndInstance(
                                    as: currModel,
                                    fallbackInstanceID: record.providerInstanceID
                                )
                            }
                            return true
                        }()
                        if !isExpectedNativeForkSessionTransition,
                           let prevSessionID = TurnHandoverInfo.normalizedNonEmpty(prevTurn.providerSessionID),
                           prevSessionID != trimmed,
                           turn.handover == nil || turn.handover?.kind == .modelSwitch {
                            turn.handover = TurnHandoverInfo.resolve(
                                previousModel: prevTurn.modelSelection,
                                currentModel: turn.modelSelection,
                                sessionWasRecreated: true,
                                rebuildReason: turn.handover?.reason ?? "session_recreated"
                            )
                        }
                    }
                }

            case .permissionRequested, .userInputRequested:
                record.latestTurnStatus = .waitingApproval
                record.settledOverride = .active
                record.unsettledAt = now

            case .swarmBoardUpdated(let boardState):
                record.swarmBoardState = boardState

            default:
                break
            }

            record.turns[turnIdx] = turn
            record.updatedAt = now
            return effect
        }), let effect = mutation.result else {
            return
        }

        if var run = activeRuns[threadID], run.turnID == turnID {
            run.thinkingStartedAt = effect.thinkingStartedAt
            run.firstTokenAt = effect.firstTokenAt
            if let startedID = effect.startedToolID, let startedAt = effect.startedToolAt,
               run.toolCallStartTimes[startedID] == nil {
                run.toolCallStartTimes[startedID] = startedAt
            }
            if let stopReason = effect.reportedStopReason {
                run.reportedStopReason = stopReason
            }
            if let failure = effect.reportedFailure {
                run.reportedFailure = failure
            }
            activeRuns[threadID] = run
        } else if var extRun = activeExternalRuns[threadID], extRun.turnID == turnID {
            extRun.thinkingStartedAt = effect.thinkingStartedAt
            extRun.firstTokenAt = effect.firstTokenAt
            if let startedID = effect.startedToolID, let startedAt = effect.startedToolAt,
               extRun.toolCallStartTimes[startedID] == nil {
                extRun.toolCallStartTimes[startedID] = startedAt
            }
            if let stopReason = effect.reportedStopReason {
                extRun.reportedStopReason = stopReason
            }
            if let failure = effect.reportedFailure {
                extRun.reportedFailure = failure
            }
            activeExternalRuns[threadID] = extRun
        }

        let updatedRecord = mutation.record
        broadcast(.turnDelta(threadID: threadID, turnID: turnID, delta: delta))
        if case .toolCallUpdated(let callID, let updatedTitle, let status, _, _) = delta {
            let turnItems = updatedRecord.turns.first(where: { $0.id == turnID })?.items ?? []
            if Self.shouldRefreshChangedFilesForToolUpdate(
                callID: callID,
                updatedTitle: updatedTitle,
                status: status,
                in: turnItems
            ) {
                scheduleLiveChangedFilesRefresh(threadID: threadID, turnID: turnID)
            }
        }
        if let opened = effect.openedRequest {
            try? await threadStore.flush(id: threadID)
            broadcast(.runtimeRequestOpened(
                threadID: threadID,
                turnID: turnID,
                requestID: opened.requestID,
                title: opened.title,
                detail: opened.detail,
                questions: opened.questions
            ))
            broadcast(.threadUpdated(updatedRecord))
            await notifyDirect(
                thread: updatedRecord,
                turnID: turnID,
                kind: opened.kind == .userInput ? .userInputRequested : .approvalRequested,
                message: opened.title
            )
        }
    }

    private static func shouldRefreshChangedFilesForToolUpdate(
        callID: String,
        updatedTitle: String?,
        status: ToolCallStatus,
        in items: [AgentTurnItem]
    ) -> Bool {
        guard status.isTerminal else { return false }
        let matchedTool = items.last(where: {
            if case .toolCall(let existingID, _, _, _, _, _, _, _) = $0.kind {
                return existingID == callID
            }
            return false
        })
        let toolKind: String?
        let toolTitle: String
        if case .toolCall(_, let itemTitle, let itemKind, _, _, _, _, _) = matchedTool?.kind {
            toolKind = itemKind
            toolTitle = itemTitle
        } else {
            toolKind = nil
            toolTitle = updatedTitle ?? ""
        }
        return !SessionFileAttribution.isKnownReadOnlyTool(kind: toolKind, title: toolTitle)
    }

    private func isolateSessionChangedFiles(
        _ rawChangedFiles: [TurnChangedFile],
        threadID: UUID,
        turnID: UUID,
        preSnapshot: CheckpointSnapshot?,
        activeRun: ActiveRun?,
        turnEndOverride: Date? = nil,
        abortIfCancelled: Bool = false
    ) async -> [TurnChangedFile] {
        await isolateSessionChangedFilesWithContext(
            rawChangedFiles,
            threadID: threadID,
            turnID: turnID,
            preSnapshot: preSnapshot,
            activeRun: activeRun,
            turnEndOverride: turnEndOverride,
            abortIfCancelled: abortIfCancelled
        ).files
    }

    private func isolateSessionChangedFilesWithContext(
        _ rawChangedFiles: [TurnChangedFile],
        threadID: UUID,
        turnID: UUID,
        preSnapshot: CheckpointSnapshot?,
        activeRun: ActiveRun?,
        turnEndOverride: Date? = nil,
        abortIfCancelled: Bool = false
    ) async -> (files: [TurnChangedFile], isReadOnlyContextArtifact: Bool) {
        guard !rawChangedFiles.isEmpty, let preSnapshot else {
            return (rawChangedFiles, false)
        }
        guard let selfThread = await threadStore.thread(id: threadID),
              let selfTurn = selfThread.turns.first(where: { $0.id == turnID }) else {
            return (rawChangedFiles, false)
        }
        let repoURL = URL(fileURLWithPath: preSnapshot.repoRootPath, isDirectory: true)
        let canonicalSnapRoot = CanonicalPathCache.resolve(preSnapshot.repoRootPath)
        let turnStart = selfTurn.startedAt
        let turnEnd = turnEndOverride ?? Date()

        let indexEntries = await threadStore.indexEntries(includeArchived: true)
        let indexEntriesByID = Dictionary(uniqueKeysWithValues: indexEntries.map { ($0.id, $0) })
        var directChildrenByParent: [UUID: [UUID]] = [:]
        for entry in indexEntries {
            if let parentID = entry.parentThreadID {
                directChildrenByParent[parentID, default: []].append(entry.id)
            }
            if let spawnedByID = entry.spawnedByThreadID, spawnedByID != entry.parentThreadID {
                directChildrenByParent[spawnedByID, default: []].append(entry.id)
            }
        }

        let explicitChildThreadIDs = Set(selfTurn.items.compactMap { item -> UUID? in
            if case .subagent(_, _, _, _, _, _, _, _, _, let cid, _, _, _) = item.kind {
                return cid
            }
            return nil
        })
        var subagentChildIDs = explicitChildThreadIDs
        for (key, cid) in subagentChildThreadIDs where key.parentThreadID == threadID {
            if let mappedTurnID = subagentChildTurnIDs[cid] {
                if mappedTurnID == turnID {
                    subagentChildIDs.insert(cid)
                }
            } else {
                subagentChildIDs.insert(cid)
            }
        }

        // Collect CLI-spawned child sessions (`spawnedByThreadID`) in the same repo/worktree and transitive descendants.
        func isSameRepoSpawnedEntry(_ id: UUID) -> Bool {
            guard let entry = indexEntriesByID[id] else { return true }
            guard entry.origin != .subagent && entry.spawnedByThreadID != nil else { return true }
            return SessionFileAttribution.belongsToCanonicalRepoRoot(
                worktreePath: entry.worktreePath,
                repoRootPath: entry.repoRootPath,
                canonicalRepoRoot: canonicalSnapRoot
            )
        }

        var descendantThreadIDs = subagentChildIDs
        var bfsQueue: [UUID] = Array(subagentChildIDs)
        for directID in directChildrenByParent[threadID] ?? [] where directID != threadID {
            guard isSameRepoSpawnedEntry(directID) else { continue }
            if descendantThreadIDs.insert(directID).inserted {
                bfsQueue.append(directID)
            }
        }
        var bfsIdx = 0
        while bfsIdx < bfsQueue.count {
            let current = bfsQueue[bfsIdx]
            bfsIdx += 1
            for next in directChildrenByParent[current] ?? [] where next != threadID {
                guard isSameRepoSpawnedEntry(next) else { continue }
                if descendantThreadIDs.insert(next).inserted {
                    bfsQueue.append(next)
                }
            }
        }

        var childThreads: [AgentThreadRecord] = []
        for cid in descendantThreadIDs {
            if abortIfCancelled, Task.isCancelled { return ([], false) }
            guard let child = await threadStore.thread(id: cid) else { continue }
            if subagentChildIDs.contains(cid) && child.spawnedByThreadID == nil {
                let isExplicit = explicitChildThreadIDs.contains(cid)
                let belongsToTurn = subagentChildTurnIDs[cid] == turnID
                let withinTurnWindow = child.createdAt <= turnEnd && (child.updatedAt >= turnStart || child.createdAt >= turnStart)
                if isExplicit || (belongsToTurn && child.createdAt <= turnEnd) || (subagentChildTurnIDs[cid] == nil && withinTurnWindow) {
                    childThreads.append(child)
                }
            } else {
                if child.origin != .subagent && child.spawnedByThreadID != nil {
                    guard SessionFileAttribution.belongsToCanonicalRepoRoot(
                        worktreePath: child.worktreePath,
                        repoRootPath: child.repoRootPath,
                        canonicalRepoRoot: canonicalSnapRoot
                    ) else {
                        continue
                    }
                }
                let overlappingTurns = child.turns.filter { childTurn in
                    if childTurn.finishedAt == nil
                        && !child.isRunning
                        && !childTurn.status.isActive
                        && activeRuns[child.id] == nil {
                        return false
                    }
                    let childEnd = childTurn.finishedAt ?? turnEnd
                    return childTurn.startedAt <= turnEnd && childEnd >= turnStart
                }
                if !overlappingTurns.isEmpty {
                    var scopedChild = child
                    scopedChild.turns = overlappingTurns
                    childThreads.append(scopedChild)
                }
            }
        }
        let selfAttribution = SessionFileAttribution.analyze(
            items: selfTurn.items,
            childThreads: childThreads,
            repoRoot: repoURL
        )

        // Context artifact sessions (`.review` / `.grouping`) keep their own explicit edits or shell edits,
        // while pure read-only / control turns never absorb concurrent peer modifications.
        let isReadOnlyContextArtifact = selfThread.origin.isContextArtifactOrigin
            && selfAttribution.editedPaths.isEmpty
            && !selfAttribution.hasUnresolvedEditTools
            && !selfAttribution.hasShellCommands
        if isReadOnlyContextArtifact {
            return ([], true)
        }

        let explicitPeerIDs = activeRun?.concurrentPeerThreadIDs ?? []
        var peerExcludedPaths: Set<String> = []
        var hasOverlappingPeers = false
        var exemptReviewAndDescendantIDs: Set<UUID> = []

        // Pre-pass `.review` threads regardless of `indexEntries` order so source-linked read-only reviews
        // and all of their transitive subagent/CLI-spawned descendants are exempted uniformly.
        for entry in indexEntries
        where entry.origin == .review
            && entry.id != threadID
            && !descendantThreadIDs.contains(entry.id)
            && entry.parentThreadID != threadID
            && entry.spawnedByThreadID != threadID {
            if abortIfCancelled, Task.isCancelled { return ([], false) }
            let isExplicitPeer = explicitPeerIDs.contains(entry.id)
            if !isExplicitPeer {
                let sameRoot = SessionFileAttribution.belongsToCanonicalRepoRoot(
                    worktreePath: entry.worktreePath,
                    repoRootPath: entry.repoRootPath,
                    canonicalRepoRoot: canonicalSnapRoot
                )
                guard sameRoot else { continue }
                let mayOverlap = entry.isRunning || activeRuns[entry.id] != nil || entry.updatedAt >= turnStart
                guard mayOverlap else { continue }
            }
            guard let reviewThread = await threadStore.thread(id: entry.id),
                  reviewThread.origin == .review,
                  reviewThread.reviewMetadata?.sourceThreadID == threadID else {
                continue
            }
            let reviewDescendants = await loadTransitiveDescendantThreads(
                for: reviewThread,
                excludingIDs: Set([threadID]).union(descendantThreadIDs),
                canonicalRepoRoot: canonicalSnapRoot,
                directChildrenByParent: directChildrenByParent
            )
            if SessionFileAttribution.isSourceLinkedReadOnlyReview(
                reviewThread,
                childThreads: reviewDescendants,
                forSourceThreadID: threadID,
                repoRoot: repoURL
            ) {
                exemptReviewAndDescendantIDs.insert(reviewThread.id)
                for child in reviewDescendants {
                    exemptReviewAndDescendantIDs.insert(child.id)
                }
            }
        }

        // Filter candidates strictly via lightweight `indexEntries` so historical threads across other repos
        // or earlier dates are never decoded from disk.
        for entry in indexEntries
        where entry.id != threadID
            && !descendantThreadIDs.contains(entry.id)
            && !exemptReviewAndDescendantIDs.contains(entry.id)
            && entry.parentThreadID != threadID
            && entry.spawnedByThreadID != threadID {
            if abortIfCancelled, Task.isCancelled { return ([], false) }
            let isExplicitPeer = explicitPeerIDs.contains(entry.id)
            if !isExplicitPeer {
                let sameRoot = SessionFileAttribution.belongsToCanonicalRepoRoot(
                    worktreePath: entry.worktreePath,
                    repoRootPath: entry.repoRootPath,
                    canonicalRepoRoot: canonicalSnapRoot
                )
                guard sameRoot else { continue }
                let mayOverlap = entry.isRunning || activeRuns[entry.id] != nil || entry.updatedAt >= turnStart
                guard mayOverlap else { continue }
            }

            guard let other = await threadStore.thread(id: entry.id) else { continue }
            if other.parentThreadID == threadID
                || other.spawnedByThreadID == threadID
                || exemptReviewAndDescendantIDs.contains(other.id) {
                continue
            }

            for peerTurn in other.turns {
                if peerTurn.finishedAt == nil && !other.isRunning && !peerTurn.status.isActive && activeRuns[other.id] == nil {
                    continue
                }
                let peerEnd = peerTurn.finishedAt ?? turnEnd
                let overlaps = peerTurn.startedAt <= turnEnd && peerEnd >= turnStart
                guard overlaps || (isExplicitPeer && peerEnd >= turnStart) else {
                    continue
                }
                let peerAttr = SessionFileAttribution.analyze(items: peerTurn.items, repoRoot: repoURL)
                let peerHasPotentialEdits = !peerAttr.editedPaths.isEmpty
                    || peerAttr.hasUnresolvedEditTools
                    || peerAttr.hasShellCommands
                    || !peerTurn.changedFiles.isEmpty
                guard peerHasPotentialEdits else {
                    continue
                }
                hasOverlappingPeers = true
                peerExcludedPaths.formUnion(peerAttr.editedPaths)
                let peerTurnSettled = peerTurn.finishedAt != nil && !peerTurn.status.isActive
                if !peerTurn.changedFiles.isEmpty && (peerAttr.editedPaths.isEmpty || peerTurnSettled) {
                    for file in peerTurn.changedFiles {
                        peerExcludedPaths.insert(file.path)
                        if let oldPath = file.oldPath, !oldPath.isEmpty {
                            peerExcludedPaths.insert(oldPath)
                        }
                    }
                }
            }
        }

        let filtered = SessionFileAttribution.filterChangedFiles(
            rawChangedFiles,
            selfAttribution: selfAttribution,
            peerExcludedPaths: peerExcludedPaths,
            hasOverlappingPeerRuns: hasOverlappingPeers
        )
        return (filtered, false)
    }

    private func scheduleLiveChangedFilesRefresh(threadID: UUID, turnID: UUID) {
        guard activeRuns[threadID]?.turnID == turnID else { return }
        liveChangedFilesRefreshTasks[threadID]?.cancel()
        liveChangedFilesRefreshTasks[threadID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self else { return }
            await self.performLiveChangedFilesRefresh(threadID: threadID, turnID: turnID)
        }
    }

    nonisolated private static func collectRawSnapshotPaths(from files: [TurnChangedFile]) -> [String] {
        var paths: Set<String> = []
        paths.reserveCapacity(files.count)
        for file in files {
            paths.insert(file.path)
            if let old = file.oldPath, !old.isEmpty {
                paths.insert(old)
            }
        }
        return paths.sorted()
    }

    private func performLiveChangedFilesRefresh(threadID: UUID, turnID: UUID) async {
        guard activeRuns[threadID]?.turnID == turnID,
              let preSnapshot = await checkpointService.snapshot(threadID: threadID, turnID: turnID) else {
            return
        }
        let rawChangedFiles = await checkpointService.changedFiles(from: preSnapshot, to: nil)
        guard !Task.isCancelled, activeRuns[threadID]?.turnID == turnID else { return }
        let computedChangedFiles = await isolateSessionChangedFiles(
            rawChangedFiles,
            threadID: threadID,
            turnID: turnID,
            preSnapshot: preSnapshot,
            activeRun: activeRuns[threadID],
            abortIfCancelled: true
        )
        guard !Task.isCancelled, activeRuns[threadID]?.turnID == turnID else { return }
        guard let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .debounced, { record -> Bool in
            guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }),
                  record.turns[turnIdx].status.isActive,
                  record.turns[turnIdx].changedFiles != computedChangedFiles else {
                return false
            }
            record.turns[turnIdx].changedFiles = computedChangedFiles
            record.updatedAt = Date()
            return true
        }), mutation.result else {
            return
        }
        guard !Task.isCancelled, activeRuns[threadID]?.turnID == turnID else { return }
        broadcast(.threadUpdated(mutation.record))
    }

    private func finalizeTurn(
        threadID: UUID,
        turnID: UUID,
        initialStatus: AgentTurnStatus,
        thrownFailureMessage: String?,
        consumedForkSourceSessionID: String? = nil,
        consumedForkResumeAtMessageID: String? = nil
    ) async {
        if forceReconnectedTurnIDs.remove(turnID) != nil {
            if activeRuns[threadID] == nil || activeRuns[threadID]?.turnID == turnID {
                liveChangedFilesRefreshTasks.removeValue(forKey: threadID)?.cancel()
            }
            return
        }
        liveChangedFilesRefreshTasks.removeValue(forKey: threadID)?.cancel()
        let preSnapshot = await checkpointService.snapshot(threadID: threadID, turnID: turnID)
        let rawChangedFiles: [TurnChangedFile]
        let rawSnapshotPaths: [String]?
        if let snap = preSnapshot {
            if let outcome = await checkpointService.capturePostTurnSnapshotIfChanged(since: snap) {
                switch outcome {
                case .unchanged:
                    rawChangedFiles = []
                    rawSnapshotPaths = []
                case .snapshot(let postSnap):
                    if let strictFiles = await checkpointService.strictChangedFiles(from: snap, toPostTurn: postSnap) {
                        rawChangedFiles = strictFiles
                        rawSnapshotPaths = Self.collectRawSnapshotPaths(from: strictFiles)
                    } else {
                        rawChangedFiles = await checkpointService.changedFiles(from: snap, toPostTurn: postSnap)
                        rawSnapshotPaths = nil
                    }
                }
            } else {
                // Post-turn snapshot failed; keep `rawSnapshotPaths = nil` because `to: nil` cannot
                // verify pre-existing untracked files or guarantee Git diff completeness.
                rawChangedFiles = await checkpointService.changedFiles(from: snap, to: nil)
                rawSnapshotPaths = nil
            }
        } else {
            rawChangedFiles = []
            rawSnapshotPaths = nil
        }

        let currentRunSnapshot = activeRuns[threadID]
        let isolation = await isolateSessionChangedFilesWithContext(
            rawChangedFiles,
            threadID: threadID,
            turnID: turnID,
            preSnapshot: preSnapshot,
            activeRun: currentRunSnapshot
        )
        let computedChangedFiles = isolation.files

        // Check again before acquiring the gate: if `.forceReconnectThread` ran during post-turn
        // Git snapshot collection, exit immediately without contending on `threadGates[threadID]`.
        if forceReconnectedTurnIDs.remove(turnID) != nil {
            return
        }

        // Acquire per-thread gate before removing `activeRuns[threadID]` and persisting final state so
        // concurrent `.steerActive` / `.dispatchMessage` / `.rollback` never see an empty-window gap.
        let ownsGate = await acquireThreadGate(threadID, isFinalize: true)
        defer {
            if ownsGate {
                releaseThreadGate(threadID)
            }
        }

        // Re-check after awaiting `acquireThreadGate`: if `.forceReconnectThread` ran while we were
        // capturing post-turn snapshots, bail out without touching a newer run's active state.
        if forceReconnectedTurnIDs.remove(turnID) != nil {
            return
        }

        let run: ActiveRun?
        if activeRuns[threadID]?.turnID == turnID {
            run = activeRuns.removeValue(forKey: threadID)
        } else {
            run = nil
        }
        let wasInterrupted = run?.wasInterruptedByUser == true
        cancelPendingRequests(for: threadID, decision: .cancel)
        pruneResolvedRequests(for: threadID)

        let capturedThinkingStartedAt = run?.thinkingStartedAt
        let capturedFirstTokenAt = run?.firstTokenAt
        let capturedReportedFailure = run?.reportedFailure
        let capturedReportedStopReason = run?.reportedStopReason

        guard let mutation = try? await threadStore.mutateReturning(id: threadID, { record -> (AgentTurnRecord, AgentTurnStatus, QueuedThreadMessage?, [(subagentID: String, childThreadID: UUID?)])? in
            guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                if record.isRunning {
                    record.isRunning = false
                }
                if let lastStatus = record.latestTurnStatus, lastStatus.isActive {
                    record.latestTurnStatus = .cancelled
                }
                if let boardState = record.swarmBoardState, boardState.needsFinalization {
                    record.swarmBoardState = boardState.finalizedForEndedSession()
                }
                return nil
            }

            var turn = record.turns[turnIdx]
            var mutableThinkingStart = capturedThinkingStartedAt
            let finishedAt = Date()
            turn.closeActiveThinking(thinkingStartedAt: &mutableThinkingStart, now: finishedAt)

            let resolvedStatus: AgentTurnStatus
            if wasInterrupted || initialStatus == .cancelled {
                resolvedStatus = .cancelled
            } else if let failure = capturedReportedFailure {
                resolvedStatus = .failed(failure)
            } else if case .failed(let message) = initialStatus {
                if !turn.items.contains(where: { if case .error = $0.kind { return true }; return false }) {
                    turn.items.append(AgentTurnItem(kind: .error(thrownFailureMessage ?? message)))
                }
                resolvedStatus = .failed(message)
            } else {
                resolvedStatus = .completed
            }

            turn.finishedAt = finishedAt
            turn.status = resolvedStatus
            turn.changedFiles = computedChangedFiles
            turn.rawSnapshotChangedPaths = (isolation.isReadOnlyContextArtifact && computedChangedFiles.isEmpty)
                ? []
                : rawSnapshotPaths

            let computedTTFT = capturedFirstTokenAt.map { max(0, Int($0.timeIntervalSince(turn.startedAt) * 1000)) }
            let toolCallsCount = turn.countUniqueToolCalls()
            let elapsedMs = max(0, Int(finishedAt.timeIntervalSince(turn.startedAt) * 1000))
            if var trace = turn.trace {
                if trace.toolCallsCount == 0 { trace.toolCallsCount = toolCallsCount }
                if trace.durationMs == nil { trace.durationMs = elapsedMs }
                if trace.stopReason == nil { trace.stopReason = capturedReportedStopReason }
                if trace.firstTokenLatencyMs == nil { trace.firstTokenLatencyMs = computedTTFT }
                turn.trace = trace
            } else if toolCallsCount > 0 || capturedReportedStopReason != nil || computedTTFT != nil {
                turn.trace = MessageTraceUsage(
                    toolCallsCount: toolCallsCount,
                    stepsCount: max(1, toolCallsCount),
                    durationMs: elapsedMs,
                    stopReason: capturedReportedStopReason,
                    firstTokenLatencyMs: computedTTFT
                )
            }

            let activeSubagentRefs: [(subagentID: String, childThreadID: UUID?)] = turn.items.compactMap { item in
                if case let .subagent(id, _, _, _, _, status, _, _, _, childThreadID, _, _, _) = item.kind,
                   status.isActive {
                    return (subagentID: id, childThreadID: childThreadID)
                }
                return nil
            }
            turn.cancelActiveItems(at: finishedAt)
            record.turns[turnIdx] = turn
            record.isRunning = false
            record.latestTurnStatus = resolvedStatus
            if !record.isMuted || resolvedStatus.isFailed {
                record.hasUnread = true
            }
            record.questionDraftsByRequestID.removeAll()
            if let boardState = record.swarmBoardState, boardState.needsFinalization {
                record.swarmBoardState = boardState.finalizedForEndedSession()
            }
            if resolvedStatus.isFailed {
                record.settledOverride = .active
                record.unsettledAt = finishedAt
            }
            if (resolvedStatus.isFailed || resolvedStatus == .cancelled),
               let consumedForkSource = TurnHandoverInfo.normalizedNonEmpty(consumedForkSourceSessionID),
               TurnHandoverInfo.normalizedNonEmpty(record.providerSessionID) == nil,
               TurnHandoverInfo.normalizedNonEmpty(record.pendingForkSourceSessionID) == nil {
                record.pendingForkSourceSessionID = consumedForkSource
                record.pendingForkResumeAtMessageID = TurnHandoverInfo.normalizedNonEmpty(consumedForkResumeAtMessageID)
            }
            record.updatedAt = finishedAt
            if var meta = record.subagentMetadata {
                switch resolvedStatus {
                case .completed:
                    meta.status = .completed
                    meta.finishedAt = finishedAt
                case .failed(let message):
                    meta.status = .failed
                    meta.errorMessage = message
                    meta.finishedAt = finishedAt
                case .cancelled:
                    meta.status = .cancelled
                    meta.finishedAt = finishedAt
                case .running, .waitingApproval:
                    break
                }
                record.subagentMetadata = meta
            }

            // Peek (do NOT pop yet!) the next queued follow-up message so it is never lost if `startTurn` fails or throws.
            let nextQueued: QueuedThreadMessage? = (resolvedStatus == .completed && !wasInterrupted)
                ? record.queuedMessages.first
                : nil
            return (turn, resolvedStatus, nextQueued, activeSubagentRefs)
        }), let result = mutation.result else {
            return
        }

        let record = mutation.record
        let turn = result.0
        let resolvedStatus = result.1
        let nextQueued = result.2
        let activeSubagentRefs = result.3

        // Evict and close failed, cancelled, or disconnected sessions so subsequent turns never reuse a broken process.
        if let activeSession = activeSessions[threadID] {
            let shouldEvictSession: Bool
            if resolvedStatus.isFailed || resolvedStatus == .cancelled || wasInterrupted {
                shouldEvictSession = true
            } else {
                shouldEvictSession = !(await activeSession.isAlive)
            }
            if shouldEvictSession {
                activeSessions.removeValue(forKey: threadID)
                await activeSession.close()
            }
        }

        if !activeSubagentRefs.isEmpty {
            await cancelStillActiveSubagents(
                activeSubagentRefs,
                parentThreadID: threadID,
                at: turn.finishedAt ?? Date()
            )
        }

        broadcast(.turnFinished(threadID: threadID, turn: turn))
        broadcast(.threadUpdated(record))

        if !turn.isFromGuestShare {
            switch resolvedStatus {
            case .completed:
                if !record.isMuted {
                    let summary = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
                    await notifyDirect(
                        thread: record,
                        turnID: turnID,
                        kind: .completed,
                        message: summary.isEmpty ? "Turn completed" : String(summary.prefix(240))
                    )
                }
            case .failed(let errorMessage):
                await notifyDirect(
                    thread: record,
                    turnID: turnID,
                    kind: .failed,
                    message: errorMessage
                )
            case .cancelled, .running, .waitingApproval:
                break
            }
        }

        if nextQueued != nil, !AppEnvironment.isAppStore, !wasInterrupted {
            // Drain queue in a loop so dropping any over-ceiling queued agent message still advances
            // to subsequent valid user/agent messages instead of stranding the queue.
            while let freshRecord = await threadStore.thread(id: threadID),
                  !freshRecord.isArchived,
                  !freshRecord.isRunning,
                  activeRuns[threadID] == nil,
                  let candidate = freshRecord.queuedMessages.first {
                if let cap = candidate.maxAllowedRuntimeMode, freshRecord.runtimeMode.exceeds(cap) {
                    _ = try? await updateThread(id: threadID) { record in
                        record.queuedMessages.removeAll { $0.id == candidate.id }
                    }
                    continue
                }
                let transition = await prepareTurnModelTransition(
                    threadID: threadID,
                    snapshot: freshRecord,
                    requestedSelection: candidate.modelSelection
                )
                // `consumeQueuedMessageID` atomically removes `candidate` ONLY when `startTurn` succeeds.
                _ = try? await startTurn(
                    on: freshRecord,
                    text: candidate.text,
                    attachments: candidate.attachments,
                    composerContext: candidate.composerContext,
                    interactionMode: candidate.interactionMode,
                    modelSelection: transition.effectiveSelection,
                    clientMessageID: candidate.clientMessageID,
                    consumeQueuedMessageID: candidate.id,
                    applyModelSelectionUpdate: transition.applyModelSelectionUpdate,
                    applyProviderInstanceID: transition.applyProviderInstanceID,
                    didSwitchProvider: transition.didSwitchProvider,
                    restoreProviderSessionID: transition.restoreProviderSessionID,
                    restoreRollbackAssistantMessageID: transition.restoreRollbackAssistantMessageID,
                    restoreForkSourceSessionID: transition.restoreForkSourceSessionID,
                    restoreForkResumeAtMessageID: transition.restoreForkResumeAtMessageID,
                    clearProviderSwitchRebuild: transition.clearProviderSwitchRebuild,
                    guestSenderName: candidate.guestSenderName
                )
                break
            }
        }
    }

    // MARK: - Helpers

    private func updateThread(
        id: UUID,
        mutate: @escaping @Sendable (inout AgentThreadRecord) throws -> Void
    ) async throws -> AgentThreadRecord {
        guard let updated = try await threadStore.mutate(id: id, mutate) else {
            throw OrchestrationError.threadNotFound(id)
        }
        broadcast(.threadUpdated(updated))
        return updated
    }

    private static func normalizedTrimmedPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedEffectiveWorkspacePath(
        worktreePath: String?,
        repoRootPath: String?
    ) -> String? {
        normalizedTrimmedPath(worktreePath) ?? normalizedTrimmedPath(repoRootPath)
    }

    private static func applyWorkspaceSwitchState(
        to record: inout AgentThreadRecord,
        clearBranch: Bool
    ) {
        if clearBranch {
            record.branch = nil
        }
        record.providerSessionID = nil
        record.pendingNativeRollbackAssistantMessageID = nil
        record.pendingForkSourceSessionID = nil
        record.pendingForkResumeAtMessageID = nil
        record.stashedProviderSession = nil
        for idx in record.turns.indices where record.turns[idx].checkpointID != nil {
            record.turns[idx].checkpointID = nil
        }
        if !record.turns.isEmpty {
            record.pendingSessionRebuildReason = "worktree_changed"
        }
    }

    private func finishWorkspaceSwitchSideEffects(forThreadID threadID: UUID) async {
        if let existing = activeSessions.removeValue(forKey: threadID) {
            await existing.close()
        }
        _ = await closeSuspendedSession(for: threadID)
        _ = await checkpointService.deleteCheckpoints(forThreadID: threadID)
    }

    private static func didEffectivePathChange(
        from previousPath: String?,
        to nextPath: String?
    ) -> Bool {
        switch (previousPath, nextPath) {
        case (nil, nil):
            return false
        case (let prev?, let next?):
            return CanonicalPathCache.resolve(prev) != CanonicalPathCache.resolve(next)
        default:
            return true
        }
    }

    private func resolveWorkingDirectory(
        for record: AgentThreadRecord,
        createScratchIfMissing: Bool = true
    ) throws -> URL {
        if let candidate = Self.normalizedEffectiveWorkspacePath(
            worktreePath: record.worktreePath,
            repoRootPath: record.repoRootPath
        ) {
            var isDir: ObjCBool = false
            if createScratchIfMissing,
               !FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir),
               record.projectID == nil,
               Self.isScratchTmpDirectory(candidate) {
                try? FileManager.default.createDirectory(atPath: candidate, withIntermediateDirectories: true)
            }
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue else {
                throw OrchestrationError.invalidWorkingDirectory(candidate)
            }
            return URL(fileURLWithPath: candidate, isDirectory: true)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    private static func isScratchTmpDirectory(_ path: String) -> Bool {
        let standardized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        let parent = (standardized as NSString).deletingLastPathComponent
        let name = (standardized as NSString).lastPathComponent
        return (parent == "/tmp" || parent == "/private/tmp") && name.hasPrefix("dif-scratch-")
    }

    private func cancelPendingRequests(for threadID: UUID, decision: RuntimeRequestDecision) {
        let matchingKeys = pendingRequests.keys.filter { $0.threadID == threadID }
        guard !matchingKeys.isEmpty else { return }
        let resolution = RuntimeRequestResolution(decision: decision)
        for key in matchingKeys {
            if let pending = pendingRequests.removeValue(forKey: key) {
                for waiter in pending.waiters {
                    waiter.continuation.resume(returning: resolution)
                }
            }
        }
    }

    private func pruneResolvedRequests(for threadID: UUID) {
        resolvedRequests = resolvedRequests.filter { $0.key.threadID != threadID }
    }

    private func notifyDirect(
        thread: AgentThreadRecord,
        turnID: UUID,
        kind: DirectNotifyEventKind,
        message: String
    ) async {
        guard thread.origin != .subagent else { return }
        let isEmptySideChat = thread.origin == .sideChat && thread.turns.isEmpty && thread.queuedMessages.isEmpty
        guard !isEmptySideChat else { return }
        guard let hook = directNotifyHook else { return }
        await hook(DirectNotifyPayload(
            threadID: thread.id,
            threadTitle: thread.title,
            turnID: turnID,
            kind: kind,
            message: message
        ))
    }

    private func broadcast(_ event: OrchestrationEvent) {
        for subscriber in subscribers.values {
            if Self.matches(event: event, filterThreadID: subscriber.filterThreadID) {
                subscriber.channel.yield(event)
            }
        }
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private static func matches(event: OrchestrationEvent, filterThreadID: UUID?) -> Bool {
        guard let filterThreadID else { return true }
        switch event {
        case .threadSnapshot(let record),
             .threadCreated(let record),
             .threadUpdated(let record):
            return record.id == filterThreadID
        case .threadDeleted(let threadID),
             .turnStarted(let threadID, _),
             .turnDelta(let threadID, _, _),
             .turnFinished(let threadID, _),
             .runtimeRequestOpened(let threadID, _, _, _, _, _),
             .runtimeRequestResolved(let threadID, _, _),
             .checkpointRestored(let threadID, _, _):
            return threadID == filterThreadID
        }
    }

    private static func hasUnresolvedRuntimeRequest(_ requestID: String, in record: AgentThreadRecord) -> Bool {
        record.turns.contains { turn in
            turn.status.isActive && turn.items.contains {
                if case .runtimeRequest(let id, _, _, _, nil) = $0.kind, id == requestID {
                    return true
                }
                return false
            }
        }
    }

    private static func isAwaitingInteractiveQuestion(_ record: AgentThreadRecord) -> Bool {
        guard record.activePendingInteractiveQuestion != nil else { return false }
        return record.latestTurnStatus == .waitingApproval || record.turns.last?.status == .waitingApproval
    }

    private static func hasActiveNonQuestionWork(in turn: AgentTurnRecord) -> Bool {
        for item in turn.items {
            switch item.kind {
            case .thinking(_, true, _):
                return true
            case .subagent(_, _, _, _, _, let status, _, _, _, _, _, _, _) where status.isActive:
                return true
            case .toolCall(_, let title, let kind, _, _, let status, _, _)
                where !status.isTerminal && !isQuestionToolCall(title: title, kind: kind):
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func needsOrphanedRunRecovery(_ record: AgentThreadRecord) -> Bool {
        if record.swarmBoardState?.needsFinalization == true {
            return true
        }
        if isAwaitingInteractiveQuestion(record) {
            if record.isRunning {
                return true
            }
            let lastIdx = record.turns.indices.last
            for idx in record.turns.indices {
                if idx == lastIdx {
                    if hasActiveNonQuestionWork(in: record.turns[idx]) {
                        return true
                    }
                } else if record.turns[idx].status.isActive || record.turns[idx].hasActiveItems {
                    return true
                }
            }
            return false
        }
        return record.hasUnsettledRuntimeState
    }

    private static func makeAutoResumeCandidate(from record: AgentThreadRecord) -> AutoResumeCandidate? {
        guard record.origin != .subagent,
              !record.isArchived,
              !isAwaitingInteractiveQuestion(record),
              record.isRunning || record.turns.last?.status == .running,
              let lastTurn = record.turns.last else {
            return nil
        }

        let madeProgress = !lastTurn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !lastTurn.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !lastTurn.taskSteps.isEmpty
            || lastTurn.items.contains { item in
                switch item.kind {
                case .toolCall, .subagent, .runtimeRequest, .markdown:
                    return true
                case .thinking, .statusNote, .error, .userSteerMessage:
                    return false
                }
            }
        // Guard against crash loops if a previous auto-resumed attempt exited before making any progress.
        if lastTurn.isAutoResumeContinuation && !madeProgress {
            return nil
        }

        let sourceTurn = record.turns.reversed().first(where: { !$0.isAutoResumeContinuation }) ?? lastTurn
        let rawOriginalPrompt = (sourceTurn.fullPrompt ?? sourceTurn.userMessage)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawOriginalPrompt.isEmpty else {
            return nil
        }

        var contextSections: [String] = [
            "The previous run was interrupted when DiffCode closed or crashed. Resume and complete the user's task from where it stopped without repeating already finished steps.",
            "Original user request:\n\(rawOriginalPrompt)"
        ]
        let partialOutput = lastTurn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !partialOutput.isEmpty {
            let tail = partialOutput.count > 1200 ? String(partialOutput.suffix(1200)) : partialOutput
            contextSections.append("Partial response already produced before interruption:\n\(tail)")
        }

        let displayMessage = L(
            "Automatically continuing interrupted task",
            "应用重启后自动继续未完成任务"
        )
        let continuationText = AgentPromptContextEnvelope.wrap(
            context: contextSections.joined(separator: "\n\n"),
            userMessage: displayMessage
        )

        return AutoResumeCandidate(
            threadID: record.id,
            continuationText: continuationText,
            interactionMode: lastTurn.interactionMode,
            modelSelection: lastTurn.modelSelection ?? record.modelSelection
        )
    }

    @discardableResult
    private static func settleOrphanedRunningState(
        in record: inout AgentThreadRecord,
        interruptionNote: String?,
        at now: Date = Date()
    ) -> Bool {
        guard needsOrphanedRunRecovery(record) else { return false }

        if isAwaitingInteractiveQuestion(record), let lastIdx = record.turns.indices.last {
            // Preserve the waiting interactive question stage and any saved user draft answers across restarts.
            record.isRunning = false
            for idx in record.turns.indices where idx < lastIdx {
                let wasTurnActive = record.turns[idx].status.isActive
                guard wasTurnActive || record.turns[idx].hasActiveItems else { continue }
                record.turns[idx].cancelActiveItems(at: now)
                if wasTurnActive {
                    record.turns[idx].status = .cancelled
                    record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                }
            }
            record.turns[lastIdx].finalizeOpenThinking(durationSeconds: nil)
            record.latestTurnStatus = record.turns[lastIdx].status
            if let boardState = record.swarmBoardState, boardState.needsFinalization {
                record.swarmBoardState = boardState.finalizedForEndedSession()
            }
            record.updatedAt = now
            return true
        }

        _ = record.settleActiveState(markSettled: false, interruptionNote: interruptionNote, at: now)
        record.latestTurnStatus = record.turns.last?.status
        record.updatedAt = now
        return true
    }

    // MARK: - Subagent Child Thread Orchestration

    /// Looks up a child subagent thread ID using memory cache first, then index-filtered `.subagent` entries only.
    private func findExistingSubagentChildThreadID(
        parentThreadID: UUID,
        subagentID: String,
        childSessionID: String?
    ) async -> UUID? {
        let key = SubagentChildKey(parentThreadID: parentThreadID, subagentID: subagentID)
        if let cached = subagentChildThreadIDs[key] {
            return cached
        }
        let entries = await threadStore.indexEntries(includeArchived: true)
        for entry in entries where entry.origin == .subagent {
            if let entryParent = entry.parentThreadID, entryParent != parentThreadID {
                continue
            }
            guard let thread = await threadStore.thread(id: entry.id),
                  thread.parentThreadID == parentThreadID else {
                continue
            }
            if thread.subagentMetadata?.providerSubagentID == subagentID {
                subagentChildThreadIDs[key] = thread.id
                return thread.id
            }
            if let childSID = childSessionID, !childSID.isEmpty,
               thread.subagentMetadata?.childSessionID == childSID {
                subagentChildThreadIDs[key] = thread.id
                return thread.id
            }
        }
        return nil
    }

    private static func applySubagentPayload(
        _ payload: SubagentUpdatePayload,
        preserveTerminalStatus: Bool,
        to child: inout AgentThreadRecord,
        at now: Date
    ) {
        var meta = child.subagentMetadata ?? AgentSubagentMetadata(
            providerSubagentID: payload.subagentID,
            startedAt: child.createdAt
        )
        if let pTool = payload.parentToolCallID, !pTool.isEmpty {
            meta.parentToolCallID = pTool
        }
        if let childSID = payload.childSessionID, !childSID.isEmpty {
            meta.childSessionID = childSID
            child.providerSessionID = childSID
        }
        if let role = payload.role, !role.isEmpty {
            meta.role = role
        }
        if let type = payload.agentType, !type.isEmpty {
            meta.agentType = type
        }
        if let modelID = payload.modelID, !modelID.isEmpty {
            meta.modelID = modelID
            child.modelSelection = derivedSubagentModelSelection(
                base: child.modelSelection,
                modelID: modelID
            )
        }
        if let prompt = payload.prompt, !prompt.isEmpty {
            meta.prompt = prompt
        }
        if let resultText = payload.resultText, !resultText.isEmpty {
            meta.resultText = resultText
        }
        if let err = payload.errorMessage, !err.isEmpty {
            meta.errorMessage = err
        }
        let effectiveStatus: AgentSubagentStatus = (preserveTerminalStatus && meta.status.isTerminal && !payload.status.isTerminal)
            ? meta.status
            : payload.status
        meta.status = effectiveStatus
        if effectiveStatus.isTerminal {
            meta.finishedAt = meta.finishedAt ?? now
        } else {
            meta.finishedAt = nil
        }
        child.subagentMetadata = meta

        if !child.hasCustomTitle,
           let incomingTitle = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incomingTitle.isEmpty,
           (AgentThreadRecord.isPlaceholderTitle(child.title) || child.title.hasPrefix("Subagent #")) {
            child.title = incomingTitle
        }

        if child.turns.isEmpty {
            child.turns = [AgentTurnRecord(
                userMessage: meta.prompt ?? meta.role ?? child.title,
                modelSelection: child.modelSelection,
                status: mapSubagentStatusToTurnStatus(effectiveStatus, error: meta.errorMessage),
                startedAt: meta.startedAt ?? child.createdAt,
                finishedAt: effectiveStatus.isTerminal ? meta.finishedAt : nil
            )]
        } else {
            var turn = child.turns[0]
            if let prompt = meta.prompt, !prompt.isEmpty,
               (turn.userMessage.isEmpty || turn.userMessage.hasPrefix("Subagent #") || turn.userMessage == meta.role) {
                turn.userMessage = prompt
            }
            if let usage = payload.usage {
                turn.trace = (turn.trace ?? MessageTraceUsage()).merging(usage, fallbackToolCallsCount: turn.countUniqueToolCalls())
            }
            if let durationMs = payload.durationMs {
                var trace = turn.trace ?? MessageTraceUsage()
                if trace.durationMs == nil { trace.durationMs = durationMs }
                turn.trace = trace
            }
            if let err = meta.errorMessage, effectiveStatus == .failed {
                if !turn.items.contains(where: { if case .error = $0.kind { return true }; return false }) {
                    turn.items.append(AgentTurnItem(kind: .error(err)))
                }
            } else if let result = meta.resultText,
                      !result.isEmpty,
                      turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                turn.assistantMarkdown = result
                if !turn.items.contains(where: { if case .markdown = $0.kind { return true }; return false }) {
                    turn.items.append(AgentTurnItem(kind: .markdown(text: result)))
                }
            }
            turn.status = mapSubagentStatusToTurnStatus(effectiveStatus, error: meta.errorMessage)
            if effectiveStatus.isTerminal {
                turn.finishedAt = turn.finishedAt ?? meta.finishedAt ?? now
            } else {
                turn.finishedAt = nil
            }
            child.turns[0] = turn
        }

        child.isRunning = effectiveStatus.isActive
        child.latestTurnStatus = child.turns.first?.status
        if effectiveStatus.isTerminal, let finishedAt = meta.finishedAt ?? child.turns.first?.finishedAt {
            child.updatedAt = finishedAt
        } else {
            child.updatedAt = now
        }
    }

    private func createSubagentChildThread(
        payload: SubagentUpdatePayload,
        parentThreadID: UUID,
        parentTurnID: UUID? = nil,
        initialEvent: SubagentChildEventPayload? = nil
    ) async -> AgentThreadRecord? {
        guard let parent = await threadStore.thread(id: parentThreadID) else {
            return nil
        }
        let entries = await threadStore.indexEntries(includeArchived: true)
        var siblingCount = 0
        for entry in entries where entry.origin == .subagent {
            if let entryParent = entry.parentThreadID {
                if entryParent == parentThreadID {
                    siblingCount += 1
                }
            } else if let legacy = await threadStore.thread(id: entry.id),
                      legacy.parentThreadID == parentThreadID {
                siblingCount += 1
            }
        }
        let ordinal = siblingCount + 1
        let fallback = AgentThreadRecord.resolvedSubagentFallbackTitle(
            title: payload.title,
            role: payload.role,
            prompt: payload.prompt,
            agentType: payload.agentType,
            ordinal: ordinal
        )
        let childModel = Self.derivedSubagentModelSelection(base: parent.modelSelection, modelID: payload.modelID)
        let now = Date()
        let initialStatus = Self.mapSubagentStatusToTurnStatus(payload.status, error: payload.errorMessage)
        var initialItems: [AgentTurnItem] = []
        var initialMarkdown = ""
        if let err = payload.errorMessage, payload.status == .failed, !err.isEmpty {
            initialItems.append(AgentTurnItem(kind: .error(err)))
        } else if let result = payload.resultText, !result.isEmpty {
            initialMarkdown = result
            initialItems.append(AgentTurnItem(kind: .markdown(text: result)))
        }
        let promptText = payload.prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let turn1 = AgentTurnRecord(
            userMessage: !promptText.isEmpty ? promptText : (payload.role ?? fallback.title),
            modelSelection: childModel,
            items: initialItems,
            assistantMarkdown: initialMarkdown,
            trace: payload.usage,
            status: initialStatus,
            startedAt: now,
            finishedAt: payload.status.isTerminal ? now : nil
        )
        var childRecord = AgentThreadRecord(
            id: UUID(),
            title: fallback.title,
            origin: .subagent,
            projectID: parent.projectID,
            repoRootPath: parent.repoRootPath,
            worktreePath: parent.worktreePath,
            providerSessionID: payload.childSessionID,
            providerInstanceID: parent.providerInstanceID,
            modelSelection: childModel,
            runtimeMode: parent.runtimeMode,
            interactionMode: .default,
            turns: [turn1],
            isRunning: payload.status.isActive,
            latestTurnStatus: initialStatus,
            createdAt: now,
            updatedAt: now,
            settledOverride: parent.isSettled ? .settled : nil,
            settledAt: parent.isSettled ? (parent.settledAt ?? now) : nil,
            parentThreadID: parentThreadID,
            subagentMetadata: AgentSubagentMetadata(
                providerSubagentID: payload.subagentID,
                parentToolCallID: payload.parentToolCallID,
                childSessionID: payload.childSessionID,
                agentType: payload.agentType,
                role: payload.role,
                modelID: payload.modelID ?? childModel.modelID,
                status: payload.status,
                prompt: promptText.isEmpty ? nil : promptText,
                resultText: payload.resultText,
                errorMessage: payload.errorMessage,
                startedAt: now,
                finishedAt: payload.status.isTerminal ? now : nil
            ),
            personaID: parent.personaID,
            hasCustomTitle: false,
            titleNeedsRefinement: fallback.needsRefinement
        )
        if let initialEvent {
            Self.applySubagentChildEvent(initialEvent, childSessionID: payload.childSessionID, to: &childRecord)
        }
        do {
            try await threadStore.save(childRecord)
        } catch {
            return nil
        }
        let key = SubagentChildKey(parentThreadID: parentThreadID, subagentID: payload.subagentID)
        subagentChildThreadIDs[key] = childRecord.id
        if let parentTurnID {
            subagentChildTurnIDs[childRecord.id] = parentTurnID
        }
        broadcast(.threadCreated(childRecord))
        return childRecord
    }

    private func resolveOrCreateSubagentChildThread(
        payload: SubagentUpdatePayload,
        parentThreadID: UUID,
        parentTurnID: UUID? = nil,
        preserveTerminalStatus: Bool = false,
        persistPolicy: ThreadStore.PersistencePolicy = .debounced
    ) async -> AgentThreadRecord? {
        if let existingID = await findExistingSubagentChildThreadID(
            parentThreadID: parentThreadID,
            subagentID: payload.subagentID,
            childSessionID: payload.childSessionID
        ) {
            if let parentTurnID, subagentChildTurnIDs[existingID] == nil {
                subagentChildTurnIDs[existingID] = parentTurnID
            }
            let effectivePolicy: ThreadStore.PersistencePolicy = payload.status.isTerminal ? .immediate : persistPolicy
            let updated = try? await threadStore.mutate(id: existingID, persistPolicy: effectivePolicy) { child in
                Self.applySubagentPayload(
                    payload,
                    preserveTerminalStatus: preserveTerminalStatus,
                    to: &child,
                    at: Date()
                )
            }
            if let updated {
                broadcast(.threadUpdated(updated))
            }
            return updated
        }

        return await createSubagentChildThread(
            payload: payload,
            parentThreadID: parentThreadID,
            parentTurnID: parentTurnID
        )
    }

    private func handleSubagentUpdated(
        _ payload: SubagentUpdatePayload,
        parentThreadID: UUID,
        parentTurnID: UUID
    ) async {
        let childRecord = await resolveOrCreateSubagentChildThread(
            payload: payload,
            parentThreadID: parentThreadID,
            parentTurnID: parentTurnID,
            persistPolicy: payload.status.isTerminal ? .immediate : .debounced
        )
        guard let updatedParent = try? await threadStore.mutate(id: parentThreadID, persistPolicy: .debounced, { parent in
            guard let tIdx = parent.turns.firstIndex(where: { $0.id == parentTurnID }) else { return }
            var turn = parent.turns[tIdx]

            if let toolCallID = payload.parentToolCallID, !toolCallID.isEmpty {
                turn.items.removeAll { item in
                    if case .toolCall(let existingID, _, _, _, _, _, _, _) = item.kind {
                        return existingID == toolCallID
                    }
                    return false
                }
            }

            let resolvedTitle = childRecord?.title
                ?? payload.title
                ?? payload.role
                ?? "Subagent"
            let resolvedChildThreadID = childRecord?.id
            let resolvedChildSessionID = payload.childSessionID ?? childRecord?.subagentMetadata?.childSessionID
            let resolvedRole = payload.role ?? childRecord?.subagentMetadata?.role
            let resolvedType = payload.agentType ?? childRecord?.subagentMetadata?.agentType
            let resolvedModel = payload.modelID ?? childRecord?.subagentMetadata?.modelID
            let resolvedPrompt = payload.prompt ?? childRecord?.subagentMetadata?.prompt
            let resolvedResult = payload.resultText ?? childRecord?.subagentMetadata?.resultText
            let resolvedError = payload.errorMessage ?? childRecord?.subagentMetadata?.errorMessage
            let resolvedUsage = payload.usage ?? childRecord?.turns.first?.trace
            let resolvedDuration = payload.durationMs ?? resolvedUsage?.durationMs

            let newKind: AgentTurnItem.Kind = .subagent(
                id: payload.subagentID,
                title: resolvedTitle,
                role: resolvedRole,
                agentType: resolvedType,
                modelID: resolvedModel,
                status: payload.status,
                prompt: resolvedPrompt,
                resultText: resolvedResult,
                errorMessage: resolvedError,
                childThreadID: resolvedChildThreadID,
                childSessionID: resolvedChildSessionID,
                usage: resolvedUsage,
                durationMs: resolvedDuration
            )

            if let existingIdx = turn.items.firstIndex(where: {
                if case .subagent(let existingID, _, _, _, _, _, _, _, _, _, _, _, _) = $0.kind {
                    return existingID == payload.subagentID
                }
                return false
            }) {
                turn.items[existingIdx].kind = newKind
            } else {
                turn.finalizeOpenThinking(durationSeconds: nil)
                let subItemID = AgentTurnRecord.stableDeltaItemID(
                    turnID: turn.id,
                    namespace: "subagent",
                    key: payload.subagentID,
                    existingItems: turn.items
                )
                turn.items.append(AgentTurnItem(id: subItemID, kind: newKind))
            }

            parent.turns[tIdx] = turn
            parent.updatedAt = Date()
        }) else {
            return
        }
        broadcast(.threadUpdated(updatedParent))
        broadcast(.turnDelta(threadID: parentThreadID, turnID: parentTurnID, delta: .subagentUpdated(payload)))
        if payload.status.isTerminal {
            scheduleLiveChangedFilesRefresh(threadID: parentThreadID, turnID: parentTurnID)
        }
    }

    private func handleSubagentChildEvent(
        subagentID: String,
        childSessionID: String?,
        event: SubagentChildEventPayload,
        parentThreadID: UUID,
        parentTurnID: UUID
    ) async {
        let seedStatus: AgentSubagentStatus = {
            if case .snapshot(let snap) = event, let override = snap.statusOverride {
                return override
            }
            if case .turnCompleted = event { return .completed }
            if case .turnFailed = event { return .failed }
            return .running
        }()
        let hasExplicitStatus: Bool = {
            switch event {
            case .turnCompleted, .turnFailed: return true
            case .snapshot(let snap): return snap.statusOverride != nil
            default: return false
            }
        }()
        let isTerminalEvent: Bool = {
            switch event {
            case .turnCompleted, .turnFailed: return true
            case .snapshot(let s): return s.statusOverride?.isTerminal ?? false
            default: return false
            }
        }()

        let seedPayload = SubagentUpdatePayload(
            subagentID: subagentID,
            childSessionID: childSessionID,
            status: seedStatus
        )
        let updatedChild: AgentThreadRecord
        let previousTerminalToolIDs: Set<String>
        let childProducedActivity: Bool
        if let existingID = await findExistingSubagentChildThreadID(
            parentThreadID: parentThreadID,
            subagentID: subagentID,
            childSessionID: childSessionID
        ) {
            if subagentChildTurnIDs[existingID] == nil {
                subagentChildTurnIDs[existingID] = parentTurnID
            }
            // Single coalesced mutation combining metadata sync + child event application (eliminates double mutate & per-token immediate writes).
            let policy: ThreadStore.PersistencePolicy = isTerminalEvent ? .immediate : .debounced
            guard let mutation = try? await threadStore.mutateReturning(id: existingID, persistPolicy: policy, { child -> (Set<String>, Bool, Bool) in
                let prevTerminalIDs = Set((child.turns.first?.items ?? []).compactMap { item -> String? in
                    if case .toolCall(let id, _, _, _, _, let status, _, _) = item.kind, status.isTerminal {
                        return id
                    }
                    return nil
                })
                let prevUpdatedAt = child.updatedAt
                let prevTurn = child.turns.first
                let prevStatus = child.subagentMetadata?.status
                let prevStats = prevTurn.map { AgentRunLivenessSnapshot.estimateOutputStats(for: $0).count } ?? 0
                let prevItemCount = prevTurn?.items.count ?? 0
                let prevToolStates: [String: ToolCallStatus] = (prevTurn?.items ?? []).reduce(into: [:]) { acc, item in
                    if case .toolCall(let id, _, _, _, _, let status, _, _) = item.kind {
                        acc[id] = status
                    }
                }
                let now = Date()
                Self.applySubagentPayload(
                    seedPayload,
                    preserveTerminalStatus: !hasExplicitStatus,
                    to: &child,
                    at: now
                )
                Self.applySubagentChildEvent(event, childSessionID: childSessionID, to: &child)
                let nextTurn = child.turns.first
                let nextStatus = child.subagentMetadata?.status
                let nextStats = nextTurn.map { AgentRunLivenessSnapshot.estimateOutputStats(for: $0).count } ?? 0
                let nextItemCount = nextTurn?.items.count ?? 0
                let nextToolStates: [String: ToolCallStatus] = (nextTurn?.items ?? []).reduce(into: [:]) { acc, item in
                    if case .toolCall(let id, _, _, _, _, let status, _, _) = item.kind {
                        acc[id] = status
                    }
                }
                let progressed: Bool
                let shouldBroadcastChildUpdate: Bool
                if case .snapshot = event {
                    progressed = nextStats != prevStats
                        || nextItemCount != prevItemCount
                        || nextStatus != prevStatus
                        || nextToolStates != prevToolStates
                    if !progressed {
                        // Preserve `updatedAt` and suppress redundant `.threadUpdated` broadcasts on no-op snapshots
                        // so periodic polling never keeps a stalled subagent artificially "alive".
                        child.updatedAt = prevUpdatedAt
                        shouldBroadcastChildUpdate = false
                    } else {
                        shouldBroadcastChildUpdate = true
                    }
                } else {
                    progressed = AgentRunLivenessSnapshot.refreshesActivity(
                        for: .subagentChildEvent(subagentID: subagentID, childSessionID: childSessionID, event: event)
                    )
                    shouldBroadcastChildUpdate = true
                }
                return (prevTerminalIDs, progressed, shouldBroadcastChildUpdate)
            }) else {
                return
            }
            updatedChild = mutation.record
            previousTerminalToolIDs = mutation.result.0
            childProducedActivity = mutation.result.1
            if mutation.result.2 {
                broadcast(.threadUpdated(updatedChild))
            }
        } else {
            guard let created = await createSubagentChildThread(
                payload: seedPayload,
                parentThreadID: parentThreadID,
                parentTurnID: parentTurnID,
                initialEvent: event
            ) else {
                return
            }
            updatedChild = created
            previousTerminalToolIDs = []
            childProducedActivity = true
        }

        if childProducedActivity {
            broadcast(.turnDelta(
                threadID: parentThreadID,
                turnID: parentTurnID,
                delta: .subagentChildEvent(
                    subagentID: subagentID,
                    childSessionID: childSessionID,
                    event: event
                )
            ))
        }

        // Mirror updated child summary back onto the parent's `.subagent` card ONLY when visible card fields changed.
        if let meta = updatedChild.subagentMetadata,
           let mutation = try? await threadStore.mutateReturning(id: parentThreadID, persistPolicy: .debounced, { parent -> Bool in
               guard let tIdx = parent.turns.firstIndex(where: { $0.id == parentTurnID }) else { return false }
               guard let iIdx = parent.turns[tIdx].items.firstIndex(where: {
                   if case .subagent(let existingID, _, _, _, _, _, _, _, _, _, _, _, _) = $0.kind {
                       return existingID == subagentID
                   }
                   return false
               }) else {
                   return false
               }
               let usage = updatedChild.turns.first?.trace
               let newKind: AgentTurnItem.Kind = .subagent(
                   id: subagentID,
                   title: updatedChild.title,
                   role: meta.role,
                   agentType: meta.agentType,
                   modelID: meta.modelID,
                   status: meta.status,
                   prompt: meta.prompt,
                   resultText: meta.resultText,
                   errorMessage: meta.errorMessage,
                   childThreadID: updatedChild.id,
                   childSessionID: meta.childSessionID,
                   usage: usage,
                   durationMs: usage?.durationMs
               )
               guard parent.turns[tIdx].items[iIdx].kind != newKind else { return false }
               parent.turns[tIdx].items[iIdx].kind = newKind
               parent.updatedAt = Date()
               return true
           }), mutation.result {
            broadcast(.threadUpdated(mutation.record))
        }

        let shouldRefreshForChildEvent: Bool = {
            if isTerminalEvent { return true }
            let childItems = updatedChild.turns.first?.items ?? []
            if case .toolCallUpdated(let callID, let updatedTitle, let status, _, _) = event {
                return Self.shouldRefreshChangedFilesForToolUpdate(
                    callID: callID,
                    updatedTitle: updatedTitle,
                    status: status,
                    in: childItems
                )
            }
            if case .snapshot = event {
                return childItems.contains { item in
                    guard case .toolCall(let id, let itemTitle, let itemKind, _, _, let status, _, _) = item.kind,
                          status.isTerminal,
                          !previousTerminalToolIDs.contains(id) else {
                        return false
                    }
                    return !SessionFileAttribution.isKnownReadOnlyTool(kind: itemKind, title: itemTitle)
                }
            }
            return false
        }()
        if shouldRefreshForChildEvent {
            scheduleLiveChangedFilesRefresh(threadID: parentThreadID, turnID: parentTurnID)
        }
    }

    private func propagateChildSubagentTitleIfNeeded(childThread: AgentThreadRecord) async {
        guard childThread.origin == .subagent,
              let parentThreadID = childThread.parentThreadID else {
            return
        }
        guard let updatedParent = try? await threadStore.mutate(id: parentThreadID, { parent in
            for tIdx in parent.turns.indices {
                for iIdx in parent.turns[tIdx].items.indices {
                    if case let .subagent(
                        id, _, role, agentType, modelID, status, prompt, resultText, errorMessage,
                        childTID, childSID, usage, durationMs
                    ) = parent.turns[tIdx].items[iIdx].kind,
                       childTID == childThread.id || id == childThread.subagentMetadata?.providerSubagentID {
                        parent.turns[tIdx].items[iIdx].kind = .subagent(
                            id: id,
                            title: childThread.title,
                            role: role,
                            agentType: agentType,
                            modelID: modelID,
                            status: status,
                            prompt: prompt,
                            resultText: resultText,
                            errorMessage: errorMessage,
                            childThreadID: childThread.id,
                            childSessionID: childSID,
                            usage: usage,
                            durationMs: durationMs
                        )
                        parent.updatedAt = Date()
                    }
                }
            }
        }) else {
            return
        }
        broadcast(.threadUpdated(updatedParent))
    }

    private func descendantSubagentThreadIDs(
        of rootThreadID: UUID,
        includeSessionReviews: Bool = false
    ) async -> [UUID] {
        await descendantChildThreadIDs(
            of: rootThreadID,
            includeSideChats: false,
            includeSessionReviews: includeSessionReviews
        )
    }

    private func descendantChildThreadIDs(
        of rootThreadID: UUID,
        includeSideChats: Bool,
        includeSessionReviews: Bool = false
    ) async -> [UUID] {
        let indexEntries = await threadStore.indexEntries(includeArchived: true)
        var matchingEntryIDs: Set<UUID> = []
        var childrenByParent: [UUID: [UUID]] = [:]

        for entry in indexEntries {
            let isMatchingOrigin = entry.origin == .subagent
                || (includeSideChats && entry.origin == .sideChat)
                || (includeSessionReviews && entry.origin == .review && entry.reviewSourceThreadID != nil)
            guard isMatchingOrigin else { continue }
            matchingEntryIDs.insert(entry.id)
            if entry.origin == .review {
                if let sourceID = entry.reviewSourceThreadID {
                    childrenByParent[sourceID, default: []].append(entry.id)
                }
            } else if let parentID = entry.parentThreadID {
                childrenByParent[parentID, default: []].append(entry.id)
            } else if let legacy = await threadStore.thread(id: entry.id),
                      let parentID = legacy.parentThreadID {
                childrenByParent[parentID, default: []].append(entry.id)
            }
        }

        var result: [UUID] = []
        var visited: Set<UUID> = [rootThreadID]
        var queue: [UUID] = [rootThreadID]
        var cursor = 0
        while cursor < queue.count {
            let currentID = queue[cursor]
            cursor += 1

            var candidateIDs = childrenByParent[currentID] ?? []
            if let currentRecord = await threadStore.thread(id: currentID) {
                for entry in currentRecord.subagentEntries {
                    if let childID = entry.childThreadID,
                       matchingEntryIDs.contains(childID) {
                        candidateIDs.append(childID)
                    }
                }
            }

            for childID in candidateIDs where visited.insert(childID).inserted {
                result.append(childID)
                queue.append(childID)
            }
        }
        return result
    }

    @discardableResult
    private func cascadeSettleDescendantSubagents(of parentThreadID: UUID, at now: Date) async -> [AgentThreadRecord] {
        let childIDs = await descendantSubagentThreadIDs(of: parentThreadID, includeSessionReviews: true)
        var settledRecords: [AgentThreadRecord] = []
        for childID in childIDs where childID != parentThreadID {
            let settled = await withThreadGate(childID) { () -> AgentThreadRecord? in
                if isRunActive(forThreadID: childID) {
                    _ = try? await handleInterruptRunUnlocked(threadID: childID, clearQueue: true)
                }
                if let existing = activeSessions.removeValue(forKey: childID) {
                    await existing.close()
                }
                let mutation = try? await threadStore.mutateReturning(id: childID) { record -> Bool in
                    var changed = record.settleActiveState(markSettled: true, at: now)
                    if !record.queuedMessages.isEmpty {
                        record.queuedMessages.removeAll()
                        changed = true
                    }
                    for idx in record.turns.indices where record.turns[idx].checkpointID != nil {
                        record.turns[idx].checkpointID = nil
                        changed = true
                    }
                    return changed
                }
                if let mutation {
                    if mutation.result {
                        broadcast(.threadUpdated(mutation.record))
                    }
                    return mutation.record
                }
                return nil
            }
            if let settled {
                settledRecords.append(settled)
            }
        }
        return settledRecords
    }

    /// Reopens any settled session-scoped `.review` child threads linked to `parentThreadID`
    /// so their settled lifecycle tracks their owning main session.
    private func cascadeUnsettleDescendantReviews(of parentThreadID: UUID, at now: Date) async {
        let childIDs = await descendantSubagentThreadIDs(of: parentThreadID, includeSessionReviews: true)
        guard !childIDs.isEmpty else { return }
        let entriesByID = Dictionary(
            uniqueKeysWithValues: (await threadStore.indexEntries(includeArchived: true)).map { ($0.id, $0) }
        )
        for childID in childIDs where childID != parentThreadID {
            guard let entry = entriesByID[childID],
                  entry.origin == .review,
                  entry.reviewSourceThreadID != nil,
                  !entry.isArchived,
                  entry.settledOverride == .settled else {
                continue
            }
            await withThreadGate(childID) {
                if let reopened = try? await updateThread(id: childID, mutate: { record in
                    record.settledOverride = .active
                    record.unsettledAt = now
                    record.updatedAt = now
                }) {
                    await restoreArchivedProviderConversationsIfNeeded(for: reopened)
                }
            }
        }
    }

    private func cancelStillActiveSubagents(
        _ refs: [(subagentID: String, childThreadID: UUID?)],
        parentThreadID: UUID,
        at now: Date
    ) async {
        var resolvedChildIDs: Set<UUID> = []
        var unresolvedSubagentIDs: Set<String> = []
        for ref in refs {
            if let childID = ref.childThreadID {
                resolvedChildIDs.insert(childID)
            } else if let cached = subagentChildThreadIDs[SubagentChildKey(parentThreadID: parentThreadID, subagentID: ref.subagentID)] {
                resolvedChildIDs.insert(cached)
            } else {
                unresolvedSubagentIDs.insert(ref.subagentID)
            }
        }
        if !unresolvedSubagentIDs.isEmpty {
            let entries = await threadStore.indexEntries(includeArchived: true)
            for entry in entries where entry.origin == .subagent {
                if let entryParent = entry.parentThreadID, entryParent != parentThreadID {
                    continue
                }
                guard let thread = await threadStore.thread(id: entry.id),
                      thread.parentThreadID == parentThreadID else {
                    continue
                }
                if let subID = thread.subagentMetadata?.providerSubagentID, unresolvedSubagentIDs.contains(subID) {
                    resolvedChildIDs.insert(thread.id)
                }
            }
        }
        for childID in resolvedChildIDs {
            let mutation = try? await threadStore.mutateReturning(id: childID) { child -> Bool in
                Self.settleOrphanedRunningState(in: &child, interruptionNote: nil, at: now)
            }
            if let mutation, mutation.result {
                broadcast(.threadUpdated(mutation.record))
            }
        }
    }

    private static func applySubagentChildEvent(
        _ event: SubagentChildEventPayload,
        childSessionID: String?,
        to child: inout AgentThreadRecord
    ) {
        let now = Date()
        if let childSessionID, !childSessionID.isEmpty {
            child.providerSessionID = childSessionID
            if var meta = child.subagentMetadata {
                meta.childSessionID = childSessionID
                child.subagentMetadata = meta
            }
        }
        if child.turns.isEmpty {
            child.turns = [AgentTurnRecord(
                userMessage: child.subagentMetadata?.prompt ?? child.title,
                modelSelection: child.modelSelection,
                status: .running,
                startedAt: child.createdAt
            )]
        }
        var turn = child.turns[0]
        var meta = child.subagentMetadata ?? AgentSubagentMetadata(
            providerSubagentID: child.id.uuidString,
            startedAt: turn.startedAt
        )

        switch event {
        case .sessionStarted(let sid):
            let trimmed = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                child.providerSessionID = trimmed
                meta.childSessionID = trimmed
            }

        case .thinkingDelta(let chunk):
            _ = turn.apply(delta: .thinkingDelta(chunk), now: now)

        case .thinkingFinished(let duration):
            turn.finalizeOpenThinking(durationSeconds: duration > 0 ? duration : nil)

        case .messageDelta(let chunk):
            _ = turn.apply(delta: .messageDelta(chunk), now: now)

        case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
            _ = turn.apply(delta: .toolCallStarted(id: id, title: title, kind: kind, input: input, segmentKey: segmentKey), now: now)

        case .toolCallUpdated(let id, let title, let status, let input, let output):
            _ = turn.apply(delta: .toolCallUpdated(id: id, title: title, status: status, input: input, output: output), now: now, fallbackToolTitle: id)

        case .usageUpdated(let usage):
            _ = turn.apply(delta: .usageUpdated(usage), now: now)

        case .statusNote(let note):
            _ = turn.apply(delta: .statusNote(note), now: now)

        case .turnCompleted(let stopReason):
            turn.finalizeOpenThinking(durationSeconds: nil)
            let end = meta.finishedAt ?? turn.finishedAt ?? now
            meta.status = .completed
            meta.finishedAt = end
            turn.status = .completed
            turn.finishedAt = end
            var trace = turn.trace ?? MessageTraceUsage()
            if trace.stopReason == nil { trace.stopReason = stopReason }
            if trace.toolCallsCount == 0 { trace.toolCallsCount = turn.countUniqueToolCalls() }
            turn.trace = trace

        case .turnFailed(let err):
            turn.finalizeOpenThinking(durationSeconds: nil)
            let end = meta.finishedAt ?? turn.finishedAt ?? now
            meta.status = .failed
            meta.errorMessage = err
            meta.finishedAt = end
            turn.status = .failed(err)
            turn.finishedAt = end
            let alreadyHasSameError = turn.items.contains {
                if case .error(let existingErr) = $0.kind {
                    return existingErr == err
                }
                return false
            }
            if !alreadyHasSameError {
                turn.items.append(AgentTurnItem(kind: .error(err)))
            }

        case .snapshot(let snap):
            if let prompt = snap.prompt, !prompt.isEmpty {
                meta.prompt = prompt
                turn.userMessage = prompt
            }
            if !snap.items.isEmpty {
                turn.items = snap.items
            }
            if !snap.assistantMarkdown.isEmpty {
                turn.assistantMarkdown = snap.assistantMarkdown
            }
            if !snap.thinkingText.isEmpty {
                turn.thinkingText = snap.thinkingText
            }
            if let modelID = snap.modelID, !modelID.isEmpty {
                meta.modelID = modelID
                child.modelSelection = derivedSubagentModelSelection(base: child.modelSelection, modelID: modelID)
                turn.modelSelection = child.modelSelection
            }
            if let usage = snap.usage {
                turn.trace = usage
            }
            if let resultText = snap.resultText, !resultText.isEmpty {
                meta.resultText = resultText
            }
            if let errorMsg = snap.errorMessage, !errorMsg.isEmpty {
                meta.errorMessage = errorMsg
            }
            if let start = snap.startedAt {
                meta.startedAt = start
                turn.startedAt = start
            }
            if let overrideStatus = snap.statusOverride {
                meta.status = overrideStatus
                turn.status = mapSubagentStatusToTurnStatus(overrideStatus, error: snap.errorMessage)
                if overrideStatus.isTerminal {
                    let end = snap.finishedAt ?? meta.finishedAt ?? turn.finishedAt ?? now
                    meta.finishedAt = end
                    turn.finishedAt = end
                }
            }
        }

        child.turns[0] = turn
        child.subagentMetadata = meta
        child.isRunning = meta.status.isActive
        child.latestTurnStatus = turn.status
        if meta.status.isTerminal, let finishedAt = meta.finishedAt ?? turn.finishedAt {
            child.updatedAt = finishedAt
        } else {
            child.updatedAt = now
        }
    }

    private static func mapSubagentStatusToTurnStatus(
        _ status: AgentSubagentStatus,
        error: String?
    ) -> AgentTurnStatus {
        switch status {
        case .pending, .running: return .running
        case .waiting: return .waitingApproval
        case .completed: return .completed
        case .failed: return .failed(error ?? "Subagent execution failed")
        case .cancelled: return .cancelled
        }
    }

    private static func derivedSubagentModelSelection(
        base: ModelSelection,
        modelID: String?
    ) -> ModelSelection {
        guard let trimmed = modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return base
        }
        return ModelSelection(
            provider: base.provider,
            instanceID: base.instanceID,
            modelID: trimmed,
            options: base.options
        )
    }
}
