import Foundation

/// One visible row of the project file tree.
struct TreeRow: Identifiable, Equatable {
    var id: String
    var path: String
    /// A file's name, or a directory's label. Chains of single-child directories share one row ("app/src/main").
    var name: String
    var depth: Int
    var isDirectory: Bool
    var isExpanded = false
    /// The file's local change, if it has one.
    var change: FileChange?
    /// Changed files somewhere below this directory.
    var changedBelow = 0
    /// Characters the filter matched, as byte offsets into `path`.
    var positions: [Int] = []
    /// Set when this row itself is a symbolic link.
    var symlink: SymlinkInfo? = nil
    /// True when this row lives inside a lazily expanded symlinked directory.
    var isInsideSymlink = false

    static func fileID(_ path: String) -> String { "f:" + path }
    static func directoryID(_ path: String) -> String { "d:" + path }

    /// The path of the row this one hangs under ("" at the top level).
    var parentPath: String {
        path.count > name.count ? String(path.dropLast(name.count + 1)) : ""
    }
}

/// A repository's files arranged as a tree. Built once per file listing, off the main thread;
/// directories are sorted lazily, the first time they are shown.
final class FileTreeIndex: @unchecked Sendable {
    final class Directory {
        let name: String
        let path: String
        fileprivate(set) var directories: [Directory] = []
        /// Indices into the index's `paths`.
        fileprivate(set) var files: [Int32] = []
        fileprivate(set) var hasNonHiddenFiles = false
        fileprivate(set) var hasNonHiddenContent = false
        fileprivate(set) var symlink: SymlinkInfo? = nil
        fileprivate var isSorted = false

        fileprivate init(name: String, path: String) {
            self.name = name
            self.path = path
        }
    }

    let paths: [String]
    /// Pre-filtered non-hidden paths built off the main thread for instant filtering when hidden files are off.
    let nonHiddenPaths: [String]
    /// Symbolic link metadata keyed by repo-relative path.
    let symlinks: [String: SymlinkInfo]
    let root = Directory(name: "", path: "")
    private var byPath: [String: Directory] = [:]

    init(paths: [String], symlinks: [String: SymlinkInfo] = [:]) {
        self.paths = paths
        self.symlinks = symlinks
        self.nonHiddenPaths = paths.filter { !FileTree.isHiddenPath($0) }
        byPath[""] = root
        // `git ls-files` lists a directory's files together, so remembering the last directory skips most lookups.
        var lastPath = ""
        var last = root
        for (index, path) in paths.enumerated() {
            if let linkInfo = symlinks[path], linkInfo.isDirectory {
                let dir = ensure(path)
                dir.symlink = linkInfo
                continue
            }
            let directoryPath = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            if directoryPath != lastPath {
                last = ensure(directoryPath)
                lastPath = directoryPath
            }
            last.files.append(Int32(index))
            if !last.hasNonHiddenFiles, !FileTree.isHiddenName(Self.name(of: path)) {
                last.hasNonHiddenFiles = true
            }
        }
        Self.computeNonHiddenContent(root)
    }

    @discardableResult
    private static func computeNonHiddenContent(_ directory: Directory) -> Bool {
        var hasVisible = directory.hasNonHiddenFiles || (directory.symlink?.isDirectory == true)
        for child in directory.directories {
            let childVisible = computeNonHiddenContent(child)
            if childVisible, !FileTree.isHiddenName(child.name) {
                hasVisible = true
            }
        }
        directory.hasNonHiddenContent = hasVisible
        return hasVisible
    }

    private func ensure(_ path: String) -> Directory {
        if let existing = byPath[path] { return existing }
        let parent: Directory
        let name: String
        if let slash = path.lastIndex(of: "/") {
            parent = ensure(String(path[..<slash]))
            name = String(path[path.index(after: slash)...])
        } else {
            parent = root
            name = path
        }
        let directory = Directory(name: name, path: path)
        parent.directories.append(directory)
        byPath[path] = directory
        return directory
    }

