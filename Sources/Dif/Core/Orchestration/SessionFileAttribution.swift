import Foundation

/// Pure tool-call attribution analyzer used to isolate a turn's modified files from concurrent or interleaved sessions
/// sharing the same repository/worktree directory.
enum SessionFileAttribution {
    struct TurnAttribution: Equatable, Sendable {
        var editedPaths: Set<String> = []
        var hasShellCommands: Bool = false
        var hasUnresolvedEditTools: Bool = false
    }

    private static let editKinds: Set<String> = [
        "edit", "write", "delete", "move", "patch", "filechange", "file_change",
    ]

    private static let shellKinds: Set<String> = [
        "execute", "bash", "shell", "command", "run", "commandexecution", "command_execution",
    ]

    private static let editToolNames: Set<String> = [
        "edit", "edit_file", "edit file",
        "write", "write_file", "write file",
        "write_to_file", "write to file",
        "write_file_content", "create_or_update_file",
        "create_file", "create file", "insert_file", "update_file", "modify_file", "save_file",
        "str_replace_editor", "str_replace_based_edit_tool", "str_replace",
        "replace_file_content", "multi_replace_file_content",
        "multiedit", "multi_edit",
        "notebookedit", "notebook_edit", "edit_notebook",
        "apply_patch", "patch_file", "file changes", "file_change", "filechange",
        "delete_file", "remove_file", "move_file", "rename_file",
    ]

    private static let editTitlePrefixes: [String] = [
        "file ", "file:",
        "edit ", "edit:",
        "write ", "write:",
        "create ", "create:",
        "update ", "update:",
        "modify ", "modify:",
        "delete ", "delete:",
        "remove ", "remove:",
        "patch ", "patch:",
        "move ", "move:",
        "rename ", "rename:",
    ]

    private static let editPathKeys: Set<String> = [
        "path", "file_path", "filepath",
        "targetfile", "target_file",
        "absolutepath", "absolute_path",
        "notebook_path", "notebookpath",
        "destination", "dest",
        "new_path", "newpath", "old_path", "oldpath",
        "file", "uri",
    ]

    private static let editPathArrayKeys: Set<String> = [
        "paths", "files", "changes", "targets", "locations", "_locations",
    ]

    private static let textPathKeyAlternation = "path|file_path|filePath|TargetFile|target_file|targetFile|AbsolutePath|absolute_path|absolutePath|notebook_path|destination|new_path|old_path|uri|file"

