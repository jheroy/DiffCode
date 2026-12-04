import Foundation

/// Resolved project-relative and absolute paths for a file, directory, or viewer request.
struct ResolvedProjectPaths: Equatable, Sendable {
    var relativePath: String?
    var absolutePath: String

    /// Formats the requested path variant (`relative` or absolute) with an optional 1-based line number (`path:line`).
    func formatted(relative: Bool, lineNumber: Int? = nil) -> String? {
        guard let base = relative ? relativePath : absolutePath else { return nil }
        guard let lineNumber, lineNumber > 0 else { return base }
        return "\(base):\(lineNumber)"
    }
}

/// Pure helper resolving repository-relative and standardized absolute paths consistently across menus and commands.
enum ProjectPathResolver {
    /// Resolves `fileURL` against an optional project root `repoURL`.
    /// Returns `relativePath = nil` when `repoURL == nil`, when `fileURL` equals `repoURL`,
    /// or when `fileURL` resides outside `repoURL`.
    static func resolve(fileURL: URL, repoURL: URL?) -> ResolvedProjectPaths {
        let standardizedFile = fileURL.standardizedFileURL
        let absolutePath = standardizedFile.path
        guard let repoURL else {
            return ResolvedProjectPaths(relativePath: nil, absolutePath: absolutePath)
        }
        let relative = relativePath(of: standardizedFile, inside: repoURL)
        return ResolvedProjectPaths(relativePath: relative, absolutePath: absolutePath)
    }

    /// Resolves a relative or absolute `path` string against `repoURL`.
    static func resolve(path: String, in repoURL: URL) -> ResolvedProjectPaths {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ResolvedProjectPaths(relativePath: nil, absolutePath: repoURL.standardizedFileURL.path)
        }
        let targetURL: URL
        if trimmed.hasPrefix("/") {
            targetURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        } else {
            targetURL = repoURL.appendingPathComponent(trimmed).standardizedFileURL
        }
        return resolve(fileURL: targetURL, repoURL: repoURL)
    }

    /// Resolves paths for a viewer `DiffRequest` given the active project root.
    /// Project-scoped requests resolve against `request.root`; external files resolve against `activeRepoURL`
    /// so files outside the active project report `relativePath = nil` while preserving `absolutePath`.
    static func resolve(request: DiffRequest, activeRepoURL: URL?) -> ResolvedProjectPaths {
        if request.isExternalFile {
            return resolve(fileURL: request.fileURL, repoURL: activeRepoURL)
        }
        return resolve(path: request.path, in: request.root)
    }

    /// Computes the relative path of `child` strictly inside `parent`, checking both standardized
    /// and symlink-canonicalized paths (such as `/var/...` vs `/private/var/...`).
    static func relativePath(of child: URL, inside parent: URL) -> String? {
        if let direct = strictRelativePath(
            childPath: child.standardizedFileURL.path,
            parentPath: parent.standardizedFileURL.path
        ) {
            return direct
        }
        let canonicalChild = LSPURI.canonicalFileURL(child).path
        let canonicalParent = LSPURI.canonicalFileURL(parent).path
        return strictRelativePath(childPath: canonicalChild, parentPath: canonicalParent)
    }

    private static func strictRelativePath(childPath: String, parentPath: String) -> String? {
        let normalizedParent = parentPath.count > 1 && parentPath.hasSuffix("/")
            ? String(parentPath.dropLast())
            : parentPath
        let prefix = normalizedParent == "/" ? "/" : normalizedParent + "/"
        guard childPath.hasPrefix(prefix) else { return nil }
        let rel = String(childPath.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }
}