    func directory(at path: String) -> Directory? { byPath[path] }

    static func name(of path: String) -> Substring {
        path.lastIndex(of: "/").map { path[path.index(after: $0)...] } ?? path[...]
    }

    /// Directories first, then files, each in Finder-like order. Main thread only.
    fileprivate func sort(_ directory: Directory) {
        guard !directory.isSorted else { return }
        directory.isSorted = true
        directory.directories.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if directory.files.count > 1 {
            let keyed = directory.files.map { (index: $0, name: String(Self.name(of: paths[Int($0)]))) }
            directory.files = keyed.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.index)
        }
    }
}

/// Flattens the file tree into the rows that are currently visible.
enum FileTree {
    static func isHiddenName<S: StringProtocol>(_ name: S) -> Bool {
        name.hasPrefix(".")
    }

    static func isHiddenPath(_ path: String) -> Bool {
        path.hasPrefix(".") || path.contains("/.")
    }

    /// - Parameters:
    ///   - expanded: paths of the directories that are open.
    ///   - showHidden: when false, hides dot-files, dot-directories, and folders whose only contents are hidden.
    ///   - symlinkChildren: lazily loaded children for expanded symlinked directories (and subdirectories inside them).
    static func rows(index: FileTreeIndex, expanded: Set<String>, changes: [FileChange], showHidden: Bool = true,
                     symlinkChildren: [String: [SymlinkSupport.DirectoryEntry]] = [:]) -> [TreeRow] {
        var byPath: [String: FileChange] = [:]
        var below: [String: Int] = [:]
        for change in changes {
            if !showHidden, isHiddenPath(change.path) { continue }
            byPath[change.path] = change
            var path = change.path[...]
            while let slash = path.lastIndex(of: "/") {
                path = path[..<slash]
                below[String(path), default: 0] += 1
            }
        }
        var rows: [TreeRow] = []
        emit(index.root, depth: 0, index: index, expanded: expanded, changes: byPath, below: below,
             showHidden: showHidden, symlinkChildren: symlinkChildren, into: &rows)
        return rows
    }

    private static func emit(_ directory: FileTreeIndex.Directory, depth: Int, index: FileTreeIndex, expanded: Set<String>,
                             changes: [String: FileChange], below: [String: Int], showHidden: Bool,
                             symlinkChildren: [String: [SymlinkSupport.DirectoryEntry]],
                             into rows: inout [TreeRow]) {
        index.sort(directory)
        for child in directory.directories {
            if !showHidden, isHiddenName(child.name) || !child.hasNonHiddenContent { continue }
            // Fold "a" → "b" → "c" into one row when the middle directories hold nothing else.
            // Never fold across a symbolic-link directory so its link badge and target stay explicit.
            var node = child
            var label = child.name
            while node.symlink == nil {
                let hasVisibleFiles = showHidden ? !node.files.isEmpty : node.hasNonHiddenFiles
                if hasVisibleFiles { break }
                var onlyVisibleChild: FileTreeIndex.Directory?
                var visibleCount = 0
                for dir in node.directories {
                    if showHidden || (!isHiddenName(dir.name) && dir.hasNonHiddenContent) {
                        visibleCount += 1
                        if visibleCount > 1 { break }
                        onlyVisibleChild = dir
                    }
                }
                guard visibleCount == 1, let only = onlyVisibleChild, only.symlink == nil else { break }
                label += "/" + only.name
                node = only
            }
            let open = expanded.contains(node.path)
            let symlinkInfo = node.symlink ?? changes[node.path]?.symlink
            let isSymlinkDir = symlinkInfo?.isDirectory == true
            rows.append(TreeRow(id: TreeRow.directoryID(node.path), path: node.path, name: label, depth: depth, isDirectory: true,
                                isExpanded: open, change: isSymlinkDir ? changes[node.path] : nil,
                                changedBelow: below[node.path] ?? 0, symlink: isSymlinkDir ? symlinkInfo : nil))
            if open {
                if isSymlinkDir {
                    emitSymlinkChildren(of: node.path, depth: depth + 1, expanded: expanded, changes: changes,
                                        showHidden: showHidden, symlinkChildren: symlinkChildren, into: &rows)
                } else {
                    emit(node, depth: depth + 1, index: index, expanded: expanded, changes: changes, below: below,
                         showHidden: showHidden, symlinkChildren: symlinkChildren, into: &rows)
                }
            }
        }
        for file in directory.files {
            let path = index.paths[Int(file)]
            let name = FileTreeIndex.name(of: path)
            if !showHidden, isHiddenName(name) { continue }
            let change = changes[path]
            rows.append(TreeRow(id: TreeRow.fileID(path), path: path, name: String(name), depth: depth,
                                isDirectory: false, change: change, symlink: index.symlinks[path] ?? change?.symlink))
        }
    }

