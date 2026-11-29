import Foundation

/// Captures and restores lightweight pre-turn repository snapshots using an isolated temporary Git index
/// (`GIT_INDEX_FILE`) plus verbatim backups of non-ignored untracked files, never modifying the user's real index.
actor CheckpointService {
    static let shared = CheckpointService()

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

    private struct UntrackedManifest: Codable {
        var version: Int = 1
        var untrackedFiles: [String]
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
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("checkpoints", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("checkpoints", isDirectory: true)
    }

    let storageRootURL: URL
    private var snapshotsByTurnID: [UUID: CheckpointSnapshot] = [:]

    init(storageRootURL: URL = CheckpointService.defaultRootURL) {
        self.storageRootURL = storageRootURL
    }

    /// Captures a pre-turn snapshot of tracked working-tree contents (via `GIT_INDEX_FILE` + `git write-tree`)
    /// and all non-ignored untracked files under `~/Library/Application Support/DiffCode/checkpoints/<threadId>/<turnId>/`.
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
            hasUntracked: !untrackedPaths.isEmpty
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
        snapshotsByTurnID[turnID] = snapshot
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

        let prevUntracked = untrackedFiles(for: preSnapshot)
        let hasUntrackedChanges = hasTrackedChanges
            || Set(currentUntracked) != Set(prevUntracked)
            || untrackedContentsDiffer(currentUntracked, since: preSnapshot, repoRoot: repoRoot)

        if !hasTrackedChanges && !hasUntrackedChanges {
            return .unchanged
        }

        let headOID = try? await Git.runString(["rev-parse", "--verify", "HEAD"], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHead = (headOID?.isEmpty == true) ? nil : headOID
        guard let treeOIDs = try? await captureTreeOIDs(
            in: repoRoot,
            headOID: effectiveHead,
            hasUntracked: !currentUntracked.isEmpty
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
            return cached
        }
        let fileURL = checkpointDirectory(threadID: threadID, turnID: turnID)
            .appendingPathComponent("snapshot.json", isDirectory: false)
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? Self.makeDecoder().encodeCheck(data: data) else {
            return nil
        }
        snapshotsByTurnID[turnID] = decoded
        return decoded
    }

    /// Restores tracked and untracked files in `checkpoint.repoRootPath` to the exact pre-turn state
    /// without altering the user's real Git index for pre-existing tracked paths.
    func rollback(checkpoint: CheckpointSnapshot) async throws {
        let repoRoot = URL(fileURLWithPath: checkpoint.repoRootPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: repoRoot.path) else {
            throw Failure.notAGitRepository(checkpoint.repoRootPath)
        }
        guard let treeOID = checkpoint.treeOID, !treeOID.isEmpty else {
            throw Failure.invalidSnapshot("Missing treeOID")
        }

        let expectedTrackedPaths = try await treePaths(treeOID: treeOID, in: repoRoot)
        let manifest = loadUntrackedManifest(for: checkpoint)
        let expectedUntrackedPaths = Set(manifest.untrackedFiles)
        let allExpectedPaths = expectedTrackedPaths.union(expectedUntrackedPaths)

        // Remove newly created tracked or untracked non-ignored files that did not exist at capture time.
        let currentTracked = try await listTrackedPaths(in: repoRoot)
        let currentUntracked = try await listUntrackedPaths(in: repoRoot)
        let fm = FileManager.default

        for path in currentUntracked where !allExpectedPaths.contains(path) {
            let fileURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            try? fm.removeItem(at: fileURL)
            pruneEmptyParentDirectories(startingAt: fileURL.deletingLastPathComponent(), stopAt: repoRoot)
        }

        var newlyStagedPaths: [String] = []
        for path in currentTracked where !expectedTrackedPaths.contains(path) {
            if !expectedUntrackedPaths.contains(path) {
                let fileURL = repoRoot.appendingPathComponent(path, isDirectory: false)
                try? fm.removeItem(at: fileURL)
                pruneEmptyParentDirectories(startingAt: fileURL.deletingLastPathComponent(), stopAt: repoRoot)
            }
            newlyStagedPaths.append(path)
        }

        if !newlyStagedPaths.isEmpty {
            for batch in newlyStagedPaths.chunked(into: 200) {
                _ = try? await Git.run(["rm", "-f", "--cached", "--quiet", "--"] + batch, in: repoRoot)
            }
        }

        // Remove any tracked files that were previously deleted before the turn if they reappeared.
        if treeOID != Git.emptyTree {
            let tempIndexURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("dif-ckpt-restore-\(UUID().uuidString).idx", isDirectory: false)
            defer { try? FileManager.default.removeItem(at: tempIndexURL) }

            let env = ["GIT_INDEX_FILE": tempIndexURL.path]
            _ = try await Git.run(["read-tree", treeOID], in: repoRoot, environment: env)
            _ = try await Git.run(["checkout-index", "-a", "-f"], in: repoRoot, environment: env)
        }

        // Restore pre-turn untracked files verbatim from backup.
        let turnDir = checkpointDirectory(threadID: checkpoint.threadID, turnID: checkpoint.turnID)
        let untrackedBackupRoot = turnDir.appendingPathComponent("untracked", isDirectory: true)
        for relativePath in manifest.untrackedFiles {
            let backupURL = untrackedBackupRoot.appendingPathComponent(relativePath, isDirectory: false)
            let destURL = repoRoot.appendingPathComponent(relativePath, isDirectory: false)
            guard fm.fileExists(atPath: backupURL.path) else { continue }
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: backupURL, to: destURL)
        }
    }

    func deleteCheckpoint(threadID: UUID, turnID: UUID) {
        snapshotsByTurnID.removeValue(forKey: turnID)
        let dir = checkpointDirectory(threadID: threadID, turnID: turnID)
        try? FileManager.default.removeItem(at: dir)
    }

    func deleteCheckpoints(forThreadID threadID: UUID) {
        snapshotsByTurnID = snapshotsByTurnID.filter { $0.value.threadID != threadID }
        let dir = storageRootURL.appendingPathComponent(threadID.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    func untrackedFiles(for checkpoint: CheckpointSnapshot) -> [String] {
        loadUntrackedManifest(for: checkpoint).untrackedFiles
    }

    /// Computes per-file diff statistics between `fromOID` and `toOID` (or the live working tree when `toOID == nil`),
    /// including newly created non-ignored untracked files when `toOID == nil`.
    func changedFiles(
        fromOID: String,
        toOID: String?,
        untrackedBefore: [String],
        repoRoot: URL
    ) async -> [TurnChangedFile] {
        guard !fromOID.isEmpty,
              let resolvedRoot = await Git.repositoryRoot(for: repoRoot) else {
            return []
        }

        var nameStatusArgs = ["diff", "--name-status", "-z", "-M", fromOID]
        var numstatArgs = ["diff", "--numstat", "-z", "-M", fromOID]
        if let toOID, !toOID.isEmpty {
            nameStatusArgs.append(toOID)
            numstatArgs.append(toOID)
        }

        let nameStatusData = (try? await Git.run(nameStatusArgs, in: resolvedRoot)) ?? Data()
        let numstatData = (try? await Git.run(numstatArgs, in: resolvedRoot)) ?? Data()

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
            let currentUntracked = (try? await listUntrackedPaths(in: resolvedRoot)) ?? []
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

        let hasFullSnapshots = (prevSnapshot.fullTreeOID?.isEmpty == false) && (nextSnapshot.fullTreeOID?.isEmpty == false)
        let fromOID = hasFullSnapshots ? prevSnapshot.fullTreeOID! : trackedFromOID
        let toOID = hasFullSnapshots ? nextSnapshot.fullTreeOID! : trackedToOID

        var files = await changedFiles(
            fromOID: fromOID,
            toOID: toOID,
            untrackedBefore: prevUntracked,
            repoRoot: repoRoot
        )
        let nextUntracked = untrackedFiles(for: nextSnapshot)
        let prevSet = Set(prevUntracked)
        let nextSet = Set(nextUntracked)

        if hasFullSnapshots {
            for idx in files.indices {
                let path = files[idx].path
                if nextSet.contains(path) && !prevSet.contains(path) && files[idx].statusCode.uppercased() == "A" {
                    files[idx].isUntracked = true
                }
            }
            return files.sorted { $0.path < $1.path }
        }

        var seen = Set(files.map(\.path))
        let backupRoot = checkpointDirectory(threadID: nextSnapshot.threadID, turnID: nextSnapshot.turnID)
            .appendingPathComponent("untracked", isDirectory: true)

        for path in nextUntracked where !prevSet.contains(path) && !seen.contains(path) {
            seen.insert(path)
            let backupURL = backupRoot.appendingPathComponent(path, isDirectory: false)
            let liveURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            let lineCount = FileManager.default.fileExists(atPath: backupURL.path)
                ? Self.countTextLines(at: backupURL)
                : Self.countTextLines(at: liveURL)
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

    /// Computes changed files between `prevSnapshot` and an immediate `PostTurnTreeSnapshot`,
    /// freezing `toTreeOID` so later edits by other sessions never pollute this turn's diff.
    func changedFiles(
        from prevSnapshot: CheckpointSnapshot,
        toPostTurn post: PostTurnTreeSnapshot
    ) async -> [TurnChangedFile] {
        guard let trackedFromOID = prevSnapshot.treeOID, !trackedFromOID.isEmpty else { return [] }
        let repoRoot = URL(fileURLWithPath: prevSnapshot.repoRootPath, isDirectory: true)
        let prevUntracked = untrackedFiles(for: prevSnapshot)
        let hasFullSnapshots = (prevSnapshot.fullTreeOID?.isEmpty == false) && !post.fullTreeOID.isEmpty
        let fromOID = hasFullSnapshots ? prevSnapshot.fullTreeOID! : trackedFromOID
        let toOID = hasFullSnapshots ? post.fullTreeOID : post.trackedTreeOID

        var files = await changedFiles(
            fromOID: fromOID,
            toOID: toOID,
            untrackedBefore: prevUntracked,
            repoRoot: repoRoot
        )
        let prevSet = Set(prevUntracked)
        let nextSet = Set(post.untrackedFiles)
        if hasFullSnapshots {
            for idx in files.indices {
                let path = files[idx].path
                if nextSet.contains(path) && !prevSet.contains(path) && files[idx].statusCode.uppercased() == "A" {
                    files[idx].isUntracked = true
                }
            }
            return files.sorted { $0.path < $1.path }
        }
        var seen = Set(files.map(\.path))
        for path in post.untrackedFiles where !prevSet.contains(path) && !seen.contains(path) {
            seen.insert(path)
            let liveURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            files.append(TurnChangedFile(
                path: path,
                oldPath: nil,
                statusCode: "A",
                additions: Self.countTextLines(at: liveURL),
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

    // MARK: - Private Helpers

    private func checkpointDirectory(threadID: UUID, turnID: UUID) -> URL {
        storageRootURL
            .appendingPathComponent(threadID.uuidString, isDirectory: true)
            .appendingPathComponent(turnID.uuidString, isDirectory: true)
    }

    private func captureTreeOIDs(
        in repoRoot: URL,
        headOID: String?,
        hasUntracked: Bool
    ) async throws -> (trackedTreeOID: String, fullTreeOID: String) {
        let tempIndexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-ckpt-cap-\(UUID().uuidString).idx", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: tempIndexURL) }

        let env = ["GIT_INDEX_FILE": tempIndexURL.path]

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

        guard hasUntracked else {
            return (trackedTreeOID, trackedTreeOID)
        }

        _ = try await Git.run(["add", "-A"], in: repoRoot, environment: env)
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
        for path in paths {
            let sourceURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            // Use attributesOfItem (does not follow symlinks) so a symlinked external directory is never traversed.
            guard let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
                  let fileType = attrs[.type] as? FileAttributeType,
                  fileType == .typeRegular || fileType == .typeSymbolicLink else {
                continue
            }
            let destURL = backupRoot.appendingPathComponent(path, isDirectory: false)
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: sourceURL, to: destURL)
            backedUp.append(path)
        }

        let manifestURL = turnDir.appendingPathComponent("untracked-manifest.json", isDirectory: false)
        let manifestData = try Self.makeEncoder().encode(UntrackedManifest(untrackedFiles: backedUp))
        try manifestData.write(to: manifestURL, options: .atomic)
        return manifestURL
    }

    private func untrackedContentsDiffer(
        _ paths: [String],
        since preSnapshot: CheckpointSnapshot,
        repoRoot: URL
    ) -> Bool {
        guard !paths.isEmpty else { return false }
        guard paths.count <= 200 else { return true }
        let fm = FileManager.default
        let backupRoot = checkpointDirectory(threadID: preSnapshot.threadID, turnID: preSnapshot.turnID)
            .appendingPathComponent("untracked", isDirectory: true)
        for path in paths {
            let liveURL = repoRoot.appendingPathComponent(path, isDirectory: false)
            let backupURL = backupRoot.appendingPathComponent(path, isDirectory: false)
            guard let liveAttrs = try? fm.attributesOfItem(atPath: liveURL.path),
                  let backupAttrs = try? fm.attributesOfItem(atPath: backupURL.path),
                  let liveSize = (liveAttrs[.size] as? NSNumber)?.int64Value,
                  let backupSize = (backupAttrs[.size] as? NSNumber)?.int64Value,
                  liveSize == backupSize else {
                return true
            }
            guard liveSize <= 5 * 1024 * 1024,
                  let liveData = try? Data(contentsOf: liveURL),
                  let backupData = try? Data(contentsOf: backupURL),
                  liveData == backupData else {
                return true
            }
        }
        return false
    }

    private func loadUntrackedManifest(for checkpoint: CheckpointSnapshot) -> UntrackedManifest {
        if let manifestPath = checkpoint.untrackedPatchPath,
           let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
           let decoded = try? Self.makeDecoder().decode(UntrackedManifest.self, from: data) {
            return decoded
        }
        return UntrackedManifest(untrackedFiles: [])
    }

    private func persistSnapshot(_ snapshot: CheckpointSnapshot, into turnDir: URL) throws {
        let url = turnDir.appendingPathComponent("snapshot.json", isDirectory: false)
        let data = try Self.makeEncoder().encode(snapshot)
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

private extension JSONDecoder {
    func encodeCheck(data: Data) throws -> CheckpointSnapshot {
        try decode(CheckpointSnapshot.self, from: data)
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return isEmpty ? [] : [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
