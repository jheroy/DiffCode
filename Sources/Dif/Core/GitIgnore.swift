import Foundation

/// Helpers for adding repository-relative file and directory rules to a repository or worktree's `.gitignore`.
enum GitIgnore {
    struct Target: Hashable, Sendable {
        var path: String
        var isDirectory: Bool

        init(path: String, isDirectory: Bool = false) {
            self.path = path
            self.isDirectory = isDirectory
        }
    }

    struct UpdateResult: Equatable, Sendable {
        var gitignoreURL: URL
        var addedRules: [String]
        var alreadyIgnoredRules: [String]

        var didModifyFile: Bool { !addedRules.isEmpty }
    }

    enum UpdateError: LocalizedError, Equatable {
        case noValidTargets
        case gitignoreIsDirectory
        case invalidEncoding

        var errorDescription: String? {
            switch self {
            case .noValidTargets:
                return L("No valid paths to add to .gitignore.", "没有可加入 .gitignore 的有效路径。")
            case .gitignoreIsDirectory:
                return L(".gitignore is a directory.", ".gitignore 是一个目录，无法写入。")
            case .invalidEncoding:
                return L("Could not decode .gitignore as UTF-8.", "无法以 UTF-8 解码 .gitignore。")
            }
        }
    }

    /// Returns the `.gitignore` file URL at the root of the given repository or linked worktree.
    static func gitignoreURL(in root: URL) -> URL {
        root.appendingPathComponent(".gitignore", isDirectory: false)
    }

    /// Resolves a file or folder `URL` inside `root` into a `Target`, or returns `nil` if it lies outside `root`,
    /// is the root itself, or is a `.gitignore` file.
    static func target(for url: URL, in root: URL, isDirectory: Bool? = nil) -> Target? {
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = resolvedRoot.path
        let filePath = resolvedURL.path
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return nil }
        let relative = String(filePath.dropFirst(prefix.count))
        let detectedDir: Bool = {
            if let isDirectory { return isDirectory }
            var dirFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &dirFlag) {
                return dirFlag.boolValue
            }
            return url.hasDirectoryPath
        }()
        guard let clean = cleanRelativePath(relative) else { return nil }
        return Target(path: clean, isDirectory: detectedDir)
    }

    /// Normalizes a repository-relative path and rejects invalid, escaping, or `.gitignore` paths.
    static func cleanRelativePath(_ rawPath: String) -> String? {
        guard !rawPath.contains("\0"), !rawPath.contains("\n"), !rawPath.contains("\r") else { return nil }
        var trimmed = rawPath
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let clean = parts.joined(separator: "/")
        if (clean as NSString).lastPathComponent == ".gitignore" { return nil }
        return clean
    }

    /// Formats a `Target` as a `.gitignore` rule relative to the repository root (trailing `/` for directories).
    static func formattedRule(for target: Target) -> String? {
        guard let clean = cleanRelativePath(target.path) else { return nil }
        let escaped: String
        if clean.hasPrefix("#") || clean.hasPrefix("!") {
            escaped = "\\" + clean
        } else {
            escaped = clean
        }
        return target.isDirectory ? escaped + "/" : escaped
    }

    /// Checks whether `content` already contains a rule line matching `rule` (ignoring surrounding whitespace and
    /// normalizing leading/trailing `/` consistently for files vs. directories).
    static func containsRule(_ rule: String, in content: String) -> Bool {
        let isDirectoryRule = rule.hasSuffix("/")
        let targetKey = normalizeRuleForComparison(rule, stripTrailingSlash: true)
        guard !targetKey.isEmpty else { return false }

        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r")).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("!") else { continue }
            if isDirectoryRule {
                if normalizeRuleForComparison(line, stripTrailingSlash: true) == targetKey {
                    return true
                }
            } else {
                // A trailing-slash line only ignores directories, so it does not already cover a file target.
                if line.hasSuffix("/") { continue }
                if normalizeRuleForComparison(line, stripTrailingSlash: false) == targetKey {
                    return true
                }
            }
        }
        return false
    }

    /// Appends unique, non-duplicate rules for `targets` into `<root>/.gitignore`, creating the file if needed.
    @discardableResult
    static func add(_ targets: [Target], in root: URL) throws -> UpdateResult {
        var uniqueTargets: [Target] = []
        var seenRules = Set<String>()
        for target in targets {
            guard let rule = formattedRule(for: target) else { continue }
            if seenRules.insert(rule).inserted {
                uniqueTargets.append(Target(path: target.path, isDirectory: target.isDirectory))
            }
        }
        guard !uniqueTargets.isEmpty else {
            throw UpdateError.noValidTargets
        }

        let fileURL = gitignoreURL(in: root)
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: fileURL.path, isDirectory: &isDirectory)
        if exists && isDirectory.boolValue {
            throw UpdateError.gitignoreIsDirectory
        }

        let existingData: Data
        let existingText: String
        if exists {
            existingData = try Data(contentsOf: fileURL)
            guard let decoded = String(data: existingData, encoding: .utf8) else {
                throw UpdateError.invalidEncoding
            }
            existingText = decoded
        } else {
            existingData = Data()
            existingText = ""
        }

        var addedRules: [String] = []
        var alreadyIgnoredRules: [String] = []
        for target in uniqueTargets {
            guard let rule = formattedRule(for: target) else { continue }
            if containsRule(rule, in: existingText) {
                alreadyIgnoredRules.append(rule)
            } else {
                addedRules.append(rule)
            }
        }

        guard !addedRules.isEmpty else {
            return UpdateResult(gitignoreURL: fileURL, addedRules: [], alreadyIgnoredRules: alreadyIgnoredRules)
        }

        var output = existingData
        if !output.isEmpty && output.last != 0x0A {
            output.append(0x0A)
        }
        let block = addedRules.joined(separator: "\n") + "\n"
        output.append(Data(block.utf8))
        try output.write(to: fileURL, options: .atomic)

        return UpdateResult(gitignoreURL: fileURL, addedRules: addedRules, alreadyIgnoredRules: alreadyIgnoredRules)
    }

    private static func normalizeRuleForComparison(_ rawRule: String, stripTrailingSlash: Bool) -> String {
        var rule = rawRule.trimmingCharacters(in: .whitespaces)
        if rule.hasPrefix("/") {
            rule.removeFirst()
        }
        if stripTrailingSlash {
            while rule.hasSuffix("/") {
                rule.removeLast()
            }
        }
        return rule
    }
}
