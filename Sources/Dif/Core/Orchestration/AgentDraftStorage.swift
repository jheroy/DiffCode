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
final class AgentDraftStorage: @unchecked Sendable {
    static let shared = AgentDraftStorage(fileURL: defaultFileURL)

    static var defaultFileURL: URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("agent-drafts.json", isDirectory: false)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("agent-drafts.json", isDirectory: false)
    }

    private let fileURL: URL
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "com.nanshanbei.DiffCode.agentDraftStorage", qos: .utility)
    private var pendingWorkItem: DispatchWorkItem?
    private var lastSavedState: PersistedAgentDraftState?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Loads the persisted draft state from disk, returning an empty snapshot if missing or unreadable.
    func load() -> PersistedAgentDraftState {
        lock.lock()
        defer { lock.unlock() }
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return PersistedAgentDraftState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var state = try? decoder.decode(PersistedAgentDraftState.self, from: data) else {
            return PersistedAgentDraftState()
        }
        state.draftThreads = state.draftThreads.filter(\.hasUserContent)
        state.unsentComposersByThreadID = state.unsentComposersByThreadID.filter { $0.value.hasUserContent }
        lastSavedState = state
        return state
    }

    /// Debounces disk persistence while typing in the composer.
    func scheduleSave(_ state: PersistedAgentDraftState, delaySeconds: TimeInterval = 0.25) {
        let normalized = Self.normalized(state)
        lock.lock()
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.writeIfNeeded(normalized)
        }
        pendingWorkItem = item
        lock.unlock()
        writeQueue.asyncAfter(deadline: .now() + delaySeconds, execute: item)
    }

    /// Immediately cancels any pending debounced write and persists `state` synchronously (used on send/discard/quit).
    func saveImmediately(_ state: PersistedAgentDraftState) {
        let normalized = Self.normalized(state)
        lock.lock()
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        lock.unlock()
        writeIfNeeded(normalized)
    }

    private func writeIfNeeded(_ state: PersistedAgentDraftState) {
        lock.lock()
        defer { lock.unlock() }
        if lastSavedState == state, FileManager.default.fileExists(atPath: fileURL.path) {
            return
        }
        if state.isEmpty {
            lastSavedState = state
            try? FileManager.default.removeItem(atPath: fileURL.path)
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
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
