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

/// Notification category emitted to direct push channels (`DirectNotifyHook`).
enum DirectNotifyEventKind: String, Sendable, Equatable {
    case completed
    case failed
    case approvalRequested
}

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
        try await threadStore.delete(id: threadID)
        await checkpointService.deleteCheckpoints(forThreadID: threadID)
        broadcast(.threadDeleted(threadID: threadID))
    }

    private func handleSwitchProvider(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
        guard var record = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let providerChanged = record.modelSelection.provider != modelSelection.provider
            || record.providerInstanceID != modelSelection.instanceID

        if providerChanged {
            if activeRuns[threadID] != nil {
                _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
                record = await threadStore.thread(id: threadID) ?? record
            }
            if let oldSession = activeSessions.removeValue(forKey: threadID) {
                await oldSession.close()
            }
            record.providerSessionID = nil
        } else if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(modelSelection)
        }

        record.modelSelection = modelSelection
        record.providerInstanceID = modelSelection.instanceID
        record.updatedAt = Date()
        try await threadStore.save(record)
        broadcast(.threadUpdated(record))
        return record
    }

    private func handleSetModelSelection(threadID: UUID, modelSelection: ModelSelection) async throws -> AgentThreadRecord {
        guard var record = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        if record.modelSelection.provider != modelSelection.provider {
            return try await handleSwitchProvider(threadID: threadID, modelSelection: modelSelection)
        }
        if let session = activeSessions[threadID] {
            try? await session.updateModelSelection(modelSelection)
        }
        record.modelSelection = modelSelection
        record.providerInstanceID = modelSelection.instanceID
        record.updatedAt = Date()
        try await threadStore.save(record)
        broadcast(.threadUpdated(record))
        return record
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
        guard var record = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestrationError.emptyMessage
        }

        let isBusy = activeRuns[threadID] != nil || record.isRunning

        if isBusy {
            switch mode {
            case .queueAfterActive:
                let queued = QueuedThreadMessage(
                    text: text,
                    attachments: attachments,
                    interactionMode: record.interactionMode,
                    modelSelection: record.modelSelection
                )
                record.queuedMessages.append(queued)
                record.updatedAt = Date()
                try await threadStore.save(record)
                broadcast(.threadUpdated(record))
                return record

            case .steerActive:
                if let session = activeSessions[threadID] {
                    try await session.steer(text)
                    if let activeTurnID = activeRuns[threadID]?.turnID,
                       let idx = record.turns.firstIndex(where: { $0.id == activeTurnID }) {
                        record.turns[idx].items.append(AgentTurnItem(kind: .statusNote(text: "Steered: \(trimmed)", isError: false)))
                        record.updatedAt = Date()
                        try await threadStore.save(record)
                        broadcast(.threadUpdated(record))
                    }
                    return record
                }
                let queued = QueuedThreadMessage(
                    text: text,
                    attachments: attachments,
                    interactionMode: record.interactionMode,
                    modelSelection: record.modelSelection
                )
                record.queuedMessages.append(queued)
                record.updatedAt = Date()
                try await threadStore.save(record)
                broadcast(.threadUpdated(record))
                return record

            case .restartActive:
                _ = try await handleInterruptRun(threadID: threadID, clearQueue: false)
                record = await threadStore.thread(id: threadID) ?? record

            case .startImmediately:
                throw OrchestrationError.threadBusy(threadID)
            }
        }

        return try await startTurn(
            on: record,
            text: text,
            attachments: attachments,
            interactionMode: record.interactionMode,
            modelSelection: record.modelSelection
        )
    }

    private func handleInterruptRun(threadID: UUID, clearQueue: Bool) async throws -> AgentThreadRecord {
        guard var record = await threadStore.thread(id: threadID) else {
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
            record = await threadStore.thread(id: threadID) ?? record
        } else if record.isRunning {
            record.isRunning = false
            let now = Date()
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
        record.updatedAt = Date()
        try await threadStore.save(record)
        broadcast(.threadUpdated(record))
        return record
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
        guard var record = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }

        let key = RequestKey(threadID: threadID, requestID: requestID)
        let pending = pendingRequests.removeValue(forKey: key)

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

        if pending == nil && !foundInTurns {
            throw OrchestrationError.runtimeRequestNotFound(requestID)
        }

        record.updatedAt = Date()
        try await threadStore.save(record)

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

        guard var record = await threadStore.thread(id: threadID) else {
            throw OrchestrationError.threadNotFound(threadID)
        }
        guard let turnIndex = record.turns.firstIndex(where: { $0.id == turnID }) else {
            throw OrchestrationError.turnNotFound(turnID)
        }
        guard let snapshot = await checkpointService.snapshot(threadID: threadID, turnID: turnID) else {
            throw OrchestrationError.checkpointNotFound(turnID)
        }

        try await checkpointService.rollback(checkpoint: snapshot)

        if !filesOnly {
            let removedTurns = Array(record.turns[turnIndex...])
            record.turns = Array(record.turns[..<turnIndex])
            record.latestTurnStatus = record.turns.last?.status
            record.isRunning = false
            record.queuedMessages.removeAll()
            record.providerSessionID = nil
            if let oldSession = activeSessions.removeValue(forKey: threadID) {
                await oldSession.close()
            }
            for removed in removedTurns {
                await checkpointService.deleteCheckpoint(threadID: threadID, turnID: removed.id)
            }
        }

        record.updatedAt = Date()
        try await threadStore.save(record)
        broadcast(.checkpointRestored(threadID: threadID, turnID: turnID, filesOnly: filesOnly))
        broadcast(.threadUpdated(record))
        return record
    }

    // MARK: - Turn Execution & Streaming Accumulation

    private func startTurn(
        on existingRecord: AgentThreadRecord,
        text: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        modelSelection: ModelSelection?
    ) async throws -> AgentThreadRecord {
        var record = existingRecord
        let effectiveModelSelection = modelSelection ?? record.modelSelection
        let workingDirectory = try resolveWorkingDirectory(for: record)

        var turn = AgentTurnRecord(
            userMessage: text,
            attachments: attachments,
            interactionMode: interactionMode,
            runtimeMode: record.runtimeMode,
            modelSelection: effectiveModelSelection,
            status: .running
        )

        if let repoRoot = await Git.repositoryRoot(for: workingDirectory),
           let snapshot = try? await checkpointService.capture(threadID: record.id, turnID: turn.id, repoRoot: repoRoot) {
            turn.checkpointID = snapshot.id
        }

        record.turns.append(turn)
        record.isRunning = true
        record.latestTurnStatus = .running
        record.updatedAt = Date()
        try await threadStore.save(record)

        broadcast(.threadUpdated(record))
        broadcast(.turnStarted(threadID: record.id, turn: turn))

        let threadID = record.id
        let turnID = turn.id
        let resumeSessionID = record.providerSessionID
        let runtimeMode = record.runtimeMode

        let task = Task { [weak self] in
            guard let self else { return }
            await self.executeTurnTask(
                threadID: threadID,
                turnID: turnID,
                prompt: text,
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

        if !session.sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           var record = await threadStore.thread(id: threadID),
           record.providerSessionID != session.sessionID {
            record.providerSessionID = session.sessionID
            try? await threadStore.save(record)
        }
        return session
    }

    private func applyDelta(_ delta: ProviderStreamDelta, threadID: UUID, turnID: UUID) async {
        guard var record = await threadStore.thread(id: threadID),
              let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
            return
        }

        var turn = record.turns[turnIdx]
        var run = activeRuns[threadID]
        var openedRequest: (id: String, title: String, detail: String?, questions: [UserInputQuestion])?

        switch delta {
        case .sessionStarted(let sessionID, _):
            let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                record.providerSessionID = trimmed
            }

        case .thinkingDelta(let chunk):
            if run?.thinkingStartedAt == nil {
                run?.thinkingStartedAt = Date()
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
            let duration = resolveThinkingDuration(reported: reportedDuration, startedAt: run?.thinkingStartedAt)
            run?.thinkingStartedAt = nil
            finalizeOpenThinkingItem(in: &turn, durationSeconds: duration)

        case .messageDelta(let chunk):
            if let duration = closeActiveThinkingIfNeeded(in: &turn, run: &run) {
                _ = duration
            }
            turn.assistantMarkdown.append(chunk)
            if let lastIdx = turn.items.indices.last,
               case .markdown(let existing) = turn.items[lastIdx].kind {
                turn.items[lastIdx].kind = .markdown(text: existing + chunk)
            } else {
                turn.items.append(AgentTurnItem(kind: .markdown(text: chunk)))
            }

        case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
            closeActiveThinkingIfNeeded(in: &turn, run: &run)
            run?.toolCallStartTimes[id] = Date()
            let resolvedTitle = title.isEmpty ? (kind ?? "Tool") : title
            if let idx = findToolCallIndex(id: id, in: turn.items),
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
            closeActiveThinkingIfNeeded(in: &turn, run: &run)
            var durationMs: Int?
            if Self.isTerminalToolStatus(status), let started = run?.toolCallStartTimes[id] {
                durationMs = max(0, Int(Date().timeIntervalSince(started) * 1000))
            }
            if let idx = findToolCallIndex(id: id, in: turn.items),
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
            closeActiveThinkingIfNeeded(in: &turn, run: &run)
            let composedDetail = Self.composePermissionDetail(
                kind: kind,
                detail: detail,
                rawCommand: rawCommand,
                targetPaths: targetPaths
            )
            let key = RequestKey(threadID: threadID, requestID: id)
            if pendingRequests[key] == nil {
                pendingRequests[key] = PendingRuntimeRequest(turnID: turnID, kind: .permission, continuations: [])
            } else {
                pendingRequests[key]?.kind = .permission
            }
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
            openedRequest = (id, title, composedDetail, [])

        case .userInputRequested(let id, let title, let questions):
            closeActiveThinkingIfNeeded(in: &turn, run: &run)
            let resolvedTitle = (title?.isEmpty == false)
                ? title!
                : (questions.first?.header ?? questions.first?.question ?? "Input Required")
            let key = RequestKey(threadID: threadID, requestID: id)
            if pendingRequests[key] == nil {
                pendingRequests[key] = PendingRuntimeRequest(turnID: turnID, kind: .userInput, continuations: [])
            } else {
                pendingRequests[key]?.kind = .userInput
            }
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
            openedRequest = (id, resolvedTitle, nil, questions)

        case .usageUpdated(let usage):
            var merged = usage
            if merged.toolCallsCount == 0 {
                merged.toolCallsCount = countToolCalls(in: turn.items)
            }
            if merged.stopReason == nil {
                merged.stopReason = turn.trace?.stopReason ?? run?.reportedStopReason
            }
            turn.trace = merged

        case .statusNote(let note):
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                turn.items.append(AgentTurnItem(kind: .statusNote(text: trimmed, isError: false)))
            }

        case .turnCompleted(let stopReason):
            closeActiveThinkingIfNeeded(in: &turn, run: &run)
            run?.reportedStopReason = stopReason

        case .turnFailed(let message):
            closeActiveThinkingIfNeeded(in: &turn, run: &run)
            run?.reportedFailure = message
            turn.items.append(AgentTurnItem(kind: .error(message)))
        }

        if let run {
            activeRuns[threadID] = run
        }
        record.turns[turnIdx] = turn
        record.updatedAt = Date()
        try? await threadStore.save(record)

        broadcast(.turnDelta(threadID: threadID, turnID: turnID, delta: delta))
        if let openedRequest {
            broadcast(.runtimeRequestOpened(
                threadID: threadID,
                turnID: turnID,
                requestID: openedRequest.id,
                title: openedRequest.title,
                detail: openedRequest.detail,
                questions: openedRequest.questions
            ))
            broadcast(.threadUpdated(record))
            await notifyDirect(
                thread: record,
                turnID: turnID,
                kind: .approvalRequested,
                message: openedRequest.title
            )
        }
    }

    private func finalizeTurn(
        threadID: UUID,
        turnID: UUID,
        initialStatus: AgentTurnStatus,
        thrownFailureMessage: String?
    ) async {
        var run = activeRuns.removeValue(forKey: threadID)
        let wasInterrupted = run?.wasInterruptedByUser == true
        cancelPendingRequests(for: threadID, decision: .cancel)

        guard var record = await threadStore.thread(id: threadID),
              let turnIdx = record.turns.firstIndex(where: { $0.id == turnID }) else {
            return
        }

        var turn = record.turns[turnIdx]
        if let runCopy = run {
            var mutableRun: ActiveRun? = runCopy
            closeActiveThinkingIfNeeded(in: &turn, run: &mutableRun)
            run = mutableRun
        } else {
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
        }

        let resolvedStatus: AgentTurnStatus
        if wasInterrupted || initialStatus == .cancelled {
            resolvedStatus = .cancelled
        } else if let failure = run?.reportedFailure {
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

        let toolCallsCount = countToolCalls(in: turn.items)
        let elapsedMs = max(0, Int(finishedAt.timeIntervalSince(turn.startedAt) * 1000))
        if var trace = turn.trace {
            if trace.toolCallsCount == 0 { trace.toolCallsCount = toolCallsCount }
            if trace.durationMs == nil { trace.durationMs = elapsedMs }
            if trace.stopReason == nil { trace.stopReason = run?.reportedStopReason }
            turn.trace = trace
        } else if toolCallsCount > 0 || run?.reportedStopReason != nil {
            turn.trace = MessageTraceUsage(
                toolCallsCount: toolCallsCount,
                stepsCount: max(1, toolCallsCount),
                durationMs: elapsedMs,
                stopReason: run?.reportedStopReason
            )
        }

        record.turns[turnIdx] = turn
        record.isRunning = false
        record.latestTurnStatus = resolvedStatus
        record.hasUnread = true
        record.updatedAt = finishedAt

        // Automatically dequeue the next queued follow-up message only when the turn finished cleanly without user interruption.
        var nextQueued: QueuedThreadMessage?
        if resolvedStatus == .completed, !wasInterrupted, !record.queuedMessages.isEmpty {
            nextQueued = record.queuedMessages.removeFirst()
        }

        try? await threadStore.save(record)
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
        mutate: (inout AgentThreadRecord) throws -> Void
    ) async throws -> AgentThreadRecord {
        guard var record = await threadStore.thread(id: id) else {
            throw OrchestrationError.threadNotFound(id)
        }
        try mutate(&record)
        try await threadStore.save(record)
        broadcast(.threadUpdated(record))
        return record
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
    private func closeActiveThinkingIfNeeded(in turn: inout AgentTurnRecord, run: inout ActiveRun?) -> TimeInterval? {
        guard let startedAt = run?.thinkingStartedAt else {
            finalizeOpenThinkingItem(in: &turn, durationSeconds: nil)
            return nil
        }
        let duration = max(0, Date().timeIntervalSince(startedAt))
        run?.thinkingStartedAt = nil
        finalizeOpenThinkingItem(in: &turn, durationSeconds: duration)
        return duration
    }

    private func resolveThinkingDuration(reported: TimeInterval, startedAt: Date?) -> TimeInterval {
        if reported > 0 { return reported }
        if let startedAt { return max(0, Date().timeIntervalSince(startedAt)) }
        return 0
    }

    private func finalizeOpenThinkingItem(in turn: inout AgentTurnRecord, durationSeconds: TimeInterval?) {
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

    private func findToolCallIndex(id: String, in items: [AgentTurnItem]) -> Int? {
        items.lastIndex { item in
            if case .toolCall(let existingID, _, _, _, _, _, _, _) = item.kind {
                return existingID == id
            }
            return false
        }
    }

    private func countToolCalls(in items: [AgentTurnItem]) -> Int {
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
