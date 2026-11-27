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

        let treeOID = try await captureTrackedTreeOID(in: resolvedRoot, headOID: effectiveHead)
        let untrackedPaths = try await listUntrackedPaths(in: resolvedRoot)
        let manifestURL = try backupUntrackedFiles(untrackedPaths, from: resolvedRoot, into: turnDir)

        let snapshot = CheckpointSnapshot(
            threadID: threadID,
            turnID: turnID,
            repoRootPath: resolvedRoot.standardizedFileURL.path,
            headOID: effectiveHead,
            treeOID: treeOID,
            untrackedPatchPath: manifestURL.path,
            modifiedFileCount: modifiedCount
        )
        try persistSnapshot(snapshot, into: turnDir)
        snapshotsByTurnID[turnID] = snapshot
        return snapshot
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

    // MARK: - Private Helpers

    private func checkpointDirectory(threadID: UUID, turnID: UUID) -> URL {
        storageRootURL
            .appendingPathComponent(threadID.uuidString, isDirectory: true)
            .appendingPathComponent(turnID.uuidString, isDirectory: true)
    }

    private func captureTrackedTreeOID(in repoRoot: URL, headOID: String?) async throws -> String {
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

        if FileManager.default.fileExists(atPath: tempIndexURL.path) {
            _ = try await Git.run(["add", "-u"], in: repoRoot, environment: env)
            let tree = try await Git.runString(["write-tree"], in: repoRoot, environment: env)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return tree.isEmpty ? Git.emptyTree : tree
        }
        return Git.emptyTree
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
