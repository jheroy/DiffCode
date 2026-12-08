import Foundation

/// Replaces one hunk of a file with what the base revision had there.
///
/// Works on the bytes of the two files rather than on decoded text, so the lines that are not
/// touched keep their encoding, line endings and trailing-newline state exactly.
enum HunkPatch {
    /// The byte range of every line, terminator included. Lines end at `\n`, as in `TextCodec.splitLines`.
    static func lineRanges(_ data: Data) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            ranges.reserveCapacity(bytes.count / 32 + 1)
            var start = 0
            for index in 0..<bytes.count where bytes[index] == 0x0A {
                ranges.append(start..<(index + 1))
                start = index + 1
            }
            if start < bytes.count { ranges.append(start..<bytes.count) }
        }
        return ranges
    }

    static func isUTF16(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
    }

    /// `new` with the lines of `hunk` put back the way they are in `old`.
    /// Returns nil when the hunk does not fit the two files.
    static func revert(_ hunk: Hunk, old: Data, new: Data) -> Data? {
        guard !isUTF16(old), !isUTF16(new) else { return nil }
        let oldLines = lineRanges(old), newLines = lineRanges(new)
        guard hunk.leftStart >= 0, hunk.leftCount >= 0, hunk.rightStart >= 0, hunk.rightCount >= 0,
              hunk.leftStart + hunk.leftCount <= oldLines.count,
              hunk.rightStart + hunk.rightCount <= newLines.count else { return nil }

        func bytes(_ data: Data, _ lines: [Range<Int>], _ range: Range<Int>) -> Data {
            guard !range.isEmpty else { return Data() }
            let from = lines[range.lowerBound].lowerBound, to = lines[range.upperBound - 1].upperBound
            return data.subdata(in: (data.startIndex + from)..<(data.startIndex + to))
        }
        var head = bytes(new, newLines, 0..<hunk.rightStart)
        var middle = bytes(old, oldLines, hunk.leftStart..<(hunk.leftStart + hunk.leftCount))
        let tail = bytes(new, newLines, (hunk.rightStart + hunk.rightCount)..<newLines.count)

        // Only the last line of a file may lack its newline. A piece that is no longer last gets one,
        // in the style of the file it is joined to.
        let crlf = Data([0x0D, 0x0A])
        let usesCRLF = new.range(of: crlf) != nil || (!new.contains(0x0A) && old.range(of: crlf) != nil)
        let newline: [UInt8] = usesCRLF ? [0x0D, 0x0A] : [0x0A]
        if !head.isEmpty, head.last != 0x0A, !(middle.isEmpty && tail.isEmpty) { head.append(contentsOf: newline) }
        if !middle.isEmpty, middle.last != 0x0A, !tail.isEmpty { middle.append(contentsOf: newline) }
        return head + middle + tail
    }
}

/// The few things Dif does to a working tree: roll changes back, move new files to the Trash,
/// and take either back. Everything else about the repository is read-only.
enum WorkingTree {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Enough of a file's state to tell whether anything touched it since.
    struct Stamp: Equatable {
        var size: Int64
        var modified: Date
    }

    struct Entry {
        var path: String
        /// Where the earlier contents are kept; nil when there was no file.
        var backup: URL?
        /// `backup` is the file itself, moved to the Trash: undoing moves it back.
        var moved = false
        /// What the operation left at `path`; nil when it left nothing.
        var after: Stamp?
    }

    /// What one operation changed, kept so that it can be undone.
    struct Record {
        var root: URL
        var entries: [Entry] = []
        /// Paths to stage again when undoing: those that were staged as new or renamed files.
        var restagePresent: [String] = []
        /// The old names of renames, staged as deleted again when undoing.
        var restageAbsent: [String] = []
        /// Where this record's copies live.
        var directory: URL?

