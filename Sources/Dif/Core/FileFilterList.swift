import Foundation

/// Independent UI/feature scopes that can each activate any combination of user-configured `FileFilterList`s.
enum FileFilterScope: String, CaseIterable, Codable, Hashable, Sendable {
    /// Local Changes and Comparison file list.
    case changes
    /// AI Change Grouping file filtering.
    case aiGrouping
    /// Find in Files popup (`⇧⌘F`).
    case findInPath
    /// Symbol References popup.
    case references

    var title: String {
        switch self {
        case .changes: return L("Changes", "变更列表")
        case .aiGrouping: return L("AI Grouping", "AI 分组")
        case .findInPath: return L("Find in Files", "文件中查找")
        case .references: return L("References", "引用查找")
        }
    }
}

/// A named, reusable regex-based file filter list that can act as either an exclusion list (blacklist)
/// or an inclusion list (whitelist), and can be freely combined with other lists.
struct FileFilterList: Identifiable, Codable, Equatable, Hashable, Sendable {
    enum Mode: String, Codable, CaseIterable, Hashable, Sendable {
        /// Hide / exclude files matching any rule in this list.
        case exclude
        /// Keep only files matching at least one rule in this list.
        case include

        var title: String {
            switch self {
            case .exclude: return L("Exclude", "排除")
            case .include: return L("Include Only", "仅包含")
            }
        }

        var detailedTitle: String {
            switch self {
            case .exclude: return L("Exclude matching files", "排除匹配的文件")
            case .include: return L("Keep only matching files", "仅显示匹配的文件")
            }
        }

        var symbol: String {
            switch self {
            case .exclude: return "minus.circle"
            case .include: return "checkmark.circle"
            }
        }
    }

    struct PatternValidationError: Equatable, Hashable, Sendable {
        let lineNumber: Int
        let pattern: String
        let message: String
    }

    struct RuleValidationSummary: Equatable, Hashable, Sendable {
        let validRuleCount: Int
        let invalidRuleLines: [PatternValidationError]
    }

    /// Stable UUID for the shipped sample list so migrations and resets stay deterministic.
    static let sampleExcludeTestsID = UUID(uuidString: "A59C7E0B-7E4A-4C46-9F63-4A0C7E98F201")!

    /// Single multi-language regex matching common test files and test directories while avoiding
    /// false positives such as `testclient/`, `contest.go`, `latest.go`, `manifest.go`, or `testing.go`.
    static let sampleExcludeTestsRegex =
        #"(?:^|/)(?:tests?|__tests__|specs?|testdata|unittests?)/|(?:^|/)(?:test|spec)s?(?:_|\.[^/]+$)|(?:[._-](?:tests?|specs?)|(?-i:(?:Test|Tests|Spec|Specs)))\.[^/]+$"#

    var id: UUID
    var name: String
    var mode: Mode
    /// Newline-separated regex rules. Empty lines and lines starting with `#` are ignored.
    var patternsText: String
    /// Marks the built-in sample list so it can be restored to its default rule if desired.
    var isSample: Bool

    init(
        id: UUID = UUID(),
        name: String,
        mode: Mode = .exclude,
        patternsText: String = "",
        isSample: Bool = false
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.patternsText = patternsText
        self.isSample = isSample
    }

    static func sampleExcludeTests(isChinese: Bool = Localization.isChinese) -> FileFilterList {
        FileFilterList(
            id: sampleExcludeTestsID,
            name: isChinese ? "排除测试文件" : "Exclude Test Files",
            mode: .exclude,
            patternsText: sampleExcludeTestsRegex,
            isSample: true
        )
    }

