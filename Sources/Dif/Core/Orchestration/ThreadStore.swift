import Foundation

/// Errors thrown by `ThreadStore` to enforce persistence safety invariants.
enum ThreadStoreError: Error, LocalizedError, Equatable, Sendable {
    case cannotPersistUnhydratedStub(UUID)
    case compressedPayloadVerificationFailed(UUID)

    var errorDescription: String? {
        switch self {
        case .cannotPersistUnhydratedStub(let id):
            return "Refused to persist unhydrated thread stub \(id.uuidString) over full thread storage."
        case .compressedPayloadVerificationFailed(let id):
            return "Compressed payload verification failed for thread \(id.uuidString)."
        }
    }
}

/// Lightweight metadata entry persisted in `index.json` for fast thread list hydration, sidebar rendering,
/// Relay reconciliation, and maintenance filtering without decoding full `<uuid>.json` conversation payloads.
struct ThreadIndexEntry: Identifiable, Codable, Equatable, Hashable, Sendable, ThreadPinSortable {
    static let currentSchemaVersion = 3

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
    var cliControlMode: CLIControlMode?
    var autoReviewOnFinish: Bool?
    var autoReviewPromptPresetID: UUID?
    var reviewSourceThreadID: UUID?
    var modelSelection: ModelSelection?
    var personaID: String?
    var hasCustomTitle: Bool?
    var titleNeedsRefinement: Bool?
    var isPinned: Bool
    var pinnedAt: Date?
    var isArchived: Bool
    var isStowed: Bool?
    var isMuted: Bool?
    var dailyResetKeepFirstTurnEnabled: Bool?
    var lastDailyResetDateKey: String?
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
    /// `true` when the persisted full body on disk is stored in compressed `<uuid>.json.zlib` form.
    var isBodyCompressed: Bool?
    /// `true` when provider-managed conversation artifacts (e.g. Antigravity `.db*`) for this settled thread have been archived.
    var providerConversationArchived: Bool?
    /// Normalized `"agent-attachments/<filename>"` paths referenced by this thread so orphan attachment GC never deletes
    /// images owned by compressed settled threads.
    var attachmentRelativePaths: [String]?
    var createdAt: Date
    var updatedAt: Date
    var scheduledTaskID: UUID?
    var parentThreadID: UUID?
    var spawnedByThreadID: UUID?
    var forkedFromThreadID: UUID?
    var forkedFromTurnID: UUID?
    var usedNativeFork: Bool?
    var pendingForkSourceSessionID: String?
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

