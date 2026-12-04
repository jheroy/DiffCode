import Foundation

/// Errors thrown by `ThreadStore` to enforce persistence safety invariants.
enum ThreadStoreError: Error, LocalizedError, Equatable, Sendable {
    case cannotPersistUnhydratedStub(UUID)

    var errorDescription: String? {
        switch self {
        case .cannotPersistUnhydratedStub(let id):
            return "Refused to persist unhydrated thread stub \(id.uuidString) over full thread storage."
        }
    }
}

/// Lightweight metadata entry persisted in `index.json` for fast thread list hydration, sidebar rendering,
/// Relay reconciliation, and maintenance filtering without decoding full `<uuid>.json` conversation payloads.
struct ThreadIndexEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int?
    var id: UUID
    var title: String
    var origin: AgentThreadOrigin
    var projectID: UUID?
    var repoRootPath: String?
    var worktreePath: String?
    var branch: String?
    var runtimeMode: RuntimeMode?
    var interactionMode: InteractionMode?
    var modelSelection: ModelSelection?
    var personaID: String?
    var hasCustomTitle: Bool?
    var titleNeedsRefinement: Bool?
    var isPinned: Bool
    var isArchived: Bool
    var hasUnread: Bool
    var isRunning: Bool
    var latestTurnStatus: AgentTurnStatus?
    var turnCount: Int
    var queuedMessageCount: Int?
    var settledOverride: AgentThreadSettledOverride?
    var settledAt: Date?
    var unsettledAt: Date?
    var pendingInputKind: AgentThreadPendingInputKind?
    var subagentCount: Int?
    var activeSubagentCount: Int?
    var providerSubagentID: String?
    var childSessionID: String?
    var subagentStatus: AgentSubagentStatus?
    var intermediateFilesCleaned: Bool?
    var createdAt: Date
    var updatedAt: Date
    var scheduledTaskID: UUID?
    var parentThreadID: UUID?
    var needsRecoveryCheck: Bool?
    var latestTurnID: UUID?
    var latestTurnStartedAt: Date?
    var latestTurnFinishedAt: Date?
    var latestMessageRole: String?
    var latestMessagePreview: String?
    var latestClientMessageID: String?
    var pendingRequestID: String?
    var pendingRequestKind: String?
    var pendingRequestCreatedAt: Date?
    var totalVisibleItemCount: Int?
    var providerThreadID: String?

    var isSettled: Bool {
        if isRunning || hasUnread || latestTurnStatus == .waitingApproval || (queuedMessageCount ?? 0) > 0 {
            return false
        }
        return settledOverride == .settled
    }

    var needsSchemaMigration: Bool {
        (schemaVersion ?? 1) < Self.currentSchemaVersion
    }

    init(record: AgentThreadRecord, intermediateFilesCleaned: Bool? = nil) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = record.id
        self.title = record.title
        self.origin = record.origin
        self.projectID = record.projectID
        self.repoRootPath = record.repoRootPath
        self.worktreePath = record.worktreePath
        self.branch = record.branch
        self.runtimeMode = record.runtimeMode
        self.interactionMode = record.interactionMode
        self.modelSelection = record.modelSelection
        self.personaID = record.personaID
        self.hasCustomTitle = record.hasCustomTitle
        self.titleNeedsRefinement = record.titleNeedsRefinement
        self.isPinned = record.isPinned
        self.isArchived = record.isArchived
        self.hasUnread = record.hasUnread
        self.isRunning = record.isRunning
        self.latestTurnStatus = record.latestTurnStatus
        self.turnCount = record.persistedTurnCount
        self.queuedMessageCount = record.effectiveQueuedMessageCount
        self.settledOverride = record.settledOverride
        self.settledAt = record.settledAt
        self.unsettledAt = record.unsettledAt
        self.pendingInputKind = record.pendingInputKind
        let counts = record.subagentCounts
        self.subagentCount = counts.total
        self.activeSubagentCount = counts.active
        self.providerSubagentID = record.subagentMetadata?.providerSubagentID
        self.childSessionID = record.subagentMetadata?.childSessionID
        self.subagentStatus = record.subagentMetadata?.status
        self.intermediateFilesCleaned = record.isSettled ? (intermediateFilesCleaned ?? false) : false
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
        self.scheduledTaskID = record.scheduledTaskID
        self.parentThreadID = record.parentThreadID
        self.needsRecoveryCheck = record.hasUnsettledRuntimeState
        let lastTurn = record.turns.last
        self.latestTurnID = lastTurn?.id
        self.latestTurnStartedAt = lastTurn?.startedAt
        self.latestTurnFinishedAt = lastTurn?.finishedAt
        if let lastTurn {
            let hasAssistant = !lastTurn.assistantMarkdown.isEmpty
            self.latestMessageRole = hasAssistant ? "assistant" : "user"
            let rawPreview = hasAssistant ? lastTurn.assistantMarkdown : lastTurn.userMessage
            self.latestMessagePreview = String(rawPreview.prefix(500))
            let trimmedClientID = lastTurn.clientMessageID?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.latestClientMessageID = (trimmedClientID?.isEmpty == false) ? trimmedClientID : nil
        } else {
            self.latestMessageRole = nil
            self.latestMessagePreview = nil
            self.latestClientMessageID = nil
        }
        var resolvedReqID: String? = nil
        var resolvedReqKind: String? = nil
        var resolvedReqCreatedAt: Date? = nil
        if let lastTurn,
           lastTurn.status == .waitingApproval || record.isRunning {
            for item in lastTurn.items.reversed() {
                if case let .runtimeRequest(reqID, _, _, questions, resolution) = item.kind, resolution == nil {
                    resolvedReqID = reqID
                    resolvedReqKind = questions.isEmpty ? "command" : "user_input"
                    resolvedReqCreatedAt = item.createdAt
                    break
                }
            }
        }
        self.pendingRequestID = resolvedReqID
        self.pendingRequestKind = resolvedReqKind
        self.pendingRequestCreatedAt = resolvedReqCreatedAt
        self.totalVisibleItemCount = record.turns.reduce(0) { $0 + 1 + ($1.assistantMarkdown.isEmpty ? 0 : 1) }
        let trimmedProviderSession = record.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedProviderSession, !trimmedProviderSession.isEmpty {
            self.providerThreadID = trimmedProviderSession
        } else if record.isRunning || !record.turns.isEmpty || !record.queuedMessages.isEmpty {
            self.providerThreadID = "pth-\(record.id.uuidString.lowercased())"
        } else {
            self.providerThreadID = nil
        }
    }

    /// Returns `true` when any index summary field other than `updatedAt` differs from `other`.
    /// Used during `.debounced` streaming flushes so token updates do not rewrite `index.json`.
    func differsInSummary(from other: ThreadIndexEntry) -> Bool {
        schemaVersion != other.schemaVersion
            || id != other.id
            || title != other.title
            || origin != other.origin
            || projectID != other.projectID
            || repoRootPath != other.repoRootPath
            || worktreePath != other.worktreePath
            || branch != other.branch
            || runtimeMode != other.runtimeMode
            || interactionMode != other.interactionMode
            || modelSelection != other.modelSelection
            || personaID != other.personaID
            || hasCustomTitle != other.hasCustomTitle
            || titleNeedsRefinement != other.titleNeedsRefinement
            || isPinned != other.isPinned
            || isArchived != other.isArchived
            || hasUnread != other.hasUnread
            || isRunning != other.isRunning
            || latestTurnStatus != other.latestTurnStatus
            || turnCount != other.turnCount
            || queuedMessageCount != other.queuedMessageCount
            || settledOverride != other.settledOverride
            || settledAt != other.settledAt
            || unsettledAt != other.unsettledAt
            || pendingInputKind != other.pendingInputKind
            || subagentCount != other.subagentCount
            || activeSubagentCount != other.activeSubagentCount
            || providerSubagentID != other.providerSubagentID
            || childSessionID != other.childSessionID
            || subagentStatus != other.subagentStatus
            || intermediateFilesCleaned != other.intermediateFilesCleaned
            || createdAt != other.createdAt
            || scheduledTaskID != other.scheduledTaskID
            || parentThreadID != other.parentThreadID
            || needsRecoveryCheck != other.needsRecoveryCheck
            || latestTurnID != other.latestTurnID
            || latestTurnStartedAt != other.latestTurnStartedAt
            || latestTurnFinishedAt != other.latestTurnFinishedAt
            || latestMessageRole != other.latestMessageRole
            || latestMessagePreview != other.latestMessagePreview
            || latestClientMessageID != other.latestClientMessageID
            || pendingRequestID != other.pendingRequestID
            || pendingRequestKind != other.pendingRequestKind
            || pendingRequestCreatedAt != other.pendingRequestCreatedAt
            || totalVisibleItemCount != other.totalVisibleItemCount
            || providerThreadID != other.providerThreadID
    }
}