        func discard() {
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    enum HunkResult {
        case reverted(Record)
        /// The file is no longer what the diff on screen was made from; nothing was changed.
        case stale
    }

    private static let backupRoot = DiffLoader.scratchDirectory.appendingPathComponent("undo")

    static func makeBackupDirectory() throws -> URL {
        let directory = backupRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Does not follow symbolic links: a link is a file in its own right here.
    static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                     modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    /// Splits `paths` into command-line-safe batches (~60 KB per batch) and runs `body` for each non-empty batch.
    private static func forEachPathBatch(_ paths: [String], _ body: ([String]) async throws -> Void) async rethrows {
        var batch: [String] = []
        var bytes = 0
        for path in paths {
            batch.append(path)
            bytes += path.utf8.count + 1
            if bytes > 60_000 {
                try await body(batch)
                batch = []
                bytes = 0
            }
        }
        if !batch.isEmpty { try await body(batch) }
    }

    /// Runs `git <arguments> -- <paths>` in as many batches as the command line needs. Paths are taken literally:
    /// a file called `*.kt` names itself, not every Kotlin file.
    /// - Parameter environment: added to git's own (`GIT_INDEX_FILE`, for an index of DiffCode's own).
    static func git(_ arguments: [String], paths: [String], in root: URL, environment: [String: String] = [:]) async throws {
        try await forEachPathBatch(paths) { batch in
            _ = try await Git.run(["--literal-pathspecs"] + arguments + ["--"] + batch, in: root, environment: environment)
        }
    }

    /// Normalizes a repo-relative pathspec (stripping redundant `.` segments and duplicate/trailing `/`)
    /// so it can be matched against git's canonical `-z` output paths.
    private static func normalizeRelativePath(_ raw: String) -> String {
        guard !raw.hasPrefix("/") else {
            var trimmed = raw
            while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
            return trimmed
        }
        let segments = raw.split(separator: "/", omittingEmptySubsequences: true)
        if segments.contains("..") {
            var trimmed = raw
            while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
            return trimmed
        }
        let cleaned = segments.filter { $0 != "." }
        return cleaned.isEmpty ? "." : cleaned.joined(separator: "/")
    }

    /// All ancestor directory prefixes of canonical repo-relative file paths (e.g. `"a/b/c.swift"` → `"a"`, `"a/b"`).
    private static func ancestorDirectories(of paths: Set<String>) -> Set<String> {
        var dirs = Set<String>()
        for path in paths {
            var idx = path.startIndex
            while let slash = path[idx...].firstIndex(of: "/") {
                dirs.insert(String(path[..<slash]))
                idx = path.index(after: slash)
            }
        }
        return dirs
    }

    /// Whether `path` (which may be non-canonical like `./src/A.kt` or a directory like `src/`) matches any canonical
    /// file path in `matched`.
    private static func matchesNormalizedPath(_ path: String, in matched: Set<String>, ancestorDirs: Set<String>) -> Bool {
        let normalized = normalizeRelativePath(path)
        if normalized == "." { return !matched.isEmpty }
        return matched.contains(normalized) || ancestorDirs.contains(normalized)
    }

    /// Which of `paths` exist in the index (at any stage, including unmerged entries).
    /// Propagates real git/index failures and task cancellation instead of silently returning an empty set.
    static func pathsInIndex(_ paths: [String], in root: URL, environment: [String: String] = [:]) async throws -> Set<String> {
        var found = Set<String>()
        try await forEachPathBatch(paths) { batch in
            let data = try await Git.run(["--literal-pathspecs", "ls-files", "-z", "--"] + batch,
                                         in: root, environment: environment)
            for name in data.split(separator: 0, omittingEmptySubsequences: true) {
                found.insert(String(decoding: name, as: UTF8.self))
            }
        }
        return found
    }

    /// Which of `paths` appear in the staged diff (`git diff --cached --no-renames`), including already-staged
    /// deletions and staged-rename old paths.
    static func stagedDiffPaths(_ paths: [String], in root: URL, environment: [String: String] = [:]) async throws -> Set<String> {
        var found = Set<String>()
        try await forEachPathBatch(paths) { batch in
            let data = try await Git.run(["--literal-pathspecs", "diff", "--cached", "--no-renames", "--name-only", "-z", "--"] + batch,
                                         in: root, environment: environment)
            for name in data.split(separator: 0, omittingEmptySubsequences: true) {
                found.insert(String(decoding: name, as: UTF8.self))
            }
        }
        return found
    }

    /// Returns the subset of `paths` that `git add -A -- <paths>` can match: paths present on disk
    /// (without following symlinks) or still present in the index (including non-canonical relative paths
    /// and deleted directories whose files remain indexed).
    /// Already-staged deletions (`D `) and staged-rename old paths exist in neither place, so passing
    /// them to `git add -A -- <path>` fails with `pathspec ... did not match any files`.
    static func stageablePaths(_ paths: [String], in root: URL, environment: [String: String] = [:]) async throws -> [String] {
        guard !paths.isEmpty else { return [] }
        var seen = Set<String>()
        var uniquePaths: [String] = []
        var onDisk = Set<String>()
        var missingFromDisk: [String] = []
        for path in paths where seen.insert(path).inserted {
            uniquePaths.append(path)
            if stamp(root.appendingPathComponent(path)) != nil {
                onDisk.insert(path)
            } else {
                missingFromDisk.append(path)
            }
        }
        guard !missingFromDisk.isEmpty else { return uniquePaths }
        let indexed = try await pathsInIndex(missingFromDisk, in: root, environment: environment)
        let indexedDirs = ancestorDirectories(of: indexed)
        return uniquePaths.filter {
            onDisk.contains($0) || matchesNormalizedPath($0, in: indexed, ancestorDirs: indexedDirs)
        }
    }

    /// Among `requested` paths excluded from `stageable`, returns those that also do not match any staged change
    /// (i.e. genuinely invalid/non-existent pathspecs rather than already-staged deletions or rename old paths).
    static func invalidPathsNotInStagedDiff(
        from requested: [String],
        stageable: [String],
        in root: URL,
        environment: [String: String] = [:]
    ) async throws -> [String] {
        let stageableSet = Set(stageable)
        var seen = Set<String>()
        let dropped = requested.filter { seen.insert($0).inserted && !stageableSet.contains($0) }
        guard !dropped.isEmpty else { return [] }
        let staged = try await stagedDiffPaths(dropped, in: root, environment: environment)
        let stagedDirs = ancestorDirectories(of: staged)
        return dropped.filter { !matchesNormalizedPath($0, in: staged, ancestorDirs: stagedDirs) }
    }

    /// Which of `paths` HEAD has. Asked just before acting, because the list on screen may be a moment old
    /// and "added" or "untracked" is only safe to act on while it is still true.
    private static func pathsInHead(_ paths: [String], in root: URL) async -> Set<String> {
        var found = Set<String>()
        await forEachPathBatch(paths) { batch in
            // Fails in a repository with no commits yet, where HEAD has nothing.
            if let data = try? await Git.run(["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] + batch, in: root) {
                for name in data.split(separator: 0, omittingEmptySubsequences: true) {
                    found.insert(String(decoding: name, as: UTF8.self))
                }
            }
        }
        return found
    }

    // MARK: Rollback

    /// Puts `changes` back to what HEAD has. Files HEAD does not have (added, never committed) are taken
    /// out of the index and left on disk, as Android Studio does; untracked files and submodules are not touched.
    ///
    /// Throws when nothing could be done. If git fails part of the way, what was done is returned
    /// together with the error, so that it can still be undone.
    static func rollback(_ changes: [FileChange], in root: URL) async throws -> (record: Record, failure: Error?) {
        let fm = FileManager.default
        let targets = changes.filter { $0.kind != .untracked && !$0.isSubmodule }
        guard !targets.isEmpty else {
            throw Failure(message: L("Nothing here can be rolled back.", "这里没有可以回滚的内容。"))
        }
        let inHead = await pathsInHead(targets.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }, in: root)

        var restore: [String] = []   // brought back from HEAD, in the index and on disk
        var unstage: [String] = []   // taken out of the index, left on disk
        var remove: [String] = []    // files that go away: the new name of a rename
        var record = Record(root: root)
        for change in targets {
            if let old = change.oldPath, change.kind == .renamed, inHead.contains(old) {
                restore.append(old)
                record.restageAbsent.append(old)
                if inHead.contains(change.path) {
                    restore.append(change.path)
                } else {
                    unstage.append(change.path)
                    remove.append(change.path)
                    record.restagePresent.append(change.path)
                }
            } else if inHead.contains(change.path) {
                restore.append(change.path)
            } else {
                unstage.append(change.path)
                record.restagePresent.append(change.path)
            }
        }

        // Keep a copy of everything about to be overwritten or removed.
        let directory = try makeBackupDirectory()
        record.directory = directory
        for (index, path) in (restore + remove).enumerated() {
            let url = root.appendingPathComponent(path)
            var backup: URL?
            if stamp(url) != nil {
                let copy = directory.appendingPathComponent(String(index))
                try fm.copyItem(at: url, to: copy)
                backup = copy
            }
            record.entries.append(Entry(path: path, backup: backup))
        }

        var failure: Error?
        do {
            try await git(["checkout", "HEAD"], paths: restore, in: root)
            try await git(["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: unstage, in: root)
            for path in remove { try fm.removeItem(at: root.appendingPathComponent(path)) }
        } catch {
            failure = error
        }
        for index in record.entries.indices {
            record.entries[index].after = stamp(root.appendingPathComponent(record.entries[index].path))
        }
        return (record, failure)
    }

    // MARK: One hunk

    /// Puts one hunk of a working-tree file back to the base revision's lines.
    ///
    /// `expectedLeft` and `expectedRight` are the two sides of the diff as shown. If either file reads
    /// differently now, nothing is written and `.stale` is returned, so a click never lands on lines
    /// other than the ones that were on screen.
    static func revertHunk(request: DiffRequest, hunk: Hunk, expectedLeft: [String], expectedRight: [String]) async throws -> HunkResult {
        guard case .worktree(let base) = request.source else {
            throw Failure(message: L("Only local changes can be rolled back.", "只有本地变更可以回滚。"))
        }
        let fm = FileManager.default
        let root = request.root
        let url = root.appendingPathComponent(request.path)
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let new = try? Data(contentsOf: url),
              let old = await Git.blob(rev: base, path: request.oldPath ?? request.path, in: root) else { return .stale }
        if HunkPatch.isUTF16(old) || HunkPatch.isUTF16(new) {
            throw Failure(message: L("UTF-16 files can only be rolled back as a whole.", "UTF-16 文件只能整个回滚。"))
        }
        guard TextCodec.splitLines(TextCodec.decode(old)) == expectedLeft,
              TextCodec.splitLines(TextCodec.decode(new)) == expectedRight,
              HunkPatch.lineRanges(old).count == expectedLeft.count,
              HunkPatch.lineRanges(new).count == expectedRight.count,
              let result = HunkPatch.revert(hunk, old: old, new: new), result != new else { return .stale }

        let directory = try makeBackupDirectory()
        let copy = directory.appendingPathComponent("0")
        try fm.copyItem(at: url, to: copy)
        var record = Record(root: root, entries: [Entry(path: request.path, backup: copy)], directory: directory)

        // Written in place: the file keeps its permissions, and whatever is watching it sees an edit, not a replacement.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: result)
        try handle.close()

        // With the last hunk gone the file is HEAD's again; drop anything still staged for it, so it leaves the list.
        if result == old, request.oldPath == nil, base == "HEAD" {
            try? await git(["checkout", "HEAD"], paths: [request.path], in: root)
        }
        record.entries[0].after = stamp(url)
        return .reverted(record)
    }

    // MARK: Delete

    /// Moves new files (untracked, or added and never committed) to the Trash.
    /// Returns what was moved and the paths that could not be.
    static func trash(_ changes: [FileChange], in root: URL) async throws -> (record: Record, failed: [String]) {
        let fm = FileManager.default
        let candidates = changes.filter { $0.kind == .untracked || $0.kind == .added }
        // A file that has been committed in the meantime is no longer a new file; it stays.
        let inHead = await pathsInHead(candidates.map(\.path), in: root)
        let targets = candidates.filter { !inHead.contains($0.path) }
        var failed = candidates.filter { inHead.contains($0.path) }.map(\.path)
        var record = Record(root: root)
        let staged = targets.filter { $0.kind == .added }.map(\.path)
        try await git(["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: staged, in: root)
        record.restagePresent = staged

        for change in targets {
            let url = root.appendingPathComponent(change.path)
            guard stamp(url) != nil else { continue }
            do {
                var resulting: NSURL?
                try fm.trashItem(at: url, resultingItemURL: &resulting)
                record.entries.append(Entry(path: change.path, backup: resulting as URL?, moved: true))
            } catch {
                failed.append(change.path)
            }
        }
        return (record, failed)
    }

    /// Collapses nested paths so deleting a parent directory does not also attempt to trash its descendants separately.
    static func deduplicatedTrashTargets(_ targets: [(path: String, isDirectory: Bool)]) -> [(path: String, isDirectory: Bool)] {
        var normalized: [(path: String, isDirectory: Bool)] = []
        var seen = Set<String>()
        for raw in targets {
            let trimmed = raw.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmed.isEmpty,
                  trimmed != ".git",
                  !trimmed.hasPrefix(".git/") else { continue }
            let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { continue }
            if seen.insert(trimmed).inserted {
                normalized.append((path: trimmed, isDirectory: raw.isDirectory))
            }
        }
        let dirPaths = normalized.filter(\.isDirectory).map(\.path)
        return normalized.filter { item in
            !dirPaths.contains { dir in
                dir != item.path && item.path.hasPrefix(dir + "/")
            }
        }
    }

    /// Moves arbitrary working-tree files or directories to the Trash so they can be recovered from Trash or via `⌘Z`.
    static func trashPaths(_ targets: [(path: String, isDirectory: Bool)], in root: URL) async throws -> (record: Record, failed: [String]) {
        let fm = FileManager.default
        let resolvedTargets = deduplicatedTrashTargets(targets)
        var record = Record(root: root)
        var failed: [String] = []

        var indexedPaths: [String] = []
        await forEachPathBatch(resolvedTargets.map(\.path)) { batch in
            if let data = try? await Git.run(["--literal-pathspecs", "ls-files", "-z", "--"] + batch, in: root) {
                for raw in data.split(separator: 0, omittingEmptySubsequences: true) {
                    indexedPaths.append(String(decoding: raw, as: UTF8.self))
                }
            }
        }
        if !indexedPaths.isEmpty {
            let inHead = await pathsInHead(indexedPaths, in: root)
            let stagedOnly = indexedPaths.filter { !inHead.contains($0) }
            if !stagedOnly.isEmpty {
                try await git(["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: stagedOnly, in: root)
                record.restagePresent = stagedOnly
            }
        }

        for target in resolvedTargets {
            let url = root.appendingPathComponent(target.path)
            guard stamp(url) != nil else { continue }
            do {
                var resulting: NSURL?
                try fm.trashItem(at: url, resultingItemURL: &resulting)
                record.entries.append(Entry(path: target.path, backup: resulting as URL?, moved: true))
            } catch {
                failed.append(target.path)
            }
        }
        return (record, failed)
    }

    // MARK: Undo

    /// Takes an operation back. A file that has changed since the operation is left as it is and counted as skipped.
    /// Returns the new stamp of every restored path (nil where the file is gone again).
    static func undo(_ record: Record) async -> (restored: [String: Stamp?], skipped: Int) {
        let fm = FileManager.default
        var restored: [String: Stamp?] = [:]
        var skipped = 0
        for entry in record.entries {
            let url = record.root.appendingPathComponent(entry.path)
            guard stamp(url) == entry.after else {
                skipped += 1
                continue
            }
            do {
                if entry.moved {
                    guard let backup = entry.backup, stamp(backup) != nil else {
                        skipped += 1
                        continue
                    }
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: backup, to: url)
                } else {
                    if entry.after != nil { try fm.removeItem(at: url) }
                    if let backup = entry.backup {
                        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.copyItem(at: backup, to: url)
                        // A copy keeps the old modification time; build tools need to see that the file changed.
                        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                    }
                }
                restored[entry.path] = .some(stamp(url))
            } catch {
                skipped += 1
            }
        }
        let present = record.restagePresent.filter { stamp(record.root.appendingPathComponent($0)) != nil }
        let absent = record.restageAbsent.filter { stamp(record.root.appendingPathComponent($0)) == nil }
        let indexedAbsent: [String]
        if absent.isEmpty {
            indexedAbsent = []
        } else if let indexed = try? await pathsInIndex(absent, in: record.root) {
            let indexedDirs = ancestorDirectories(of: indexed)
            indexedAbsent = absent.filter { matchesNormalizedPath($0, in: indexed, ancestorDirs: indexedDirs) }
        } else {
            indexedAbsent = []
        }
        try? await git(["add", "-A"], paths: present + indexedAbsent, in: record.root)
        return (restored, skipped)
    }
}
