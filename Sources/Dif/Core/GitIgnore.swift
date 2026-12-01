import Darwin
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
        case symlinkLoop

        var errorDescription: String? {
            switch self {
            case .noValidTargets:
                return L("No valid paths to add to .gitignore.", "没有可加入 .gitignore 的有效路径。")
            case .gitignoreIsDirectory:
                return L(".gitignore is a directory.", ".gitignore 是一个目录，无法写入。")
            case .invalidEncoding:
                return L("Could not decode .gitignore as UTF-8.", "无法以 UTF-8 解码 .gitignore。")
            case .symlinkLoop:
                return L(".gitignore symlink points in a loop.", ".gitignore 符号链接存在循环指向。")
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

    /// Formats a `Target` as a `.gitignore` rule anchored to the repository root:
    /// - Escapes glob metacharacters (`\`, `*`, `?`, `[`, `]`) and unescaped trailing spaces.
    /// - Anchors single-segment root items with a leading `/` so they do not ignore identically named nested items.
    /// - Escapes leading `#` / `!` on nested paths and appends a trailing `/` for directories.
    static func formattedRule(for target: Target) -> String? {
        guard let clean = cleanRelativePath(target.path) else { return nil }
        let isSingleSegment = !clean.contains("/")

        var escaped = ""
        escaped.reserveCapacity(clean.count + 4)
        for ch in clean {
            switch ch {
            case "\\", "*", "?", "[", "]":
                escaped.append("\\")
                escaped.append(ch)
            default:
                escaped.append(ch)
            }
        }

        if isSingleSegment {
            escaped = "/" + escaped
        } else if escaped.hasPrefix("#") || escaped.hasPrefix("!") {
            escaped = "\\" + escaped
        }

        if target.isDirectory {
            return escaped + "/"
        }

        // Git strips unescaped trailing spaces from ignore lines, so quote every trailing space.
        if escaped.hasSuffix(" ") {
            var trailingSpaces = 0
            while escaped.last == " " {
                escaped.removeLast()
                trailingSpaces += 1
            }
            for _ in 0..<trailingSpaces {
                escaped.append("\\ ")
            }
        }
        return escaped
    }

    /// Checks whether `content` currently ignores `rule` according to `.gitignore` last-match semantics
    /// (handling UTF-8 BOM, CRLF/CR line endings, trailing-space escaping, leading `/` anchoring, and `!` negations).
    static func containsRule(_ rule: String, in content: String) -> Bool {
        let isDirectoryRule = rule.hasSuffix("/")
        let targetKey = normalizeRuleForComparison(rule, stripTrailingSlash: true, allowLeadingTrim: false)
        guard !targetKey.isEmpty else { return false }
        let targetStartsWithWhitespace = targetKey.first == " " || targetKey.first == "\t"

        var text = content
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let normalizedNewlines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var matched = false
        for rawLine in normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = stripUnescapedTrailingSpaces(String(rawLine))
            if line.hasPrefix("\u{FEFF}") {
                line.removeFirst()
            }
            if !targetStartsWithWhitespace {
                while line.first == " " || line.first == "\t" {
                    line.removeFirst()
                }
            }
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") { continue }

            let isNegation = line.hasPrefix("!")
            let pattern = isNegation ? String(line.dropFirst()) : line
            guard !pattern.isEmpty else { continue }

            let patternMatches: Bool
            if isDirectoryRule {
                patternMatches = normalizeRuleForComparison(
                    pattern,
                    stripTrailingSlash: true,
                    allowLeadingTrim: !targetStartsWithWhitespace
                ) == targetKey
            } else {
                // A trailing-slash line only applies to directories, not to files.
                if pattern.hasSuffix("/") {
                    patternMatches = false
                } else {
                    patternMatches = normalizeRuleForComparison(
                        pattern,
                        stripTrailingSlash: false,
                        allowLeadingTrim: !targetStartsWithWhitespace
                    ) == targetKey
                }
            }

            if patternMatches {
                matched = !isNegation
            }
        }
        return matched
    }

    /// Appends unique, non-duplicate rules for `targets` into `<root>/.gitignore`, creating the file if needed.
    /// Preserves `.gitignore` when it is a symbolic link by updating its resolved target instead of replacing the link.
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
        let writeURL = try resolveWritableURL(for: fileURL)
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: writeURL.path, isDirectory: &isDirectory)
        if exists && isDirectory.boolValue {
            throw UpdateError.gitignoreIsDirectory
        }

        let existingData: Data
        let existingText: String
        if exists {
            existingData = try Data(contentsOf: writeURL)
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

        let lineEnding = existingText.contains("\r\n") ? "\r\n" : "\n"
        var output = existingData
        if !output.isEmpty {
            if output.last == 0x0D, lineEnding == "\r\n" {
                output.append(0x0A)
            } else if output.last != 0x0A && output.last != 0x0D {
                output.append(Data(lineEnding.utf8))
            }
        }
        let block = addedRules.joined(separator: lineEnding) + lineEnding
        output.append(Data(block.utf8))
        try output.write(to: writeURL, options: .atomic)

        return UpdateResult(gitignoreURL: fileURL, addedRules: addedRules, alreadyIgnoredRules: alreadyIgnoredRules)
    }

    private static func resolveWritableURL(for fileURL: URL) throws -> URL {
        var current = fileURL.standardizedFileURL
        let fm = FileManager.default
        for _ in 0..<40 {
            var st = stat()
            guard lstat(current.path, &st) == 0 else {
                // Path does not exist yet: safe to write here (preserving any earlier symlink traversed).
                return current
            }
            guard (st.st_mode & S_IFMT) == S_IFLNK else {
                return current
            }
            let destination = try fm.destinationOfSymbolicLink(atPath: current.path)
            if destination.hasPrefix("/") {
                current = URL(fileURLWithPath: destination).standardizedFileURL
            } else {
                current = URL(fileURLWithPath: destination, relativeTo: current.deletingLastPathComponent()).standardizedFileURL
            }
        }
        throw UpdateError.symlinkLoop
    }

    private static func stripUnescapedTrailingSpaces(_ line: String) -> String {
        var result = line
        while result.last == " " {
            let beforeSpace = result.index(before: result.endIndex)
            var backslashes = 0
            var cursor = beforeSpace
            while cursor > result.startIndex {
                let prev = result.index(before: cursor)
                if result[prev] == "\\" {
                    backslashes += 1
                    cursor = prev
                } else {
                    break
                }
            }
            if backslashes % 2 == 1 {
                break
            }
            result.removeLast()
        }
        return result
    }

    private static func normalizeRuleForComparison(
        _ rawRule: String,
        stripTrailingSlash: Bool,
        allowLeadingTrim: Bool
    ) -> String {
        var rule = stripUnescapedTrailingSpaces(rawRule)
        if allowLeadingTrim {
            while rule.first == " " || rule.first == "\t" {
                rule.removeFirst()
            }
        }
        if rule.hasPrefix("/") {
            rule.removeFirst()
        } else if rule.hasPrefix("\\#") || rule.hasPrefix("\\!") {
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
