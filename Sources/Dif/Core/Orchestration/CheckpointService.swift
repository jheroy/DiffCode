import CryptoKit
import Foundation

/// Captures and restores lightweight pre-turn repository snapshots using an isolated temporary Git index
/// (`GIT_INDEX_FILE`) plus deduplicated backups of non-ignored untracked files, never modifying the user's real index.
actor CheckpointService {
    static let shared = CheckpointService()

    static let defaultMaxUntrackedFileBytes: Int64 = 10 * 1024 * 1024
    static let defaultMaxUntrackedTurnTotalBytes: Int64 = 50 * 1024 * 1024
    static let defaultMaxRetainedCheckpointsPerThread = 30
    static let defaultMaxCheckpointAgeSeconds: TimeInterval = 30 * 24 * 3600
    static let defaultMaxCachedSnapshots = 128
    private static let fastByteCompareThresholdBytes: Int64 = 5 * 1024 * 1024

    enum Failure: Error, LocalizedError {
        case notAGitRepository(String)
        case missingSnapshot(UUID)
        case invalidSnapshot(String)

        var errorDescription: String? {
            switch self {
            case .notAGitRepository(let path):
                return "Path is not inside a Git repository: \(path)"
            case .missingSnapshot(let turnID):
                return "No checkpoint snapshot found for turn \(turnID.uuidString)"
            case .invalidSnapshot(let reason):
                return "Invalid checkpoint snapshot: \(reason)"
            }
        }
    }

    private struct UntrackedFileStamp: Codable, Equatable {
        var size: Int64
        var mtimeSeconds: TimeInterval
    }

    private struct UntrackedManifest: Codable {
        var version: Int = 1
        var untrackedFiles: [String]
        var skippedUntrackedFiles: [String]?
        var fileStampsByPath: [String: UntrackedFileStamp]?

        var allUntrackedFiles: [String] {
            guard let skipped = skippedUntrackedFiles, !skipped.isEmpty else {
                return untrackedFiles
            }
            var seen = Set(untrackedFiles)
            var combined = untrackedFiles
            for path in skipped where seen.insert(path).inserted {
                combined.append(path)
            }
            return combined
        }
    }

    struct PostTurnTreeSnapshot: Sendable {
        var trackedTreeOID: String
        var fullTreeOID: String
        var untrackedFiles: [String]
    }

    enum PostTurnCaptureOutcome: Sendable {
        case unchanged
        case snapshot(PostTurnTreeSnapshot)
    }

    /// Root checkpoint storage directory (`~/Library/Application Support/DiffCode/checkpoints`, or isolated under XCTest).
    static var defaultRootURL: URL {
        DiffCodeStoragePaths.item("checkpoints", isDirectory: true)
    }

    let storageRootURL: URL
    private let maxUntrackedFileBytes: Int64
    private let maxUntrackedTurnTotalBytes: Int64
    private let maxRetainedCheckpointsPerThread: Int
    private let maxCheckpointAgeSeconds: TimeInterval
    private let maxCachedSnapshots: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private var snapshotsByTurnID: [UUID: CheckpointSnapshot] = [:]
    private var snapshotLRUOrder: [UUID] = []
    private var hasRunExpiredCleanup = false
    private var deletionsSinceBlobGC = 0

    init(
        storageRootURL: URL = CheckpointService.defaultRootURL,
        maxUntrackedFileBytes: Int64 = CheckpointService.defaultMaxUntrackedFileBytes,
        maxUntrackedTurnTotalBytes: Int64 = CheckpointService.defaultMaxUntrackedTurnTotalBytes,
        maxRetainedCheckpointsPerThread: Int = CheckpointService.defaultMaxRetainedCheckpointsPerThread,
        maxCheckpointAgeSeconds: TimeInterval = CheckpointService.defaultMaxCheckpointAgeSeconds,
        maxCachedSnapshots: Int = CheckpointService.defaultMaxCachedSnapshots
    ) {
        self.storageRootURL = storageRootURL
        self.maxUntrackedFileBytes = max(1, maxUntrackedFileBytes)
        self.maxUntrackedTurnTotalBytes = max(1, maxUntrackedTurnTotalBytes)
        self.maxRetainedCheckpointsPerThread = max(1, maxRetainedCheckpointsPerThread)
        self.maxCheckpointAgeSeconds = max(60, maxCheckpointAgeSeconds)
        self.maxCachedSnapshots = max(1, maxCachedSnapshots)
        self.encoder = SharedJSONCodecs.makeEncoder(iso8601Dates: true, outputFormatting: [.sortedKeys])
        self.decoder = SharedJSONCodecs.makeDecoder(iso8601Dates: true)
    }

    /// Number of checkpoint snapshots currently held in the bounded LRU cache.
    var cachedSnapshotCount: Int {
        snapshotsByTurnID.count
    }

    /// Captures a pre-turn snapshot of tracked working-tree contents (via `GIT_INDEX_FILE` + `git write-tree`)
    /// and bounded, content-deduplicated backups of non-ignored untracked files under
    /// `~/Library/Application Support/DiffCode/checkpoints/<threadId>/<turnId>/`.
    func capture(threadID: UUID, turnID: UUID, repoRoot: URL) async throws -> CheckpointSnapshot {
        guard let resolvedRoot = await Git.repositoryRoot(for: repoRoot) else {
            throw Failure.notAGitRepository(repoRoot.path)
        }

        let headOID = try? await Git.runString(["rev-parse", "--verify", "HEAD"], in: resolvedRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHead = (headOID?.isEmpty == true) ? nil : headOID

        let statusOutput = try await Git.run(
            ["status", "--porcelain=v2", "-z", "--untracked-files=all"],
            in: resolvedRoot
        )
        let modifiedCount = Git.parseStatus(statusOutput).changes.count

        let turnDir = checkpointDirectory(threadID: threadID, turnID: turnID)
        try FileManager.default.createDirectory(at: turnDir, withIntermediateDirectories: true)

        let untrackedPaths = try await listUntrackedPaths(in: resolvedRoot)
        let treeOIDs = try await captureTreeOIDs(
            in: resolvedRoot,
            headOID: effectiveHead,
            untrackedPaths: untrackedPaths
        )
        let manifestURL = try backupUntrackedFiles(untrackedPaths, from: resolvedRoot, into: turnDir)

        let snapshot = CheckpointSnapshot(
            threadID: threadID,
            turnID: turnID,
            repoRootPath: resolvedRoot.standardizedFileURL.path,
            headOID: effectiveHead,
            treeOID: treeOIDs.trackedTreeOID,
            fullTreeOID: treeOIDs.fullTreeOID,
            untrackedPatchPath: manifestURL.path,
            modifiedFileCount: modifiedCount
        )
        try persistSnapshot(snapshot, into: turnDir)
        cacheSnapshot(snapshot)

        pruneOldCheckpoints(forThreadID: threadID, keepingTurnID: turnID)
        if !hasRunExpiredCleanup {
            hasRunExpiredCleanup = true
            _ = pruneExpiredCheckpoints(excludingThreadIDs: [threadID], runBlobGC: true)
        }
        return snapshot
    }

    /// Reuses `preSnapshot.repoRootPath` and skips `captureTreeOIDs` when the working tree has not changed
    /// since `preSnapshot` (pure Q&A / no-op turns incur zero temp-index or tree-object writes).
    func capturePostTurnSnapshotIfChanged(since preSnapshot: CheckpointSnapshot) async -> PostTurnCaptureOutcome? {
        let repoRoot = URL(fileURLWithPath: preSnapshot.repoRootPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: repoRoot.path),
              let trackedTreeOID = preSnapshot.treeOID, !trackedTreeOID.isEmpty else {
            return nil
        }

        var hasTrackedChanges = false
        do {
            _ = try await Git.run(["diff", "--quiet", trackedTreeOID], in: repoRoot)
        } catch {
            hasTrackedChanges = true
        }

        guard let currentUntracked = try? await listUntrackedPaths(in: repoRoot) else {
            return nil
        }

        let prevManifest = loadUntrackedManifest(for: preSnapshot)
        let prevUntracked = prevManifest.allUntrackedFiles
        let hasUntrackedChanges = hasTrackedChanges
            || Set(currentUntracked) != Set(prevUntracked)
            || untrackedContentsDiffer(currentUntracked, manifest: prevManifest, since: preSnapshot, repoRoot: repoRoot)

        if !hasTrackedChanges && !hasUntrackedChanges {
            return .unchanged
        }

        let headOID = try? await Git.runString(["rev-parse", "--verify", "HEAD"], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHead = (headOID?.isEmpty == true) ? nil : headOID
        guard let treeOIDs = try? await captureTreeOIDs(
            in: repoRoot,
            headOID: effectiveHead,
            untrackedPaths: currentUntracked
        ) else {
            return nil
        }
        return .snapshot(PostTurnTreeSnapshot(
            trackedTreeOID: treeOIDs.trackedTreeOID,
            fullTreeOID: treeOIDs.fullTreeOID,
            untrackedFiles: currentUntracked
        ))
    }

    /// Looks up a previously captured snapshot from memory or disk.
    func snapshot(threadID: UUID, turnID: UUID) -> CheckpointSnapshot? {
        if let cached = snapshotsByTurnID[turnID], cached.threadID == threadID {
            touchSnapshotLRU(turnID)
            return cached
        }
        let fileURL = checkpointDirectory(threadID: threadID, turnID: turnID)
            .appendingPathComponent("snapshot.json", isDirectory: false)
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? decoder.decode(CheckpointSnapshot.self, from: data) else {
            return nil
        }
        cacheSnapshot(decoded)
        return decoded
    }

    /// Read-only check verifying that `checkpoint`'s repository directory, Git tree object,
    /// and any backed-up untracked files still exist.
    func isRestorable(_ checkpoint: CheckpointSnapshot) async -> Bool {
        guard let treeOID = checkpoint.treeOID, !treeOID.isEmpty else {
            return false
        }
        let repoRoot = URL(fileURLWithPath: checkpoint.repoRootPath, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: repoRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        let treeValid: Bool
        if treeOID == Git.emptyTree {
            treeValid = await Git.repositoryRoot(for: repoRoot) != nil
        } else {
            treeValid = (try? await Git.run(["cat-file", "-e", "\(treeOID)^{tree}"], in: repoRoot)) != nil
        }
        guard treeValid else {
            return false
        }
        guard let manifest = loadUntrackedManifestStrict(for: checkpoint) else {
            return false
        }
        if !manifest.untrackedFiles.isEmpty {
            let fm = FileManager.default
            let untrackedBackupRoot = checkpointDirectory(threadID: checkpoint.threadID, turnID: checkpoint.turnID)
                .appendingPathComponent("untracked", isDirectory: true)
            for relativePath in manifest.untrackedFiles {
                let backupURL = untrackedBackupRoot.appendingPathComponent(relativePath, isDirectory: false)
                // Use attributesOfItem (does not follow symlinks) so relative/dangling symlink backups validate cleanly.
                if (try? fm.attributesOfItem(atPath: backupURL.path)) == nil {
                    return false
                }
            }
        }
        return true
    }

    /// Restores tracked and untracked files in `checkpoint.repoRootPath` to the exact pre-turn working-tree state
    /// without ever modifying the user's real Git index or acquiring `.git/index.lock`.
    func rollback(checkpoint: CheckpointSnapshot) async throws {
        let repoRoot = URL(fileURLWithPath: checkpoint.repoRootPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: repoRoot.path) else {
            throw Failure.notAGitRepository(checkpoint.repoRootPath)
        }
        guard let treeOID = checkpoint.treeOID, !treeOID.isEmpty else {
            throw Failure.invalidSnapshot("Missing treeOID")
        }
        guard let manifest = loadUntrackedManifestStrict(for: checkpoint) else {
            throw Failure.invalidSnapshot("Missing or corrupted untracked manifest")
        }

        let expectedTrackedPaths = try await treePaths(treeOID: treeOID, in: repoRoot)
        let expectedUntrackedPaths = Set(manifest.allUntrackedFiles)
        let allExpectedPaths = expectedTrackedPaths.union(expectedUntrackedPaths)

        // Remove newly created non-ignored working-tree files that did not exist at capture time,
        // strictly leaving `.git/index` untouched.
        let currentTracked = try await listTrackedPaths(in: repoRoot)
        let currentUntracked = try await listUntrackedPaths(in: repoRoot)
        let fm = FileManager.default

        for path in currentUntracked where !allExpectedPaths.contains(path) {
            let fileURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            try? fm.removeItem(at: fileURL)
            pruneEmptyParentDirectories(startingAt: fileURL.deletingLastPathComponent(), stopAt: repoRoot)
        }

        for path in currentTracked where !expectedTrackedPaths.contains(path) {
            if !expectedUntrackedPaths.contains(path) {
                let fileURL = repoRoot.appendingPathComponent(path, isDirectory: false)
                try? fm.removeItem(at: fileURL)
                pruneEmptyParentDirectories(startingAt: fileURL.deletingLastPathComponent(), stopAt: repoRoot)
            }
        }

        // Restore pre-turn tracked files into the working tree via an isolated temporary index.
        if treeOID != Git.emptyTree {
            let tempIndexURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("dif-ckpt-restore-\(UUID().uuidString).idx", isDirectory: false)
            defer { try? FileManager.default.removeItem(at: tempIndexURL) }

            let env = ["GIT_INDEX_FILE": tempIndexURL.path]
            _ = try await Git.run(["read-tree", treeOID], in: repoRoot, environment: env)
            _ = try await Git.run(["checkout-index", "-a", "-f"], in: repoRoot, environment: env)
        }

        // Restore pre-turn backed-up untracked files verbatim from backup (copying cleanly so pool blobs stay immutable).
        let turnDir = checkpointDirectory(threadID: checkpoint.threadID, turnID: checkpoint.turnID)
        let untrackedBackupRoot = turnDir.appendingPathComponent("untracked", isDirectory: true)
        for relativePath in manifest.untrackedFiles {
            let backupURL = untrackedBackupRoot.appendingPathComponent(relativePath, isDirectory: false)
            let destURL = repoRoot.appendingPathComponent(relativePath, isDirectory: false)
            guard (try? fm.attributesOfItem(atPath: backupURL.path)) != nil else { continue }
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.attributesOfItem(atPath: destURL.path)) != nil {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: backupURL, to: destURL)
        }
    }

    func deleteCheckpoint(threadID: UUID, turnID: UUID) {
        removeCachedSnapshot(turnID: turnID)
        let dir = checkpointDirectory(threadID: threadID, turnID: turnID)
        try? FileManager.default.removeItem(at: dir)
        recordDeletionForBlobGC()
    }

    @discardableResult
    func deleteCheckpoints(forThreadID threadID: UUID) -> Bool {
        let idsToRemove = snapshotsByTurnID.compactMap { $0.value.threadID == threadID ? $0.key : nil }
        for id in idsToRemove {
            removeCachedSnapshot(turnID: id)
        }
        let dir = storageRootURL.appendingPathComponent(threadID.uuidString, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path), (try? fm.removeItem(at: dir)) != nil else {
            return false
        }
        recordDeletionForBlobGC(force: true)
        return true
    }

    func untrackedFiles(for checkpoint: CheckpointSnapshot) -> [String] {
        loadUntrackedManifest(for: checkpoint).allUntrackedFiles
    }

    /// Computes per-file diff statistics between `fromOID` and `toOID` (or the live working tree when `toOID == nil`),
    /// returning `nil` if Git execution fails so callers can distinguish a verified empty diff from an error.
    private func computeChangedFilesStrict(
        fromOID: String,
        toOID: String?,
        untrackedBefore: [String],
        repoRoot: URL
    ) async -> [TurnChangedFile]? {
        guard !fromOID.isEmpty,
              let resolvedRoot = await Git.repositoryRoot(for: repoRoot) else {
            return nil
        }

        var nameStatusArgs = ["diff", "--name-status", "-z", "-M", fromOID]
        var numstatArgs = ["diff", "--numstat", "-z", "-M", fromOID]
        if let toOID, !toOID.isEmpty {
            nameStatusArgs.append(toOID)
            numstatArgs.append(toOID)
        }

        guard let nameStatusData = try? await Git.run(nameStatusArgs, in: resolvedRoot),
              let numstatData = try? await Git.run(numstatArgs, in: resolvedRoot) else {
            return nil
        }

        let statusEntries = Self.parseNameStatusNullSeparated(nameStatusData)
        let statEntries = Self.parseNumstatNullSeparated(numstatData)

        var results: [TurnChangedFile] = []
        var seenPaths: Set<String> = []

        for entry in statusEntries {
            guard seenPaths.insert(entry.path).inserted else { continue }
            let counts = statEntries[entry.path]
            results.append(TurnChangedFile(
                path: entry.path,
                oldPath: entry.oldPath ?? counts?.oldPath,
                statusCode: entry.statusCode,
                additions: counts?.additions ?? 0,
                deletions: counts?.deletions ?? 0,
                fromTreeOID: fromOID,
                toTreeOID: toOID,
                isUntracked: false
            ))
        }

        // Include any numstat entries not emitted by name-status (defensive fallback).
        for (path, counts) in statEntries where !seenPaths.contains(path) {
            seenPaths.insert(path)
            results.append(TurnChangedFile(
                path: path,
                oldPath: counts.oldPath,
                statusCode: counts.oldPath == nil ? "M" : "R",
                additions: counts.additions,
                deletions: counts.deletions,
                fromTreeOID: fromOID,
                toTreeOID: toOID,
                isUntracked: false
            ))
        }

        if toOID == nil {
            guard let currentUntracked = try? await listUntrackedPaths(in: resolvedRoot) else {
                return nil
            }
            let beforeSet = Set(untrackedBefore)
            for path in currentUntracked where !beforeSet.contains(path) && !seenPaths.contains(path) {
                seenPaths.insert(path)
                let fileURL = resolvedRoot.appendingPathComponent(path, isDirectory: false)
                let lineCount = Self.countTextLines(at: fileURL)
                results.append(TurnChangedFile(
                    path: path,
                    oldPath: nil,
                    statusCode: "A",
                    additions: lineCount,
                    deletions: 0,
                    fromTreeOID: fromOID,
                    toTreeOID: nil,
                    isUntracked: true
                ))
            }
        }

        return results.sorted { $0.path < $1.path }
    }

    /// Computes per-file diff statistics between `fromOID` and `toOID` (or the live working tree when `toOID == nil`),
    /// including newly created non-ignored untracked files when `toOID == nil`.
    func changedFiles(
        fromOID: String,
        toOID: String?,
        untrackedBefore: [String],
        repoRoot: URL
    ) async -> [TurnChangedFile] {
        await computeChangedFilesStrict(
            fromOID: fromOID,
            toOID: toOID,
            untrackedBefore: untrackedBefore,
            repoRoot: repoRoot
        ) ?? []
    }

    /// Computes changed files between `prevSnapshot` and `nextSnapshot`, returning `nil` if Git diff fails.
    func strictChangedFiles(
        from prevSnapshot: CheckpointSnapshot,
        to nextSnapshot: CheckpointSnapshot
    ) async -> [TurnChangedFile]? {
        guard let trackedFromOID = prevSnapshot.treeOID, !trackedFromOID.isEmpty,
              let trackedToOID = nextSnapshot.treeOID, !trackedToOID.isEmpty else {
            return nil
        }
        let prevUntracked = untrackedFiles(for: prevSnapshot)
        let backupRoot = checkpointDirectory(threadID: nextSnapshot.threadID, turnID: nextSnapshot.turnID)
            .appendingPathComponent("untracked", isDirectory: true)
        return await computeChangedFilesBetweenSnapshotsStrict(
            prevSnapshot: prevSnapshot,
            prevUntracked: prevUntracked,
            trackedToOID: trackedToOID,
            fullToOID: nextSnapshot.fullTreeOID,
            nextUntracked: untrackedFiles(for: nextSnapshot),
            backupRootForNextUntracked: backupRoot,
            requireFullUntrackedCoverage: true
        )
    }

    /// Computes changed files between `prevSnapshot` and an immediate `PostTurnTreeSnapshot`,
    /// returning `nil` if Git diff fails so callers do not confuse a failure with an empty diff.
    func strictChangedFiles(
        from prevSnapshot: CheckpointSnapshot,
        toPostTurn post: PostTurnTreeSnapshot
    ) async -> [TurnChangedFile]? {
        await computeChangedFilesBetweenSnapshotsStrict(
            prevSnapshot: prevSnapshot,
            prevUntracked: untrackedFiles(for: prevSnapshot),
            trackedToOID: post.trackedTreeOID,
            fullToOID: post.fullTreeOID,
            nextUntracked: post.untrackedFiles,
            backupRootForNextUntracked: nil,
            requireFullUntrackedCoverage: true
        )
    }

    /// Computes changed files between `prevSnapshot` and `nextSnapshot` (or live working tree when `nextSnapshot == nil`).
    func changedFiles(
        from prevSnapshot: CheckpointSnapshot,
        to nextSnapshot: CheckpointSnapshot?
    ) async -> [TurnChangedFile] {
        guard let trackedFromOID = prevSnapshot.treeOID, !trackedFromOID.isEmpty else { return [] }
        let repoRoot = URL(fileURLWithPath: prevSnapshot.repoRootPath, isDirectory: true)
        let prevUntracked = untrackedFiles(for: prevSnapshot)

        guard let nextSnapshot, let trackedToOID = nextSnapshot.treeOID, !trackedToOID.isEmpty else {
            return await changedFiles(
                fromOID: trackedFromOID,
                toOID: nil,
                untrackedBefore: prevUntracked,
                repoRoot: repoRoot
            )
        }

        let backupRoot = checkpointDirectory(threadID: nextSnapshot.threadID, turnID: nextSnapshot.turnID)
            .appendingPathComponent("untracked", isDirectory: true)
        return await computeChangedFilesBetweenSnapshotsStrict(
            prevSnapshot: prevSnapshot,
            prevUntracked: prevUntracked,
            trackedToOID: trackedToOID,
            fullToOID: nextSnapshot.fullTreeOID,
            nextUntracked: untrackedFiles(for: nextSnapshot),
            backupRootForNextUntracked: backupRoot
        ) ?? []
    }

    /// Computes changed files between `prevSnapshot` and an immediate `PostTurnTreeSnapshot`,
    /// freezing `toTreeOID` so later edits by other sessions never pollute this turn's diff.
    func changedFiles(
        from prevSnapshot: CheckpointSnapshot,
        toPostTurn post: PostTurnTreeSnapshot
    ) async -> [TurnChangedFile] {
        await computeChangedFilesBetweenSnapshotsStrict(
            prevSnapshot: prevSnapshot,
            prevUntracked: untrackedFiles(for: prevSnapshot),
            trackedToOID: post.trackedTreeOID,
            fullToOID: post.fullTreeOID,
            nextUntracked: post.untrackedFiles,
            backupRootForNextUntracked: nil
        ) ?? []
    }

    private func computeChangedFilesBetweenSnapshotsStrict(
        prevSnapshot: CheckpointSnapshot,
        prevUntracked: [String],
        trackedToOID: String,
        fullToOID: String?,
        nextUntracked: [String],
        backupRootForNextUntracked: URL?,
        requireFullUntrackedCoverage: Bool = false
    ) async -> [TurnChangedFile]? {
        guard let trackedFromOID = prevSnapshot.treeOID, !trackedFromOID.isEmpty else { return nil }
        let repoRoot = URL(fileURLWithPath: prevSnapshot.repoRootPath, isDirectory: true)
        let hasFullSnapshots = (prevSnapshot.fullTreeOID?.isEmpty == false) && (fullToOID?.isEmpty == false)
        if requireFullUntrackedCoverage && !hasFullSnapshots && (!prevUntracked.isEmpty || !nextUntracked.isEmpty) {
            return nil
        }
        let fromOID = hasFullSnapshots ? prevSnapshot.fullTreeOID! : trackedFromOID
        let toOID = hasFullSnapshots ? fullToOID! : trackedToOID

        guard var files = await computeChangedFilesStrict(
            fromOID: fromOID,
            toOID: toOID,
            untrackedBefore: prevUntracked,
            repoRoot: repoRoot
        ) else {
            return nil
        }
        let prevSet = Set(prevUntracked)
        let nextSet = Set(nextUntracked)

        if hasFullSnapshots {
            for idx in files.indices {
                let path = files[idx].path
                let upperStatus = files[idx].statusCode.uppercased()
                if upperStatus == "D" && nextSet.contains(path) {
                    files[idx].statusCode = "M"
                } else if upperStatus == "A" && nextSet.contains(path) && !prevSet.contains(path) {
                    files[idx].isUntracked = true
                }
            }
            var seen = Set(files.map(\.path))
            for path in nextUntracked where !prevSet.contains(path) && !seen.contains(path) {
                seen.insert(path)
                let targetURL: URL = {
                    if let backupRootForNextUntracked {
                        let backupURL = backupRootForNextUntracked.appendingPathComponent(path, isDirectory: false)
                        if FileManager.default.fileExists(atPath: backupURL.path) {
                            return backupURL
                        }
                    }
                    return repoRoot.appendingPathComponent(path, isDirectory: false)
                }()
                let additions: Int = {
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
                       let size = (attrs[.size] as? NSNumber)?.int64Value,
                       size <= maxUntrackedFileBytes {
                        return Self.countTextLines(at: targetURL)
                    }
                    return 0
                }()
                files.append(TurnChangedFile(
                    path: path,
                    oldPath: nil,
                    statusCode: "A",
                    additions: additions,
                    deletions: 0,
                    fromTreeOID: fromOID,
                    toTreeOID: toOID,
                    isUntracked: true
                ))
            }
            return files.sorted { $0.path < $1.path }
        }

        var seen = Set(files.map(\.path))
        for path in nextUntracked where !prevSet.contains(path) && !seen.contains(path) {
            seen.insert(path)
            let liveURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            let lineCount: Int = {
                if let backupRootForNextUntracked {
                    let backupURL = backupRootForNextUntracked.appendingPathComponent(path, isDirectory: false)
                    if FileManager.default.fileExists(atPath: backupURL.path) {
                        return Self.countTextLines(at: backupURL)
                    }
                }
                return Self.countTextLines(at: liveURL)
            }()
            files.append(TurnChangedFile(
                path: path,
                oldPath: nil,
                statusCode: "A",
                additions: lineCount,
                deletions: 0,
                fromTreeOID: fromOID,
                toTreeOID: toOID,
                isUntracked: true
            ))
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Computes the net changed files across an ordered list of turns using the earliest available checkpoint
    /// against the live working tree, falling back to merged per-turn records when snapshots are absent.
    func computeAggregateChangedFiles(
        for turns: [AgentTurnRecord],
        snapshotsByTurnID: [UUID: CheckpointSnapshot],
        repoRoot: URL
    ) async -> [TurnChangedFile] {
        for turn in turns {
            if let snap = snapshotsByTurnID[turn.id],
               let fromOID = snap.treeOID, !fromOID.isEmpty {
                return await changedFiles(
                    fromOID: fromOID,
                    toOID: nil,
                    untrackedBefore: untrackedFiles(for: snap),
                    repoRoot: repoRoot
                )
            }
        }
        return TurnChangedFile.mergeOrdered(turns.flatMap(\.changedFiles)).sorted { $0.path < $1.path }
    }

    // MARK: - LRU Cache Helpers

    private func cacheSnapshot(_ snapshot: CheckpointSnapshot) {
        snapshotsByTurnID[snapshot.turnID] = snapshot
        touchSnapshotLRU(snapshot.turnID)
        while snapshotsByTurnID.count > maxCachedSnapshots, !snapshotLRUOrder.isEmpty {
            let oldest = snapshotLRUOrder.removeFirst()
            snapshotsByTurnID.removeValue(forKey: oldest)
        }
    }

    private func touchSnapshotLRU(_ turnID: UUID) {
        if snapshotLRUOrder.last == turnID { return }
        snapshotLRUOrder.removeAll { $0 == turnID }
        snapshotLRUOrder.append(turnID)
    }

    private func removeCachedSnapshot(turnID: UUID) {
        snapshotsByTurnID.removeValue(forKey: turnID)
        snapshotLRUOrder.removeAll { $0 == turnID }
    }

    // MARK: - Retention & Content-Pool Deduplication

    private var blobPoolRootURL: URL {
        storageRootURL.appendingPathComponent("_blobs", isDirectory: true)
    }

    private func blobURL(forSHA256 hex: String) -> URL {
        let prefix = String(hex.prefix(2))
        return blobPoolRootURL
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(hex, isDirectory: false)
    }

    private func storeOrLinkBlob(from sourceURL: URL, to destURL: URL) throws {
        let fm = FileManager.default
        if let sha = Self.sha256Hex(ofFileAt: sourceURL) {
            let poolFile = blobURL(forSHA256: sha)
            let poolDir = poolFile.deletingLastPathComponent()
            if !fm.fileExists(atPath: poolFile.path) {
                try fm.createDirectory(at: poolDir, withIntermediateDirectories: true)
                let tmpPool = poolDir.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: false)
                try fm.copyItem(at: sourceURL, to: tmpPool)
                do {
                    try fm.moveItem(at: tmpPool, to: poolFile)
                } catch {
                    try? fm.removeItem(at: tmpPool)
                }
            }
            if fm.fileExists(atPath: poolFile.path) {
                do {
                    try fm.linkItem(at: poolFile, to: destURL)
                    return
                } catch {
                    // Fallback to direct copy if hard linking fails (e.g. cross-volume or link limit).
                }
            }
        }
        try fm.copyItem(at: sourceURL, to: destURL)
    }

    private func pruneOldCheckpoints(forThreadID threadID: UUID, keepingTurnID: UUID) {
        let fm = FileManager.default
        let threadDir = storageRootURL.appendingPathComponent(threadID.uuidString, isDirectory: true)
        guard let children = try? fm.contentsOfDirectory(
            at: threadDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var turnDirs: [(url: URL, turnID: UUID, date: Date)] = []
        for child in children {
            guard let turnID = UUID(uuidString: child.lastPathComponent) else { continue }
            let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let date = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            turnDirs.append((child, turnID, date))
        }
        guard turnDirs.count > maxRetainedCheckpointsPerThread else { return }

        // Sort oldest first; never evict `keepingTurnID`.
        turnDirs.sort { $0.date < $1.date }
        var remaining = turnDirs.count
        var removedAny = false
        for entry in turnDirs where remaining > maxRetainedCheckpointsPerThread {
            if entry.turnID == keepingTurnID { continue }
            removeCachedSnapshot(turnID: entry.turnID)
            try? fm.removeItem(at: entry.url)
            remaining -= 1
            removedAny = true
        }
        if removedAny {
            recordDeletionForBlobGC()
        }
    }

    /// Runs age-based expired checkpoint pruning and orphan blob GC on demand (e.g. during idle maintenance
    /// or user-initiated storage cleanup) even if no new checkpoints have been captured recently.
    @discardableResult
    func pruneExpiredCheckpointsOnDemand(excludingThreadIDs: Set<UUID> = []) -> [UUID] {
        hasRunExpiredCleanup = true
        let removedThreadIDs = pruneExpiredCheckpoints(excludingThreadIDs: excludingThreadIDs, runBlobGC: false)
        deletionsSinceBlobGC = 0
        pruneOrphanedBlobs()
        return removedThreadIDs
    }

    @discardableResult
    private func pruneExpiredCheckpoints(excludingThreadIDs: Set<UUID>, runBlobGC: Bool) -> [UUID] {
        let fm = FileManager.default
        guard let threadDirs = try? fm.contentsOfDirectory(
            at: storageRootURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let cutoff = Date().addingTimeInterval(-maxCheckpointAgeSeconds)
        var removedThreadIDs: [UUID] = []
        for dir in threadDirs {
            guard let tid = UUID(uuidString: dir.lastPathComponent) else { continue }
            if excludingThreadIDs.contains(tid) { continue }
            let values = try? dir.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            if let mtime = values?.contentModificationDate, mtime < cutoff {
                let idsToRemove = snapshotsByTurnID.compactMap { $0.value.threadID == tid ? $0.key : nil }
                for id in idsToRemove {
                    removeCachedSnapshot(turnID: id)
                }
                if (try? fm.removeItem(at: dir)) != nil {
                    removedThreadIDs.append(tid)
                }
            }
        }
        if runBlobGC && !removedThreadIDs.isEmpty {
            recordDeletionForBlobGC(force: true)
        }
        return removedThreadIDs
    }

    private func recordDeletionForBlobGC(force: Bool = false) {
        deletionsSinceBlobGC += 1
        guard force || deletionsSinceBlobGC >= 8 else { return }
        deletionsSinceBlobGC = 0
        pruneOrphanedBlobs()
    }

    private func pruneOrphanedBlobs() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: blobPoolRootURL.path),
              let prefixDirs = try? fm.contentsOfDirectory(
                  at: blobPoolRootURL,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return
        }
        for prefixDir in prefixDirs {
            guard let files = try? fm.contentsOfDirectory(
                at: prefixDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for file in files {
                guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                      let refCount = (attrs[.referenceCount] as? NSNumber)?.intValue,
                      refCount <= 1 else {
                    continue
                }
                try? fm.removeItem(at: file)
            }
            if let remaining = try? fm.contentsOfDirectory(atPath: prefixDir.path), remaining.isEmpty {
                try? fm.removeItem(at: prefixDir)
            }
        }
    }

    private static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private Helpers

    private func checkpointDirectory(threadID: UUID, turnID: UUID) -> URL {
        storageRootURL
            .appendingPathComponent(threadID.uuidString, isDirectory: true)
            .appendingPathComponent(turnID.uuidString, isDirectory: true)
    }

    /// Filters untracked relative paths using the same file-type, per-file, and per-turn size limits applied to
    /// `backupUntrackedFiles`, preventing directories, special files, or oversized untracked files from bloating `.git/objects/`.
    private func sizeBoundedUntrackedPaths(_ paths: [String], in repoRoot: URL) -> [String] {
        guard !paths.isEmpty else { return [] }
        let fm = FileManager.default
        var totalBytes: Int64 = 0
        var eligible: [String] = []
        eligible.reserveCapacity(paths.count)
        for relative in paths {
            let sourceURL = repoRoot.appendingPathComponent(relative, isDirectory: false)
            guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
                  let fileType = attrs[.type] as? FileAttributeType,
                  fileType == .typeRegular || fileType == .typeSymbolicLink else {
                continue
            }
            if fileType == .typeSymbolicLink {
                eligible.append(relative)
                continue
            }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if size > maxUntrackedFileBytes || totalBytes + size > maxUntrackedTurnTotalBytes {
                continue
            }
            totalBytes += size
            eligible.append(relative)
        }
        return eligible
    }

    private func isStageableUntrackedPath(_ relativePath: String, in repoRoot: URL) -> Bool {
        let fileURL = repoRoot.appendingPathComponent(relativePath, isDirectory: false)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let fileType = attrs[.type] as? FileAttributeType else {
            return false
        }
        return fileType == .typeRegular || fileType == .typeSymbolicLink
    }

    private func captureTreeOIDs(
        in repoRoot: URL,
        headOID: String?,
        untrackedPaths: [String]
    ) async throws -> (trackedTreeOID: String, fullTreeOID: String) {
        let tempIndexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-ckpt-cap-\(UUID().uuidString).idx", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: tempIndexURL) }

        let env = [
            "GIT_INDEX_FILE": tempIndexURL.path,
            "GIT_LITERAL_PATHSPECS": "1",
        ]

        // Seed temp index from real index if present (preserving any pre-staged new paths without mutating real index),
        // or from HEAD otherwise.
        if let realIndexRel = try? await Git.runString(["rev-parse", "--git-path", "index"], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !realIndexRel.isEmpty {
            let realIndexURL = realIndexRel.hasPrefix("/")
                ? URL(fileURLWithPath: realIndexRel, isDirectory: false)
                : repoRoot.appendingPathComponent(realIndexRel, isDirectory: false)
            if FileManager.default.fileExists(atPath: realIndexURL.path) {
                try FileManager.default.copyItem(at: realIndexURL, to: tempIndexURL)
            } else if let headOID {
                _ = try await Git.run(["read-tree", headOID], in: repoRoot, environment: env)
            }
        } else if let headOID {
            _ = try await Git.run(["read-tree", headOID], in: repoRoot, environment: env)
        }

        var trackedTreeOID = Git.emptyTree
        if FileManager.default.fileExists(atPath: tempIndexURL.path) {
            _ = try await Git.run(["add", "-u"], in: repoRoot, environment: env)
            let tree = try await Git.runString(["write-tree"], in: repoRoot, environment: env)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !tree.isEmpty {
                trackedTreeOID = tree
            }
        }

        let eligibleUntracked = sizeBoundedUntrackedPaths(untrackedPaths, in: repoRoot)
        guard !eligibleUntracked.isEmpty else {
            return (trackedTreeOID, trackedTreeOID)
        }

        let batchSize = 100
        var offset = 0
        while offset < eligibleUntracked.count {
            let end = min(offset + batchSize, eligibleUntracked.count)
            let batch = eligibleUntracked[offset..<end].filter {
                isStageableUntrackedPath($0, in: repoRoot)
            }
            offset = end
            guard !batch.isEmpty else { continue }
            do {
                _ = try await Git.run(["update-index", "--add", "--replace", "--"] + batch, in: repoRoot, environment: env)
            } catch {
                let remaining = batch.filter { isStageableUntrackedPath($0, in: repoRoot) }
                guard !remaining.isEmpty else { continue }
                if remaining.count < batch.count,
                   (try? await Git.run(["update-index", "--add", "--replace", "--"] + remaining, in: repoRoot, environment: env)) != nil {
                    continue
                }
                for path in remaining where isStageableUntrackedPath(path, in: repoRoot) {
                    _ = try? await Git.run(["update-index", "--add", "--replace", "--", path], in: repoRoot, environment: env)
                }
            }
        }
        guard FileManager.default.fileExists(atPath: tempIndexURL.path) else {
            return (trackedTreeOID, trackedTreeOID)
        }
        let fullTree = try await Git.runString(["write-tree"], in: repoRoot, environment: env)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (trackedTreeOID, fullTree.isEmpty ? trackedTreeOID : fullTree)
    }

    private func listTrackedPaths(in repoRoot: URL) async throws -> Set<String> {
        let data = try await Git.run(["ls-files", "-z"], in: repoRoot)
        return Set(parseNullSeparatedPaths(data))
    }

    private func listUntrackedPaths(in repoRoot: URL) async throws -> [String] {
        let data = try await Git.run(["ls-files", "-z", "--others", "--exclude-standard"], in: repoRoot)
        return parseNullSeparatedPaths(data)
    }

    private func treePaths(treeOID: String, in repoRoot: URL) async throws -> Set<String> {
        guard treeOID != Git.emptyTree else { return [] }
        let data = try await Git.run(["ls-tree", "-r", "-z", "--name-only", treeOID], in: repoRoot)
        return Set(parseNullSeparatedPaths(data))
    }

    private func parseNullSeparatedPaths(_ data: Data) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: true).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    private func backupUntrackedFiles(_ paths: [String], from repoRoot: URL, into turnDir: URL) throws -> URL {
        let fm = FileManager.default
        let backupRoot = turnDir.appendingPathComponent("untracked", isDirectory: true)
        if fm.fileExists(atPath: backupRoot.path) {
            try fm.removeItem(at: backupRoot)
        }
        try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)

        var backedUp: [String] = []
        var skippedLarge: [String] = []
        var stampsByPath: [String: UntrackedFileStamp] = [:]
        var totalBackedUpBytes: Int64 = 0

        for path in paths {
            let sourceURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            // Use attributesOfItem (does not follow symlinks) so a symlinked external directory is never traversed.
            guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
                  let fileType = attrs[.type] as? FileAttributeType,
                  fileType == .typeRegular || fileType == .typeSymbolicLink else {
                continue
            }

            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            stampsByPath[path] = UntrackedFileStamp(size: fileSize, mtimeSeconds: mtime)

            if fileType == .typeRegular {
                if fileSize > maxUntrackedFileBytes || (totalBackedUpBytes + fileSize) > maxUntrackedTurnTotalBytes {
                    skippedLarge.append(path)
                    continue
                }
            }

            let destURL = backupRoot.appendingPathComponent(path, isDirectory: false)
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileType == .typeSymbolicLink {
                try fm.copyItem(at: sourceURL, to: destURL)
            } else {
                try storeOrLinkBlob(from: sourceURL, to: destURL)
                totalBackedUpBytes += fileSize
            }
            backedUp.append(path)
        }

        let manifest = UntrackedManifest(
            untrackedFiles: backedUp,
            skippedUntrackedFiles: skippedLarge.isEmpty ? nil : skippedLarge,
            fileStampsByPath: stampsByPath.isEmpty ? nil : stampsByPath
        )
        let manifestURL = turnDir.appendingPathComponent("untracked-manifest.json", isDirectory: false)
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: manifestURL, options: .atomic)
        return manifestURL
    }

    private func untrackedContentsDiffer(
        _ paths: [String],
        manifest: UntrackedManifest,
        since preSnapshot: CheckpointSnapshot,
        repoRoot: URL
    ) -> Bool {
        guard !paths.isEmpty else { return false }
        guard paths.count <= 200 else { return true }
        let fm = FileManager.default
        let backupRoot = checkpointDirectory(threadID: preSnapshot.threadID, turnID: preSnapshot.turnID)
            .appendingPathComponent("untracked", isDirectory: true)
        let stamps = manifest.fileStampsByPath ?? [:]

        for path in paths {
            let liveURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            guard let liveAttrs = try? fm.attributesOfItem(atPath: liveURL.path),
                  let liveSize = (liveAttrs[.size] as? NSNumber)?.int64Value else {
                return true
            }
            let liveMtime = (liveAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let backupURL = backupRoot.appendingPathComponent(path, isDirectory: false)

            // For large (>5MB) files or unbacked large files, compare (size, mtime) to avoid writing duplicate large blobs every turn.
            if liveSize > Self.fastByteCompareThresholdBytes || !fm.fileExists(atPath: backupURL.path) {
                if let recorded = stamps[path] {
                    if recorded.size != liveSize || abs(recorded.mtimeSeconds - liveMtime) >= 0.001 {
                        return true
                    }
                    continue
                }
                guard let backupAttrs = try? fm.attributesOfItem(atPath: backupURL.path),
                      let backupSize = (backupAttrs[.size] as? NSNumber)?.int64Value,
                      let backupMtime = (backupAttrs[.modificationDate] as? Date)?.timeIntervalSince1970,
                      liveSize == backupSize,
                      abs(backupMtime - liveMtime) < 0.001 else {
                    return true
                }
                continue
            }

            guard let backupAttrs = try? fm.attributesOfItem(atPath: backupURL.path),
                  let backupSize = (backupAttrs[.size] as? NSNumber)?.int64Value,
                  liveSize == backupSize else {
                return true
            }
            if let liveType = liveAttrs[.type] as? FileAttributeType, liveType == .typeSymbolicLink {
                let liveTarget = try? fm.destinationOfSymbolicLink(atPath: liveURL.path)
                let backupTarget = try? fm.destinationOfSymbolicLink(atPath: backupURL.path)
                if liveTarget != backupTarget {
                    return true
                }
                continue
            }
            guard let liveData = try? Data(contentsOf: liveURL),
                  let backupData = try? Data(contentsOf: backupURL),
                  liveData == backupData else {
                return true
            }
        }
        return false
    }

    private func loadUntrackedManifestStrict(for checkpoint: CheckpointSnapshot) -> UntrackedManifest? {
        guard let manifestPath = checkpoint.untrackedPatchPath, !manifestPath.isEmpty else {
            return UntrackedManifest(untrackedFiles: [])
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
              let decoded = try? decoder.decode(UntrackedManifest.self, from: data) else {
            return nil
        }
        return decoded
    }

    private func loadUntrackedManifest(for checkpoint: CheckpointSnapshot) -> UntrackedManifest {
        loadUntrackedManifestStrict(for: checkpoint) ?? UntrackedManifest(untrackedFiles: [])
    }

    private func persistSnapshot(_ snapshot: CheckpointSnapshot, into turnDir: URL) throws {
        let url = turnDir.appendingPathComponent("snapshot.json", isDirectory: false)
        let data = try encoder.encode(snapshot)
        try data.write(to: url, options: .atomic)
    }

    private func pruneEmptyParentDirectories(startingAt dir: URL, stopAt root: URL) {
        let fm = FileManager.default
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        var current = dir.standardizedFileURL.resolvingSymlinksInPath()
        while current.path.hasPrefix(canonicalRoot + "/") && current.path != canonicalRoot {
            guard let contents = try? fm.contentsOfDirectory(atPath: current.path), contents.isEmpty else {
                break
            }
            try? fm.removeItem(at: current)
            current = current.deletingLastPathComponent()
        }
    }

    private struct ParsedNameStatusEntry {
        var statusCode: String
        var path: String
        var oldPath: String?
    }

    private static func parseNameStatusNullSeparated(_ data: Data) -> [ParsedNameStatusEntry] {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        var entries: [ParsedNameStatusEntry] = []
        var i = 0
        while i < tokens.count {
            let rawStatus = tokens[i]
            i += 1
            if rawStatus.isEmpty { continue }
            let code = String(rawStatus.prefix(1)).uppercased()
            if code == "R" || code == "C" {
                guard i + 1 < tokens.count else { break }
                let oldPath = tokens[i]
                let newPath = tokens[i + 1]
                i += 2
                guard !newPath.isEmpty else { continue }
                entries.append(ParsedNameStatusEntry(
                    statusCode: code == "R" ? "R" : "A",
                    path: newPath,
                    oldPath: code == "R" ? oldPath : nil
                ))
            } else {
                guard i < tokens.count else { break }
                let path = tokens[i]
                i += 1
                guard !path.isEmpty else { continue }
                entries.append(ParsedNameStatusEntry(statusCode: code, path: path, oldPath: nil))
            }
        }
        return entries
    }

    private static func parseNumstatNullSeparated(_ data: Data) -> [String: (additions: Int, deletions: Int, oldPath: String?)] {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        var map: [String: (additions: Int, deletions: Int, oldPath: String?)] = [:]
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            i += 1
            if token.isEmpty { continue }
            let parts = token.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let adds = Int(parts[0]) ?? 0
            let dels = Int(parts[1]) ?? 0
            let pathPart = String(parts[2])
            if pathPart.isEmpty {
                guard i + 1 < tokens.count else { break }
                let oldPath = tokens[i]
                let newPath = tokens[i + 1]
                i += 2
                if !newPath.isEmpty {
                    map[newPath] = (adds, dels, oldPath)
                }
            } else {
                map[pathPart] = (adds, dels, nil)
            }
        }
        return map
    }

    private static func countTextLines(at url: URL) -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.intValue <= 5 * 1024 * 1024,
              let data = try? Data(contentsOf: url),
              !data.contains(0),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return 0
        }
        var lines = text.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) }
        if !text.hasSuffix("\n") {
            lines += 1
        }
        return lines
    }
}