    private static func emitSymlinkChildren(of path: String, depth: Int, expanded: Set<String>,
                                            changes: [String: FileChange], showHidden: Bool,
                                            symlinkChildren: [String: [SymlinkSupport.DirectoryEntry]],
                                            into rows: inout [TreeRow]) {
        guard depth <= 32, let children = symlinkChildren[path] else { return }
        for entry in children {
            if !showHidden, isHiddenName(entry.name) { continue }
            if entry.isDirectory {
                let open = expanded.contains(entry.path)
                rows.append(TreeRow(id: TreeRow.directoryID(entry.path), path: entry.path, name: entry.name,
                                    depth: depth, isDirectory: true, isExpanded: open,
                                    symlink: entry.symlink, isInsideSymlink: true))
                if open {
                    emitSymlinkChildren(of: entry.path, depth: depth + 1, expanded: expanded, changes: changes,
                                        showHidden: showHidden, symlinkChildren: symlinkChildren, into: &rows)
                }
            } else {
                rows.append(TreeRow(id: TreeRow.fileID(entry.path), path: entry.path, name: entry.name,
                                    depth: depth, isDirectory: false, change: changes[entry.path],
                                    symlink: entry.symlink, isInsideSymlink: true))
            }
        }
    }

    /// The flat list shown while a filter is typed: best fuzzy matches first.
    static func rows(matches: [Fuzzy.Ranked], changes: [FileChange], showHidden: Bool = true,
                     symlinks: [String: SymlinkInfo] = [:]) -> [TreeRow] {
        let byPath = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        return matches.compactMap { match in
            if !showHidden, isHiddenPath(match.path) { return nil }
            let change = byPath[match.path]
            let symlinkInfo = symlinks[match.path] ?? change?.symlink
            let isDir = symlinkInfo?.isDirectory == true
            return TreeRow(id: isDir ? TreeRow.directoryID(match.path) : TreeRow.fileID(match.path),
                           path: match.path, name: String(FileTreeIndex.name(of: match.path)), depth: 0,
                           isDirectory: isDir, change: change, positions: match.positions, symlink: symlinkInfo)
        }
    }

    /// Every directory that must be open for `path` to be visible: "a", "a/b" for "a/b/File.kt".
    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var rest = path[...]
        while let slash = rest.lastIndex(of: "/") {
            rest = rest[..<slash]
            result.append(String(rest))
        }
        return result.reversed()
    }

    /// The directory rows above `index` that enclose it, outermost first.
    static func enclosing(_ rows: [TreeRow], at index: Int) -> [TreeRow] {
        guard index >= 0, index < rows.count else { return [] }
        var chain: [TreeRow] = []
        var depth = rows[index].depth
        var cursor = index - 1
        while depth > 0, cursor >= 0 {
            if rows[cursor].depth < depth {
                chain.append(rows[cursor])
                depth = rows[cursor].depth
            }
            cursor -= 1
        }
        return chain.reversed()
    }
}
