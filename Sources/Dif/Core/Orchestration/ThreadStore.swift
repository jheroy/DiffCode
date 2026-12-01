import Foundation

/// Lightweight metadata entry persisted in `index.json` for fast thread list hydration and filtering.
struct ThreadIndexEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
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

    init(record: AgentThreadRecord) {
        self.id = record.id
        self.title = record.title
        self.origin = record.origin
        self.projectID = record.projectID
        self.repoRootPath = record.repoRootPath
        self.worktreePath = record.worktreePath
        self.isPinned = record.isPinned
        self.isArchived = record.isArchived
        self.hasUnread = record.hasUnread
        self.isRunning = record.isRunning
        self.latestTurnStatus = record.latestTurnStatus
        self.turnCount = record.turns.count
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
        self.scheduledTaskID = record.scheduledTaskID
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
actor ThreadStore {
    static let shared = ThreadStore()

    private struct IndexEnvelope: Codable {
        var version: Int = 1
        var entries: [ThreadIndexEntry]
    }

    /// Root storage directory (`~/Library/Application Support/DiffCode/threads`, or an isolated temp directory under XCTest).
    static var defaultRootURL: URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("threads", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("threads", isDirectory: true)
    }

    enum PersistencePolicy: Sendable {
        case immediate
        case debounced
    }

    let directoryURL: URL
    private var loaded = false
    private var recordsByID: [UUID: AgentThreadRecord] = [:]
    private var indexByID: [UUID: ThreadIndexEntry] = [:]
    private var dirtyRecordIDs: Set<UUID> = []
    private var dirtyIndex = false
    private var debouncedFlushTask: Task<Void, Never>?

    init(directoryURL: URL = ThreadStore.defaultRootURL) {
        self.directoryURL = directoryURL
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
    func listThreads(
        includeArchived: Bool = false,
        projectID: UUID? = nil,
        worktreePath: String? = nil,
        pinnedOnly: Bool = false
    ) -> [AgentThreadRecord] {
        ensureLoaded()
        let normalizedWorktree = worktreePath.map(Self.normalizePath)
        return recordsByID.values
            .filter { record in
                if !includeArchived && record.isArchived { return false }
                if pinnedOnly && !record.isPinned { return false }
                if let projectID, record.projectID != projectID { return false }
                if let normalizedWorktree {
                    guard let recordPath = record.worktreePath.map(Self.normalizePath),
                          recordPath == normalizedWorktree else {
                        return false
                    }
                }
                return true
            }
            .sorted(by: Self.sortOrder)
    }

    func listActive(projectID: UUID? = nil, worktreePath: String? = nil) -> [AgentThreadRecord] {
        listThreads(includeArchived: false, projectID: projectID, worktreePath: worktreePath)
    }

    func listArchived(projectID: UUID? = nil, worktreePath: String? = nil) -> [AgentThreadRecord] {
        ensureLoaded()
        let normalizedWorktree = worktreePath.map(Self.normalizePath)
        return recordsByID.values
            .filter { record in
                guard record.isArchived else { return false }
                if let projectID, record.projectID != projectID { return false }
                if let normalizedWorktree {
                    guard let recordPath = record.worktreePath.map(Self.normalizePath),
                          recordPath == normalizedWorktree else {
                        return false
                    }
                }
                return true
            }
            .sorted(by: Self.sortOrder)
    }

    func listPinned(projectID: UUID? = nil, worktreePath: String? = nil) -> [AgentThreadRecord] {
        listThreads(includeArchived: false, projectID: projectID, worktreePath: worktreePath, pinnedOnly: true)
    }

    /// Returns lightweight index entries matching optional filters.
    func indexEntries(
        includeArchived: Bool = true,
        projectID: UUID? = nil,
        worktreePath: String? = nil
    ) -> [ThreadIndexEntry] {
        ensureLoaded()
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
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    func thread(id: UUID) -> AgentThreadRecord? {
        ensureLoaded()
        return recordsByID[id]
    }

    /// Atomically persists `record` to `<threadId>.json` and updates `index.json`.
    func save(_ record: AgentThreadRecord) throws {
        ensureLoaded()
        dirtyRecordIDs.remove(record.id)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(record)
        try data.write(to: threadFileURL(for: record.id), options: .atomic)
        recordsByID[record.id] = record
        indexByID[record.id] = ThreadIndexEntry(record: record)
        dirtyIndex = false
        try persistIndex()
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
        ensureLoaded()
        guard var record = recordsByID[id] else { return nil }
        let result = try body(&record)
        switch persistPolicy {
        case .immediate:
            try save(record)
        case .debounced:
            recordsByID[record.id] = record
            indexByID[record.id] = ThreadIndexEntry(record: record)
            dirtyRecordIDs.insert(record.id)
            dirtyIndex = true
            scheduleDebouncedFlush()
        }
        return (record, result)
    }

    /// Flushes any debounced delta writes to disk immediately.
    func flush(id: UUID? = nil) throws {
        debouncedFlushTask?.cancel()
        debouncedFlushTask = nil
        let targetIDs: [UUID]
        if let id {
            targetIDs = dirtyRecordIDs.remove(id) != nil ? [id] : []
        } else {
            targetIDs = Array(dirtyRecordIDs)
            dirtyRecordIDs.removeAll()
        }
        guard !targetIDs.isEmpty || (id == nil && dirtyIndex) else { return }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = Self.makeEncoder()
        for recordID in targetIDs {
            guard let record = recordsByID[recordID] else { continue }
            let data = try encoder.encode(record)
            try data.write(to: threadFileURL(for: recordID), options: .atomic)
        }
        if dirtyIndex {
            dirtyIndex = false
            try persistIndex()
        }
    }

    private func scheduleDebouncedFlush() {
        guard debouncedFlushTask == nil else { return }
        debouncedFlushTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            try? self.flush()
        }
    }

    /// Removes `<threadId>.json` and updates `index.json`.
    func delete(id: UUID) throws {
        ensureLoaded()
        dirtyRecordIDs.remove(id)
        let fileURL = threadFileURL(for: id)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        recordsByID.removeValue(forKey: id)
        indexByID.removeValue(forKey: id)
        dirtyIndex = false
        try persistIndex()
    }

    /// Clears `hasUnread` on the persisted thread if present.
    @discardableResult
    func markRead(id: UUID) throws -> AgentThreadRecord? {
        ensureLoaded()
        guard var record = recordsByID[id] else { return nil }
        if record.hasUnread {
            record.hasUnread = false
            try save(record)
        }
        return record
    }

    /// Clears unread/running flags, finalizes any orphaned active turn/subagent as `.cancelled`, and marks the thread settled.
    @discardableResult
    func settle(id: UUID) throws -> AgentThreadRecord? {
        ensureLoaded()
        guard var record = recordsByID[id] else { return nil }
        let now = Date()
        var mutated = false
        if record.hasUnread {
            record.hasUnread = false
            mutated = true
        }
        if record.isRunning {
            record.isRunning = false
            mutated = true
        }
        for idx in record.turns.indices where record.turns[idx].status.isActive {
            record.turns[idx].status = .cancelled
            record.turns[idx].finishedAt = record.turns[idx].finishedAt ?? now
            mutated = true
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
        if let boardState = record.swarmBoardState, boardState.needsFinalization {
            record.swarmBoardState = boardState.finalizedForEndedSession()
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
            try save(record)
        }
        return record
    }

    @discardableResult
    func archive(id: UUID, archived: Bool) throws -> AgentThreadRecord? {
        ensureLoaded()
        guard var record = recordsByID[id] else { return nil }
        record.isArchived = archived
        record.updatedAt = Date()
        try save(record)
        return record
    }

    @discardableResult
    func pin(id: UUID, pinned: Bool) throws -> AgentThreadRecord? {
        ensureLoaded()
        guard var record = recordsByID[id] else { return nil }
        record.isPinned = pinned
        record.updatedAt = Date()
        try save(record)
        return record
    }

    /// Imports or returns an already-migrated thread converted from a legacy `AgentConversation` snapshot.
    @discardableResult
    func importLegacyConversation(_ snapshot: LegacyAgentConversationSnapshot) throws -> AgentThreadRecord {
        ensureLoaded()
        if let existing = recordsByID[snapshot.id] {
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

    /// Re-reads all persisted thread JSON files from disk, refreshing the in-memory cache and `index.json`.
    func reloadFromDisk() {
        loaded = false
        recordsByID.removeAll()
        indexByID.removeAll()
        ensureLoaded()
    }

    // MARK: - Private Helpers

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true

        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path),
              let contents = try? fm.contentsOfDirectory(
                  at: directoryURL,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return
        }

        let decoder = Self.makeDecoder()
        var indexNeedsRebuild = false

        if let indexData = try? Data(contentsOf: indexFileURL),
           let envelope = try? decoder.decode(IndexEnvelope.self, from: indexData) {
            for entry in envelope.entries {
                indexByID[entry.id] = entry
            }
        } else {
            indexNeedsRebuild = true
        }

        for fileURL in contents where fileURL.pathExtension == "json" && fileURL.lastPathComponent != "index.json" {
            guard let uuid = UUID(uuidString: fileURL.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: fileURL),
                  let record = try? decoder.decode(AgentThreadRecord.self, from: data) else {
                continue
            }
            recordsByID[uuid] = record
            let expectedEntry = ThreadIndexEntry(record: record)
            if indexByID[uuid] != expectedEntry {
                indexByID[uuid] = expectedEntry
                indexNeedsRebuild = true
            }
        }

        // Prune index entries whose thread file no longer exists on disk.
        let validIDs = Set(recordsByID.keys)
        for id in Array(indexByID.keys) where !validIDs.contains(id) {
            indexByID.removeValue(forKey: id)
            indexNeedsRebuild = true
        }

        if indexNeedsRebuild {
            try? persistIndex()
        }
    }

    private func persistIndex() throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let sortedEntries = indexByID.values.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let data = try Self.makeEncoder().encode(IndexEnvelope(entries: sortedEntries))
        try data.write(to: indexFileURL, options: .atomic)
    }

    private var indexFileURL: URL {
        directoryURL.appendingPathComponent("index.json", isDirectory: false)
    }

    private func threadFileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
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
