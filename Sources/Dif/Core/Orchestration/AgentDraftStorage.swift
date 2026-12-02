import Foundation

/// Serializable snapshot of an existing thread's unsent composer text and attachments.
struct PersistedUnsentComposer: Codable, Equatable, Sendable {
    var text: String
    var attachments: [ChatAttachment]

    var hasUserContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }
}

/// Persisted workspace draft state across app restarts (`draftThreads`, per-thread unsent inputs, and active selection).
struct PersistedAgentDraftState: Codable, Equatable, Sendable {
    var version: Int = 1
    var draftThreads: [AgentDraftThread] = []
    var unsentComposersByThreadID: [String: PersistedUnsentComposer] = [:]
    var activeDraftID: UUID? = nil
    var selectedThreadID: UUID? = nil

    var isEmpty: Bool {
        draftThreads.isEmpty && unsentComposersByThreadID.isEmpty && activeDraftID == nil && selectedThreadID == nil
    }
}

/// Persists unsent Agent drafts and per-thread composer inputs in Application Support as atomic JSON.
///
/// Uses a monotonic write sequence number and a shared serial write queue so:
/// 1. Delayed debounced writes can never resurrect or overwrite newer immediate writes (e.g. cleared/sent drafts).
/// 2. Immediate saves never block `@MainActor` on synchronous disk I/O or lock contention.
/// 3. Fresh instances reading the same file immediately after `saveImmediately` see the latest flushed state.
final class AgentDraftStorage: @unchecked Sendable {
    static let shared = AgentDraftStorage(fileURL: defaultFileURL)

    static var defaultFileURL: URL {
        DiffCodeStoragePaths.item("agent-drafts.json", isDirectory: false)
    }

    private static let sharedWriteQueue = DispatchQueue(
        label: "com.nanshanbei.DiffCode.agentDraftStorage",
        qos: .utility
    )

    private let fileURL: URL
    private let lock = NSLock()
    private var pendingWorkItem: DispatchWorkItem?
    private var writeSequence: UInt64 = 0
    // Accessed strictly on `Self.sharedWriteQueue`.
    private var lastSavedState: PersistedAgentDraftState?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Waits for all queued background draft writes to finish (used during termination or direct disk assertions).
    static func flushAllPendingWrites() {
        sharedWriteQueue.sync {}
    }

    /// Waits for all queued writes for this storage to finish.
    func flush() {
        Self.sharedWriteQueue.sync {}
    }

    /// Loads the persisted draft state from disk after draining any queued immediate writes,
    /// returning an empty snapshot if missing or unreadable.
    func load() -> PersistedAgentDraftState {
        lock.lock()
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        lock.unlock()

        return Self.sharedWriteQueue.sync {
            lock.lock()
            writeSequence &+= 1
            lock.unlock()

            guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
                lastSavedState = PersistedAgentDraftState()
                return PersistedAgentDraftState()
            }
            guard var state = try? SharedJSONCodecs.iso8601Decoder.decode(PersistedAgentDraftState.self, from: data) else {
                lastSavedState = PersistedAgentDraftState()
                return PersistedAgentDraftState()
            }
            state.draftThreads = state.draftThreads.filter(\.hasUserContent)
            state.unsentComposersByThreadID = state.unsentComposersByThreadID.filter { $0.value.hasUserContent }
            lastSavedState = state
            return state
        }
    }

    /// Debounces disk persistence while typing in the composer.
    func scheduleSave(_ state: PersistedAgentDraftState, delaySeconds: TimeInterval = 0.25) {
        let normalized = Self.normalized(state)
        let sequence: UInt64
        lock.lock()
        writeSequence &+= 1
        sequence = writeSequence
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.writeOnSerialQueueIfCurrent(normalized, sequence: sequence)
        }
        pendingWorkItem = item
        lock.unlock()
        Self.sharedWriteQueue.asyncAfter(deadline: .now() + max(0, delaySeconds), execute: item)
    }

    /// Immediately cancels any pending debounced write and enqueues `state` on the serial write queue
    /// with a newer monotonic sequence number without blocking the caller's thread.
    func saveImmediately(_ state: PersistedAgentDraftState) {
        let normalized = Self.normalized(state)
        let sequence: UInt64
        lock.lock()
        writeSequence &+= 1
        sequence = writeSequence
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        lock.unlock()
        Self.sharedWriteQueue.async { [weak self] in
            self?.writeOnSerialQueueIfCurrent(normalized, sequence: sequence)
        }
    }

    private func writeOnSerialQueueIfCurrent(_ state: PersistedAgentDraftState, sequence: UInt64) {
        let isLatest: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return sequence == writeSequence
        }()
        guard isLatest else { return }

        if state.isEmpty {
            let exists = FileManager.default.fileExists(atPath: fileURL.path)
            if lastSavedState == state && !exists {
                return
            }
            if exists {
                try? FileManager.default.removeItem(atPath: fileURL.path)
            }
            lastSavedState = state
            return
        }

        if lastSavedState == state, FileManager.default.fileExists(atPath: fileURL.path) {
            return
        }

        guard let data = try? SharedJSONCodecs.iso8601SortedEncoder.encode(state) else { return }

        // Re-check right before touching disk in case a newer write superseded us during encoding.
        let stillLatest: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return sequence == writeSequence
        }()
        guard stillLatest else { return }

        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if (try? data.write(to: fileURL, options: .atomic)) != nil {
            lastSavedState = state
        }
    }

    private static func normalized(_ state: PersistedAgentDraftState) -> PersistedAgentDraftState {
        var copy = state
        copy.draftThreads = state.draftThreads.filter(\.hasUserContent)
        copy.unsentComposersByThreadID = state.unsentComposersByThreadID.filter { $0.value.hasUserContent }
        if let activeDraftID = copy.activeDraftID,
           !copy.draftThreads.contains(where: { $0.id == activeDraftID }) {
            copy.activeDraftID = nil
        }
        return copy
    }
}