    init(
        record: AgentThreadRecord,
        intermediateFilesCleaned: Bool? = nil,
        isBodyCompressed: Bool? = nil,
        providerConversationArchived: Bool? = nil
    ) {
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
        self.cliControlMode = record.cliControlMode
        self.autoReviewOnFinish = record.autoReviewOnFinish ? true : nil
        self.autoReviewPromptPresetID = record.autoReviewPromptPresetID
        self.reviewSourceThreadID = record.reviewMetadata?.sourceThreadID
        self.modelSelection = record.modelSelection
        self.personaID = record.personaID
        self.hasCustomTitle = record.hasCustomTitle
        self.titleNeedsRefinement = record.titleNeedsRefinement
        self.isPinned = record.isPinned
        self.pinnedAt = record.pinnedAt
        self.isArchived = record.isArchived
        self.isStowed = record.isStowed ? true : nil
        self.isMuted = record.isMuted ? true : nil
        self.dailyResetKeepFirstTurnEnabled = record.dailyResetKeepFirstTurnEnabled ? true : nil
        self.lastDailyResetDateKey = record.lastDailyResetDateKey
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
        self.isBodyCompressed = record.isSettled ? (isBodyCompressed ?? false) : false
        self.providerConversationArchived = record.isSettled ? (providerConversationArchived ?? false) : false
        let extractedAttachments = ThreadAttachmentReferenceExtractor.extractRelativePaths(from: record)
        self.attachmentRelativePaths = extractedAttachments.isEmpty ? nil : extractedAttachments
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
        self.scheduledTaskID = record.scheduledTaskID
        self.parentThreadID = record.parentThreadID
        self.spawnedByThreadID = record.spawnedByThreadID
        self.forkedFromThreadID = record.forkedFromThreadID
        self.forkedFromTurnID = record.forkedFromTurnID
        self.usedNativeFork = record.usedNativeFork
        self.pendingForkSourceSessionID = TurnHandoverInfo.normalizedNonEmpty(record.pendingForkSourceSessionID)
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
            || cliControlMode != other.cliControlMode
            || (autoReviewOnFinish ?? false) != (other.autoReviewOnFinish ?? false)
            || autoReviewPromptPresetID != other.autoReviewPromptPresetID
            || reviewSourceThreadID != other.reviewSourceThreadID
            || modelSelection != other.modelSelection
            || personaID != other.personaID
            || hasCustomTitle != other.hasCustomTitle
            || titleNeedsRefinement != other.titleNeedsRefinement
            || isPinned != other.isPinned
            || pinnedAt != other.pinnedAt
            || isArchived != other.isArchived
            || (isStowed ?? false) != (other.isStowed ?? false)
            || (isMuted ?? false) != (other.isMuted ?? false)
            || (dailyResetKeepFirstTurnEnabled ?? false) != (other.dailyResetKeepFirstTurnEnabled ?? false)
            || lastDailyResetDateKey != other.lastDailyResetDateKey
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
            || isBodyCompressed != other.isBodyCompressed
            || providerConversationArchived != other.providerConversationArchived
            || attachmentRelativePaths != other.attachmentRelativePaths
            || createdAt != other.createdAt
            || scheduledTaskID != other.scheduledTaskID
            || parentThreadID != other.parentThreadID
            || spawnedByThreadID != other.spawnedByThreadID
            || forkedFromThreadID != other.forkedFromThreadID
            || forkedFromTurnID != other.forkedFromTurnID
            || usedNativeFork != other.usedNativeFork
            || pendingForkSourceSessionID != other.pendingForkSourceSessionID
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
                status: entry.subagentStatus ?? (entry.isRunning ? .running : .completed),
                startedAt: entry.latestTurnStartedAt,
                finishedAt: entry.isRunning ? nil : entry.latestTurnFinishedAt
            )
        }()
        let lightweightReviewMeta: AgentReviewThreadMetadata? = {
            guard entry.origin == .review, let sourceThreadID = entry.reviewSourceThreadID else { return nil }
            return AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: sourceThreadID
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
            cliControlMode: entry.cliControlMode ?? .off,
            autoReviewOnFinish: entry.autoReviewOnFinish ?? false,
            autoReviewPromptPresetID: entry.autoReviewPromptPresetID,
            turns: [],
            queuedMessages: [],
            isPinned: entry.isPinned,
            pinnedAt: entry.pinnedAt,
            isArchived: entry.isArchived,
            isStowed: entry.isStowed ?? false,
            isMuted: entry.isMuted ?? false,
            dailyResetKeepFirstTurnEnabled: entry.dailyResetKeepFirstTurnEnabled ?? false,
            lastDailyResetDateKey: entry.lastDailyResetDateKey,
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
            spawnedByThreadID: entry.spawnedByThreadID,
            sideChatSourceQuote: nil,
            subagentMetadata: lightweightSubagentMeta,
            personaID: entry.personaID,
            hasCustomTitle: entry.hasCustomTitle ?? false,
            titleNeedsRefinement: entry.titleNeedsRefinement ?? false,
            reviewMetadata: lightweightReviewMeta,
            isBodyHydrated: false,
            indexedTurnCount: entry.turnCount,
            indexedQueuedMessageCount: entry.queuedMessageCount ?? 0,
            indexedPendingInputKind: entry.pendingInputKind,
            indexedSubagentCount: entry.subagentCount ?? 0,
            indexedActiveSubagentCount: entry.activeSubagentCount ?? 0
        )
        self.forkedFromThreadID = entry.forkedFromThreadID
        self.forkedFromTurnID = entry.forkedFromTurnID
        self.usedNativeFork = entry.usedNativeFork
        self.pendingForkSourceSessionID = entry.pendingForkSourceSessionID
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
        static let currentVersion = 3
        var version: Int = IndexEnvelope.currentVersion
        var entries: [ThreadIndexEntry]
    }

    /// File extension for zlib-compressed settled thread payloads (`<UUID>.json.zlib`).
    static let compressedThreadExtension = "zlib"
    static let compressedThreadSuffix = ".json.zlib"
    static let searchIndexFileName = "search-index.zlib"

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
    private var searchIndexLoaded = false
    private var searchDocumentsByID: [UUID: ThreadSearchDocument] = [:]
    private var dirtyRecordIDs: Set<UUID> = []
    private var dirtyIndex = false
    private var dirtySearchIndex = false
    private var indexTimestampDirty = false
    private var debouncedFlushTask: Task<Void, Never>?
    /// Counts how many `<uuid>.json` / `<uuid>.json.zlib` full thread files have been decoded from disk by this store instance.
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
        return results.sorted(by: ThreadSortOrder.standard)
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
        return results.sorted(by: ThreadSortOrder.standard)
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
            .sorted(by: ThreadSortOrder.standard)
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

    /// Marks the given settled thread IDs as having completed intermediate file cleanup (and optional provider
    /// conversation archiving) in `index.json` without rewriting full thread payloads.
    func markIntermediateFilesCleaned(
        ids: Set<UUID>,
        providerConversationArchived: Bool? = nil
    ) {
        guard !ids.isEmpty else { return }
        ensureIndexLoaded()
        var changed = false
        for id in ids {
            guard var entry = indexByID[id], entry.isSettled else { continue }
            if entry.intermediateFilesCleaned != true {
                entry.intermediateFilesCleaned = true
                changed = true
            }
            if let providerConversationArchived,
               entry.providerConversationArchived != providerConversationArchived {
                entry.providerConversationArchived = providerConversationArchived
                changed = true
            }
            if changed {
                indexByID[id] = entry
            }
        }
        guard changed else { return }
        try? persistIndex()
        dirtyIndex = false
        indexTimestampDirty = false
        cancelDebouncedFlushIfIdle()
    }

    /// Returns a complete search snapshot (`entries` + `documentsByID`), lazily loading `search-index.zlib`
    /// and incrementally indexing only missing or stale threads without polluting the LRU record cache.
    func searchSnapshot(includeChildThreads: Bool = false) -> (entries: [ThreadIndexEntry], documentsByID: [UUID: ThreadSearchDocument]) {
        ensureIndexLoaded()
        ensureSearchIndexUpToDate()
        let entries = indexByID.values
            .filter { includeChildThreads || !$0.origin.isChildThread }
            .sorted(by: ThreadSortOrder.standard)
        return (entries, searchDocumentsByID)
    }

    /// Background one-time migration & compaction pass:
    /// 1. Upgrades legacy v2 `index.json` entries to v3 (capturing `attachmentRelativePaths`).
    /// 2. Compresses any settled threads that still reside on disk as uncompressed `<uuid>.json` into `<uuid>.json.zlib`,
    ///    verifying lossless decompression before removing the plaintext file.
    /// 3. Builds or refreshes `search-index.zlib` for all missing/stale entries.
    ///
    /// Subsequent launches short-circuit in < 1 ms when all entries are already v3, settled bodies are compressed,
    /// and `search-index.zlib` exists.
    @discardableResult
    func compactPendingSettledThreads() -> (compressedCount: Int, migratedCount: Int) {
        ensureIndexLoaded()
        let fm = FileManager.default
        let hasSearchIndexFile = fm.fileExists(atPath: searchIndexFileURL.path)

        let pendingIDs: [UUID] = indexByID.values.compactMap { entry in
            if entry.needsSchemaMigration {
                return entry.id
            }
            if entry.isSettled && entry.isBodyCompressed != true {
                return entry.id
            }
            if entry.origin == .review,
               entry.reviewSourceThreadID == nil,
               !entry.isArchived,
               (entry.title.hasPrefix("Review: Session Changes") || entry.title.hasPrefix("审查：会话改动")) {
                return entry.id
            }
            return nil
        }

        if pendingIDs.isEmpty && hasSearchIndexFile {
            return (0, 0)
        }

        loadSearchIndexIfNeeded()

        var compressedCount = 0
        var migratedCount = 0
        var indexChanged = false
        var searchChanged = false

        let targetIDs: [UUID]
        if !hasSearchIndexFile {
            // Also populate search documents for any active entries not yet indexed.
            let missingSearchIDs = indexByID.keys.filter { id in
                guard let entry = indexByID[id] else { return false }
                guard let doc = searchDocumentsByID[id] else { return true }
                return doc.updatedAt < entry.updatedAt
            }
            targetIDs = Array(Set(pendingIDs).union(missingSearchIDs))
        } else {
            targetIDs = pendingIDs
        }

        for id in targetIDs {
            autoreleasepool {
                guard let existingEntry = indexByID[id] else { return }
                let loaded: (record: AgentThreadRecord, isCompressedOnDisk: Bool)?
                if let cached = recordsByID[id] {
                    let isCompressed = fm.fileExists(atPath: compressedThreadFileURL(for: id).path)
                        && !fm.fileExists(atPath: threadFileURL(for: id).path)
                    loaded = (cached, isCompressed)
                } else {
                    loaded = decodeRecordFromDiskWithoutCaching(id: id)
                }
                guard let loaded else { return }

                let record = loaded.record
                var isCompressedOnDisk = loaded.isCompressedOnDisk

                if record.isSettled && !isCompressedOnDisk {
                    if let compressed = try? persistRecordData(record), compressed {
                        isCompressedOnDisk = true
                        compressedCount += 1
                    }
                } else if !record.isSettled && isCompressedOnDisk {
                    if let compressed = try? persistRecordData(record), !compressed {
                        isCompressedOnDisk = false
                    }
                }

                let updatedEntry = ThreadIndexEntry(
                    record: record,
                    intermediateFilesCleaned: Self.resolvedIntermediateFilesCleaned(for: record, previous: existingEntry),
                    isBodyCompressed: isCompressedOnDisk,
                    providerConversationArchived: Self.resolvedProviderConversationArchived(for: record, previous: existingEntry)
                )
                if updatedEntry != existingEntry {
                    indexByID[id] = updatedEntry
                    indexChanged = true
                    migratedCount += 1
                }

                let doc = ThreadSearchDocument.make(from: record)
                if searchDocumentsByID[id] != doc {
                    searchDocumentsByID[id] = doc
                    searchChanged = true
                }
            }
        }

        // Prune deleted thread IDs from search index.
        let validIDs = Set(indexByID.keys)
        let staleSearchIDs = searchDocumentsByID.keys.filter { !validIDs.contains($0) }
        if !staleSearchIDs.isEmpty {
            for id in staleSearchIDs {
                searchDocumentsByID.removeValue(forKey: id)
            }
            searchChanged = true
        }

        if indexChanged {
            try? persistIndex()
            dirtyIndex = false
            indexTimestampDirty = false
        }
        if searchChanged || !hasSearchIndexFile {
            try? persistSearchIndex()
            dirtySearchIndex = false
        }
        return (compressedCount, migratedCount)
    }

    /// Loads a single thread record on demand (from LRU cache, `<id>.json`, or temporarily decompressed in memory from `<id>.json.zlib`).
    func thread(id: UUID) -> AgentThreadRecord? {
        loadRecord(id: id)
    }

    /// Alias for on-demand single-thread loading.
    func load(id: UUID) -> AgentThreadRecord? {
        loadRecord(id: id)
    }

    /// Atomically persists `record` to `<threadId>.json` (active) or `<threadId>.json.zlib` (settled) and updates `index.json`.
    /// Active and settled formats are strictly mutually exclusive so restoring and re-settling never leaves duplicate files.
    /// Refuses to persist unhydrated index stubs (`isBodyHydrated == false`) so empty stub `turns` can never overwrite disk history.
    func save(_ record: AgentThreadRecord) throws {
        guard record.isBodyHydrated else {
            throw ThreadStoreError.cannotPersistUnhydratedStub(record.id)
        }
        ensureIndexLoaded()
        let previousEntry = indexByID[record.id]
        var record = record
        if record.isPinned && record.pinnedAt == nil {
            record.pinnedAt = Self.normalizedLegacyPinnedAt(
                from: previousEntry?.pinnedAt ?? previousEntry?.updatedAt ?? record.updatedAt
            )
        }
        let isCompressed = try persistRecordData(record)

        let cleanedFlag = Self.resolvedIntermediateFilesCleaned(for: record, previous: previousEntry)
        let providerArchivedFlag = Self.resolvedProviderConversationArchived(for: record, previous: previousEntry)
        dirtyRecordIDs.remove(record.id)
        cacheRecord(record)
        indexByID[record.id] = ThreadIndexEntry(
            record: record,
            intermediateFilesCleaned: cleanedFlag,
            isBodyCompressed: isCompressed,
            providerConversationArchived: providerArchivedFlag
        )
        if searchIndexLoaded {
            searchDocumentsByID[record.id] = ThreadSearchDocument.make(from: record)
            try? persistSearchIndex()
            dirtySearchIndex = false
        }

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
        freezeLegacyPinnedAtIfNeeded(&record)
        let result = try body(&record)
        try persistMutatedRecord(record, persistPolicy: persistPolicy)
        return (record, result)
    }

    /// Atomically reads and conditionally mutates a thread record within a single `ThreadStore` actor turn.
    /// When `body` reports `changed == false`, skips persistence completely (no disk writes, no index dirtying).
    func mutateIfChanged<Result: Sendable>(
        id: UUID,
        persistPolicy: PersistencePolicy = .immediate,
        _ body: @Sendable (inout AgentThreadRecord) throws -> (changed: Bool, result: Result)
    ) throws -> (record: AgentThreadRecord, changed: Bool, result: Result)? {
        guard let originalRecord = loadRecord(id: id) else { return nil }
        var record = originalRecord
        freezeLegacyPinnedAtIfNeeded(&record)
        let outcome = try body(&record)
        guard outcome.changed else {
            return (originalRecord, false, outcome.result)
        }
        try persistMutatedRecord(record, persistPolicy: persistPolicy)
        return (record, true, outcome.result)
    }

    private func freezeLegacyPinnedAtIfNeeded(_ record: inout AgentThreadRecord) {
        guard record.isPinned, record.pinnedAt == nil else { return }
        let previousEntry = indexByID[record.id]
        record.pinnedAt = Self.normalizedLegacyPinnedAt(
            from: previousEntry?.pinnedAt ?? previousEntry?.updatedAt ?? record.updatedAt
        )
    }

    private static func normalizedLegacyPinnedAt(from date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    private func persistMutatedRecord(
        _ record: AgentThreadRecord,
        persistPolicy: PersistencePolicy
    ) throws {
        guard record.isBodyHydrated else {
            throw ThreadStoreError.cannotPersistUnhydratedStub(record.id)
        }
        switch persistPolicy {
        case .immediate:
            try save(record)
        case .debounced:
            let previousEntry = indexByID[record.id]
            let cleanedFlag = Self.resolvedIntermediateFilesCleaned(for: record, previous: previousEntry)
            let providerArchivedFlag = Self.resolvedProviderConversationArchived(for: record, previous: previousEntry)
            let compressedFlag = record.isSettled ? (previousEntry?.isBodyCompressed ?? false) : false
            let nextEntry = ThreadIndexEntry(
                record: record,
                intermediateFilesCleaned: cleanedFlag,
                isBodyCompressed: compressedFlag,
                providerConversationArchived: providerArchivedFlag
            )
            cacheRecord(record)
            indexByID[record.id] = nextEntry
            if searchIndexLoaded {
                searchDocumentsByID[record.id] = ThreadSearchDocument.make(from: record)
                dirtySearchIndex = true
            }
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
        let shouldWriteSearchIndex = dirtySearchIndex && searchIndexLoaded
        guard !targetIDs.isEmpty || shouldWriteIndex || shouldWriteSearchIndex else {
            cancelDebouncedFlushIfIdle()
            return
        }

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        var compressionFlagChanged = false
        for recordID in targetIDs {
            guard let record = recordsByID[recordID], record.isBodyHydrated else {
                dirtyRecordIDs.remove(recordID)
                continue
            }
            let isCompressed = try persistRecordData(record)
            if var entry = indexByID[recordID], entry.isBodyCompressed != isCompressed {
                entry.isBodyCompressed = isCompressed
                indexByID[recordID] = entry
                compressionFlagChanged = true
            }
            // Only clear the dirty marker after the atomic write succeeds.
            dirtyRecordIDs.remove(recordID)
        }

        if shouldWriteIndex || compressionFlagChanged {
            try persistIndex()
            dirtyIndex = false
            indexTimestampDirty = false
        }

        if shouldWriteSearchIndex {
            try? persistSearchIndex()
            dirtySearchIndex = false
        }

        if dirtyRecordIDs.isEmpty && !dirtyIndex && !dirtySearchIndex {
            cancelDebouncedFlushIfIdle()
        } else if debouncedFlushTask == nil {
            scheduleDebouncedFlush()
        }
        evictLRUIfNeeded()
    }

    private func cancelDebouncedFlushIfIdle() {
        guard dirtyRecordIDs.isEmpty && !dirtyIndex && !dirtySearchIndex else { return }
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
            if !self.dirtyRecordIDs.isEmpty || self.dirtyIndex || self.dirtySearchIndex {
                self.scheduleDebouncedFlush()
            }
        }
    }

    /// Removes `<threadId>.json` / `<threadId>.json.zlib`, updates `index.json` and the search index.
    func delete(id: UUID) throws {
        ensureIndexLoaded()
        let fm = FileManager.default
        let plainURL = threadFileURL(for: id)
        if fm.fileExists(atPath: plainURL.path) {
            try fm.removeItem(at: plainURL)
        }
        let compressedURL = compressedThreadFileURL(for: id)
        if fm.fileExists(atPath: compressedURL.path) {
            try fm.removeItem(at: compressedURL)
        }
        dirtyRecordIDs.remove(id)
        recordsByID.removeValue(forKey: id)
        lruOrder.removeAll { $0 == id }
        indexByID.removeValue(forKey: id)
        if searchIndexLoaded, searchDocumentsByID.removeValue(forKey: id) != nil {
            try? persistSearchIndex()
            dirtySearchIndex = false
        }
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
        let wasArchived = record.isArchived
        record.isArchived = archived
        // Unarchiving a thread opted into daily reset refreshes today's baseline so returning to inspect
        // older turns does not immediately wipe them within the next 30-second scheduler tick.
        if wasArchived && !archived && record.dailyResetKeepFirstTurnEnabled {
            record.lastDailyResetDateKey = ThreadDailyResetPolicy.localDateKey(for: Date())
        }
        record.updatedAt = Date()
        try save(record)
        return record
    }

    @discardableResult
    func setStowed(id: UUID, stowed: Bool) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        var changed = false
        if record.isStowed != stowed {
            record.isStowed = stowed
            changed = true
        }
        // Stowing and pinning are mutually exclusive so a stowed thread does not stay pinned in the collapsed group.
        if stowed && (record.isPinned || record.pinnedAt != nil) {
            record.isPinned = false
            record.pinnedAt = nil
            changed = true
        }
        guard changed else { return record }
        try save(record)
        return record
    }

    @discardableResult
    func setMuted(id: UUID, muted: Bool) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        var changed = false
        if record.isMuted != muted {
            record.isMuted = muted
            changed = true
        }
        // Enabling mute clears any stale non-failure unread dot immediately while keeping error unread intact.
        let isFailed = (record.latestTurnStatus ?? record.turns.last?.status)?.isFailed == true
        if muted, record.hasUnread, !isFailed {
            record.hasUnread = false
            changed = true
        }
        if changed {
            try save(record)
        }
        return record
    }

    @discardableResult
    func setDailyResetKeepFirstTurn(
        id: UUID,
        enabled: Bool,
        baselineDateKey: String?
    ) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        var changed = false
        if record.dailyResetKeepFirstTurnEnabled != enabled {
            record.dailyResetKeepFirstTurnEnabled = enabled
            changed = true
        }
        if enabled {
            let targetKey = record.lastDailyResetDateKey ?? baselineDateKey
            if record.lastDailyResetDateKey != targetKey {
                record.lastDailyResetDateKey = targetKey
                changed = true
            }
        } else if record.lastDailyResetDateKey != nil {
            record.lastDailyResetDateKey = nil
            changed = true
        }
        if changed {
            try save(record)
        }
        return record
    }

    @discardableResult
    func recordDailyResetDateKey(id: UUID, dateKey: String) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        guard record.lastDailyResetDateKey != dateKey else { return record }
        record.lastDailyResetDateKey = dateKey
        try save(record)
        return record
    }

    @discardableResult
    func pin(id: UUID, pinned: Bool) throws -> AgentThreadRecord? {
        guard var record = loadRecord(id: id) else { return nil }
        if pinned {
            if record.isPinned {
                var changed = false
                if record.pinnedAt == nil {
                    freezeLegacyPinnedAtIfNeeded(&record)
                    changed = true
                }
                if record.isStowed {
                    record.isStowed = false
                    changed = true
                }
                if changed {
                    try save(record)
                }
                return record
            }
            let nowSec = floor(Date().timeIntervalSince1970)
            let maxExistingPinnedSec = indexByID.values
                .filter { $0.isPinned && $0.id != id }
                .map { floor(($0.pinnedAt ?? $0.updatedAt).timeIntervalSince1970) }
                .max()
            // ISO-8601 JSON encoding persists whole-second timestamps, so step by 1s
            // to guarantee strict, lossless pin ordering across rapid pins and reloads.
            let assignedSec = maxExistingPinnedSec.map { max(nowSec, $0 + 1.0) } ?? nowSec
            record.isPinned = true
            record.pinnedAt = Date(timeIntervalSince1970: assignedSec)
            // Pinning automatically unstows the thread so it returns to the main active list.
            record.isStowed = false
        } else {
            guard record.isPinned || record.pinnedAt != nil else {
                return record
            }
            record.isPinned = false
            record.pinnedAt = nil
        }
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
        dirtySearchIndex = false
        indexTimestampDirty = false
        indexLoaded = false
        searchIndexLoaded = false
        recordsByID.removeAll()
        lruOrder.removeAll()
        indexByID.removeAll()
        searchDocumentsByID.removeAll()
        ensureIndexLoaded()
    }

    // MARK: - Private Helpers

    /// Loads `index.json` only. Fast-loads both v2 and v3 envelopes without blocking launch;
    /// v2 → v3 migration and settled compaction run asynchronously in `compactPendingSettledThreads()`.
    /// Only rebuilds synchronously if `index.json` is missing, unreadable, or pre-v2.
    private func ensureIndexLoaded() {
        guard !indexLoaded else { return }
        indexLoaded = true

        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) else {
            return
        }

        var priorCleanedByID: [UUID: Bool] = [:]
        var priorProviderArchivedByID: [UUID: Bool] = [:]
        var hadLegacyIndexFile = false
        if let indexData = try? Data(contentsOf: indexFileURL),
           let envelope = try? decoder.decode(IndexEnvelope.self, from: indexData) {
            let isFastLoadCompatible = envelope.version >= 2
                && !envelope.entries.contains(where: { ($0.schemaVersion ?? 1) < 2 })
            if isFastLoadCompatible {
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
                if let archived = entry.providerConversationArchived {
                    priorProviderArchivedByID[entry.id] = archived
                }
            }
        }

        // Legacy directory without `index.json`, unreadable index, or pre-v2 index schema:
        // scan `<uuid>.json` and `<uuid>.json.zlib` once with `autoreleasepool` (never populating LRU cache).
        guard let contents = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var candidateIDs = Set<UUID>()
        for fileURL in contents {
            if let uuid = Self.threadUUID(from: fileURL) {
                candidateIDs.insert(uuid)
            }
        }

        var rebuiltAny = false
        for uuid in candidateIDs {
            autoreleasepool {
                guard let loaded = decodeRecordFromDiskWithoutCaching(id: uuid) else { return }
                let record = loaded.record
                let preservedCleaned: Bool = {
                    guard record.isSettled,
                          priorCleanedByID[uuid] == true,
                          !record.turns.contains(where: { $0.checkpointID != nil }) else {
                        return false
                    }
                    return true
                }()
                let preservedArchived = record.isSettled && (priorProviderArchivedByID[uuid] == true)
                indexByID[uuid] = ThreadIndexEntry(
                    record: record,
                    intermediateFilesCleaned: preservedCleaned,
                    isBodyCompressed: loaded.isCompressedOnDisk,
                    providerConversationArchived: preservedArchived
                )
                rebuiltAny = true
            }
        }

        if rebuiltAny || hadLegacyIndexFile {
            try? persistIndex()
        }
    }

    /// Writes `record` in its mutually exclusive on-disk format:
    /// settled → `<uuid>.json.zlib` (verified lossless, then removes `<uuid>.json`);
    /// active  → `<uuid>.json` (then removes `<uuid>.json.zlib`).
    /// Returns `true` when persisted in compressed form.
    private func persistRecordData(_ record: AgentThreadRecord) throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let plainURL = threadFileURL(for: record.id)
        let compressedURL = compressedThreadFileURL(for: record.id)
        let rawData = try encoder.encode(record)

        if record.isSettled {
            let compressed = try ThreadCompression.compress(rawData)
            let verified = try ThreadCompression.decompress(compressed)
            guard verified.count == rawData.count else {
                throw ThreadStoreError.compressedPayloadVerificationFailed(record.id)
            }
            try compressed.write(to: compressedURL, options: .atomic)
            if fm.fileExists(atPath: plainURL.path) {
                try? fm.removeItem(at: plainURL)
            }
            return true
        } else {
            try rawData.write(to: plainURL, options: .atomic)
            if fm.fileExists(atPath: compressedURL.path) {
                try? fm.removeItem(at: compressedURL)
            }
            return false
        }
    }

    /// Decodes a thread record from disk (supporting both plaintext `.json` and compressed `.json.zlib`)
    /// without mutating LRU cache or rewriting compressed settled files back to plaintext.
    /// If both files unexpectedly coexist (e.g. crash mid-transition), picks the newer valid file and prunes the stale duplicate.
    private func decodeRecordFromDiskWithoutCaching(id: UUID) -> (record: AgentThreadRecord, isCompressedOnDisk: Bool)? {
        let fm = FileManager.default
        let plainURL = threadFileURL(for: id)
        let compressedURL = compressedThreadFileURL(for: id)
        let hasPlain = fm.fileExists(atPath: plainURL.path)
        let hasCompressed = fm.fileExists(atPath: compressedURL.path)

        func decodePlain() -> AgentThreadRecord? {
            guard let data = try? Data(contentsOf: plainURL),
                  let record = try? decoder.decode(AgentThreadRecord.self, from: data) else {
                return nil
            }
            return record
        }

        func decodeCompressed() -> AgentThreadRecord? {
            guard let compressedData = try? Data(contentsOf: compressedURL),
                  let rawData = try? ThreadCompression.decompress(compressedData),
                  let record = try? decoder.decode(AgentThreadRecord.self, from: rawData) else {
                return nil
            }
            return record
        }

        if hasPlain && hasCompressed {
            let plainDate = (try? plainURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let compressedDate = (try? compressedURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if compressedDate >= plainDate {
                if let record = decodeCompressed() {
                    fullRecordDecodeCount += 1
                    try? fm.removeItem(at: plainURL)
                    return (record, true)
                }
                if let record = decodePlain() {
                    fullRecordDecodeCount += 1
                    try? fm.removeItem(at: compressedURL)
                    return (record, false)
                }
            } else {
                if let record = decodePlain() {
                    fullRecordDecodeCount += 1
                    try? fm.removeItem(at: compressedURL)
                    return (record, false)
                }
                if let record = decodeCompressed() {
                    fullRecordDecodeCount += 1
                    try? fm.removeItem(at: plainURL)
                    return (record, true)
                }
            }
            return nil
        }

        if hasCompressed {
            guard let record = decodeCompressed() else { return nil }
            fullRecordDecodeCount += 1
            return (record, true)
        }

        if hasPlain {
            guard let record = decodePlain() else { return nil }
            fullRecordDecodeCount += 1
            return (record, false)
        }

        return nil
    }

    private func loadRecord(id: UUID) -> AgentThreadRecord? {
        ensureIndexLoaded()
        if let cached = recordsByID[id] {
            touchLRU(id)
            return cached
        }
        guard let loaded = decodeRecordFromDiskWithoutCaching(id: id) else {
            if indexByID.removeValue(forKey: id) != nil {
                dirtyIndex = true
                scheduleDebouncedFlush()
            }
            return nil
        }
        let record = loaded.record
        cacheRecord(record)
        let existingEntry = indexByID[id]
        let cleanedFlag = Self.resolvedIntermediateFilesCleaned(for: record, previous: existingEntry)
        let providerArchivedFlag = Self.resolvedProviderConversationArchived(for: record, previous: existingEntry)
        let expectedEntry = ThreadIndexEntry(
            record: record,
            intermediateFilesCleaned: cleanedFlag,
            isBodyCompressed: loaded.isCompressedOnDisk,
            providerConversationArchived: providerArchivedFlag
        )
        if let existingEntry {
            if existingEntry != expectedEntry {
                indexByID[id] = expectedEntry
                dirtyIndex = true
                scheduleDebouncedFlush()
            }
        } else {
            indexByID[id] = expectedEntry
            dirtyIndex = true
            scheduleDebouncedFlush()
        }
        evictLRUIfNeeded()
        return record
    }

    private func loadSearchIndexIfNeeded() {
        guard !searchIndexLoaded else { return }
        searchIndexLoaded = true
        guard let compressed = try? Data(contentsOf: searchIndexFileURL),
              let raw = try? ThreadCompression.decompress(compressed),
              let envelope = try? decoder.decode(ThreadSearchIndexEnvelope.self, from: raw),
              envelope.version == ThreadSearchIndexEnvelope.currentVersion else {
            return
        }
        searchDocumentsByID.reserveCapacity(envelope.documents.count)
        for doc in envelope.documents {
            searchDocumentsByID[doc.id] = doc
        }
    }

    private func ensureSearchIndexUpToDate() {
        loadSearchIndexIfNeeded()
        var changed = false

        // Remove entries for deleted threads.
        let validIDs = Set(indexByID.keys)
        for existingID in Array(searchDocumentsByID.keys) where !validIDs.contains(existingID) {
            searchDocumentsByID.removeValue(forKey: existingID)
            changed = true
        }

        // Index any missing or stale threads without mutating LRU cache or disk compression state.
        for (id, entry) in indexByID {
            if let existing = searchDocumentsByID[id],
               existing.updatedAt >= entry.updatedAt,
               existing.title == entry.title {
                continue
            }
            autoreleasepool {
                if let cached = recordsByID[id] {
                    searchDocumentsByID[id] = ThreadSearchDocument.make(from: cached)
                    changed = true
                } else if let loaded = decodeRecordFromDiskWithoutCaching(id: id) {
                    searchDocumentsByID[id] = ThreadSearchDocument.make(from: loaded.record)
                    changed = true
                }
            }
        }

        if changed || !FileManager.default.fileExists(atPath: searchIndexFileURL.path) {
            try? persistSearchIndex()
            dirtySearchIndex = false
        }
    }

    private func persistSearchIndex() throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let sortedDocs = searchDocumentsByID.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let raw = try encoder.encode(ThreadSearchIndexEnvelope(documents: sortedDocs))
        let compressed = try ThreadCompression.compress(raw)
        try compressed.write(to: searchIndexFileURL, options: .atomic)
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

    private static func resolvedProviderConversationArchived(
        for record: AgentThreadRecord,
        previous: ThreadIndexEntry?
    ) -> Bool {
        guard record.isSettled else { return false }
        guard let previous,
              previous.isSettled,
              previous.providerConversationArchived == true,
              record.turns.count <= previous.turnCount else {
            return false
        }
        return true
    }

    private static func threadUUID(from fileURL: URL) -> UUID? {
        let name = fileURL.lastPathComponent
        if name == "index.json" || name == searchIndexFileName {
            return nil
        }
        if name.hasSuffix(compressedThreadSuffix) {
            let stem = String(name.dropLast(compressedThreadSuffix.count))
            return UUID(uuidString: stem)
        }
        if fileURL.pathExtension == "json" {
            return UUID(uuidString: fileURL.deletingPathExtension().lastPathComponent)
        }
        return nil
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
        let sortedEntries = indexByID.values.sorted(by: ThreadSortOrder.standard)
        let data = try encoder.encode(IndexEnvelope(entries: sortedEntries))
        try data.write(to: indexFileURL, options: .atomic)
    }

    private var indexFileURL: URL {
        directoryURL.appendingPathComponent("index.json", isDirectory: false)
    }

    private var searchIndexFileURL: URL {
        directoryURL.appendingPathComponent(Self.searchIndexFileName, isDirectory: false)
    }

    private func threadFileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    private func compressedThreadFileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString)\(Self.compressedThreadSuffix)", isDirectory: false)
    }

    private static func normalizePath(_ path: String) -> String {
        CanonicalPathCache.resolve(path)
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