extension AgentThreadRecord {
    /// Constructs a lightweight, non-persistable stub from `ThreadIndexEntry` (`isBodyHydrated == false`, `turns == []`).
    /// Full body (`turns`, `items`, `swarmBoardState`, etc.) is hydrated on demand from `ThreadStore.thread(id:)`.
    init(indexEntry entry: ThreadIndexEntry) {
        let lightweightSubagentMeta: AgentSubagentMetadata? = {
            guard entry.origin == .subagent else { return nil }
            guard entry.providerSubagentID != nil || entry.childSessionID != nil || entry.subagentStatus != nil else {
                return nil
            }
            return AgentSubagentMetadata(
                providerSubagentID: entry.providerSubagentID ?? "",
                childSessionID: entry.childSessionID,
                status: entry.subagentStatus ?? (entry.isRunning ? .running : .completed)
            )
        }()
        self.init(
            id: entry.id,
            title: entry.title,
            origin: entry.origin,
            projectID: entry.projectID,
            repoRootPath: entry.repoRootPath,
            worktreePath: entry.worktreePath,
            branch: entry.branch,
            providerSessionID: nil,
            providerInstanceID: entry.modelSelection?.instanceID,
            modelSelection: entry.modelSelection ?? ModelSelection(),
            runtimeMode: entry.runtimeMode ?? .approvalRequired,
            interactionMode: entry.interactionMode ?? .default,
            turns: [],
            queuedMessages: [],
            isPinned: entry.isPinned,
            isArchived: entry.isArchived,
            hasUnread: entry.hasUnread,
            isRunning: entry.isRunning,
            latestTurnStatus: entry.latestTurnStatus,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            scheduledTaskID: entry.scheduledTaskID,
            settledOverride: entry.settledOverride,
            settledAt: entry.settledAt,
            unsettledAt: entry.unsettledAt,
            parentThreadID: entry.parentThreadID,
            sideChatSourceQuote: nil,
            subagentMetadata: lightweightSubagentMeta,
            personaID: entry.personaID,
            hasCustomTitle: entry.hasCustomTitle ?? false,
            titleNeedsRefinement: entry.titleNeedsRefinement ?? false,
            isBodyHydrated: false,
            indexedTurnCount: entry.turnCount,
            indexedQueuedMessageCount: entry.queuedMessageCount ?? 0,
            indexedPendingInputKind: entry.pendingInputKind,
            indexedSubagentCount: entry.subagentCount ?? 0,
            indexedActiveSubagentCount: entry.activeSubagentCount ?? 0
        )
    }
}