    /// Trimmed display title with a neutral fallback when the user leaves the name blank.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Untitled List", "未命名名单") : trimmed
    }

    /// Non-empty, non-comment rule lines paired with their 1-based line numbers.
    var parsedRuleLines: [(lineNumber: Int, pattern: String)] {
        var result: [(Int, String)] = []
        let lines = patternsText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            result.append((idx + 1, trimmed))
        }
        return result
    }

    /// Validates all non-empty, non-comment rule lines in a single pass, returning both the valid rule count
    /// and any syntax errors without compiling regular expressions twice.
    func validateRules() -> RuleValidationSummary {
        var validCount = 0
        var errors: [PatternValidationError] = []
        for entry in parsedRuleLines {
            do {
                _ = try NSRegularExpression(pattern: entry.pattern, options: [.caseInsensitive])
                validCount += 1
            } catch {
                errors.append(PatternValidationError(
                    lineNumber: entry.lineNumber,
                    pattern: entry.pattern,
                    message: error.localizedDescription
                ))
            }
        }
        return RuleValidationSummary(validRuleCount: validCount, invalidRuleLines: errors)
    }

    /// Syntax errors for any invalid regex lines in `patternsText`.
    var invalidRuleLines: [PatternValidationError] {
        validateRules().invalidRuleLines
    }

    /// Number of valid compiled regex rules in this list.
    var validRuleCount: Int {
        validateRules().validRuleCount
    }

    /// Returns `true` if `path` matches at least one valid regex rule in this list (ignoring mode).
    func matchesAnyRule(path: String) -> Bool {
        let normalized = Self.normalizePath(path)
        guard !normalized.isEmpty else { return false }
        let range = NSRange(location: 0, length: (normalized as NSString).length)
        for entry in parsedRuleLines {
            guard let regex = try? NSRegularExpression(pattern: entry.pattern, options: [.caseInsensitive]) else {
                continue
            }
            if regex.firstMatch(in: normalized, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Normalizes repository-relative paths by replacing backslashes and stripping leading `./` or `/` prefixes.
    static func normalizePath(_ raw: String) -> String {
        var result = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while result.hasPrefix("./") || result.hasPrefix("/") {
            if result.hasPrefix("./") {
                result.removeFirst(2)
            } else {
                result.removeFirst()
            }
        }
        return result
    }

    /// Builds an anchored regex matching a single exact normalized repository-relative path.
    static func exactPathPattern(for rawPath: String) -> String {
        let normalized = normalizePath(rawPath)
        guard !normalized.isEmpty else { return "" }
        return "^\(NSRegularExpression.escapedPattern(for: normalized))$"
    }

    /// Returns `true` when this list already contains an exact-path rule for `path`.
    func containsExactPath(_ path: String) -> Bool {
        let target = Self.exactPathPattern(for: path)
        guard !target.isEmpty else { return false }
        return parsedRuleLines.contains { $0.pattern == target }
    }

    /// Returns a copy with an exact-path rule for `path` appended (if not already present).
    func addingExactPath(_ path: String) -> FileFilterList {
        let target = Self.exactPathPattern(for: path)
        guard !target.isEmpty, !containsExactPath(path) else { return self }
        var copy = self
        let trimmedEnd = copy.patternsText.trimmingCharacters(in: .newlines)
        copy.patternsText = trimmedEnd.isEmpty ? target : trimmedEnd + "\n" + target
        return copy
    }

    /// Returns a copy with every exact-path rule matching `path` removed.
    func removingExactPath(_ path: String) -> FileFilterList {
        let target = Self.exactPathPattern(for: path)
        guard !target.isEmpty else { return self }
        var copy = self
        let lines = copy.patternsText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let kept = lines.filter { $0.trimmingCharacters(in: .whitespaces) != target }
        copy.patternsText = kept.joined(separator: "\n")
        return copy
    }

    /// Converts a legacy glob pattern (`*.go`, `db/**/*.sql`, `file?.go`) into an equivalent regex rule.
    static func regexPattern(fromGlob rawGlob: String) -> String {
        let pattern = normalizePath(rawGlob)
        guard !pattern.isEmpty else { return "" }

        let chars = Array(pattern)
        var regex = pattern.contains("/") ? "^" : "(?:^|/)"
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        regex += "(?:.*/)?"
                        i += 3
                    } else {
                        regex += ".*"
                        i += 2
                    }
                } else {
                    regex += "[^/]*"
                    i += 1
                }
            } else if ch == "?" {
                regex += "[^/]"
                i += 1
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(ch))
                i += 1
            }
        }
        regex += "$"
        return regex
    }
}

/// Policy chosen by the user when deleting a `FileFilterList` that belongs to one or more `FileFilterGroup`s.
enum FileFilterGroupDeletePolicy: Equatable, Hashable, Sendable {
    /// Keep the affected groups and remove the deleted list ID from each of them.
    case removeFromGroups
    /// Delete every shortcut group that contains the deleted list ID.
    case deleteAffectedGroups
}

