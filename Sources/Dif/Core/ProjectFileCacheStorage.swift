import Foundation

/// Serializable caret location (`0`-based row and UTF-16 column).
struct PersistedTextPosition: Equatable, Codable, Sendable {
    var row: Int
    var column: Int
}

/// Serializable scroll origin inside `CodeScrollContainer`.
struct PersistedScrollOrigin: Equatable, Codable, Sendable {
    var x: Double
    var y: Double
}

/// Serializable scroll viewport state for rendered Markdown previews.
struct PersistedMarkdownPreviewScroll: Equatable, Codable, Sendable {
    var offsetY: Double
    var anchorRowIndex: Int?
    var anchorRowDeltaY: Double
}

/// Serializable per-file CodeCanvas viewport snapshot.
struct PersistedFileViewportState: Equatable, Codable, Sendable {
    var scrollOrigin: PersistedScrollOrigin?
    var caret: PersistedTextPosition?
    var focusedHunk: Int?
    var expandedFoldSegments: [Int]

    init(
        scrollOrigin: PersistedScrollOrigin? = nil,
        caret: PersistedTextPosition? = nil,
        focusedHunk: Int? = nil,
        expandedFoldSegments: [Int] = []
    ) {
        self.scrollOrigin = scrollOrigin
        self.caret = caret
        self.focusedHunk = focusedHunk
        self.expandedFoldSegments = expandedFoldSegments
    }
}

/// One MRU/LRU cache entry for an opened file or diff inside a project.
struct PersistedFileViewportEntry: Equatable, Codable, Sendable {
    var key: String
    var relativePath: String?
    var viewport: PersistedFileViewportState?
    var markdownKey: String?
    var markdownScroll: PersistedMarkdownPreviewScroll?

    init(
        key: String,
        relativePath: String? = nil,
        viewport: PersistedFileViewportState? = nil,
        markdownKey: String? = nil,
        markdownScroll: PersistedMarkdownPreviewScroll? = nil
    ) {
        self.key = key
        self.relativePath = relativePath
        self.viewport = viewport
        self.markdownKey = markdownKey
        self.markdownScroll = markdownScroll
    }

    var hasContent: Bool {
        viewport != nil || markdownScroll != nil
    }
}

/// Serializable snapshot of a project's currently open file/tab selection.
struct PersistedProjectActiveFile: Equatable, Codable, Sendable {
    var tab: String?
    var browsedPath: String?
    var selectedChangeID: String?
    var treeSelectedID: String?
    var isMarkdownRendered: Bool?
    var agentPaneVisible: Bool?

    init(
        tab: String? = nil,
        browsedPath: String? = nil,
        selectedChangeID: String? = nil,
        treeSelectedID: String? = nil,
        isMarkdownRendered: Bool? = nil,
        agentPaneVisible: Bool? = nil
    ) {
        self.tab = tab
        self.browsedPath = browsedPath
        self.selectedChangeID = selectedChangeID
        self.treeSelectedID = treeSelectedID
        self.isMarkdownRendered = isMarkdownRendered
        self.agentPaneVisible = agentPaneVisible
    }

    var hasContent: Bool {
        if let browsedPath, !browsedPath.isEmpty { return true }
        if let selectedChangeID, !selectedChangeID.isEmpty { return true }
        if let treeSelectedID, !treeSelectedID.isEmpty { return true }
        if let tab, !tab.isEmpty, tab != "changes" { return true }
        if isMarkdownRendered != nil { return true }
        if agentPaneVisible != nil { return true }
        return false
    }
}

/// Serializable per-project cache holding active file selection, MRU recent files, and LRU viewport positions.
struct PersistedProjectFileCache: Equatable, Codable, Sendable {
    var activeFile: PersistedProjectActiveFile?
    var recentPaths: [String]
    var viewports: [PersistedFileViewportEntry]

    init(
        activeFile: PersistedProjectActiveFile? = nil,
        recentPaths: [String] = [],
        viewports: [PersistedFileViewportEntry] = []
    ) {
        self.activeFile = activeFile
        self.recentPaths = recentPaths
        self.viewports = viewports
    }