/// Sendable snapshot of a legacy in-memory `AgentConversation` for importing into `ThreadStore`.
struct LegacyAgentConversationSnapshot: Sendable {
    struct Turn: Sendable {
        var id: UUID
        var userPromptDisplay: String
        var fullPrompt: String?
        var thinking: String
        var toolCalls: [AgentToolCallRecord]
        var statusNotes: [String]
        var assistantText: String
        var status: AgentConversationStatus
        var startedAt: Date
        var finishedAt: Date?
    }

    var id: UUID
    var projectID: UUID
    var repoRootPath: String
    var kind: AgentConversationKind
    var title: String
    var provider: AgentProvider
    var model: String?
    var toolAccess: AgentToolAccess
    var remoteSessionID: String?
    var turns: [Turn]
    var createdAt: Date

    init(
        id: UUID,
        projectID: UUID,
        repoRootPath: String,
        kind: AgentConversationKind,
        title: String,
        provider: AgentProvider,
        model: String?,
        toolAccess: AgentToolAccess,
        remoteSessionID: String?,
        turns: [Turn],
        createdAt: Date
    ) {
        self.id = id
        self.projectID = projectID
        self.repoRootPath = repoRootPath
        self.kind = kind
        self.title = title
        self.provider = provider
        self.model = model
        self.toolAccess = toolAccess
        self.remoteSessionID = remoteSessionID
        self.turns = turns
        self.createdAt = createdAt
    }
}

