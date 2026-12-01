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

/// Core thread, turn, queue, approval, checkpoint, and streaming event coordinator.
actor OrchestrationEngine: OrchestrationServiceProtocol {
    private struct Subscriber {
        var filterThreadID: UUID?
        var continuation: AsyncStream<OrchestrationEvent>.Continuation
    }

    private struct ActiveRun {
        var turnID: UUID
        var task: Task<Void, Never>
        var canonicalRepoRoot: String = ""
        var concurrentPeerThreadIDs: Set<UUID> = []
        var wasInterruptedByUser: Bool = false
        var thinkingStartedAt: Date?
        var firstTokenAt: Date?
        var toolCallStartTimes: [String: Date] = [:]
        var reportedStopReason: String?
        var reportedFailure: String?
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

    private struct PendingRuntimeRequest {
        var turnID: UUID
        var kind: PendingRequestKind
        var continuations: [CheckedContinuation<RuntimeRequestResolution, Never>]
    }

    private let threadStore: ThreadStore
    private let checkpointService: CheckpointService
    private var driverLookup: ProviderDriverLookup
    private var configLookup: ProviderConfigLookup
    private var sessionFactory: ProviderSessionFactory
    private var directNotifyHook: DirectNotifyHook?

    private var activeSessions: [UUID: any T3ProviderSession] = [:]
    private var activeRuns: [UUID: ActiveRun] = [:]
    private var subagentChildThreadIDs: [SubagentChildKey: UUID] = [:]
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
    func recoverInterruptedRuns(prepareAutoResume: Bool) async -> InterruptedRecoveryResult {
        let all = await threadStore.listThreads(includeArchived: true)
        var recovered: [AgentThreadRecord] = []
        var candidates: [AutoResumeCandidate] = []
        for thread in all where activeRuns[thread.id] == nil && activeSessions[thread.id] == nil {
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
            guard activeRuns[candidate.threadID] == nil,
                  let fresh = await threadStore.thread(id: candidate.threadID),
                  !fresh.isArchived,
                  !fresh.isRunning,
                  !Self.isAwaitingInteractiveQuestion(fresh) else {
                continue
            }
            if (try? await startTurn(
                on: fresh,
                text: candidate.continuationText,
                attachments: [],
                interactionMode: candidate.interactionMode,
                modelSelection: candidate.modelSelection,
                isAutoResumeContinuation: true
            )) != nil {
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
    }

    private func recoverOrphanedThreadIfNeeded(
        id threadID: UUID,
        willAutoResume: Bool = false
    ) async -> AgentThreadRecord? {
        guard activeRuns[threadID] == nil, activeSessions[threadID] == nil else {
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

    func activeRunThreadIDs() async -> Set<UUID>? {
        Set(activeRuns.keys)
    }

    func eventStream(for threadID: UUID? = nil) async -> AsyncStream<OrchestrationEvent> {
        let subscriberID = UUID()
        let (stream, continuation) = AsyncStream<OrchestrationEvent>.makeStream()
        subscribers[subscriberID] = Subscriber(filterThreadID: threadID, continuation: continuation)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id: subscriberID) }
        }
        return stream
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
            if archived, activeRuns[threadID] != nil {
                _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
            }
            guard let updated = try await threadStore.archive(id: threadID, archived: archived) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .pinThread(let threadID, let pinned):
            guard let updated = try await threadStore.pin(id: threadID, pinned: pinned) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .renameThread(let threadID, let title, let isManual):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let updated = try await updateThread(id: threadID) { record in
                if !trimmed.isEmpty {
                    record.title = trimmed
                }
                record.hasCustomTitle = isManual
                record.titleNeedsRefinement = false
                record.updatedAt = Date()
            }
            await propagateChildSubagentTitleIfNeeded(childThread: updated)
            return updated

        case .deleteThread(let threadID):
            try await handleDeleteThread(threadID: threadID)
            return nil

        case .settleThread(let threadID):
            guard let updated = try await threadStore.settle(id: threadID) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            await cascadeSettleDescendantSubagents(of: threadID, at: updated.settledAt ?? Date())
            return updated

        case .setThreadSettled(let threadID, let settled):
            let now = Date()
            let updated = try await updateThread(id: threadID) { record in
                record.settledOverride = settled ? .settled : .active
                if settled {
                    record.settledAt = now
                    record.hasUnread = false
                } else {
                    record.unsettledAt = now
                }
                record.updatedAt = now
            }
            if settled {
                await cascadeSettleDescendantSubagents(of: threadID, at: now)
            }
            return updated

        case .setThreadPersona(let threadID, let personaID):
            return try await updateThread(id: threadID) { record in
                record.personaID = personaID
                record.updatedAt = Date()
            }

        case .setThreadWorktree(let threadID, let projectID, let repoRootPath, let worktreePath):
            if activeRuns[threadID] != nil {
                throw OrchestrationError.threadBusy(threadID)
            }
            if let existing = activeSessions.removeValue(forKey: threadID) {
                await existing.close()
            }
            return try await updateThread(id: threadID) { record in
                record.projectID = projectID
                record.repoRootPath = repoRootPath
                record.worktreePath = worktreePath
                record.providerSessionID = nil
                if !record.turns.isEmpty {
                    record.pendingSessionRebuildReason = "worktree_changed"
                }
                record.updatedAt = Date()
            }

        case .updateThreadMetadata(let threadID, let title, let updateBranch, let branch, let updateWorktreePath, let worktreePath):
            return try await updateThread(id: threadID) { record in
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
                    let trimmedPath = worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines)
                    record.worktreePath = (trimmedPath?.isEmpty == false) ? trimmedPath : nil
                }
                record.updatedAt = Date()
            }

        case .switchProvider(let threadID, let modelSelection):
            return try await handleSwitchProvider(threadID: threadID, modelSelection: modelSelection)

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
            return try await handleInterruptRun(threadID: threadID, clearQueue: clearQueue)

        case .stopThread(let threadID):
            return try await handleStopThread(threadID: threadID)

        case .editQueuedMessage(let threadID, let messageID, let text):
            return try await handleEditQueuedMessage(threadID: threadID, messageID: messageID, text: text)

        case .reorderQueuedMessage(let threadID, let messageID, let toIndex):
            return try await handleReorderQueuedMessage(threadID: threadID, messageID: messageID, toIndex: toIndex)

        case .removeQueuedMessage(let threadID, let messageID):
            return try await handleRemoveQueuedMessage(threadID: threadID, messageID: messageID)

        case .setRuntimeMode(let threadID, let runtimeMode):
            return try await updateThread(id: threadID) { record in
                record.runtimeMode = runtimeMode
                record.updatedAt = Date()
            }

        case .setInteractionMode(let threadID, let interactionMode):
            return try await updateThread(id: threadID) { record in
                record.interactionMode = interactionMode
                record.updatedAt = Date()
            }

        case .setModelSelection(let threadID, let modelSelection):
            return try await handleSetModelSelection(threadID: threadID, modelSelection: modelSelection)

        case .resolveRuntimeRequest(let threadID, let requestID, let resolution):
            return try await handleResolveRuntimeRequest(
                threadID: threadID,
                requestID: requestID,
                resolution: resolution
            )

        case .rollbackCheckpoint(let threadID, let turnID, let filesOnly):
            return try await handleRollbackCheckpoint(
                threadID: threadID,
                turnID: turnID,
                filesOnly: filesOnly
            )

        case .rewindThread(let threadID, let upToTurnID):
            return try await handleRewindThread(threadID: threadID, upToTurnID: upToTurnID)
        }
    }

    // MARK: - Runtime Request Continuation Bridge

    /// Suspends until `resolveRuntimeRequest` is called for `(threadID, requestID)` or the run is interrupted.
    /// Safe across desktop UI and remote `t3-connect` callers.
    func awaitRuntimeRequestResolution(threadID: UUID, requestID: String) async -> RuntimeRequestResolution {
        let key = RequestKey(threadID: threadID, requestID: requestID)
        if let alreadyResolved = resolvedRequests.removeValue(forKey: key) {
            return alreadyResolved
        }

        return await withCheckedContinuation { continuation in
            if var pending = pendingRequests[key] {
                pending.continuations.append(continuation)
                pendingRequests[key] = pending
            } else {
                let turnID = activeRuns[threadID]?.turnID ?? UUID()
                pendingRequests[key] = PendingRuntimeRequest(
                    turnID: turnID,
                    kind: .permission,
                    continuations: [continuation]
                )
            }
        }
    }

    /// Applies an AI-generated or manually refined thread title while tracking whether a second-pass refinement is still needed.
    @discardableResult
    func applyGeneratedThreadTitle(
        id: UUID,
        title: String,
        isManual: Bool,
        needsRefinement: Bool
    ) async throws -> AgentThreadRecord {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = try await updateThread(id: id) { record in
            if !trimmed.isEmpty {
                record.title = trimmed
            }
            record.hasCustomTitle = isManual
            record.titleNeedsRefinement = isManual ? false : needsRefinement
            record.updatedAt = Date()
        }
        await propagateChildSubagentTitleIfNeeded(childThread: updated)
        return updated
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

        let copiedTurns: [AgentTurnRecord]
        if let upToTurnID {
            guard let cutIndex = source.turns.firstIndex(where: { $0.id == upToTurnID }) else {
                throw OrchestrationError.turnNotFound(upToTurnID)
            }
            copiedTurns = Array(source.turns[...cutIndex])
        } else {
            copiedTurns = source.turns
        }

        let now = Date()
        let sanitizedTurns = copiedTurns.map { turn -> AgentTurnRecord in
            var copy = turn
            if copy.status.isActive {
                copy.status = .cancelled
                copy.finishedAt = copy.finishedAt ?? now
            }
            return copy
        }

        var forkedSessionID: String?
        var activeForkedSession: (any T3ProviderSession)?
        if !sanitizedTurns.isEmpty,
           let sourceSessionID = TurnHandoverInfo.normalizedNonEmpty(source.providerSessionID),
           let driver = await driverLookup(source.modelSelection.provider),
           driver.nativeCapabilities.supportsNativeFork {
            let boundaryTurnID = sanitizedTurns.last?.providerTurnID
            let boundaryAssistantID = sanitizedTurns.last?.providerAssistantMessageID
            let nextUserMessageID: String? = {
                guard let upToTurnID,
                      let cutIndex = source.turns.firstIndex(where: { $0.id == upToTurnID }),
                      cutIndex + 1 < source.turns.endIndex else {
                    return nil
                }
                return source.turns[cutIndex + 1].providerTurnID
            }()
            let config = await configLookup(source.modelSelection.provider, source.providerInstanceID)
            let cwd = (try? resolveWorkingDirectory(for: source)) ?? URL(fileURLWithPath: newWorktreePath ?? source.worktreePath ?? source.repoRootPath ?? FileManager.default.currentDirectoryPath, isDirectory: true)
            if let forkedSession = try? await driver.forkSession(
                config: config,
                cwd: cwd,
                sourceSessionID: sourceSessionID,
                boundaryTurnID: boundaryTurnID,
                boundaryAssistantMessageID: boundaryAssistantID,
                nextUserMessageID: nextUserMessageID,
                runtimeMode: source.runtimeMode,
                modelSelection: source.modelSelection
            ) {
                let sid = forkedSession.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !sid.isEmpty {
                    forkedSessionID = sid
                    activeForkedSession = forkedSession
                } else {
                    await forkedSession.close()
                }
            }
        }

        let forked = AgentThreadRecord(
            id: UUID(),
            title: "\(source.title) (Fork)",
            origin: source.origin,
            projectID: source.projectID,
            repoRootPath: source.repoRootPath,
            worktreePath: newWorktreePath ?? source.worktreePath,
            providerSessionID: forkedSessionID,
            providerInstanceID: source.providerInstanceID,
            modelSelection: source.modelSelection,
            runtimeMode: source.runtimeMode,
            interactionMode: source.interactionMode,
            turns: sanitizedTurns,
            queuedMessages: [],
            isPinned: false,
            isArchived: false,
            hasUnread: false,
            isRunning: false,
            latestTurnStatus: sanitizedTurns.last?.status,
            createdAt: now,
            updatedAt: now,
            pendingSessionRebuildReason: (sanitizedTurns.isEmpty || forkedSessionID != nil) ? nil : "fork"
        )
        try await threadStore.save(forked)
        if let activeForkedSession {
            activeSessions[forked.id] = activeForkedSession
        }
        broadcast(.threadCreated(forked))
        return forked
    }

    private func handleDeleteThread(threadID: UUID) async throws {
        if activeRuns[threadID] != nil {
            _ = try? await handleStopThread(threadID: threadID)
        } else if let session = activeSessions.removeValue(forKey: threadID) {
            await session.close()
        }
        cancelPendingRequests(for: threadID, decision: .cancel)
        pruneResolvedRequests(for: threadID)
        try await threadStore.delete(id: threadID)
        await checkpointService.deleteCheckpoints(forThreadID: threadID)
        broadcast(.threadDeleted(threadID: threadID))
    }

    private func handleSwitchProvider(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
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
        let providerChanged = initial.modelSelection.provider != modelSelection.provider
            || previousInstanceID != nextInstanceID

        if providerChanged {
            if activeRuns[threadID] != nil {
                _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
            }
            if let oldSession = activeSessions.removeValue(forKey: threadID) {
                await oldSession.close()
            }
        } else if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(modelSelection)
        }

        let updated = try await updateThread(id: threadID) { record in
            if providerChanged {
                record.providerSessionID = nil
                if !record.turns.isEmpty {
                    record.pendingSessionRebuildReason = "provider_switch"
                }
            }
            record.modelSelection = modelSelection
            record.providerInstanceID = nextInstanceID
            record.updatedAt = Date()
        }
        return updated
    }

    private func handleSetModelSelection(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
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
            return try await handleSwitchProvider(threadID: threadID, modelSelection: modelSelection)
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
        modelSelection: ModelSelection? = nil
    ) async throws -> AgentThreadRecord {
        try await handleDispatchMessage(
            threadID: threadID,
            text: text,
            attachments: attachments,
            mode: mode,
            turnID: turnID,
            clientMessageID: clientMessageID,
            composerContext: composerContext,
            modelSelection: modelSelection
        )
    }

    private static func switchesProvider(from record: AgentThreadRecord, to requested: ModelSelection) -> Bool {
        let existingInstanceID = ProviderRegistry.effectiveInstanceID(
            record.providerInstanceID ?? record.modelSelection.instanceID,
            for: record.modelSelection.provider
        )
        let nextInstanceID = ProviderRegistry.effectiveInstanceID(
            requested.instanceID,
            for: requested.provider
        )
        return record.modelSelection.provider != requested.provider
            || existingInstanceID != nextInstanceID
    }

    private func enqueueQueuedMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        clientMessageID: String?,
        composerContext: JSONValue?,
        modelSelection: ModelSelection?
    ) async throws -> AgentThreadRecord {
        try await updateThread(id: threadID) { record in
            let queued = QueuedThreadMessage(
                clientMessageID: clientMessageID,
                text: text,
                attachments: attachments,
                composerContext: composerContext,
                interactionMode: record.interactionMode,
                modelSelection: modelSelection ?? record.modelSelection
            )
            record.queuedMessages.append(queued)
            record.updatedAt = Date()
        }
    }

    private func handleDispatchMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        turnID explicitTurnID: UUID? = nil,
        clientMessageID: String? = nil,
        composerContext: JSONValue? = nil,
        modelSelection: ModelSelection? = nil
    ) async throws -> AgentThreadRecord {
        guard !AppEnvironment.isAppStore else {
            throw OrchestrationError.unsupportedInAppStore
        }
        guard let initial = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let extracted = AgentPromptContextEnvelope.extract(from: text, composerContext: composerContext)
        let cleanTrimmed = extracted.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTrimmed.isEmpty || !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestrationError.emptyMessage
        }

        if activeRuns[threadID] == nil && activeSessions[threadID] == nil && Self.needsOrphanedRunRecovery(initial) {
            _ = await recoverOrphanedThreadIfNeeded(id: threadID)
        }

        let currentSnapshot = await threadStore.thread(id: threadID) ?? initial
        let isBusy = activeRuns[threadID] != nil || currentSnapshot.isRunning

        if isBusy {
            switch mode {
            case .queueAfterActive:
                return try await enqueueQueuedMessage(
                    threadID: threadID,
                    text: text,
                    attachments: attachments,
                    clientMessageID: clientMessageID,
                    composerContext: composerContext,
                    modelSelection: modelSelection
                )

            case .steerActive:
                if let session = activeSessions[threadID] {
                    if let modelSelection, !Self.switchesProvider(from: currentSnapshot, to: modelSelection) {
                        _ = try? await handleSetModelSelection(threadID: threadID, modelSelection: modelSelection)
                    }
                    do {
                        try await session.steer(extracted.fullPrompt ?? extracted.userMessage, attachments: attachments)
                        let activeTurnID = activeRuns[threadID]?.turnID
                        let displayText = cleanTrimmed.isEmpty ? trimmed : cleanTrimmed
                        let now = Date()
                        return try await updateThread(id: threadID) { record in
                            if let activeTurnID,
                               let idx = record.turns.firstIndex(where: { $0.id == activeTurnID }) {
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
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Mirror t3code: if the active turn finished concurrently during steer delivery, fall through
                        // and start a fresh turn immediately; if still active (steer declined), queue gracefully.
                        let storedRunning = (await threadStore.thread(id: threadID))?.isRunning == true
                        let stillBusy = activeRuns[threadID] != nil || storedRunning
                        if stillBusy {
                            return try await enqueueQueuedMessage(
                                threadID: threadID,
                                text: text,
                                attachments: attachments,
                                clientMessageID: clientMessageID,
                                composerContext: composerContext,
                                modelSelection: modelSelection
                            )
                        }
                    }
                } else {
                    return try await enqueueQueuedMessage(
                        threadID: threadID,
                        text: text,
                        attachments: attachments,
                        clientMessageID: clientMessageID,
                        composerContext: composerContext,
                        modelSelection: modelSelection
                    )
                }

            case .restartActive:
                _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
                guard activeRuns[threadID] == nil else {
                    throw OrchestrationError.threadBusy(threadID)
                }

            case .startImmediately:
                // Mirror t3code: dispatching while a turn is active queues behind the running turn instead of failing.
                return try await enqueueQueuedMessage(
                    threadID: threadID,
                    text: text,
                    attachments: attachments,
                    clientMessageID: clientMessageID,
                    composerContext: composerContext,
                    modelSelection: modelSelection
                )
            }
        }

        if !isBusy, Self.isAwaitingInteractiveQuestion(currentSnapshot), mode != .queueAfterActive {
            _ = try? await updateThread(id: threadID) { record in
                let now = Date()
                record.questionDraftsByRequestID.removeAll()
                for idx in record.turns.indices where record.turns[idx].status.isActive || Self.hasActiveItem(in: record.turns[idx]) {
                    Self.cancelActiveItems(in: &record.turns[idx], at: now)
                    if record.turns[idx].status.isActive {
                        record.turns[idx].status = .cancelled
                        record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                    }
                }
                if record.latestTurnStatus?.isActive == true {
                    record.latestTurnStatus = .cancelled
                }
                record.updatedAt = now
            }
        }

        if let modelSelection,
           let preStartSnapshot = await threadStore.thread(id: threadID),
           preStartSnapshot.modelSelection != modelSelection || Self.switchesProvider(from: preStartSnapshot, to: modelSelection) {
            _ = try await handleSetModelSelection(threadID: threadID, modelSelection: modelSelection)
        }

        guard let fresh = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        return try await startTurn(
            on: fresh,
            text: text,
            attachments: attachments,
            composerContext: composerContext,
            interactionMode: fresh.interactionMode,
            modelSelection: fresh.modelSelection,
            turnID: explicitTurnID,
            clientMessageID: clientMessageID
        )
    }

    private func handleInterruptRun(threadID: UUID, clearQueue: Bool) async throws -> AgentThreadRecord {
        guard await threadStore.thread(id: threadID) != nil else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        cancelPendingRequests(for: threadID, decision: .cancel)

        if var run = activeRuns[threadID] {
            run.wasInterruptedByUser = true
            activeRuns[threadID] = run
            if let session = activeSessions[threadID] {
                try? await session.interrupt()
            }
            run.task.cancel()
            await run.task.value
        }

        return try await updateThread(id: threadID) { record in
            let now = Date()
            record.questionDraftsByRequestID.removeAll()
            let hasActiveWork = record.isRunning
                || record.latestTurnStatus?.isActive == true
                || record.subagentMetadata?.status.isActive == true
                || record.turns.contains { $0.status.isActive || Self.hasActiveItem(in: $0) }
                || record.swarmBoardState?.needsFinalization == true
            if hasActiveWork {
                record.isRunning = false
                for idx in record.turns.indices where record.turns[idx].status.isActive || Self.hasActiveItem(in: record.turns[idx]) {
                    Self.cancelActiveItems(in: &record.turns[idx], at: now)
                    if record.turns[idx].status.isActive {
                        record.turns[idx].status = .cancelled
                        record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                    }
                }
                if record.latestTurnStatus?.isActive == true {
                    record.latestTurnStatus = .cancelled
                }
                if var meta = record.subagentMetadata, meta.status.isActive {
                    meta.status = .cancelled
                    meta.finishedAt = meta.finishedAt ?? now
                    record.subagentMetadata = meta
                }
                if let boardState = record.swarmBoardState, boardState.needsFinalization {
                    record.swarmBoardState = boardState.finalizedForEndedSession()
                }
            }
            if clearQueue && !record.queuedMessages.isEmpty {
                record.queuedMessages.removeAll()
            }
            record.updatedAt = now
        }
    }

    private func handleStopThread(threadID: UUID) async throws -> AgentThreadRecord {
        let updated = try await handleInterruptRun(threadID: threadID, clearQueue: true)
        if let session = activeSessions.removeValue(forKey: threadID) {
            await session.close()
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
        let isLiveSession = hasPending || activeRuns[threadID] != nil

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

        if let pending {
            for continuation in pending.continuations {
                continuation.resume(returning: resolution)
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
            if let started = try? await startTurn(
                on: record,
                text: promptText,
                attachments: [],
                interactionMode: record.interactionMode,
                modelSelection: record.modelSelection
            ) {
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

    private func handleRollbackCheckpoint(
        threadID: UUID,
        turnID: UUID,
        filesOnly: Bool
    ) async throws -> AgentThreadRecord {
        if activeRuns[threadID] != nil {
            _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
        }

        guard let existing = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        guard existing.turns.contains(where: { $0.id == turnID }) else {
            throw OrchestrationError.turnNotFound(turnID)
        }
        guard let snapshot = await checkpointService.snapshot(threadID: threadID, turnID: turnID) else {
            throw OrchestrationError.checkpointNotFound(turnID)
        }

        try await checkpointService.rollback(checkpoint: snapshot)

        let refreshedTargetFiles: [TurnChangedFile] = filesOnly
            ? await checkpointService.changedFiles(from: snapshot, to: nil)
            : []

        if !filesOnly, let oldSession = activeSessions.removeValue(forKey: threadID) {
            await oldSession.close()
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
        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> [UUID] in
            var removedTurnIDs: [UUID] = []
            guard let idx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                throw OrchestrationError.turnNotFound(turnID)
            }
            if !filesOnly {
                removedTurnIDs = record.turns[idx...].map(\.id)
                record.turns = Array(record.turns[..<idx])
                record.latestTurnStatus = record.turns.last?.status
                record.isRunning = false
                record.queuedMessages.removeAll()
                Self.applyRollbackOutcome(resolvedNativeOutcome, to: &record, fallbackReason: "rollback")
            } else {
                record.turns[idx].changedFiles = refreshedTargetFiles
                for afterIdx in record.turns.index(after: idx)..<record.turns.endIndex {
                    record.turns[afterIdx].changedFiles = []
                }
            }
            record.updatedAt = Date()
            return removedTurnIDs
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        for removedTurnID in mutation.result {
            await checkpointService.deleteCheckpoint(threadID: threadID, turnID: removedTurnID)
        }

        broadcast(.checkpointRestored(threadID: threadID, turnID: turnID, filesOnly: filesOnly))
        broadcast(.threadUpdated(mutation.record))
        return mutation.record
    }

    private func handleRewindThread(
        threadID: UUID,
        upToTurnID: UUID
    ) async throws -> AgentThreadRecord {
        if activeRuns[threadID] != nil {
            _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
        }

        if let oldSession = activeSessions.removeValue(forKey: threadID) {
            await oldSession.close()
        }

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
        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> [UUID] in
            guard let idx = record.turns.firstIndex(where: { $0.id == upToTurnID }) else {
                throw OrchestrationError.turnNotFound(upToTurnID)
            }
            let removedTurnIDs = Array(record.turns[idx...].map(\.id))
            record.turns = Array(record.turns[..<idx])
            record.latestTurnStatus = record.turns.last?.status
            record.isRunning = false
            record.queuedMessages.removeAll()
            Self.applyRollbackOutcome(resolvedNativeOutcome, to: &record, fallbackReason: "rewind")
            record.updatedAt = Date()
            return removedTurnIDs
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        for removedTurnID in mutation.result {
            await checkpointService.deleteCheckpoint(threadID: threadID, turnID: removedTurnID)
        }

        broadcast(.threadUpdated(mutation.record))
        return mutation.record
    }

    // MARK: - Turn Execution & Streaming Accumulation

    private func startTurn(
        on existingRecord: AgentThreadRecord,
        text: String,
        attachments: [ChatAttachment],
        composerContext: JSONValue? = nil,
        interactionMode: InteractionMode,
        modelSelection: ModelSelection?,
        turnID explicitTurnID: UUID? = nil,
        clientMessageID: String? = nil,
        isAutoResumeContinuation: Bool = false
    ) async throws -> AgentThreadRecord {
        guard activeRuns[existingRecord.id] == nil else {
            throw OrchestrationError.threadBusy(existingRecord.id)
        }
        let threadID = existingRecord.id
        let effectiveModelSelection = modelSelection ?? existingRecord.modelSelection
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
            sideChatForkBoundaryCount = forkPlan.boundaryTurnCount
            sideChatUsedNativeFork = forkPlan.usedNativeFork
            if !forkPlan.contextBlock.isEmpty {
                let basePrompt = extracted.fullPrompt ?? extracted.userMessage
                extracted.fullPrompt = "\(forkPlan.contextBlock)\n\n---\n\n\(basePrompt)"
            }
        } else if !existingRecord.turns.isEmpty {
            let willNeedPortableRecovery: Bool = {
                if existingRecord.pendingNativeRollbackAssistantMessageID != nil { return false }
                if existingRecord.pendingSessionRebuildReason != nil { return true }
                if existingRecord.providerSessionID == nil { return true }
                if let lastProvider = existingRecord.turns.last?.modelSelection?.provider,
                   lastProvider != effectiveModelSelection.provider {
                    return true
                }
                return false
            }()
            if willNeedPortableRecovery {
                let reason = existingRecord.pendingSessionRebuildReason ?? "session_recreated"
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
        let resolvedSideChatForkBoundaryCount = sideChatForkBoundaryCount
        let resolvedSideChatUsedNativeFork = sideChatUsedNativeFork
        let resolvedUserMessage = extracted.userMessage
        let resolvedFullPrompt = extracted.fullPrompt
        let providerPrompt = resolvedFullPrompt ?? resolvedUserMessage
        struct StartTurnSnapshot: Sendable {
            let turn: AgentTurnRecord
            let resumeSessionID: String?
            let resumeAtMessageID: String?
            let hadPreviousTurn: Bool
            let previousModelSelection: ModelSelection?
            let previousSessionID: String?
            let rebuildReason: String?
        }
        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> StartTurnSnapshot in
            guard !record.isRunning else {
                throw OrchestrationError.threadBusy(threadID)
            }
            let now = Date()
            let previousTurn = record.turns.last
            let rebuildReason = record.pendingSessionRebuildReason
            record.pendingSessionRebuildReason = nil
            let resumeAtMessageID = TurnHandoverInfo.normalizedNonEmpty(record.pendingNativeRollbackAssistantMessageID)
            record.pendingNativeRollbackAssistantMessageID = nil
            if let resolvedSideChatForkSessionID {
                record.providerSessionID = resolvedSideChatForkSessionID
            }
            if let resolvedSideChatForkBoundaryCount {
                record.sideChatForkBoundaryTurnCount = resolvedSideChatForkBoundaryCount
            }
            if let resolvedSideChatUsedNativeFork {
                record.sideChatUsedNativeFork = resolvedSideChatUsedNativeFork
            }
            let resumeSessionID = TurnHandoverInfo.normalizedNonEmpty(record.providerSessionID)
            let previousSessionID = TurnHandoverInfo.normalizedNonEmpty(previousTurn?.providerSessionID) ?? resumeSessionID
            let willCreateFreshSession = previousTurn != nil && (resumeSessionID == nil || rebuildReason != nil)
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
                modelSelection: effectiveModelSelection,
                providerSessionID: willCreateFreshSession ? nil : resumeSessionID,
                handover: initialHandover,
                checkpointID: nil,
                status: .running,
                startedAt: now,
                isAutoResumeContinuation: isAutoResumeContinuation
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
                hadPreviousTurn: previousTurn != nil,
                previousModelSelection: previousTurn?.modelSelection,
                previousSessionID: previousSessionID,
                rebuildReason: rebuildReason
            )
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        let record = mutation.record
        let snapshot = mutation.result
        let turn = snapshot.turn
        let resumeSessionID = snapshot.resumeSessionID

        broadcast(.threadUpdated(record))
        broadcast(.turnStarted(threadID: record.id, turn: turn))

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
    ) async {
        guard let repoRoot = await Git.repositoryRoot(for: cwd),
              let snapshot = try? await checkpointService.capture(threadID: threadID, turnID: turnID, repoRoot: repoRoot) else {
            return
        }
        guard !Task.isCancelled else {
            await checkpointService.deleteCheckpoint(threadID: threadID, turnID: turnID)
            return
        }
        let prevTurnNeedsFreeze: Bool
        if let prevTurnID,
           let existing = await threadStore.thread(id: threadID),
           let prevTurn = existing.turns.first(where: { $0.id == prevTurnID }) {
            prevTurnNeedsFreeze = prevTurn.changedFiles.contains { $0.toTreeOID == nil }
        } else {
            prevTurnNeedsFreeze = false
        }
        let frozenPrevFiles: [TurnChangedFile]
        if prevTurnNeedsFreeze,
           let prevTurnID,
           let prevSnapshot = await checkpointService.snapshot(threadID: threadID, turnID: prevTurnID) {
            frozenPrevFiles = await checkpointService.changedFiles(from: prevSnapshot, to: snapshot)
        } else {
            frozenPrevFiles = []
        }
        if let updated = try? await threadStore.mutate(id: threadID, { record in
            if let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) {
                record.turns[turnIdx].checkpointID = snapshot.id
            }
            if prevTurnNeedsFreeze,
               let prevTurnID,
               let prevIdx = record.turns.firstIndex(where: { $0.id == prevTurnID }) {
                record.turns[prevIdx].changedFiles = frozenPrevFiles
            }
        }) {
            broadcast(.threadUpdated(updated))
        }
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
            // Capture the pre-turn Git checkpoint concurrently with session startup so neither blocks user bubble display
            // and the workspace tree is snapshotted before `sendPrompt` executes any edits.
            async let checkpointReady: Void = captureTurnCheckpointIfGitRepo(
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
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            )
            await reconcileTurnSessionAndHandover(
                threadID: threadID,
                turnID: turnID,
                actualSessionID: TurnHandoverInfo.normalizedNonEmpty(session.sessionID),
                reusedActiveSession: reusedActiveSession,
                resumeSessionID: resumeSessionID,
                hadPreviousTurn: hadPreviousTurn,
                previousModelSelection: previousModelSelection,
                previousSessionID: previousSessionID,
                currentModelSelection: modelSelection,
                rebuildReason: rebuildReason
            )
            _ = await checkpointReady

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
            thrownFailureMessage: thrownFailureMessage
        )
    }

    private func reconcileTurnSessionAndHandover(
        threadID: UUID,
        turnID: UUID,
        actualSessionID: String?,
        reusedActiveSession: Bool,
        resumeSessionID: String?,
        hadPreviousTurn: Bool,
        previousModelSelection: ModelSelection?,
        previousSessionID: String?,
        currentModelSelection: ModelSelection,
        rebuildReason: String?
    ) async {
        let sessionWasRecreated: Bool = {
            guard hadPreviousTurn, !reusedActiveSession else { return false }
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

        guard actualSessionID != nil || resolvedHandover != nil else { return }
        if let updated = try? await threadStore.mutate(id: threadID, { record in
            guard let idx = record.turns.firstIndex(where: { $0.id == turnID }) else { return }
            if let actualSessionID {
                record.turns[idx].providerSessionID = actualSessionID
            }
            if let resolvedHandover {
                record.turns[idx].handover = resolvedHandover
            }
        }) {
            broadcast(.threadUpdated(updated))
        }
    }

    nonisolated private static func applyRollbackOutcome(
        _ outcome: ProviderNativeRollbackOutcome,
        to record: inout AgentThreadRecord,
        fallbackReason: String
    ) {
        switch outcome {
        case .succeeded(let updatedSessionID):
            record.providerSessionID = updatedSessionID
            record.pendingSessionRebuildReason = nil
            record.pendingNativeRollbackAssistantMessageID = nil
        case .deferredResumeAt(let sessionID, let resumeAtMessageID):
            record.providerSessionID = sessionID
            record.pendingSessionRebuildReason = nil
            record.pendingNativeRollbackAssistantMessageID = resumeAtMessageID
        case .unsupported:
            record.providerSessionID = nil
            record.pendingNativeRollbackAssistantMessageID = nil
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
            return (nil, nil, false, block)
        }

        // Identify the latest completed/settled turn boundary in parent thread (`latest_stable`).
        let stableTurns = parentThread.turns.prefix(while: { !$0.status.isActive })
        let boundaryCount = stableTurns.count
        let lastStableTurn = stableTurns.last
        let hasActiveTurnAfterBoundary = boundaryCount < parentThread.turns.count
        let sameProvider = parentThread.modelSelection.provider == effectiveModelSelection.provider
        let sameInstance = ProviderRegistry.effectiveInstanceID(parentThread.modelSelection.instanceID, for: parentThread.modelSelection.provider)
            == ProviderRegistry.effectiveInstanceID(effectiveModelSelection.instanceID, for: effectiveModelSelection.provider)

        var forkedSessionID: String?
        var usedNativeFork = false

        if boundaryCount > 0,
           sameProvider,
           sameInstance,
           let parentSessionID = TurnHandoverInfo.normalizedNonEmpty(lastStableTurn?.providerSessionID ?? parentThread.providerSessionID),
           let driver = await driverLookup(effectiveModelSelection.provider),
           driver.nativeCapabilities.supportsNativeFork,
           (!hasActiveTurnAfterBoundary || driver.nativeCapabilities.supportsForkWhileRunning) {
            let nextUserMessageID: String? = hasActiveTurnAfterBoundary
                ? parentThread.turns[boundaryCount].providerTurnID
                : nil
            let canHonorBoundary: Bool = {
                if !hasActiveTurnAfterBoundary { return true }
                return driver.nativeCapabilities.supportsNativeForkFromTurn
                    && (lastStableTurn?.providerTurnID != nil || nextUserMessageID != nil)
            }()
            if canHonorBoundary {
                let config = await configLookup(effectiveModelSelection.provider, effectiveModelSelection.instanceID)
                if let forked = try? await driver.forkSession(
                    config: config,
                    cwd: workingDirectory,
                    sourceSessionID: parentSessionID,
                    boundaryTurnID: lastStableTurn?.providerTurnID,
                    boundaryAssistantMessageID: lastStableTurn?.providerAssistantMessageID,
                    nextUserMessageID: nextUserMessageID,
                    runtimeMode: sideThread.runtimeMode,
                    modelSelection: effectiveModelSelection
                ) {
                    let sid = forked.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sid.isEmpty {
                        activeSessions[sideThread.id] = forked
                        forkedSessionID = sid
                        usedNativeFork = true
                    } else {
                        await forked.close()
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
        return (forkedSessionID, boundaryCount, usedNativeFork, block)
    }

    private func obtainSession(
        threadID: UUID,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String? = nil,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection
    ) async throws -> (session: any T3ProviderSession, reusedActiveSession: Bool) {
        if let existing = activeSessions[threadID], existing.provider == modelSelection.provider {
            return (existing, true)
        }
        if let stale = activeSessions.removeValue(forKey: threadID) {
            await stale.close()
        }
        guard let driver = await driverLookup(modelSelection.provider) else {
            throw OrchestrationError.providerUnavailable(modelSelection.provider)
        }
        let config = await configLookup(modelSelection.provider, modelSelection.instanceID)
        let session: any T3ProviderSession
        if let resumeAtMessageID, !resumeAtMessageID.isEmpty {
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

        let sessionID = session.sessionID
        if !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try? await threadStore.mutate(id: threadID) { record in
                if record.providerSessionID != sessionID {
                    record.providerSessionID = sessionID
                }
            }
        }
        return (session, false)
    }

    private struct DeltaMutationResult: Sendable {
        var nextThinkingStartedAt: Date?
        var firstTokenAt: Date?
        var startedToolID: String?
        var startedToolAt: Date?
        var reportedStopReason: String?
        var reportedFailure: String?
        var pendingKindToRegister: PendingRequestKind?
        var openedRequestID: String?
        var openedRequestTitle: String?
        var openedRequestDetail: String?
        var openedRequestQuestions: [UserInputQuestion] = []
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

        let initialThinkingStartedAt = activeRuns[threadID]?.thinkingStartedAt
        let initialFirstTokenAt = activeRuns[threadID]?.firstTokenAt
        let toolStartTimes = activeRuns[threadID]?.toolCallStartTimes ?? [:]
        let existingStopReason = activeRuns[threadID]?.reportedStopReason

        guard let mutation = try? await threadStore.mutateReturning(id: threadID, persistPolicy: .debounced, { record -> DeltaMutationResult? in
            guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                return nil
            }
            var turn = record.turns[turnIdx]
            var result = DeltaMutationResult(
                nextThinkingStartedAt: initialThinkingStartedAt,
                firstTokenAt: initialFirstTokenAt,
                reportedStopReason: existingStopReason
            )

            switch delta {
            case .sessionStarted(let sessionID, _):
                let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    record.providerSessionID = trimmed
                    turn.providerSessionID = trimmed
                    if turnIdx > 0 {
                        let prevTurn = record.turns[turnIdx - 1]
                        if let prevSessionID = TurnHandoverInfo.normalizedNonEmpty(prevTurn.providerSessionID),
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

            case .turnCursor(let providerTurnID, let assistantMessageID):
                if let tid = providerTurnID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                    turn.providerTurnID = tid
                }
                if let mid = assistantMessageID?.trimmingCharacters(in: .whitespacesAndNewlines), !mid.isEmpty {
                    turn.providerAssistantMessageID = mid
                }

            case .thinkingDelta(let chunk):
                let now = Date()
                if result.firstTokenAt == nil {
                    result.firstTokenAt = now
                    var trace = turn.trace ?? MessageTraceUsage()
                    if trace.firstTokenLatencyMs == nil {
                        trace.firstTokenLatencyMs = max(0, Int(now.timeIntervalSince(turn.startedAt) * 1000))
                        turn.trace = trace
                    }
                }
                if result.nextThinkingStartedAt == nil {
                    result.nextThinkingStartedAt = now
                }
                turn.thinkingText.append(chunk)
                if let lastIdx = turn.items.indices.last,
                   case .thinking(let existing, true, _) = turn.items[lastIdx].kind {
                    turn.items[lastIdx].kind = .thinking(
                        text: existing + chunk,
                        isStreaming: true,
                        durationSeconds: nil
                    )
                } else {
                    turn.items.append(AgentTurnItem(kind: .thinking(text: chunk, isStreaming: true, durationSeconds: nil)))
                }

            case .thinkingFinished(let reportedDuration):
                let duration = Self.resolveThinkingDuration(reported: reportedDuration, startedAt: result.nextThinkingStartedAt)
                result.nextThinkingStartedAt = nil
                Self.finalizeOpenThinkingItem(in: &turn, durationSeconds: duration)

            case .messageDelta(let chunk):
                let now = Date()
                if result.firstTokenAt == nil {
                    result.firstTokenAt = now
                    var trace = turn.trace ?? MessageTraceUsage()
                    if trace.firstTokenLatencyMs == nil {
                        trace.firstTokenLatencyMs = max(0, Int(now.timeIntervalSince(turn.startedAt) * 1000))
                        turn.trace = trace
                    }
                }
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                turn.assistantMarkdown.append(chunk)
                if let lastIdx = turn.items.indices.last,
                   case .markdown(let existing) = turn.items[lastIdx].kind {
                    turn.items[lastIdx].kind = .markdown(text: existing + chunk)
                } else {
                    turn.items.append(AgentTurnItem(kind: .markdown(text: chunk)))
                }

            case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                result.startedToolID = id
                result.startedToolAt = Date()
                let resolvedTitle = title.isEmpty ? (kind ?? "Tool") : title
                if let idx = Self.findToolCallIndex(id: id, in: turn.items),
                   case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, _, let prevSegment, let prevDuration) = turn.items[idx].kind {
                    turn.items[idx].kind = .toolCall(
                        id: id,
                        title: resolvedTitle.isEmpty ? prevTitle : resolvedTitle,
                        kind: kind ?? prevKind,
                        input: input ?? prevInput,
                        output: prevOutput,
                        status: .inputStreaming,
                        segmentKey: segmentKey ?? prevSegment,
                        durationMs: prevDuration
                    )
                } else {
                    turn.items.append(AgentTurnItem(
                        kind: .toolCall(
                            id: id,
                            title: resolvedTitle,
                            kind: kind,
                            input: input,
                            output: nil,
                            status: .inputStreaming,
                            segmentKey: segmentKey,
                            durationMs: nil
                        )
                    ))
                }

            case .toolCallUpdated(let id, let title, let status, let input, let output):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                if let idx = Self.findToolCallIndex(id: id, in: turn.items),
                   case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, _, let prevSegment, let prevDuration) = turn.items[idx].kind {
                    var durationMs = prevDuration
                    if durationMs == nil, status.isTerminal {
                        let started = toolStartTimes[id] ?? turn.items[idx].createdAt
                        durationMs = max(0, Int(Date().timeIntervalSince(started) * 1000))
                    }
                    let merged = CommandToolFormatter.mergeToolCallUpdate(
                        previousTitle: prevTitle,
                        previousKind: prevKind,
                        previousInput: prevInput,
                        incomingTitle: title,
                        incomingInput: input
                    )
                    turn.items[idx].kind = .toolCall(
                        id: id,
                        title: merged.title,
                        kind: merged.kind,
                        input: merged.input,
                        output: output ?? prevOutput,
                        status: status,
                        segmentKey: prevSegment,
                        durationMs: durationMs
                    )
                } else {
                    let now = Date()
                    if !status.isTerminal {
                        result.startedToolID = id
                        result.startedToolAt = now
                    }
                    let durationMs: Int? = status.isTerminal ? toolStartTimes[id].map { max(0, Int(now.timeIntervalSince($0) * 1000)) } : nil
                    turn.items.append(AgentTurnItem(
                        createdAt: now,
                        kind: .toolCall(
                            id: id,
                            title: (title?.isEmpty == false) ? title! : "Tool",
                            kind: nil,
                            input: input,
                            output: output,
                            status: status,
                            segmentKey: nil,
                            durationMs: durationMs
                        )
                    ))
                }

            case .permissionRequested(let id, let title, let kind, let detail, let rawCommand, let targetPaths):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                let composedDetail = Self.composePermissionDetail(
                    kind: kind,
                    detail: detail,
                    rawCommand: rawCommand,
                    targetPaths: targetPaths
                )
                turn.items.append(AgentTurnItem(
                    kind: .runtimeRequest(
                        requestID: id,
                        title: title,
                        detail: composedDetail,
                        questions: [],
                        resolution: nil
                    )
                ))
                turn.status = .waitingApproval
                record.latestTurnStatus = .waitingApproval
                record.settledOverride = .active
                record.unsettledAt = Date()
                result.pendingKindToRegister = .permission
                result.openedRequestID = id
                result.openedRequestTitle = title
                result.openedRequestDetail = composedDetail

            case .userInputRequested(let id, let title, let questions):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                let resolvedTitle = (title?.isEmpty == false)
                    ? title!
                    : (questions.first?.header ?? questions.first?.question ?? "Input Required")
                turn.items.append(AgentTurnItem(
                    kind: .runtimeRequest(
                        requestID: id,
                        title: resolvedTitle,
                        detail: nil,
                        questions: questions,
                        resolution: nil
                    )
                ))
                turn.status = .waitingApproval
                record.latestTurnStatus = .waitingApproval
                record.settledOverride = .active
                record.unsettledAt = Date()
                result.pendingKindToRegister = .userInput
                result.openedRequestID = id
                result.openedRequestTitle = resolvedTitle
                result.openedRequestQuestions = questions

            case .usageUpdated(let incoming):
                turn.trace = (turn.trace ?? MessageTraceUsage()).merging(
                    incoming,
                    fallbackToolCallsCount: Self.countToolCalls(in: turn.items),
                    fallbackStopReason: existingStopReason
                )

            case .taskStepsUpdated(let steps):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                turn.taskSteps = steps

            case .slashCommandsUpdated, .subagentUpdated, .subagentChildEvent:
                break

            case .swarmBoardUpdated(let boardState):
                record.swarmBoardState = boardState

            case .statusNote(let note):
                let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    turn.items.append(AgentTurnItem(kind: .statusNote(text: trimmed, isError: false)))
                }

            case .turnCompleted(let stopReason):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                result.reportedStopReason = stopReason

            case .turnFailed(let message):
                Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &result.nextThinkingStartedAt)
                result.reportedFailure = message
                turn.items.append(AgentTurnItem(kind: .error(message)))
            }

            record.turns[turnIdx] = turn
            record.updatedAt = Date()
            return result
        }), let effect = mutation.result else {
            return
        }

        if var run = activeRuns[threadID], run.turnID == turnID {
            run.thinkingStartedAt = effect.nextThinkingStartedAt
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
        }

        if let requestID = effect.openedRequestID, let kind = effect.pendingKindToRegister {
            let key = RequestKey(threadID: threadID, requestID: requestID)
            if pendingRequests[key] == nil {
                pendingRequests[key] = PendingRuntimeRequest(turnID: turnID, kind: kind, continuations: [])
            } else {
                pendingRequests[key]?.kind = kind
            }
        }

        let updatedRecord = mutation.record
        broadcast(.turnDelta(threadID: threadID, turnID: turnID, delta: delta))
        if let requestID = effect.openedRequestID, let title = effect.openedRequestTitle {
            try? await threadStore.flush(id: threadID)
            broadcast(.runtimeRequestOpened(
                threadID: threadID,
                turnID: turnID,
                requestID: requestID,
                title: title,
                detail: effect.openedRequestDetail,
                questions: effect.openedRequestQuestions
            ))
            broadcast(.threadUpdated(updatedRecord))
            await notifyDirect(
                thread: updatedRecord,
                turnID: turnID,
                kind: effect.pendingKindToRegister == .userInput ? .userInputRequested : .approvalRequested,
                message: title
            )
        }
    }

    private func isolateSessionChangedFiles(
        _ rawChangedFiles: [TurnChangedFile],
        threadID: UUID,
        turnID: UUID,
        preSnapshot: CheckpointSnapshot?,
        activeRun: ActiveRun?
    ) async -> [TurnChangedFile] {
        guard !rawChangedFiles.isEmpty, let preSnapshot else {
            return rawChangedFiles
        }
        let allThreads = await threadStore.listThreads(includeArchived: true)
        guard let selfThread = allThreads.first(where: { $0.id == threadID }),
              let selfTurn = selfThread.turns.first(where: { $0.id == turnID }) else {
            return rawChangedFiles
        }
        let repoURL = URL(fileURLWithPath: preSnapshot.repoRootPath, isDirectory: true)
        let canonicalSnapRoot = CanonicalPathCache.resolve(preSnapshot.repoRootPath)

        let childThreadIDs: Set<UUID> = Set(selfTurn.items.compactMap { item in
            if case .subagent(_, _, _, _, _, _, _, _, _, let cid, _, _, _) = item.kind {
                return cid
            }
            return nil
        })
        let childThreads = allThreads.filter { childThreadIDs.contains($0.id) }
        let selfAttribution = SessionFileAttribution.analyze(
            items: selfTurn.items,
            childThreads: childThreads,
            repoRoot: repoURL
        )

        let turnStart = selfTurn.startedAt
        let turnEnd = Date()
        let explicitPeerIDs = activeRun?.concurrentPeerThreadIDs ?? []
        var peerExcludedPaths: Set<String> = []
        var hasOverlappingPeers = !explicitPeerIDs.isEmpty

        for other in allThreads where other.id != threadID && !childThreadIDs.contains(other.id) && other.parentThreadID != threadID {
            let otherRootRaw = other.worktreePath ?? other.repoRootPath
            let sameRoot = otherRootRaw.map { CanonicalPathCache.resolve($0) == canonicalSnapRoot } ?? false
            guard sameRoot || explicitPeerIDs.contains(other.id) else { continue }

            for peerTurn in other.turns {
                if peerTurn.finishedAt == nil && !other.isRunning && !peerTurn.status.isActive && activeRuns[other.id] == nil {
                    continue
                }
                let peerEnd = peerTurn.finishedAt ?? turnEnd
                let overlaps = peerTurn.startedAt <= turnEnd && peerEnd >= turnStart
                guard overlaps || (explicitPeerIDs.contains(other.id) && peerEnd >= turnStart) else {
                    continue
                }
                hasOverlappingPeers = true
                let peerAttr = SessionFileAttribution.analyze(items: peerTurn.items, repoRoot: repoURL)
                peerExcludedPaths.formUnion(peerAttr.editedPaths)
                if peerAttr.editedPaths.isEmpty && !peerTurn.changedFiles.isEmpty {
                    peerExcludedPaths.formUnion(peerTurn.changedFiles.map(\.path))
                }
            }
        }

        return SessionFileAttribution.filterChangedFiles(
            rawChangedFiles,
            selfAttribution: selfAttribution,
            peerExcludedPaths: peerExcludedPaths,
            hasOverlappingPeerRuns: hasOverlappingPeers
        )
    }

    private func finalizeTurn(
        threadID: UUID,
        turnID: UUID,
        initialStatus: AgentTurnStatus,
        thrownFailureMessage: String?
    ) async {
        let preSnapshot = await checkpointService.snapshot(threadID: threadID, turnID: turnID)
        let rawChangedFiles: [TurnChangedFile]
        if let snap = preSnapshot {
            if let outcome = await checkpointService.capturePostTurnSnapshotIfChanged(since: snap) {
                switch outcome {
                case .unchanged:
                    rawChangedFiles = []
                case .snapshot(let postSnap):
                    rawChangedFiles = await checkpointService.changedFiles(from: snap, toPostTurn: postSnap)
                }
            } else {
                rawChangedFiles = await checkpointService.changedFiles(from: snap, to: nil)
            }
        } else {
            rawChangedFiles = []
        }

        let run = activeRuns.removeValue(forKey: threadID)
        let computedChangedFiles: [TurnChangedFile] = await isolateSessionChangedFiles(
            rawChangedFiles,
            threadID: threadID,
            turnID: turnID,
            preSnapshot: preSnapshot,
            activeRun: run
        )
        let wasInterrupted = run?.wasInterruptedByUser == true
        cancelPendingRequests(for: threadID, decision: .cancel)
        pruneResolvedRequests(for: threadID)

        let capturedThinkingStartedAt = run?.thinkingStartedAt
        let capturedFirstTokenAt = run?.firstTokenAt
        let capturedReportedFailure = run?.reportedFailure
        let capturedReportedStopReason = run?.reportedStopReason

        guard let mutation = try? await threadStore.mutateReturning(id: threadID, { record -> (AgentTurnRecord, AgentTurnStatus, QueuedThreadMessage?, [(subagentID: String, childThreadID: UUID?)])? in
            guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
                // Ensure the thread does not stay permanently marked as running if its turn was already pruned or replaced.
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
            Self.closeActiveThinkingIfNeeded(in: &turn, thinkingStartedAt: &mutableThinkingStart)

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

            let finishedAt = Date()
            turn.finishedAt = finishedAt
            turn.status = resolvedStatus
            turn.changedFiles = computedChangedFiles

            let computedTTFT = capturedFirstTokenAt.map { max(0, Int($0.timeIntervalSince(turn.startedAt) * 1000)) }
            let toolCallsCount = Self.countToolCalls(in: turn.items)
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
            Self.cancelActiveItems(in: &turn, at: finishedAt)
            record.turns[turnIdx] = turn
            record.isRunning = false
            record.latestTurnStatus = resolvedStatus
            record.hasUnread = true
            record.questionDraftsByRequestID.removeAll()
            if let boardState = record.swarmBoardState, boardState.needsFinalization {
                record.swarmBoardState = boardState.finalizedForEndedSession()
            }
            if resolvedStatus.isFailed {
                record.settledOverride = .active
                record.unsettledAt = finishedAt
            }
            record.updatedAt = finishedAt

            // Automatically dequeue the next queued follow-up message only when the turn finished cleanly without user interruption.
            var nextQueued: QueuedThreadMessage?
            if resolvedStatus == .completed, !wasInterrupted, !record.queuedMessages.isEmpty {
                nextQueued = record.queuedMessages.removeFirst()
            }
            return (turn, resolvedStatus, nextQueued, activeSubagentRefs)
        }), let result = mutation.result else {
            return
        }

        let record = mutation.record
        let turn = result.0
        let resolvedStatus = result.1
        let nextQueued = result.2
        let activeSubagentRefs = result.3

        if !activeSubagentRefs.isEmpty {
            await cancelStillActiveSubagents(
                activeSubagentRefs,
                parentThreadID: threadID,
                at: turn.finishedAt ?? Date()
            )
        }

        broadcast(.turnFinished(threadID: threadID, turn: turn))
        broadcast(.threadUpdated(record))

        switch resolvedStatus {
        case .completed:
            let summary = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            await notifyDirect(
                thread: record,
                turnID: turnID,
                kind: .completed,
                message: summary.isEmpty ? "Turn completed" : String(summary.prefix(240))
            )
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

        if let nextQueued, !AppEnvironment.isAppStore {
            if var freshRecord = await threadStore.thread(id: threadID),
               !freshRecord.isArchived,
               !freshRecord.isRunning,
               activeRuns[threadID] == nil {
                if let queuedSelection = nextQueued.modelSelection,
                   queuedSelection != freshRecord.modelSelection || Self.switchesProvider(from: freshRecord, to: queuedSelection) {
                    if let switched = try? await handleSetModelSelection(threadID: threadID, modelSelection: queuedSelection) {
                        freshRecord = switched
                    }
                }
                _ = try? await startTurn(
                    on: freshRecord,
                    text: nextQueued.text,
                    attachments: nextQueued.attachments,
                    composerContext: nextQueued.composerContext,
                    interactionMode: nextQueued.interactionMode,
                    modelSelection: nextQueued.modelSelection,
                    clientMessageID: nextQueued.clientMessageID
                )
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

    private func resolveWorkingDirectory(for record: AgentThreadRecord) throws -> URL {
        let candidate = record.worktreePath ?? record.repoRootPath
        if let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir),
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
                for continuation in pending.continuations {
                    continuation.resume(returning: resolution)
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
                subscriber.continuation.yield(event)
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

    @discardableResult
    private static func closeActiveThinkingIfNeeded(
        in turn: inout AgentTurnRecord,
        thinkingStartedAt: inout Date?
    ) -> TimeInterval? {
        guard let startedAt = thinkingStartedAt else {
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
            return nil
        }
        let duration = max(0, Date().timeIntervalSince(startedAt))
        thinkingStartedAt = nil
        finalizeOpenThinkingItem(in: &turn, durationSeconds: duration)
        return duration
    }

    private static func resolveThinkingDuration(reported: TimeInterval, startedAt: Date?) -> TimeInterval {
        if reported > 0 { return reported }
        if let startedAt { return max(0, Date().timeIntervalSince(startedAt)) }
        return 0
    }

    private static func finalizeOpenThinkingItem(in turn: inout AgentTurnRecord, durationSeconds: TimeInterval?) {
        for idx in turn.items.indices.reversed() {
            if case .thinking(let text, true, let existingDuration) = turn.items[idx].kind {
                let blockDuration = durationSeconds ?? existingDuration
                turn.items[idx].kind = .thinking(
                    text: text,
                    isStreaming: false,
                    durationSeconds: blockDuration
                )
                if let blockDuration {
                    turn.thinkingDurationSeconds = (turn.thinkingDurationSeconds ?? 0) + blockDuration
                }
                break
            }
        }
    }

    private static func findToolCallIndex(id: String, in items: [AgentTurnItem]) -> Int? {
        items.lastIndex { item in
            if case .toolCall(let existingID, _, _, _, _, _, _, _) = item.kind {
                return existingID == id
            }
            return false
        }
    }

    private static func countToolCalls(in items: [AgentTurnItem]) -> Int {
        var seen = Set<String>()
        for item in items {
            if case .toolCall(let id, _, _, _, _, _, _, _) = item.kind {
                seen.insert(id)
            }
        }
        return seen.count
    }

    private static func isTerminalToolStatus(_ status: ToolCallStatus) -> Bool {
        status.isTerminal
    }

    private static func hasActiveItem(in turn: AgentTurnRecord) -> Bool {
        for item in turn.items {
            switch item.kind {
            case .thinking(_, true, _):
                return true
            case .toolCall(_, _, _, _, _, let status, _, _) where !isTerminalToolStatus(status):
                return true
            case .subagent(_, _, _, _, _, let status, _, _, _, _, _, _, _) where status.isActive:
                return true
            case .runtimeRequest(_, _, _, _, nil):
                return true
            default:
                continue
            }
        }
        return false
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
                where !isTerminalToolStatus(status) && !isQuestionToolCall(title: title, kind: kind):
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
                } else if record.turns[idx].status.isActive || hasActiveItem(in: record.turns[idx]) {
                    return true
                }
            }
            return false
        }
        return record.isRunning
            || record.latestTurnStatus?.isActive == true
            || record.subagentMetadata?.status.isActive == true
            || record.turns.contains { $0.status.isActive || hasActiveItem(in: $0) }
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

    private static func cancelActiveItems(in turn: inout AgentTurnRecord, at now: Date) {
        finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
        for itemIdx in turn.items.indices {
            switch turn.items[itemIdx].kind {
            case .toolCall(let id, let title, let kind, let input, let output, let status, let seg, let dur)
                where !isTerminalToolStatus(status):
                turn.items[itemIdx].kind = .toolCall(
                    id: id,
                    title: title,
                    kind: kind,
                    input: input,
                    output: output,
                    status: .cancelled,
                    segmentKey: seg,
                    durationMs: dur
                )
            case .subagent(
                let id, let title, let role, let agentType, let modelID,
                let status, let prompt, let resultText, let errorMessage,
                let childThreadID, let childSessionID, let usage, let durationMs
            ) where status.isActive:
                turn.items[itemIdx].kind = .subagent(
                    id: id,
                    title: title,
                    role: role,
                    agentType: agentType,
                    modelID: modelID,
                    status: .cancelled,
                    prompt: prompt,
                    resultText: resultText,
                    errorMessage: errorMessage,
                    childThreadID: childThreadID,
                    childSessionID: childSessionID,
                    usage: usage,
                    durationMs: durationMs
                )
            case .runtimeRequest(let requestID, let title, let detail, let questions, nil):
                turn.items[itemIdx].kind = .runtimeRequest(
                    requestID: requestID,
                    title: title,
                    detail: detail,
                    questions: questions,
                    resolution: RuntimeRequestResolution(decision: .cancel, resolvedAt: now)
                )
            default:
                break
            }
        }
    }

    @discardableResult
    private static func settleOrphanedRunningState(
        in record: inout AgentThreadRecord,
        interruptionNote: String?,
        at now: Date = Date()
    ) -> Bool {
        guard needsOrphanedRunRecovery(record) else { return false }
        record.isRunning = false

        if isAwaitingInteractiveQuestion(record), let lastIdx = record.turns.indices.last {
            // Preserve the waiting interactive question stage and any saved user draft answers across restarts.
            for idx in record.turns.indices where idx < lastIdx {
                let wasTurnActive = record.turns[idx].status.isActive
                guard wasTurnActive || hasActiveItem(in: record.turns[idx]) else { continue }
                cancelActiveItems(in: &record.turns[idx], at: now)
                if wasTurnActive {
                    record.turns[idx].status = .cancelled
                    record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                }
            }
            finalizeOpenThinkingItem(in: &record.turns[lastIdx], durationSeconds: nil)
            record.latestTurnStatus = record.turns[lastIdx].status
            if let boardState = record.swarmBoardState, boardState.needsFinalization {
                record.swarmBoardState = boardState.finalizedForEndedSession()
            }
            record.updatedAt = now
            return true
        }

        record.questionDraftsByRequestID.removeAll()
        for idx in record.turns.indices {
            let wasTurnActive = record.turns[idx].status.isActive
            guard wasTurnActive || hasActiveItem(in: record.turns[idx]) else { continue }
            cancelActiveItems(in: &record.turns[idx], at: now)
            if wasTurnActive {
                record.turns[idx].status = .cancelled
                record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                if let interruptionNote, !interruptionNote.isEmpty {
                    let alreadyNoted = record.turns[idx].items.last.map {
                        if case .statusNote(let text, _) = $0.kind {
                            return text == interruptionNote
                        }
                        return false
                    } ?? false
                    if !alreadyNoted {
                        record.turns[idx].items.append(AgentTurnItem(
                            createdAt: now,
                            kind: .statusNote(text: interruptionNote, isError: false)
                        ))
                    }
                }
            }
        }
        record.latestTurnStatus = record.turns.last?.status
        if var meta = record.subagentMetadata, meta.status.isActive {
            meta.status = .cancelled
            meta.finishedAt = meta.finishedAt ?? now
            record.subagentMetadata = meta
        }
        if let boardState = record.swarmBoardState, boardState.needsFinalization {
            record.swarmBoardState = boardState.finalizedForEndedSession()
        }
        record.updatedAt = now
        return true
    }

    private static func composePermissionDetail(
        kind: String?,
        detail: String?,
        rawCommand: String?,
        targetPaths: [String]
    ) -> String? {
        var parts: [String] = []
        if let kind, !kind.isEmpty { parts.append("[\(kind)]") }
        if let detail, !detail.isEmpty { parts.append(detail) }
        if let rawCommand, !rawCommand.isEmpty { parts.append("Command: \(rawCommand)") }
        if !targetPaths.isEmpty { parts.append("Paths: \(targetPaths.joined(separator: ", "))") }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // MARK: - Subagent Child Thread Orchestration

    private func resolveOrCreateSubagentChildThread(
        payload: SubagentUpdatePayload,
        parentThreadID: UUID,
        preserveTerminalStatus: Bool = false
    ) async -> AgentThreadRecord? {
        let key = SubagentChildKey(parentThreadID: parentThreadID, subagentID: payload.subagentID)
        var existingID = subagentChildThreadIDs[key]

        if existingID == nil {
            let allThreads = await threadStore.listThreads(includeArchived: true)
            if let matched = allThreads.first(where: { thread in
                guard thread.origin == .subagent, thread.parentThreadID == parentThreadID else { return false }
                if thread.subagentMetadata?.providerSubagentID == payload.subagentID { return true }
                if let childSID = payload.childSessionID, !childSID.isEmpty,
                   thread.subagentMetadata?.childSessionID == childSID {
                    return true
                }
                return false
            }) {
                existingID = matched.id
                subagentChildThreadIDs[key] = matched.id
            }
        }

        if let existingID {
            let updated = try? await threadStore.mutate(id: existingID) { child in
                let now = Date()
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
                    child.modelSelection = Self.derivedSubagentModelSelection(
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
                        status: Self.mapSubagentStatusToTurnStatus(effectiveStatus, error: meta.errorMessage),
                        startedAt: meta.startedAt ?? child.createdAt
                    )]
                } else {
                    var turn = child.turns[0]
                    if let prompt = meta.prompt, !prompt.isEmpty,
                       (turn.userMessage.isEmpty || turn.userMessage.hasPrefix("Subagent #") || turn.userMessage == meta.role) {
                        turn.userMessage = prompt
                    }
                    if let usage = payload.usage {
                        turn.trace = (turn.trace ?? MessageTraceUsage()).merging(usage, fallbackToolCallsCount: Self.countToolCalls(in: turn.items))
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
                    turn.status = Self.mapSubagentStatusToTurnStatus(effectiveStatus, error: meta.errorMessage)
                    if effectiveStatus.isTerminal {
                        turn.finishedAt = turn.finishedAt ?? meta.finishedAt ?? now
                    } else {
                        turn.finishedAt = nil
                    }
                    child.turns[0] = turn
                }

                child.isRunning = effectiveStatus.isActive
                child.latestTurnStatus = child.turns.first?.status
                child.updatedAt = now
            }
            if let updated {
                broadcast(.threadUpdated(updated))
            }
            return updated
        }

        guard let parent = await threadStore.thread(id: parentThreadID) else {
            return nil
        }
        let allExisting = await threadStore.listThreads(includeArchived: true)
        let ordinal = allExisting.filter { $0.origin == .subagent && $0.parentThreadID == parentThreadID }.count + 1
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
        let childRecord = AgentThreadRecord(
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
        do {
            try await threadStore.save(childRecord)
        } catch {
            return nil
        }
        subagentChildThreadIDs[key] = childRecord.id
        broadcast(.threadCreated(childRecord))
        return childRecord
    }

    private func handleSubagentUpdated(
        _ payload: SubagentUpdatePayload,
        parentThreadID: UUID,
        parentTurnID: UUID
    ) async {
        let childRecord = await resolveOrCreateSubagentChildThread(
            payload: payload,
            parentThreadID: parentThreadID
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
                Self.finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
                turn.items.append(AgentTurnItem(kind: newKind))
            }

            parent.turns[tIdx] = turn
            parent.updatedAt = Date()
        }) else {
            return
        }
        broadcast(.threadUpdated(updatedParent))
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
        guard let existingChild = await resolveOrCreateSubagentChildThread(
            payload: SubagentUpdatePayload(
                subagentID: subagentID,
                childSessionID: childSessionID,
                status: seedStatus
            ),
            parentThreadID: parentThreadID,
            preserveTerminalStatus: !hasExplicitStatus
        ) else {
            return
        }

        let isTerminalEvent: Bool = {
            switch event {
            case .turnCompleted, .turnFailed: return true
            case .snapshot(let s): return s.statusOverride?.isTerminal ?? false
            default: return false
            }
        }()
        let policy: ThreadStore.PersistencePolicy = isTerminalEvent ? .immediate : .debounced
        guard let updatedChild = try? await threadStore.mutate(id: existingChild.id, persistPolicy: policy, { child in
            Self.applySubagentChildEvent(event, childSessionID: childSessionID, to: &child)
        }) else {
            return
        }
        broadcast(.threadUpdated(updatedChild))

        // Mirror updated child metadata (status, model, usage, result, error) back onto the parent's `.subagent` card.
        if let meta = updatedChild.subagentMetadata,
           let updatedParent = try? await threadStore.mutate(id: parentThreadID, persistPolicy: .debounced, { parent in
            guard let tIdx = parent.turns.firstIndex(where: { $0.id == parentTurnID }) else { return }
            if let iIdx = parent.turns[tIdx].items.firstIndex(where: {
                if case .subagent(let existingID, _, _, _, _, _, _, _, _, _, _, _, _) = $0.kind {
                    return existingID == subagentID
                }
                return false
            }) {
                let usage = updatedChild.turns.first?.trace
                parent.turns[tIdx].items[iIdx].kind = .subagent(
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
                parent.updatedAt = Date()
            }
        }) {
            broadcast(.threadUpdated(updatedParent))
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

    private func descendantSubagentThreadIDs(of rootThreadID: UUID) async -> [UUID] {
        let allThreads = await threadStore.listThreads(includeArchived: true)
        var byID: [UUID: AgentThreadRecord] = [:]
        var childrenByParent: [UUID: [UUID]] = [:]
        for thread in allThreads {
            byID[thread.id] = thread
            if thread.origin == .subagent, let parentID = thread.parentThreadID {
                childrenByParent[parentID, default: []].append(thread.id)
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
            if let currentRecord = byID[currentID] {
                for entry in currentRecord.subagentEntries {
                    if let childID = entry.childThreadID,
                       byID[childID]?.origin == .subagent {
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

    private func cascadeSettleDescendantSubagents(of parentThreadID: UUID, at now: Date) async {
        let childIDs = await descendantSubagentThreadIDs(of: parentThreadID)
        for childID in childIDs {
            let mutation = try? await threadStore.mutateReturning(id: childID) { record -> Bool in
                var mutated = false
                if record.hasUnread {
                    record.hasUnread = false
                    mutated = true
                }
                if record.isRunning {
                    record.isRunning = false
                    mutated = true
                }
                for idx in record.turns.indices {
                    let wasActive = record.turns[idx].status.isActive
                    if wasActive || Self.hasActiveItem(in: record.turns[idx]) {
                        Self.cancelActiveItems(in: &record.turns[idx], at: now)
                        if wasActive {
                            record.turns[idx].status = .cancelled
                            record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                        }
                        mutated = true
                    }
                }
                if let lastStatus = record.latestTurnStatus, lastStatus.isActive {
                    record.latestTurnStatus = .cancelled
                    mutated = true
                }
                if var meta = record.subagentMetadata, meta.status.isActive {
                    meta.status = .cancelled
                    meta.finishedAt = meta.finishedAt ?? now
                    record.subagentMetadata = meta
                    mutated = true
                }
                if record.settledOverride != .settled {
                    record.settledOverride = .settled
                    record.settledAt = now
                    mutated = true
                } else if record.settledAt == nil {
                    record.settledAt = now
                    mutated = true
                }
                if mutated {
                    record.updatedAt = now
                }
                return mutated
            }
            if let mutation, mutation.result {
                broadcast(.threadUpdated(mutation.record))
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
            let allThreads = await threadStore.listThreads(includeArchived: true)
            for thread in allThreads where thread.origin == .subagent && thread.parentThreadID == parentThreadID {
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
            turn.thinkingText.append(chunk)
            if let lastIdx = turn.items.indices.last,
               case .thinking(let existing, true, _) = turn.items[lastIdx].kind {
                turn.items[lastIdx].kind = .thinking(text: existing + chunk, isStreaming: true, durationSeconds: nil)
            } else {
                turn.items.append(AgentTurnItem(kind: .thinking(text: chunk, isStreaming: true, durationSeconds: nil)))
            }

        case .thinkingFinished(let duration):
            finalizeOpenThinkingItem(in: &turn, durationSeconds: duration > 0 ? duration : nil)

        case .messageDelta(let chunk):
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
            turn.assistantMarkdown.append(chunk)
            if let lastIdx = turn.items.indices.last,
               case .markdown(let existing) = turn.items[lastIdx].kind {
                turn.items[lastIdx].kind = .markdown(text: existing + chunk)
            } else {
                turn.items.append(AgentTurnItem(kind: .markdown(text: chunk)))
            }

        case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
            let normalizedTitle = title.isEmpty ? (kind ?? "Tool") : title
            if findToolCallIndex(id: id, in: turn.items) == nil {
                turn.items.append(AgentTurnItem(kind: .toolCall(
                    id: id,
                    title: normalizedTitle,
                    kind: kind,
                    input: input,
                    output: nil,
                    status: .inputStreaming,
                    segmentKey: segmentKey,
                    durationMs: nil
                )))
            }

        case .toolCallUpdated(let id, let title, let status, let input, let output):
            if let existingIdx = findToolCallIndex(id: id, in: turn.items),
               case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, _, let prevSegment, let prevDur) = turn.items[existingIdx].kind {
                var durationMs = prevDur
                if durationMs == nil, status.isTerminal {
                    durationMs = max(0, Int(Date().timeIntervalSince(turn.items[existingIdx].createdAt) * 1000))
                }
                let merged = CommandToolFormatter.mergeToolCallUpdate(
                    previousTitle: prevTitle,
                    previousKind: prevKind,
                    previousInput: prevInput,
                    incomingTitle: title,
                    incomingInput: input
                )
                turn.items[existingIdx].kind = .toolCall(
                    id: id,
                    title: merged.title,
                    kind: merged.kind,
                    input: merged.input,
                    output: output ?? prevOutput,
                    status: status,
                    segmentKey: prevSegment,
                    durationMs: durationMs
                )
            } else {
                turn.items.append(AgentTurnItem(kind: .toolCall(
                    id: id,
                    title: (title?.isEmpty == false) ? title! : id,
                    kind: nil,
                    input: input,
                    output: output,
                    status: status,
                    segmentKey: nil,
                    durationMs: nil
                )))
            }

        case .usageUpdated(let usage):
            turn.trace = (turn.trace ?? MessageTraceUsage()).merging(
                usage,
                fallbackToolCallsCount: countToolCalls(in: turn.items)
            )

        case .statusNote(let note):
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                turn.items.append(AgentTurnItem(kind: .statusNote(text: trimmed, isError: false)))
            }

        case .turnCompleted(let stopReason):
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
            meta.status = .completed
            meta.finishedAt = now
            turn.status = .completed
            turn.finishedAt = now
            var trace = turn.trace ?? MessageTraceUsage()
            if trace.stopReason == nil { trace.stopReason = stopReason }
            if trace.toolCallsCount == 0 { trace.toolCallsCount = countToolCalls(in: turn.items) }
            turn.trace = trace

        case .turnFailed(let err):
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
            meta.status = .failed
            meta.errorMessage = err
            meta.finishedAt = now
            turn.status = .failed(err)
            turn.finishedAt = now
            turn.items.append(AgentTurnItem(kind: .error(err)))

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
                    let end = snap.finishedAt ?? now
                    meta.finishedAt = end
                    turn.finishedAt = end
                }
            }
        }

        child.turns[0] = turn
        child.subagentMetadata = meta
        child.isRunning = meta.status.isActive
        child.latestTurnStatus = turn.status
        child.updatedAt = now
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