/// A named shortcut group bundling multiple `FileFilterList`s so users can apply a favorite
/// multi-list combination with a single click.
struct FileFilterGroup: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    /// Ordered, unique `FileFilterList.id` values bundled in this shortcut group.
    var listIDs: [UUID]

    init(id: UUID = UUID(), name: String, listIDs: [UUID] = []) {
        self.id = id
        self.name = name
        var seen: Set<UUID> = []
        self.listIDs = listIDs.filter { seen.insert($0).inserted }
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Untitled Group", "未命名组合") : trimmed
    }

    /// Resolves the active `FileFilterList` items referenced by this group in configured list order.
    func resolvedLists(from allLists: [FileFilterList]) -> [FileFilterList] {
        let idSet = Set(listIDs)
        guard !idSet.isEmpty else { return [] }
        return allLists.filter { idSet.contains($0.id) }
    }

    /// Returns the valid `FileFilterList.id` values from `listIDs` that still exist in `allLists`.
    func resolvedListIDs(from allLists: [FileFilterList]) -> [UUID] {
        let validSet = Set(allLists.map(\.id))
        var seen: Set<UUID> = []
        return listIDs.filter { validSet.contains($0) && seen.insert($0).inserted }
    }
}

/// Thread-safe, precompiled file filter combining zero or more `FileFilterList`s.
///
/// Combination rules:
/// - Multiple `.include` lists are unioned (a path passes the include phase if it matches ANY active include rule).
/// - Multiple `.exclude` lists are unioned (a path is excluded if it matches ANY active exclude rule).
/// - When both `.include` and `.exclude` lists are active, a path must pass the include phase AND not match any exclude rule.
/// - Lists with zero valid rules are treated as no-ops so newly created empty lists do not hide everything.
struct CompiledFileFilter: Sendable {
    private struct CompiledRegex: @unchecked Sendable {
        let regex: NSRegularExpression
    }

    let selectedLists: [FileFilterList]
    private let includeRegexes: [CompiledRegex]
    private let excludeRegexes: [CompiledRegex]

    static let empty = CompiledFileFilter(lists: [])

    init(lists: [FileFilterList]) {
        self.selectedLists = lists
        var includes: [CompiledRegex] = []
        var excludes: [CompiledRegex] = []
        for list in lists {
            for entry in list.parsedRuleLines {
                guard let compiled = try? NSRegularExpression(pattern: entry.pattern, options: [.caseInsensitive]) else {
                    continue
                }
                let wrapped = CompiledRegex(regex: compiled)
                switch list.mode {
                case .include: includes.append(wrapped)
                case .exclude: excludes.append(wrapped)
                }
            }
        }
        self.includeRegexes = includes
        self.excludeRegexes = excludes
    }

    /// True when at least one valid regex rule is actively filtering paths.
    var isActive: Bool {
        !includeRegexes.isEmpty || !excludeRegexes.isEmpty
    }

    /// True when at least one list is checked (even if currently empty of rules).
    var hasSelectedLists: Bool {
        !selectedLists.isEmpty
    }

    var summaryText: String {
        selectedLists.map(\.displayName).joined(separator: " · ")
    }

    var compactBadgeText: String {
        let full = summaryText
        guard full.count > 28 else { return full }
        return String(full.prefix(27)) + "…"
    }

    func matches(path: String) -> Bool {
        guard isActive else { return true }
        let normalized = FileFilterList.normalizePath(path)
        guard !normalized.isEmpty else { return false }
        let range = NSRange(location: 0, length: (normalized as NSString).length)

        if !includeRegexes.isEmpty {
            let matchedInclude = includeRegexes.contains {
                $0.regex.firstMatch(in: normalized, options: [], range: range) != nil
            }
            if !matchedInclude {
                return false
            }
        }

        if !excludeRegexes.isEmpty {
            let matchedExclude = excludeRegexes.contains {
                $0.regex.firstMatch(in: normalized, options: [], range: range) != nil
            }
            if matchedExclude {
                return false
            }
        }

        return true
    }

    func apply(to changes: [FileChange]) -> [FileChange] {
        guard isActive else { return changes }
        return changes.filter { matches(path: $0.path) }
    }
}
