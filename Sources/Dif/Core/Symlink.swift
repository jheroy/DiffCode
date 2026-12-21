import Darwin
import Foundation

/// What a symbolic link currently points to on disk.
enum SymlinkTargetKind: String, Hashable, Codable, Sendable {
    case directory
    case file
    case broken
}

/// Metadata for a symbolic link entry in the working tree.
struct SymlinkInfo: Hashable, Codable, Sendable {
    var target: String
    var targetKind: SymlinkTargetKind

    var isDirectory: Bool { targetKind == .directory }
    var isFile: Bool { targetKind == .file }
    var isBroken: Bool { targetKind == .broken }
}

/// Helpers for inspecting symbolic links and lazily listing symlinked directories without following cycles.
enum SymlinkSupport {
    /// Caps entries read from a single symlinked directory so accidentally expanding a huge folder cannot stall the UI.
    static let maxDirectoryEntries = 2_000

    /// One direct child entry inside a lazily expanded symlinked directory.
    struct DirectoryEntry: Hashable, Sendable {
        var name: String
        var path: String
        var isDirectory: Bool
        var symlink: SymlinkInfo?
    }

    /// Returns symbolic link metadata if `url` itself is a symlink (does not follow the link for the type check),
    /// otherwise `nil`.
    static func inspect(at url: URL) -> SymlinkInfo? {
        var linkStat = stat()
        guard lstat(url.path, &linkStat) == 0, (linkStat.st_mode & S_IFMT) == S_IFLNK else {
            return nil
        }
        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? ""
        var targetStat = stat()
        let kind: SymlinkTargetKind
        if stat(url.path, &targetStat) == 0 {
            kind = (targetStat.st_mode & S_IFMT) == S_IFDIR ? .directory : .file
        } else {
            kind = .broken
        }
        return SymlinkInfo(target: target, targetKind: kind)
    }

    /// Returns `true` if any strict ancestor directory between `repoRoot` and `relativePath` is itself a symlink.
    static func isInsideSymlinkDirectory(relativePath: String, in repoRoot: URL) -> Bool {
        let components = relativePath.split(separator: "/").map(String.init)
        guard components.count > 1, !relativePath.hasPrefix("/"), !components.contains("..") else {
            return false
        }
        var cursor = repoRoot.standardizedFileURL
        for component in components.dropLast() {
            cursor.appendPathComponent(component)
            var linkStat = stat()
            if lstat(cursor.path, &linkStat) == 0, (linkStat.st_mode & S_IFMT) == S_IFLNK {
                return true
            }
        }
        return false
    }

    /// Collects symlink metadata for tracked (`mode 120000`) and untracked (non-ignored) paths in `repoRoot`.
    /// Intentionally uses `--exclude-standard` to avoid running `lstat` across huge gitignored trees
    /// (e.g. `node_modules` or build artifacts); tracked symlinks and normal untracked symlinks are always included.
    static func collectSymlinks(in repoRoot: URL) async -> [String: SymlinkInfo] {
        var candidatePaths = Set<String>()

        if let stagedData = try? await Git.run(["ls-files", "-z", "--stage", "--cached"], in: repoRoot) {
            for token in stagedData.split(separator: 0, omittingEmptySubsequences: true) {
                guard token.starts(with: Data("120000 ".utf8)),
                      let tabIndex = token.firstIndex(of: 0x09) else { continue }
                let path = String(decoding: token[token.index(after: tabIndex)...], as: UTF8.self)
                if !path.isEmpty { candidatePaths.insert(path) }
            }
        }

        if let untrackedData = try? await Git.run(["ls-files", "-z", "--others", "--exclude-standard"], in: repoRoot) {
            for token in untrackedData.split(separator: 0, omittingEmptySubsequences: true) {
                guard token.last != UInt8(ascii: "/") else { continue }
                let path = String(decoding: token, as: UTF8.self)
                if !path.isEmpty { candidatePaths.insert(path) }
            }
        }

        var result: [String: SymlinkInfo] = [:]
        for path in candidatePaths {
            if let info = inspect(at: repoRoot.appendingPathComponent(path)) {
                result[path] = info
            }
        }
        return result
    }

    /// Returns `true` if `relativePath` resolves to the same canonical directory as one of its strict ancestors
    /// (preventing infinite expansion on symlink cycles such as `a/b -> ..`).
    static func hasSymlinkCycle(relativePath: String, in repoRoot: URL) -> Bool {
        guard !relativePath.hasPrefix("/") else { return false }
        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return false }

        var ancestorRealPaths = Set<String>()
        var cursor = repoRoot.standardizedFileURL
        ancestorRealPaths.insert(cursor.resolvingSymlinksInPath().standardizedFileURL.path)

        for index in 0..<components.count {
            cursor.appendPathComponent(components[index])
            let realPath = cursor.resolvingSymlinksInPath().standardizedFileURL.path
            if index == components.count - 1 {
                return ancestorRealPaths.contains(realPath)
            }
            if !ancestorRealPaths.insert(realPath).inserted {
                return true
            }
        }
        return false
    }

    /// Lists direct children of `relativePath` relative to `repoRoot`, skipping `.git` and sorting
    /// directories before files in Finder order. Returns empty on invalid path, cycle, or unreadable directory.
    static func listChildren(ofRelativePath relativePath: String, in repoRoot: URL) -> [DirectoryEntry] {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains(".."),
              !hasSymlinkCycle(relativePath: relativePath, in: repoRoot) else {
            return []
        }

        let resolvedDirURL = repoRoot
            .appendingPathComponent(relativePath, isDirectory: true)
            .resolvingSymlinksInPath()
        var dirStat = stat()
        guard stat(resolvedDirURL.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              let children = try? FileManager.default.contentsOfDirectory(
                  at: resolvedDirURL,
                  includingPropertiesForKeys: nil,
                  options: []
              ) else {
            return []
        }

        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(min(children.count, maxDirectoryEntries))

        for childURL in children {
            let name = childURL.lastPathComponent
            if name == ".git" || name == "." || name == ".." { continue }
            var linkStat = stat()
            guard lstat(childURL.path, &linkStat) == 0 else { continue }
            let fileType = linkStat.st_mode & S_IFMT
            let info = fileType == S_IFLNK ? inspect(at: childURL) : nil
            let isDirectory = info?.isDirectory ?? (fileType == S_IFDIR)
            let childPath = relativePath.hasSuffix("/") ? relativePath + name : "\(relativePath)/\(name)"
            entries.append(DirectoryEntry(name: name, path: childPath, isDirectory: isDirectory, symlink: info))
        }

        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        if entries.count > maxDirectoryEntries {
            entries.removeSubrange(maxDirectoryEntries...)
        }
        return entries
    }

    /// Formats a tooltip describing a symlink's path and destination.
    static func tooltip(path: String, symlink: SymlinkInfo?) -> String {
        guard let symlink else { return path }
        let arrow = symlink.target.isEmpty ? "" : " → \(symlink.target)"
        if symlink.isBroken {
            return "\(path)\(arrow) (\(L("broken link", "目标不存在")))"
        }
        return "\(path)\(arrow)"
    }
}