    private static let quotedTextPathRegex: NSRegularExpression? = {
        let pattern = "\"(?:" + textPathKeyAlternation + ")\"\\s*:\\s*\"([^\"]+)\""
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let unquotedTextPathRegex: NSRegularExpression? = {
        let pattern = "(?<![A-Za-z0-9_])(?:" + textPathKeyAlternation + ")\\s*[:=]\\s*([^\\s,;\"'\\]}()]+)"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let trailingLineRangeRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #":\d+(?:-\d+)?$"#)
    }()

    private static let readOnlyKinds: Set<String> = [
        "read", "search", "grep", "glob", "list", "fetch", "think", "view", "find",
    ]

    private static let readOnlyToolNames: Set<String> = [
        "read_file", "read file",
        "view_file", "view file", "view_file_outline", "view_code_item",
        "list_dir", "list_files", "find_by_name", "find_files",
        "grep_search", "search_web", "read_url_content",
    ]

    private static let exactReadOnlyToolNames: Set<String> = [
        "read", "grep", "glob", "ls",
    ]

    /// Returns `true` when a tool call is unambiguously read-only so live diff refreshes can skip redundant `git diff` scans.
    static func isKnownReadOnlyTool(kind: String?, title: String) -> Bool {
        if isEditTool(kind: kind, title: title)
            || isShellTool(kind: kind, title: title)
            || containsShellOperator(title) {
            return false
        }
        let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if readOnlyKinds.contains(normalizedKind) {
            return true
        }
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return readOnlyToolNames.contains(normalizedTitle)
            || readOnlyToolNames.contains(where: { normalizedTitle.hasPrefix($0 + " ") || normalizedTitle.hasPrefix($0 + ":") })
            || exactReadOnlyToolNames.contains(normalizedTitle)
    }

    /// Analyzes `items` (and any spawned child subagent threads) to identify explicitly edited repo-relative file paths
    /// and whether any shell/command tool ran during the turn.
    static func analyze(
        items: [AgentTurnItem],
        childThreads: [AgentThreadRecord] = [],
        repoRoot: URL
    ) -> TurnAttribution {
        var result = TurnAttribution()
        analyzeItems(items, repoRoot: repoRoot, into: &result)

        func findMatchingChild(
            subagentID: String,
            childThreadID: UUID?,
            childSessionID: String?
        ) -> AgentThreadRecord? {
            childThreads.first { child in
                if let childThreadID, child.id == childThreadID {
                    return true
                }
                if child.subagentMetadata?.providerSubagentID == subagentID {
                    return true
                }
                if let childSessionID, !childSessionID.isEmpty,
                   child.subagentMetadata?.childSessionID == childSessionID {
                    return true
                }
                return false
            }
        }

        func isThreadObservable(_ thread: AgentThreadRecord, visited: inout Set<UUID>) -> Bool {
            guard visited.insert(thread.id).inserted else { return true }
            var hasDirectToolCalls = false
            var terminalSubagents: [(id: String, childThreadID: UUID?, childSessionID: String?)] = []
            for turn in thread.turns {
                for item in turn.items {
                    switch item.kind {
                    case .toolCall:
                        hasDirectToolCalls = true
                    case .subagent(let subID, _, _, _, _, let status, _, _, _, let cid, let csid, _, _) where status.isTerminal:
                        terminalSubagents.append((subID, cid, csid))
                    default:
                        break
                    }
                }
            }
            for sub in terminalSubagents {
                guard let nested = findMatchingChild(
                    subagentID: sub.id,
                    childThreadID: sub.childThreadID,
                    childSessionID: sub.childSessionID
                ) else {
                    return false
                }
                if !isThreadObservable(nested, visited: &visited) {
                    return false
                }
            }
            // A pure coordinator subagent (no direct tool calls of its own, only delegating to resolved
            // observable descendant subagents) is fully observable.
            return hasDirectToolCalls || !terminalSubagents.isEmpty
        }

        for child in childThreads {
            for turn in child.turns {
                analyzeItems(turn.items, repoRoot: repoRoot, into: &result)
            }
            var visited: Set<UUID> = []
            if !isThreadObservable(child, visited: &visited) {
                result.hasUnresolvedEditTools = true
            }
        }
        for item in items {
            guard case .subagent(let subagentID, _, _, _, _, let status, _, _, _, let childThreadID, let childSessionID, _, _) = item.kind,
                  status.isTerminal else {
                continue
            }
            guard let matchingChild = findMatchingChild(
                subagentID: subagentID,
                childThreadID: childThreadID,
                childSessionID: childSessionID
            ) else {
                result.hasUnresolvedEditTools = true
                continue
            }
            var visited: Set<UUID> = []
            if !isThreadObservable(matchingChild, visited: &visited) {
                result.hasUnresolvedEditTools = true
            }
        }
        return result
    }

    /// Filters checkpoint-derived `files` so concurrent or external edits in the same directory do not leak into this turn.
    static func filterChangedFiles(
        _ files: [TurnChangedFile],
        selfAttribution: TurnAttribution,
        peerExcludedPaths: Set<String>,
        hasOverlappingPeerRuns: Bool
    ) -> [TurnChangedFile] {
        guard !files.isEmpty else { return [] }

        if !selfAttribution.editedPaths.isEmpty
            && !selfAttribution.hasShellCommands
            && !selfAttribution.hasUnresolvedEditTools {
            let matched = files.filter { file in
                selfAttribution.editedPaths.contains(file.path)
                    || (file.oldPath.map { selfAttribution.editedPaths.contains($0) } ?? false)
            }
            // When there are no overlapping peer sessions, avoid dropping all valid repo edits to empty
            // if attribution paths did not intersect the Git diff (e.g. external formatter/MCP tool side-effects).
            if !matched.isEmpty || hasOverlappingPeerRuns || !peerExcludedPaths.isEmpty {
                return matched
            }
        }

        let excluded = peerExcludedPaths.subtracting(selfAttribution.editedPaths)
        if !excluded.isEmpty {
            return files.filter { file in
                !excluded.contains(file.path)
                    && !(file.oldPath.map { excluded.contains($0) } ?? false)
            }
        }

        if hasOverlappingPeerRuns
            && !selfAttribution.editedPaths.isEmpty
            && !selfAttribution.hasUnresolvedEditTools {
            return files.filter { file in
                selfAttribution.editedPaths.contains(file.path)
                    || (file.oldPath.map { selfAttribution.editedPaths.contains($0) } ?? false)
            }
        }

        return files
    }

    // MARK: - Helpers

    static func isEditTool(kind: String?, title: String) -> Bool {
        let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return editKinds.contains(normalizedKind)
            || editToolNames.contains(normalizedTitle)
            || editToolNames.contains(where: { normalizedTitle.hasPrefix($0 + " ") || normalizedTitle.hasPrefix($0 + ":") })
    }

    private static func isShellTool(kind: String?, title: String) -> Bool {
        let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return shellKinds.contains(normalizedKind)
            || CommandToolFormatter.isGenericCommandToolName(title)
    }

    private static func containsShellOperator(_ title: String) -> Bool {
        title.contains(">")
            || title.contains("|")
            || title.contains("&&")
            || title.contains(";")
    }

    private static func analyzeItems(
        _ items: [AgentTurnItem],
        repoRoot: URL,
        into attribution: inout TurnAttribution
    ) {
        for item in items {
            guard case .toolCall(_, let title, let kind, let input, let output, _, _, _) = item.kind else {
                continue
            }

            if isShellTool(kind: kind, title: title) {
                attribution.hasShellCommands = true
            }

            guard isEditTool(kind: kind, title: title) else { continue }

            var extracted: [String] = []
            if let input, !input.isEmpty {
                extracted.append(contentsOf: extractNormalizedPaths(from: input, repoRoot: repoRoot))
            }
            extracted.append(contentsOf: extractPathsFromTitle(title, repoRoot: repoRoot))
            if let output, !output.isEmpty {
                extracted.append(contentsOf: extractStructuredPaths(fromOutput: output, repoRoot: repoRoot))
            }

            if extracted.isEmpty {
                attribution.hasUnresolvedEditTools = true
            } else {
                for path in extracted {
                    attribution.editedPaths.insert(path)
                }
            }
        }
    }

    static func extractPathsFromTitle(_ title: String, repoRoot: URL) -> [String] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lower = trimmed.lowercased()
        var candidate: String?
        for prefix in editTitlePrefixes where lower.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty {
                candidate = rest
                break
            }
        }
        guard var raw = candidate else { return [] }
        // Strip trailing parenthetical annotations or line ranges like `Foo.swift:10-20` or `Foo.swift (2 edits)`.
        if let parenRange = raw.range(of: " (") {
            raw = String(raw[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        raw = stripTrailingLineRange(from: raw)
        guard looksLikeFilePath(raw),
              let rel = normalizeToRepoRelative(raw, repoRoot: repoRoot) else {
            return []
        }
        return [rel]
    }

    static func extractStructuredPaths(fromOutput output: String, repoRoot: URL) -> [String] {
        var rawPaths: [String] = []
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
           let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            collectJSONPaths(from: json, currentKey: nil, into: &rawPaths)
        }
        collectPatchHeaderPaths(from: output, into: &rawPaths)

        var normalized: [String] = []
        var seen: Set<String> = []
        for raw in rawPaths {
            guard let rel = normalizeToRepoRelative(raw, repoRoot: repoRoot),
                  seen.insert(rel).inserted else {
                continue
            }
            normalized.append(rel)
        }
        return normalized
    }

    static func extractNormalizedPaths(from input: String, repoRoot: URL) -> [String] {
        var rawPaths: [String] = []
        var parsedFullJSON = false
        if let data = input.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            collectJSONPaths(from: json, currentKey: nil, into: &rawPaths)
            parsedFullJSON = true
        } else if let leadingJSON = extractLeadingJSONObject(from: input),
                  let data = leadingJSON.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) {
            collectJSONPaths(from: json, currentKey: nil, into: &rawPaths)
        }