/// Persists `AgentThreadRecord` files as individual JSON documents alongside a lightweight `index.json`.
///
/// Startup only decodes `index.json` (auto-rebuilding once if absent), and full thread records are lazily
/// loaded on demand into an LRU cache (never evicting running or dirty threads).
actor ThreadStore {
    static let shared = ThreadStore()
    static let defaultMaxCachedRecords = 32

    private struct IndexEnvelope: Codable {
        static let currentVersion = 2
        var version: Int = IndexEnvelope.currentVersion
        var entries: [ThreadIndexEntry]
    }

    /// Root storage directory (`~/Library/Application Support/DiffCode/threads`, or an isolated temp directory under XCTest).
    static var defaultRootURL: URL {
        DiffCodeStoragePaths.item("threads", isDirectory: true)
    }

    enum PersistencePolicy: Sendable {
        case immediate
        case debounced
    }

    let directoryURL: URL
    private let maxCachedRecords: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private var indexLoaded = false
    private var recordsByID: [UUID: AgentThreadRecord] = [:]
    private var lruOrder: [UUID] = []
    private var indexByID: [UUID: ThreadIndexEntry] = [:]
    private var dirtyRecordIDs: Set<UUID> = []
    private var dirtyIndex = false
    private var indexTimestampDirty = false
    private var debouncedFlushTask: Task<Void, Never>?
    /// Counts how many `<uuid>.json` full thread files have been decoded from disk by this store instance.
    private(set) var fullRecordDecodeCount = 0

    init(
        directoryURL: URL = ThreadStore.defaultRootURL,
        maxCachedRecords: Int = ThreadStore.defaultMaxCachedRecords
    ) {
        self.directoryURL = directoryURL
        self.maxCachedRecords = max(1, maxCachedRecords)
        self.encoder = SharedJSONCodecs.makeEncoder(iso8601Dates: true, outputFormatting: [.sortedKeys])
        self.decoder = SharedJSONCodecs.makeDecoder(iso8601Dates: true)
    }

    /// Number of full thread records currently resident in the in-memory LRU cache.
    var cachedRecordCount: Int {
        recordsByID.count
    }

    /// Returns `true` if the full record for `id` is currently resident in memory.
    func isRecordCached(id: UUID) -> Bool {
        recordsByID[id] != nil
    }

    /// Captures a `Sendable` snapshot from a `@MainActor` legacy `AgentConversation` for migration.
    @MainActor
    static func snapshot(from conversation: AgentConversation) -> LegacyAgentConversationSnapshot {
        LegacyAgentConversationSnapshot(
            id: conversation.id,
            projectID: conversation.projectID,
            repoRootPath: conversation.repoRoot.standardizedFileURL.path,
            kind: conversation.kind,
            title: conversation.title,
            provider: conversation.provider,
            model: conversation.model,
            toolAccess: conversation.toolAccess,
            remoteSessionID: conversation.remoteSessionID,
            turns: conversation.turns.map { turn in
                LegacyAgentConversationSnapshot.Turn(
                    id: turn.id,
                    userPromptDisplay: turn.userPromptDisplay,
                    fullPrompt: turn.fullPrompt,
                    thinking: turn.thinking,
                    toolCalls: turn.toolCalls,
                    statusNotes: turn.statusNotes,
                    assistantText: turn.assistantText,
                    status: turn.status,
                    startedAt: turn.startedAt,
                    finishedAt: turn.finishedAt
                )
            },
            createdAt: conversation.createdAt
        )
    }

    /// Lists threads matching optional filters, sorted with pinned threads first and newest `updatedAt` first.
    /// Uses `indexByID` to pre-filter before lazily decoding matching records from disk.
    func listThreads(
        includeArchived: Bool = false,
        projectID: UUID? = nil,
        worktreePath: String? = nil,
        pinnedOnly: Bool = false
    ) -> [AgentThreadRecord] {
        ensureIndexLoaded()
        let normalizedWorktree = worktreePath.map(Self.normalizePath)
        let matchingIDs = indexByID.values
            .filter { entry in
                if !includeArchived && entry.isArchived { return false }
                if pinnedOnly && !entry.isPinned { return false }
                if let projectID, entry.projectID != projectID { return false }
                if let normalizedWorktree {
                    guard let entryPath = entry.worktreePath.map(Self.normalizePath),
                          entryPath == normalizedWorktree else {
                        return false
                    }
                }
                return true
            }
            .map(\.id)

        var results: [AgentThreadRecord] = []
        results.reserveCapacity(matchingIDs.count)
        for id in matchingIDs {
            if let record = loadRecord(id: id) {
                results.append(record)
            }
        }
        return results.sorted(by: Self.sortOrder)
    }

    func listActive(projectID: UUID? = nil, worktreePath: String? = nil) -> [AgentThreadRecord] {
        listThreads(includeArchived: false, projectID: projectID, worktreePath: worktreePath)
    }

    func listArchived(projectID: UUID? = nil, worktreePath: String? = nil) -> [AgentThreadRecord] {
        ensureIndexLoaded()
        let normalizedWorktree = worktreePath.map(Self.normalizePath)
        let matchingIDs = indexByID.values
            .filter { entry in
                guard entry.isArchived else { return false }
                if let projectID, entry.projectID != projectID { return false }
                if let normalizedWorktree {
                    guard let entryPath = entry.worktreePath.map(Self.normalizePath),
                          entryPath == normalizedWorktree else {
                        return false
                    }
                }
                return true
            }
            .map(\.id)

        var results: [AgentThreadRecord] = []
        results.reserveCapacity(matchingIDs.count)
        for id in matchingIDs {
            if let record = loadRecord(id: id) {
                results.append(record)
            }
        }
        return results.sorted(by: Self.sortOrder)
    }

    func listPinned(projectID: UUID? = nil, worktreePath: String? = nil) -> [AgentThreadRecord] {
        listThreads(includeArchived: false, projectID: projectID, worktreePath: worktreePath, pinnedOnly: true)
    }

    /// Returns lightweight index entries matching optional filters without decoding individual thread JSON files.
    func indexEntries(
        includeArchived: Bool = true,
        projectID: UUID? = nil,
        worktreePath: String? = nil
    ) -> [ThreadIndexEntry] {
        ensureIndexLoaded()
        let normalizedWorktree = worktreePath.map(Self.normalizePath)
        return indexByID.values
            .filter { entry in
                if !includeArchived && entry.isArchived { return false }
                if let projectID, entry.projectID != projectID { return false }
                if let normalizedWorktree {
                    guard let entryPath = entry.worktreePath.map(Self.normalizePath),
                          entryPath == normalizedWorktree else {
                        return false
                    }
                }
                return true
            }
            .sorted(by: Self.indexSortOrder)
    }

    /// Returns lightweight index entries without decoding any `<uuid>.json` conversation payload from disk.
    func listIndexEntries(includeArchived: Bool = false) -> [ThreadIndexEntry] {
        indexEntries(includeArchived: includeArchived)
    }

    /// Returns lightweight non-hydrated thread stubs (`isBodyHydrated == false`, `turns == []`) directly from `index.json`
    /// without decoding any `<id>.json` conversation payload from disk.
    func listThreadStubs(
        includeArchived: Bool = false,
        projectID: UUID? = nil,
        worktreePath: String? = nil,
        pinnedOnly: Bool = false
    ) -> [AgentThreadRecord] {
        let entries = indexEntries(
            includeArchived: includeArchived,
            projectID: projectID,
            worktreePath: worktreePath
        )
        if pinnedOnly {
            return entries.filter(\.isPinned).map(AgentThreadRecord.init(indexEntry:))
        }
        return entries.map(AgentThreadRecord.init(indexEntry:))
    }

    /// Marks the given settled thread IDs as having completed intermediate file cleanup in `index.json`
    /// without rewriting full `<id>.json` files, preventing redundant full decodes on subsequent launches.
    func markIntermediateFilesCleaned(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        ensureIndexLoaded()
        var changed = false
        for id in ids {
            guard var entry = indexByID[id], entry.isSettled else { continue }
            if entry.intermediateFilesCleaned != true {
                entry.intermediateFilesCleaned = true
                indexByID[id] = entry
                changed = true
            }
        }
        guard changed else { return }
        try? persistIndex()
        dirtyIndex = false
        indexTimestampDirty = false
        cancelDebouncedFlushIfIdle()
    }

    /// Loads a single thread record on demand (from LRU cache or `<id>.json`).
    func thread(id: UUID) -> AgentThreadRecord? {
        loadRecord(id: id)
    }

    /// Alias for on-demand single-thread loading.
    func load(id: UUID) -> AgentThreadRecord? {
        loadRecord(id: id)
    }

    /// Atomically persists `record` to `<threadId>.json` and updates `index.json`.
    /// Refuses to persist unhydrated index stubs (`isBodyHydrated == false`) so empty stub `turns` can never overwrite disk history.
    func save(_ record: AgentThreadRecord) throws {
        guard record.isBodyHydrated else {
            throw ThreadStoreError.cannotPersistUnhydratedStub(record.id)
        }
        ensureIndexLoaded()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try encoder.encode(record)
        try data.write(to: threadFileURL(for: record.id), options: .atomic)

        let previousEntry = indexByID[record.id]
        let cleanedFlag = Self.resolvedIntermediateFilesCleaned(for: record, previous: previousEntry)
        dirtyRecordIDs.remove(record.id)
        cacheRecord(record)
        indexByID[record.id] = ThreadIndexEntry(record: record, intermediateFilesCleaned: cleanedFlag)

        try persistIndex()
        dirtyIndex = false
        indexTimestampDirty = false
        cancelDebouncedFlushIfIdle()
        evictLRUIfNeeded()
    }

    /// Atomically reads, mutates, and persists the thread for `id` in a single actor turn with no `await` gap.
    @discardableResult
    func mutate(
        id: UUID,
        persistPolicy: PersistencePolicy = .immediate,
        _ body: @Sendable (inout AgentThreadRecord) throws -> Void
    ) throws -> AgentThreadRecord? {
        try mutateReturning(id: id, persistPolicy: persistPolicy) { record in
            try body(&record)
        }?.record
    }

    /// Atomically reads, mutates, persists (immediately or coalesced), and returns both the updated record and a custom `Sendable` value.
    func mutateReturning<Result: Sendable>(
        id: UUID,
        persistPolicy: PersistencePolicy = .immediate,
        _ body: @Sendable (inout AgentThreadRecord) throws -> Result
    ) throws -> (record: AgentThreadRecord, result: Result)? {
        guard var record = loadRecord(id: id) else { return nil }
        let result = try body(&record)
        guard record.isBodyHydrated else {
            throw ThreadStoreError.cannotPersistUnhydratedStub(record.id)
        }
        switch persistPolicy {
        case .immediate:
            try save(record)
        case .debounced:
            let previousEntry = indexByID[record.id]
            let cleanedFlag = Self.resolvedIntermediateFilesCleaned(for: record, previous: previousEntry)
            let nextEntry = ThreadIndexEntry(record: record, intermediateFilesCleaned: cleanedFlag)
            cacheRecord(record)
            indexByID[record.id] = nextEntry
            dirtyRecordIDs.insert(record.id)
            if let previousEntry {
                if nextEntry.differsInSummary(from: previousEntry) {
                    dirtyIndex = true
                } else if nextEntry.updatedAt != previousEntry.updatedAt {
                    indexTimestampDirty = true
                }
            } else {
                dirtyIndex = true
            }
            scheduleDebouncedFlush()
        }
        return (record, result)
    }

    /// Flushes any debounced delta writes to disk immediately.
    ///
    /// When `id` is specified, only flushes that thread and preserves pending debounced flushes for any other dirty threads.
    func flush(id: UUID? = nil) throws {
        try performFlush(id: id, syncTimestampIndex: id == nil)
    }

    private func performFlush(id: UUID?, syncTimestampIndex: Bool) throws {
        let targetIDs: [UUID]
        if let id {
            targetIDs = dirtyRecordIDs.contains(id) ? [id] : []
        } else {
            targetIDs = Array(dirtyRecordIDs)
        }

        let shouldWriteIndex = dirtyIndex || (syncTimestampIndex && indexTimestampDirty)
        guard !targetIDs.isEmpty || shouldWriteIndex else {
            cancelDebouncedFlushIfIdle()
            return
        }

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        for recordID in targetIDs {
            guard let record = recordsByID[recordID], record.isBodyHydrated else {
                dirtyRecordIDs.remove(recordID)
                continue
            }
            let data = try encoder.encode(record)
            try data.write(to: threadFileURL(for: recordID), options: .atomic)
            // Only clear the dirty marker after the atomic write succeeds.
            dirtyRecordIDs.remove(recordID)
        }

        if shouldWriteIndex {
            try persistIndex()
            dirtyIndex = false
            indexTimestampDirty = false
        }

        if dirtyRecordIDs.isEmpty && !dirtyIndex {
            cancelDebouncedFlushIfIdle()
        } else if debouncedFlushTask == nil {
            scheduleDebouncedFlush()
        }
        evictLRUIfNeeded()
    }

    private func cancelDebouncedFlushIfIdle() {
        guard dirtyRecordIDs.isEmpty && !dirtyIndex else { return }
        debouncedFlushTask?.cancel()
        debouncedFlushTask = nil
    }

    private func scheduleDebouncedFlush() {
        guard debouncedFlushTask == nil else { return }
        debouncedFlushTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self.debouncedFlushTask = nil
            try? self.performFlush(id: nil, syncTimestampIndex: false)
            if !self.dirtyRecordIDs.isEmpty || self.dirtyIndex {
                self.scheduleDebouncedFlush()
            }
        }
    }

    /// Removes `<threadId>.json` and updates `index.json`.
    func delete(id: UUID) throws {
        ensureIndexLoaded()
        let fileURL = threadFileURL(for: id)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        dirtyRecordIDs.remove(id)
        recordsByID.removeValue(forKey: id)
        lruOrder.removeAll { $0 == id }
        indexByID.removeValue(forKey: id)
        try persistIndex()
        dirtyIndex = false
        indexTimestampDirty = false
        cancelDebouncedFlushIfIdle()
    }

    /// Clears `hasUnread` on the persisted thread if present.
    @discardableResult
    func markRead(id: UUID) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        if record.hasUnread {
            record.hasUnread = false
            try save(record)
        }
        return record
    }

    /// Clears unread/running flags, finalizes any orphaned active turn/items/subagent/drafts as `.cancelled`, and marks the thread settled.
    @discardableResult
    func settle(id: UUID) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        let now = Date()
        if record.settleActiveState(markSettled: true, at: now) {
            try save(record)
        }
        return record
    }

    @discardableResult
    func archive(id: UUID, archived: Bool) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        record.isArchived = archived
        record.updatedAt = Date()
        try save(record)
        return record
    }

    @discardableResult
    func pin(id: UUID, pinned: Bool) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        record.isPinned = pinned
        record.updatedAt = Date()
        try save(record)
        return record
    }

    /// Imports or returns an already-migrated thread converted from a legacy `AgentConversation` snapshot.
    @discardableResult
    func importLegacyConversation(_ snapshot: LegacyAgentConversationSnapshot) throws -> AgentThreadRecord {
        if let existing = loadRecord(id: snapshot.id) {
            return existing
        }

        let origin: AgentThreadOrigin = snapshot.kind == .review ? .review : .grouping
        let runtimeMode = RuntimeMode(toolAccess: snapshot.toolAccess)
        let modelSelection = ModelSelection(
            provider: T3ProviderKind(legacy: snapshot.provider),
            modelID: snapshot.model
        )

        let convertedTurns: [AgentTurnRecord] = snapshot.turns.map { turn in
            var items: [AgentTurnItem] = []
            if !turn.thinking.isEmpty {
                items.append(AgentTurnItem(
                    createdAt: turn.startedAt,
                    kind: .thinking(text: turn.thinking, isStreaming: false, durationSeconds: nil)
                ))
            }
            for call in turn.toolCalls {
                items.append(AgentTurnItem(
                    createdAt: turn.startedAt,
                    kind: .toolCall(
                        id: call.id,
                        title: call.title,
                        kind: call.kind,
                        input: call.input,
                        output: call.output,
                        status: Self.mapLegacyToolStatus(call.status),
                        segmentKey: nil,
                        durationMs: nil
                    )
                ))
            }
            for note in turn.statusNotes {
                items.append(AgentTurnItem(
                    createdAt: turn.startedAt,
                    kind: .statusNote(text: note, isError: false)
                ))
            }
            if !turn.assistantText.isEmpty {
                items.append(AgentTurnItem(
                    createdAt: turn.finishedAt ?? turn.startedAt,
                    kind: .markdown(text: turn.assistantText)
                ))
            }
            let turnStatus = Self.mapLegacyTurnStatus(turn.status)
            if case .failed(let message) = turnStatus {
                items.append(AgentTurnItem(
                    createdAt: turn.finishedAt ?? turn.startedAt,
                    kind: .error(message)
                ))
            }
            return AgentTurnRecord(
                id: turn.id,
                userMessage: turn.userPromptDisplay,
                fullPrompt: turn.fullPrompt,
                interactionMode: .default,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection,
                items: items,
                assistantMarkdown: turn.assistantText,
                thinkingText: turn.thinking,
                status: turnStatus,
                startedAt: turn.startedAt,
                finishedAt: turn.finishedAt
            )
        }

        let lastTurn = convertedTurns.last
        let record = AgentThreadRecord(
            id: snapshot.id,
            title: snapshot.title,
            origin: origin,
            projectID: snapshot.projectID,
            repoRootPath: snapshot.repoRootPath,
            worktreePath: snapshot.repoRootPath,
            providerSessionID: snapshot.remoteSessionID,
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: .default,
            turns: convertedTurns,
            isRunning: false,
            latestTurnStatus: lastTurn?.status,
            createdAt: snapshot.createdAt,
            updatedAt: lastTurn?.finishedAt ?? lastTurn?.startedAt ?? snapshot.createdAt
        )
        try save(record)
        return record
    }

    /// Discards unflushed dirty state and cached records, then reloads `index.json` (or rebuilds it if missing) from disk.
    func reloadFromDisk() {
        debouncedFlushTask?.cancel()
        debouncedFlushTask = nil
        dirtyRecordIDs.removeAll()
        dirtyIndex = false
        indexTimestampDirty = false
        indexLoaded = false
        recordsByID.removeAll()
        lruOrder.removeAll()
        indexByID.removeAll()
        ensureIndexLoaded()
    }

    // MARK: - Private Helpers

    /// Loads `index.json` only. Rebuilds or migrates from `<uuid>.json` files once only if `index.json`
    /// is missing, corrupted, or uses an older schema version (< v2).
    private func ensureIndexLoaded() {
        guard !indexLoaded else { return }
        indexLoaded = true

        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) else {
            return
        }

        var priorCleanedByID: [UUID: Bool] = [:]
        var hadLegacyIndexFile = false
        if let indexData = try? Data(contentsOf: indexFileURL),
           let envelope = try? decoder.decode(IndexEnvelope.self, from: indexData) {
            let isCurrentVersion = envelope.version >= IndexEnvelope.currentVersion
                && !envelope.entries.contains(where: \.needsSchemaMigration)
            if isCurrentVersion {
                for entry in envelope.entries {
                    indexByID[entry.id] = entry
                }
                return
            }
            hadLegacyIndexFile = true
            for entry in envelope.entries {
                if let cleaned = entry.intermediateFilesCleaned {
                    priorCleanedByID[entry.id] = cleaned
                }
            }
        }

        // Legacy directory without `index.json`, unreadable index, or pre-v2 index schema:
        // scan `<uuid>.json` once with `autoreleasepool` (never populating LRU cache) and persist upgraded v2 `index.json`.
        guard let contents = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var rebuiltAny = false
        for fileURL in contents where fileURL.pathExtension == "json" && fileURL.lastPathComponent != "index.json" {
            autoreleasepool {
                guard let uuid = UUID(uuidString: fileURL.deletingPathExtension().lastPathComponent),
                      let data = try? Data(contentsOf: fileURL),
                      let record = try? decoder.decode(AgentThreadRecord.self, from: data) else {
                    return
                }
                fullRecordDecodeCount += 1
                let preservedCleaned: Bool = {
                    guard record.isSettled,
                          priorCleanedByID[uuid] == true,
                          !record.turns.contains(where: { $0.checkpointID != nil }) else {
                        return false
                    }
                    return true
                }()
                indexByID[uuid] = ThreadIndexEntry(
                    record: record,
                    intermediateFilesCleaned: preservedCleaned
                )
                rebuiltAny = true
            }
        }

        if rebuiltAny || hadLegacyIndexFile {
            try? persistIndex()
        }
    }

    private func loadRecord(id: UUID) -> AgentThreadRecord? {
        ensureIndexLoaded()
        if let cached = recordsByID[id] {
            touchLRU(id)
            return cached
        }
        let fileURL = threadFileURL(for: id)
        guard let data = try? Data(contentsOf: fileURL),
              let record = try? decoder.decode(AgentThreadRecord.self, from: data) else {
            if indexByID.removeValue(forKey: id) != nil {
                dirtyIndex = true
                scheduleDebouncedFlush()
            }
            return nil
        }
        fullRecordDecodeCount += 1

        cacheRecord(record)
        let existingEntry = indexByID[id]
        let cleanedFlag = Self.resolvedIntermediateFilesCleaned(for: record, previous: existingEntry)
        let expectedEntry = ThreadIndexEntry(record: record, intermediateFilesCleaned: cleanedFlag)
        if let existingEntry {
            if existingEntry != expectedEntry {
                indexByID[id] = expectedEntry
            }
        } else {
            indexByID[id] = expectedEntry
            dirtyIndex = true
            scheduleDebouncedFlush()
        }
        evictLRUIfNeeded()
        return record
    }

    private func cacheRecord(_ record: AgentThreadRecord) {
        guard record.isBodyHydrated else { return }
        recordsByID[record.id] = record
        touchLRU(record.id)
    }

    private static func resolvedIntermediateFilesCleaned(
        for record: AgentThreadRecord,
        previous: ThreadIndexEntry?
    ) -> Bool {
        guard record.isSettled else { return false }
        guard let previous,
              previous.isSettled,
              previous.intermediateFilesCleaned == true,
              record.turns.count <= previous.turnCount,
              !record.turns.contains(where: { $0.checkpointID != nil }) else {
            return false
        }
        return true
    }

    private func touchLRU(_ id: UUID) {
        if lruOrder.last == id { return }
        lruOrder.removeAll { $0 == id }
        lruOrder.append(id)
    }

    private func evictLRUIfNeeded() {
        guard recordsByID.count > maxCachedRecords else { return }
        var idx = 0
        while recordsByID.count > maxCachedRecords && idx < lruOrder.count {
            let candidateID = lruOrder[idx]
            let isPinnedInCache = dirtyRecordIDs.contains(candidateID)
                || recordsByID[candidateID]?.isRunning == true
            if isPinnedInCache {
                idx += 1
                continue
            }
            lruOrder.remove(at: idx)
            recordsByID.removeValue(forKey: candidateID)
        }
    }

    private func persistIndex() throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let sortedEntries = indexByID.values.sorted(by: Self.indexSortOrder)
        let data = try encoder.encode(IndexEnvelope(entries: sortedEntries))
        try data.write(to: indexFileURL, options: .atomic)
    }

    private var indexFileURL: URL {
        directoryURL.appendingPathComponent("index.json", isDirectory: false)
    }

    private func threadFileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    private static func normalizePath(_ path: String) -> String {
        CanonicalPathCache.resolve(path)
    }

    private static func indexSortOrder(_ lhs: ThreadIndexEntry, _ rhs: ThreadIndexEntry) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func sortOrder(_ lhs: AgentThreadRecord, _ rhs: AgentThreadRecord) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func mapLegacyTurnStatus(_ status: AgentConversationStatus) -> AgentTurnStatus {
        switch status {
        case .running: return .cancelled
        case .completed: return .completed
        case .failed(let message): return .failed(message)
        case .cancelled: return .cancelled
        }
    }

    private static func mapLegacyToolStatus(_ raw: String) -> ToolCallStatus {
        if let exact = ToolCallStatus(rawValue: raw) {
            return exact
        }
        switch raw.lowercased() {
        case "completed", "success", "done": return .outputAvailable
        case "error", "failed": return .outputError
        case "denied": return .outputDenied
        case "cancelled", "canceled": return .cancelled
        default: return .inputAvailable
        }
    }
}