    var isEmpty: Bool {
        (activeFile?.hasContent != true) && recentPaths.isEmpty && viewports.isEmpty
    }
}

/// Persists per-repository opened files, MRU recent file order, and LRU scroll/cursor positions
/// in Application Support as a versioned JSON map.
final class ProjectFileCacheStorage: @unchecked Sendable {
    static let defaultMaxEntries = 30
    static let shared = ProjectFileCacheStorage(fileURL: defaultFileURL)

    private struct Envelope: Codable {
        var version: Int = 1
        var records: [String: PersistedProjectFileCache] = [:]
    }

    static var defaultFileURL: URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("project-file-cache.json", isDirectory: false)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("project-file-cache.json", isDirectory: false)
    }

    /// Normalizes a repository URL into a stable storage key resilient to symlinks and trailing slashes.
    static func repoKey(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Deduplicates and bounds `recentPaths` and `viewports` in MRU-first order up to `maxEntries`.
    /// Viewport entries are keyed by `(file + view mode + commit)` so each mode keeps its own scroll/cursor
    /// position while repeated updates in the same mode overwrite in place without consuming extra slots.
    static func normalized(_ state: PersistedProjectFileCache, maxEntries: Int) -> PersistedProjectFileCache {
        let limit = max(1, maxEntries)

        var seenRecent = Set<String>()
        var boundedRecent: [String] = []
        boundedRecent.reserveCapacity(min(limit, state.recentPaths.count))
        for rawPath in state.recentPaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenRecent.insert(trimmed).inserted else { continue }
            boundedRecent.append(trimmed)
            if boundedRecent.count >= limit { break }
        }

        var seenKeys = Set<String>()
        var boundedViewports: [PersistedFileViewportEntry] = []
        boundedViewports.reserveCapacity(min(limit, state.viewports.count))
        for entry in state.viewports {
            guard !entry.key.isEmpty, entry.hasContent, seenKeys.insert(entry.key).inserted else { continue }
            var normalizedEntry = entry
            if let vp = entry.viewport {
                let normalizedFolds = Array(Set(vp.expandedFoldSegments)).sorted()
                normalizedEntry.viewport = PersistedFileViewportState(
                    scrollOrigin: vp.scrollOrigin.map {
                        PersistedScrollOrigin(
                            x: $0.x.isFinite ? max(0, $0.x) : 0,
                            y: $0.y.isFinite ? max(0, $0.y) : 0
                        )
                    },
                    caret: vp.caret.map {
                        PersistedTextPosition(row: max(0, $0.row), column: max(0, $0.column))
                    },
                    focusedHunk: vp.focusedHunk.map { max(0, $0) },
                    expandedFoldSegments: normalizedFolds
                )
            }
            if let md = entry.markdownScroll {
                normalizedEntry.markdownScroll = PersistedMarkdownPreviewScroll(
                    offsetY: md.offsetY.isFinite ? max(0, md.offsetY) : 0,
                    anchorRowIndex: md.anchorRowIndex.map { max(0, $0) },
                    anchorRowDeltaY: md.anchorRowDeltaY.isFinite ? md.anchorRowDeltaY : 0
                )
            }
            boundedViewports.append(normalizedEntry)
            if boundedViewports.count >= limit { break }
        }

        let normalizedActive: PersistedProjectActiveFile? = {
            guard let active = state.activeFile, active.hasContent else { return nil }
            return active
        }()

        return PersistedProjectFileCache(
            activeFile: normalizedActive,
            recentPaths: boundedRecent,
            viewports: boundedViewports
        )
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var loaded = false
    private var records: [String: PersistedProjectFileCache] = [:]
    private var generationByKey: [String: UInt64] = [:]

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func currentGeneration(for repoURL: URL) -> UInt64 {
        let key = Self.repoKey(for: repoURL)
        lock.lock()
        defer { lock.unlock() }
        return generationByKey[key] ?? 0
    }

    /// Loads the persisted file cache for `repoURL`, returning `nil` when absent or empty.
    func load(for repoURL: URL, maxEntries: Int? = nil) -> PersistedProjectFileCache? {
        let key = Self.repoKey(for: repoURL)
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        guard let state = records[key], !state.isEmpty else {
            return nil
        }
        if let maxEntries {
            let trimmed = Self.normalized(state, maxEntries: maxEntries)
            return trimmed.isEmpty ? nil : trimmed
        }
        return state
    }

    /// Saves `state` for `repoURL`, bounded to `maxEntries` (or deletes the record if empty).
    /// When `expectedGeneration` is supplied, stale background writes after a deletion are discarded.
    func save(
        _ state: PersistedProjectFileCache,
        for repoURL: URL,
        maxEntries: Int = defaultMaxEntries,
        expectedGeneration: UInt64? = nil
    ) {
        let normalizedState = Self.normalized(state, maxEntries: maxEntries)
        let key = Self.repoKey(for: repoURL)
        lock.lock()
        defer { lock.unlock() }
        if let expectedGeneration, (generationByKey[key] ?? 0) != expectedGeneration {
            return
        }
        ensureLoadedLocked()
        if normalizedState.isEmpty {
            generationByKey[key] = (generationByKey[key] ?? 0) &+ 1
            guard records.removeValue(forKey: key) != nil else { return }
            if records.isEmpty {
                try? FileManager.default.removeItem(atPath: fileURL.path)
            } else {
                writeLocked()
            }
            return
        }
        if records[key] == normalizedState, FileManager.default.fileExists(atPath: fileURL.path) {
            return
        }
        records[key] = normalizedState
        writeLocked()
    }

    /// Removes the persisted record for `repoURL` (and deletes the backing file when empty).
    func delete(for repoURL: URL) {
        let key = Self.repoKey(for: repoURL)
        lock.lock()
        defer { lock.unlock() }
        generationByKey[key] = (generationByKey[key] ?? 0) &+ 1
        ensureLoadedLocked()
        guard records.removeValue(forKey: key) != nil else { return }
        if records.isEmpty {
            try? FileManager.default.removeItem(atPath: fileURL.path)
        } else {
            writeLocked()
        }
    }

    /// Removes cached entries whose repository or worktree directories no longer exist on disk,
    /// except for `keepingRepoURLs` (e.g. sandboxed bookmarks awaiting user permission).
    func pruneMissingDirectories(keepingRepoURLs: [URL]) {
        let keptKeys = Set(keepingRepoURLs.map { Self.repoKey(for: $0) })
        let fm = FileManager.default
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        var changed = false
        for key in Array(records.keys) {
            if keptKeys.contains(key) { continue }
            if !fm.fileExists(atPath: key) {
                records.removeValue(forKey: key)
                generationByKey[key] = (generationByKey[key] ?? 0) &+ 1
                changed = true
            }
        }
        guard changed else { return }
        if records.isEmpty {
            try? fm.removeItem(atPath: fileURL.path)
        } else {
            writeLocked()
        }
    }

    /// Trims all stored project caches to `maxEntries`, persisting changes when any record shrank.
    func trimAll(maxEntries: Int) {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        guard !records.isEmpty else { return }
        var changed = false
        var updated: [String: PersistedProjectFileCache] = [:]
        updated.reserveCapacity(records.count)
        for (key, value) in records {
            let normalized = Self.normalized(value, maxEntries: maxEntries)
            if normalized != value {
                changed = true
            }
            if !normalized.isEmpty {
                updated[key] = normalized
            } else {
                changed = true
            }
        }
        guard changed else { return }
        records = updated
        if records.isEmpty {
            try? FileManager.default.removeItem(atPath: fileURL.path)
        } else {
            writeLocked()
        }
    }

    /// Returns all repository keys currently stored on disk.
    func allKeys() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return Set(records.keys)
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            records = [:]
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
            records = [:]
            return
        }
        records = envelope.records.filter { !$0.value.isEmpty }
    }

    private func writeLocked() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Envelope(version: 1, records: records)) else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