        if !parsedFullJSON || rawPaths.isEmpty {
            if rawPaths.isEmpty {
                collectTextPaths(from: input, into: &rawPaths)
            }
            collectPatchHeaderPaths(from: input, into: &rawPaths)
            collectStandalonePathLines(from: input, into: &rawPaths)
        }

        var normalized: [String] = []
        var seen: Set<String> = []
        for raw in rawPaths {
            guard let rel = normalizeToRepoRelative(raw, repoRoot: repoRoot),
                  seen.insert(rel).inserted else {
                continue
            }
            normalized.append(rel)
        }
        return normalized
    }

    private static func extractLeadingJSONObject(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" || trimmed.first == "[" else { return nil }
        let openChar = trimmed.first!
        let closeChar: Character = openChar == "{" ? "}" : "]"
        var depth = 0
        var inString = false
        var escaped = false
        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            if ch == "\"" {
                inString = true
            } else if ch == openChar {
                depth += 1
            } else if ch == closeChar {
                depth -= 1
                if depth == 0 {
                    return String(trimmed[...idx])
                }
            }
        }
        return nil
    }

    private static func collectJSONPaths(from value: Any, currentKey: String?, into out: inout [String]) {
        if let dict = value as? [String: Any] {
            for (k, v) in dict {
                let lower = k.lowercased()
                if editPathKeys.contains(lower), let str = v as? String {
                    out.append(str)
                } else if editPathArrayKeys.contains(lower) {
                    collectJSONPaths(from: v, currentKey: lower, into: &out)
                } else {
                    collectJSONPaths(from: v, currentKey: lower, into: &out)
                }
            }
        } else if let array = value as? [Any] {
            for element in array {
                if let str = element as? String,
                   let currentKey,
                   editPathArrayKeys.contains(currentKey) || editPathKeys.contains(currentKey) {
                    out.append(str)
                } else {
                    collectJSONPaths(from: element, currentKey: currentKey, into: &out)
                }
            }
        }
    }

    private static func collectTextPaths(from text: String, into out: inout [String]) {
        let unescaped = text.replacingOccurrences(of: "\\/", with: "/")
        let ns = unescaped as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        if let regex = quotedTextPathRegex {
            for match in regex.matches(in: unescaped, range: fullRange) {
                let r = match.range(at: 1)
                if r.location != NSNotFound, r.length > 0 {
                    let candidate = ns.substring(with: r)
                    if looksLikeFilePath(candidate) {
                        out.append(candidate)
                    }
                }
            }
        }
        if let regex = unquotedTextPathRegex {
            for match in regex.matches(in: unescaped, range: fullRange) {
                let r = match.range(at: 1)
                if r.location != NSNotFound, r.length > 0 {
                    let candidate = ns.substring(with: r)
                    if looksLikeFilePath(candidate) {
                        out.append(candidate)
                    }
                }
            }
        }
    }

    private static func collectPatchHeaderPaths(from text: String, into out: inout [String]) {
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("+++ b/") || trimmed.hasPrefix("--- a/") {
                let path = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if path != "/dev/null", looksLikeFilePath(path) {
                    out.append(path)
                }
            } else if trimmed.hasPrefix("*** Update File:") {
                let path = String(trimmed.dropFirst("*** Update File:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if looksLikeFilePath(path) { out.append(path) }
            } else if trimmed.hasPrefix("*** Add File:") {
                let path = String(trimmed.dropFirst("*** Add File:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if looksLikeFilePath(path) { out.append(path) }
            } else if trimmed.hasPrefix("*** Delete File:") {
                let path = String(trimmed.dropFirst("*** Delete File:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if looksLikeFilePath(path) { out.append(path) }
            } else if trimmed.hasPrefix("*** Move to:") {
                let path = String(trimmed.dropFirst("*** Move to:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if looksLikeFilePath(path) { out.append(path) }
            }
        }
    }

    private static func collectStandalonePathLines(from text: String, into out: inout [String]) {
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine
                .replacingOccurrences(of: "\\/", with: "/")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("{"),
                  !trimmed.contains("}"),
                  !trimmed.contains(" "),
                  looksLikeFilePath(trimmed) else { continue }
            out.append(trimmed)
        }
    }

    private static func stripTrailingLineRange(from raw: String) -> String {
        guard let regex = trailingLineRangeRegex else {
            return raw
        }
        let ns = raw as NSString
        return regex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
    }

    private static func looksLikeFilePath(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !s.isEmpty,
              !s.contains("\n"),
              !s.contains("{"),
              !s.contains("}"),
              !s.hasPrefix("http://"),
              !s.hasPrefix("https://") else {
            return false
        }
        if s.hasPrefix("/") || s.hasPrefix("file://") || s.contains("/") {
            return true
        }
        if let dot = s.lastIndex(of: "."), dot != s.startIndex, dot < s.index(before: s.endIndex) {
            let ext = s[s.index(after: dot)...]
            return ext.count <= 12 && ext.allSatisfy { $0.isLetter || $0.isNumber }
        }
        return false
    }

    static func normalizeToRepoRelative(_ rawPath: String, repoRoot: URL) -> String? {
        var trimmed = rawPath
            .replacingOccurrences(of: "\\/", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
            trimmed = url.path
        }
        guard !trimmed.isEmpty else { return nil }

        let canonicalRoot = CanonicalPathCache.resolve(repoRoot.path)
        let standardizedRoot = repoRoot.standardizedFileURL.path

        if trimmed.hasPrefix("/") {
            let canonicalFile = CanonicalPathCache.resolve(trimmed)
            if canonicalFile.hasPrefix(canonicalRoot + "/") {
                return String(canonicalFile.dropFirst(canonicalRoot.count + 1))
            }
            let standardizedFile = URL(fileURLWithPath: trimmed).standardizedFileURL.path
            if standardizedFile.hasPrefix(standardizedRoot + "/") {
                return String(standardizedFile.dropFirst(standardizedRoot.count + 1))
            }
            return nil
        }

        while trimmed.hasPrefix("./") {
            trimmed.removeFirst(2)
        }
        while trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        return trimmed.isEmpty ? nil : trimmed
    }
}
