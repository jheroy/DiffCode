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

        case .deleteThread(let threadID):
            try await handleDeleteThread(threadID: threadID)
            return nil

        case .settleThread(let threadID):
            guard let updated = try await threadStore.settle(id: threadID) else {
                throw OrchestrationError.threadNotFound(threadID)
            }
            broadcast(.threadUpdated(updated))
            return updated

        case .setThreadSettled(let threadID, let settled):
            return try await updateThread(id: threadID) { record in
                let now = Date()
                record.settledOverride = settled ? .settled : .active
                if settled {
                    record.settledAt = now
                    record.hasUnread = false
                } else {
                    record.unsettledAt = now
                }
                record.updatedAt = now
            }

        case .setThreadPersona(let threadID, let personaID):
            return try await updateThread(id: threadID) { record in
                record.personaID = personaID
                record.updatedAt = Date()
            }

        case .switchProvider(let threadID, let modelSelection):
            return try await handleSwitchProvider(threadID: threadID, modelSelection: modelSelection)

        case .dispatchMessage(let threadID, let text, let attachments, let mode):
            return try await handleDispatchMessage(
                threadID: threadID,
                text: text,
                attachments: attachments,
                mode: mode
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
            id: UUID(),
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
            providerInstanceID: modelSelection.instanceID,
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

        let forked = AgentThreadRecord(
            id: UUID(),
            title: "\(source.title) (Fork)",
            origin: source.origin,
            projectID: source.projectID,
            repoRootPath: source.repoRootPath,
            worktreePath: newWorktreePath ?? source.worktreePath,
            providerSessionID: nil,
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
            updatedAt: now
        )
        try await threadStore.save(forked)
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
        let providerChanged = initial.modelSelection.provider != modelSelection.provider
            || initial.providerInstanceID != modelSelection.instanceID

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
            }
            record.modelSelection = modelSelection
            record.providerInstanceID = modelSelection.instanceID
            record.updatedAt = Date()
        }
        return updated
    }

    private func handleSetModelSelection(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
        guard let existing = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        if existing.modelSelection.provider != modelSelection.provider {
            return try await handleSwitchProvider(threadID: threadID, modelSelection: modelSelection)
        }
        if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(modelSelection)
        }
        return try await updateThread(id: threadID) { record in
            record.modelSelection = modelSelection
            record.providerInstanceID = modelSelection.instanceID
            record.updatedAt = Date()
        }
    }

    private func handleDispatchMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode
    ) async throws -> AgentThreadRecord {
        guard !AppEnvironment.isAppStore else {
            throw OrchestrationError.unsupportedInAppStore
        }
        guard let initial = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let extracted = AgentPromptContextEnvelope.extract(from: text)
        let cleanTrimmed = extracted.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTrimmed.isEmpty || !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestrationError.emptyMessage
        }

        let isBusy = activeRuns[threadID] != nil || initial.isRunning

        if isBusy {
            switch mode {
            case .queueAfterActive:
                return try await updateThread(id: threadID) { record in
                    let queued = QueuedThreadMessage(
                        text: text,
                        attachments: attachments,
                        interactionMode: record.interactionMode,
                        modelSelection: record.modelSelection
                    )
                    record.queuedMessages.append(queued)
                    record.updatedAt = Date()
                }

            case .steerActive:
                if let session = activeSessions[threadID] {
                    try await session.steer(extracted.fullPrompt ?? extracted.userMessage)
                    let activeTurnID = activeRuns[threadID]?.turnID
                    return try await updateThread(id: threadID) { record in
                        if let activeTurnID,
                           let idx = record.turns.firstIndex(where: { $0.id == activeTurnID }) {
                            record.turns[idx].items.append(AgentTurnItem(kind: .statusNote(text: "Steered: \(cleanTrimmed)", isError: false)))
                            record.updatedAt = Date()
                        }
                    }
                }
                return try await updateThread(id: threadID) { record in
                    let queued = QueuedThreadMessage(
                        text: text,
                        attachments: attachments,
                        interactionMode: record.interactionMode,
                        modelSelection: record.modelSelection
                    )
                    record.queuedMessages.append(queued)
                    record.updatedAt = Date()
                }

            case .restartActive:
                _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
                guard activeRuns[threadID] == nil else {
                    throw OrchestrationError.threadBusy(threadID)
                }

            case .startImmediately:
                throw OrchestrationError.threadBusy(threadID)
            }
        }

        guard let fresh = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        return try await startTurn(
            on: fresh,
            text: text,
            attachments: attachments,
            interactionMode: fresh.interactionMode,
            modelSelection: fresh.modelSelection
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
            if record.isRunning {
                record.isRunning = false
                for idx in record.turns.indices where record.turns[idx].status.isActive {
                    record.turns[idx].status = .cancelled
                    record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
                }
                if record.latestTurnStatus?.isActive == true {
                    record.latestTurnStatus = .cancelled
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

    private func handleResolveRuntimeRequest(
        threadID: UUID,
        requestID: String,
        resolution: RuntimeRequestResolution
    ) async throws -> AgentThreadRecord {
        let key = RequestKey(threadID: threadID, requestID: requestID)
        let pending = pendingRequests.removeValue(forKey: key)
        let hasPending = pending != nil

        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record in
            var foundInTurns = false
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
                        if record.turns[turnIdx].status == .waitingApproval {
                            record.turns[turnIdx].status = .running
                            record.latestTurnStatus = .running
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
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let record = mutation.record

        if let pending {
            for continuation in pending.continuations {
                continuation.resume(returning: resolution)
            }
        } else {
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
        return record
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
                record.providerSessionID = nil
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

        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> [UUID] in
            guard let idx = record.turns.firstIndex(where: { $0.id == upToTurnID }) else {
                throw OrchestrationError.turnNotFound(upToTurnID)
            }
            let removedTurnIDs = Array(record.turns[idx...].map(\.id))
            record.turns = Array(record.turns[..<idx])
            record.latestTurnStatus = record.turns.last?.status
            record.isRunning = false
            record.queuedMessages.removeAll()
            record.providerSessionID = nil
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
        interactionMode: InteractionMode,
        modelSelection: ModelSelection?
    ) async throws -> AgentThreadRecord {
        guard activeRuns[existingRecord.id] == nil else {
            throw OrchestrationError.threadBusy(existingRecord.id)
        }
        let threadID = existingRecord.id
        let effectiveModelSelection = modelSelection ?? existingRecord.modelSelection
        let workingDirectory = try resolveWorkingDirectory(for: existingRecord)
        let turnID = UUID()

        var checkpointID: UUID?
        var capturedSnapshot: CheckpointSnapshot?
        if let repoRoot = await Git.repositoryRoot(for: workingDirectory),
           let snapshot = try? await checkpointService.capture(threadID: threadID, turnID: turnID, repoRoot: repoRoot) {
            checkpointID = snapshot.id
            capturedSnapshot = snapshot
        }

        guard activeRuns[threadID] == nil else {
            if checkpointID != nil {
                await checkpointService.deleteCheckpoint(threadID: threadID, turnID: turnID)
            }
            throw OrchestrationError.threadBusy(threadID)
        }

        var frozenPrevTurnID: UUID?
        var frozenPrevFiles: [TurnChangedFile] = []
        if let prevTurn = existingRecord.turns.last,
           let capturedSnapshot,
           let prevSnapshot = await checkpointService.snapshot(threadID: threadID, turnID: prevTurn.id) {
            frozenPrevTurnID = prevTurn.id
            frozenPrevFiles = await checkpointService.changedFiles(from: prevSnapshot, to: capturedSnapshot)
        }

        let extracted = AgentPromptContextEnvelope.extract(from: text)
        let providerPrompt = extracted.fullPrompt ?? extracted.userMessage
        let capturedCheckpointID = checkpointID
        let capturedFrozenPrevTurnID = frozenPrevTurnID
        let capturedFrozenPrevFiles = frozenPrevFiles
        guard let mutation = try await threadStore.mutateReturning(id: threadID, { record -> (AgentTurnRecord, String?) in
            guard !record.isRunning else {
                throw OrchestrationError.threadBusy(threadID)
            }
            let now = Date()
            if let frozenID = capturedFrozenPrevTurnID,
               let prevIdx = record.turns.lastIndex(where: { $0.id == frozenID }) {
                record.turns[prevIdx].changedFiles = capturedFrozenPrevFiles
            }
            let turn = AgentTurnRecord(
                id: turnID,
                userMessage: extracted.userMessage,
                fullPrompt: extracted.fullPrompt,
                attachments: attachments,
                interactionMode: interactionMode,
                runtimeMode: record.runtimeMode,
                modelSelection: effectiveModelSelection,
                checkpointID: capturedCheckpointID,
                status: .running,
                startedAt: now
            )
            record.turns.append(turn)
            record.isRunning = true
            record.latestTurnStatus = .running
            record.settledOverride = .active
            record.unsettledAt = now
            record.updatedAt = now
            return (turn, record.providerSessionID)
        }) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        let record = mutation.record
        let turn = mutation.result.0
        let resumeSessionID = mutation.result.1

        broadcast(.threadUpdated(record))
        broadcast(.turnStarted(threadID: record.id, turn: turn))

        let runtimeMode = record.runtimeMode
        let task = Task { [weak self] in
            guard let self else { return }
            await self.executeTurnTask(
                threadID: threadID,
                turnID: turnID,
                prompt: providerPrompt,
                attachments: attachments,
                interactionMode: interactionMode,
                runtimeMode: runtimeMode,
                modelSelection: effectiveModelSelection,
                cwd: workingDirectory,
                resumeSessionID: resumeSessionID
            )
        }
        activeRuns[threadID] = ActiveRun(turnID: turnID, task: task)
        return record
    }

    private func executeTurnTask(
        threadID: UUID,
        turnID: UUID,
        prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection,
        cwd: URL,
        resumeSessionID: String?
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
            let session = try await obtainSession(
                threadID: threadID,
                cwd: cwd,
                resumeSessionID: resumeSessionID,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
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
            thrownFailureMessage: thrownFailureMessage
        )
    }

    private func obtainSession(
        threadID: UUID,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection
    ) async throws -> any T3ProviderSession {
        if let existing = activeSessions[threadID], existing.provider == modelSelection.provider {
            return existing
        }
        if let stale = activeSessions.removeValue(forKey: threadID) {
            await stale.close()
        }
        guard let driver = await driverLookup(modelSelection.provider) else {
            throw OrchestrationError.providerUnavailable(modelSelection.provider)
        }
        let config = await configLookup(modelSelection.provider, modelSelection.instanceID)
        let session = try await sessionFactory(
            driver,
            config,
            cwd,
            resumeSessionID,
            runtimeMode,
            modelSelection
        )
        activeSessions[threadID] = session

        let sessionID = session.sessionID
        if !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try? await threadStore.mutate(id: threadID) { record in
                if record.providerSessionID != sessionID {
                    record.providerSessionID = sessionID
                }
            }
        }
        return session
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
        let initialThinkingStartedAt = activeRuns[threadID]?.thinkingStartedAt
        let initialFirstTokenAt = activeRuns[threadID]?.firstTokenAt
        let toolStartTimes = activeRuns[threadID]?.toolCallStartTimes ?? [:]
        let existingStopReason = activeRuns[threadID]?.reportedStopReason

        guard let mutation = try? await threadStore.mutateReturning(id: threadID, { record -> DeltaMutationResult? in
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
                var durationMs: Int?
                if Self.isTerminalToolStatus(status), let started = toolStartTimes[id] {
                    durationMs = max(0, Int(Date().timeIntervalSince(started) * 1000))
                }
                if let idx = Self.findToolCallIndex(id: id, in: turn.items),
                   case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, _, let prevSegment, let prevDuration) = turn.items[idx].kind {
                    let nextTitle = (title?.isEmpty == false) ? title! : prevTitle
                    turn.items[idx].kind = .toolCall(
                        id: id,
                        title: nextTitle,
                        kind: prevKind,
                        input: input ?? prevInput,
                        output: output ?? prevOutput,
                        status: status,
                        segmentKey: prevSegment,
                        durationMs: durationMs ?? prevDuration
                    )
                } else {
                    turn.items.append(AgentTurnItem(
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
                var merged = turn.trace ?? MessageTraceUsage()
                if let v = incoming.inputTokens { merged.inputTokens = v }
                if let v = incoming.outputTokens { merged.outputTokens = v }
                if let v = incoming.cachedInputTokens { merged.cachedInputTokens = v }
                if let v = incoming.cacheWriteInputTokens { merged.cacheWriteInputTokens = v }
                if let v = incoming.reasoningTokens { merged.reasoningTokens = v }
                if let v = incoming.totalTokens { merged.totalTokens = v }
                if let v = incoming.contextWindowTokens { merged.contextWindowTokens = v }
                if let v = incoming.usedContextTokens { merged.usedContextTokens = v }
                if let v = incoming.durationMs { merged.durationMs = v }
                if let v = incoming.firstTokenLatencyMs { merged.firstTokenLatencyMs = v }
                if incoming.toolCallsCount > 0 {
                    merged.toolCallsCount = incoming.toolCallsCount
                } else if merged.toolCallsCount == 0 {
                    merged.toolCallsCount = Self.countToolCalls(in: turn.items)
                }
                if incoming.stepsCount > 0 {
                    merged.stepsCount = incoming.stepsCount
                }
                if let v = incoming.stopReason {
                    merged.stopReason = v
                } else if merged.stopReason == nil {
                    merged.stopReason = existingStopReason
                }
                turn.trace = merged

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
            if let startedID = effect.startedToolID, let startedAt = effect.startedToolAt {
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
                kind: .approvalRequested,
                message: title
            )
        }
    }

    private func finalizeTurn(
        threadID: UUID,
        turnID: UUID,
        initialStatus: AgentTurnStatus,
        thrownFailureMessage: String?
    ) async {
        let computedChangedFiles: [TurnChangedFile]
        if let snap = await checkpointService.snapshot(threadID: threadID, turnID: turnID) {
            computedChangedFiles = await checkpointService.changedFiles(from: snap, to: nil)
        } else {
            computedChangedFiles = []
        }

        let run = activeRuns.removeValue(forKey: threadID)
        let wasInterrupted = run?.wasInterruptedByUser == true
        cancelPendingRequests(for: threadID, decision: .cancel)
        pruneResolvedRequests(for: threadID)

        let capturedThinkingStartedAt = run?.thinkingStartedAt
        let capturedFirstTokenAt = run?.firstTokenAt
        let capturedReportedFailure = run?.reportedFailure
        let capturedReportedStopReason = run?.reportedStopReason

        guard let mutation = try? await threadStore.mutateReturning(id: threadID, { record -> (AgentTurnRecord, AgentTurnStatus, QueuedThreadMessage?)? in
            guard let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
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

            record.turns[turnIdx] = turn
            record.isRunning = false
            record.latestTurnStatus = resolvedStatus
            record.hasUnread = true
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
            return (turn, resolvedStatus, nextQueued)
        }), let result = mutation.result else {
            return
        }

        let record = mutation.record
        let turn = result.0
        let resolvedStatus = result.1
        let nextQueued = result.2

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
            if let freshRecord = await threadStore.thread(id: threadID),
               !freshRecord.isArchived,
               !freshRecord.isRunning,
               activeRuns[threadID] == nil {
                _ = try? await startTurn(
                    on: freshRecord,
                    text: nextQueued.text,
                    attachments: nextQueued.attachments,
                    interactionMode: nextQueued.interactionMode,
                    modelSelection: nextQueued.modelSelection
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
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue else {
                throw OrchestrationError.invalidWorkingDirectory(candidate)
            }
            return URL(fileURLWithPath: candidate, isDirectory: true)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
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
        switch status {
        case .outputAvailable, .outputError, .outputDenied, .permissionDenied, .cancelled:
            return true
        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested, .approvalResponded:
            return false
        }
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
}
