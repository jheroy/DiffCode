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
            // Locally-managed CLI-spawned sessions persist all of their tool calls directly,
            // so a pure Q&A turn without tool calls is still fully observable.
            if thread.origin != .subagent && thread.spawnedByThreadID != nil {
                return true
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

        if hasOverlappingPeerRuns
            && selfAttribution.editedPaths.isEmpty
            && !selfAttribution.hasShellCommands
            && !selfAttribution.hasUnresolvedEditTools {
            return []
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

            if isShellTool(kind: kind, title: title),
               !isNonMutatingControlShellCommand(input: input) {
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

    /// Returns `true` when `worktreePath ?? repoRootPath` resolves to `canonicalRepoRoot`.
    static func belongsToCanonicalRepoRoot(
        worktreePath: String?,
        repoRootPath: String?,
        canonicalRepoRoot: String
    ) -> Bool {
        let trimmedWorktree = worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRepo = repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = (trimmedWorktree?.isEmpty == false ? trimmedWorktree : nil)
            ?? (trimmedRepo?.isEmpty == false ? trimmedRepo : nil)
        guard let raw else { return false }
        return CanonicalPathCache.resolve(raw) == canonicalRepoRoot
    }

    /// Returns `true` when `thread` (or any of its `childThreads`) contains recorded changed files,
    /// edit tools, or potentially mutating shell commands in `repoRoot`.
    static func threadHasPotentialEdits(
        _ thread: AgentThreadRecord,
        childThreads: [AgentThreadRecord] = [],
        repoRoot: URL
    ) -> Bool {
        threadContainsMutatingEvidence(
            thread,
            childThreads: childThreads,
            repoRoot: repoRoot,
            includeShellCommands: true
        )
    }

    /// Returns `true` when `peer` is a `.review` session created specifically for `sourceThreadID`
    /// whose turns (and child threads) contain zero recorded file changes and zero edit tool calls.
    /// Such source-linked review sessions may run read-only checks, build verification, or `dif session send`
    /// while waiting for `sourceThreadID` to finish fixing review findings, and must not block commits as
    /// concurrent editors of `sourceThreadID`.
    static func isSourceLinkedReadOnlyReview(
        _ peer: AgentThreadRecord,
        childThreads: [AgentThreadRecord] = [],
        forSourceThreadID sourceThreadID: UUID,
        repoRoot: URL
    ) -> Bool {
        guard peer.origin == .review,
              peer.reviewMetadata?.sourceThreadID == sourceThreadID else {
            return false
        }
        return !threadContainsMutatingEvidence(
            peer,
            childThreads: childThreads,
            repoRoot: repoRoot,
            includeShellCommands: false
        )
    }

    private static func threadContainsMutatingEvidence(
        _ thread: AgentThreadRecord,
        childThreads: [AgentThreadRecord],
        repoRoot: URL,
        includeShellCommands: Bool
    ) -> Bool {
        for turn in thread.turns where !turn.changedFiles.isEmpty {
            return true
        }
        for child in childThreads {
            for turn in child.turns where !turn.changedFiles.isEmpty {
                return true
            }
        }
        let directItems = thread.turns.flatMap(\.items)
        let attr = analyze(items: directItems, childThreads: childThreads, repoRoot: repoRoot)
        return !attr.editedPaths.isEmpty
            || attr.hasUnresolvedEditTools
            || (includeShellCommands && attr.hasShellCommands)
    }

    private static let editPayloadContentKeys: Set<String> = [
        "edits", "changes", "replacementchunks", "replacement_chunks",
        "patch", "unified_diff", "unifieddiff", "patch_text",
        "old_string", "oldstring", "old_text", "oldtext", "old_str", "oldstr",
        "new_string", "newstring", "new_text", "newtext", "new_str", "newstr",
        "replacement", "replacementcontent", "replacement_content",
        "targetcontent", "target_content",
    ]

    private static let writePayloadContentKeys: Set<String> = [
        "content", "codecontent", "code_content", "file_text",
    ]

    /// Returns `true` when `input` looks like structured edit/write tool arguments even if `kind` was omitted.
    static func looksLikeEditInput(_ input: JSONValue?) -> Bool {
        guard let input, !input.isNull else { return false }
        if case .string(let raw) = input {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.first == "{",
                  let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONValue.decode(from: data) else {
                return false
            }
            return looksLikeEditInput(decoded)
        }
        return containsEditPayloadKeys(input)
    }

    private static func containsEditPayloadKeys(_ value: JSONValue) -> Bool {
        switch value {
        case .object(let dict):
            var hasPath = false
            var hasWriteContent = false
            for (k, v) in dict {
                let lower = k.lowercased()
                if editPayloadContentKeys.contains(lower) {
                    return true
                }
                if editPathKeys.contains(lower) || editPathArrayKeys.contains(lower) {
                    hasPath = true
                }
                if writePayloadContentKeys.contains(lower) {
                    hasWriteContent = true
                }
                if case .object = v, containsEditPayloadKeys(v) {
                    return true
                }
                if case .array = v, containsEditPayloadKeys(v) {
                    return true
                }
            }
            return hasPath && hasWriteContent
        case .array(let items):
            return items.contains(where: containsEditPayloadKeys)
        default:
            return false
        }
    }

    private static let readOnlyGitSubcommands: Set<String> = [
        "status", "diff", "log", "show", "rev-parse", "ls-files",
        "grep", "cat-file", "merge-base", "describe", "shortlog",
        "ls-tree", "diff-tree", "diff-files", "diff-index",
    ]

    private static let safeGitConfigKeys: Set<String> = [
        "core.quotepath", "color.ui", "color.diff", "color.status",
        "diff.mnemonicprefix", "log.date", "status.showuntrackedfiles",
    ]

    private static let allowedDifPaths: Set<String> = [
        "dif", "/usr/local/bin/dif", "/opt/homebrew/bin/dif", "/usr/bin/dif",
    ]

    private static let safeDifTopLevelSubcommands: Set<String> = [
        "status", "capabilities", "providers", "models", "projects", "sessions", "threads",
        "schedules", "cron",
    ]

    private static let safeDifScheduleSubcommands: Set<String> = [
        "list", "ls", "show", "get", "info",
        "create", "add", "new",
        "update", "edit", "set",
        "enable", "resume", "disable", "pause", "toggle",
        "delete", "rm",
    ]

    private static let safeDifSessionSubcommands: Set<String> = [
        "list", "show", "messages", "output", "diff", "search", "children",
        "send", "spawn", "wait", "cancel", "stop", "interrupt",
        "delete", "rename", "runtime-mode", "focus", "switch", "open",
    ]

    private static let shellWrapperCommands: Set<String> = [
        "sh", "bash", "zsh", "/bin/sh", "/bin/bash", "/bin/zsh",
    ]

    private static let heredocAssignRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*=\$\(\s*cat\s+<<(-?)\s*'([A-Za-z0-9_]+)'\s*$"#)
    }()

    private static let trailingQuotedHeredocRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?:^|\s)<<(-?)\s*'([A-Za-z0-9_]+)'\s*$"#)
    }()

    /// Returns `true` only when a shell tool call unambiguously executes read-only inspection or `dif` CLI
    /// commands without output redirection, pipelines, or arbitrary subshells.
    static func isNonMutatingControlShellCommand(input: String?) -> Bool {
        guard let rawCommand = extractRawShellCommand(from: input), !rawCommand.isEmpty else {
            return false
        }
        return isSafeReadOnlyScript(rawCommand, allowShellWrapper: true)
    }

    private static func isSafeReadOnlyScript(_ script: String, allowShellWrapper: Bool) -> Bool {
        guard let sanitized = stripQuotedHeredocAssignments(from: script),
              let statements = splitSafeShellStatements(sanitized) else {
            return false
        }
        var sawStatement = false
        for tokens in statements {
            guard !tokens.isEmpty else { continue }
            sawStatement = true
            guard isSafeReadOnlyTokens(tokens, allowShellWrapper: allowShellWrapper) else {
                return false
            }
        }
        return sawStatement
    }

    private static func extractRawShellCommand(from input: String?) -> String? {
        guard let input = input?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty else {
            return nil
        }
        if input.first == "{",
           let jsonString = extractLeadingJSONObject(from: input),
           let data = jsonString.data(using: .utf8),
           let jsonValue = try? JSONValue.decode(from: data),
           let extracted = CommandToolFormatter.extractCommand(from: jsonValue) {
            return extracted
        }
        return input
    }

    private static func stripQuotedHeredocAssignments(from script: String) -> String? {
        let lines = script.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var kept: [String] = []
        var idx = 0
        var inSingleQuote = false
        var inDoubleQuote = false
        var lineContinuationPending = false

        while idx < lines.count {
            let line = lines[idx]
            let startsInsideQuoteOrContinuation = inSingleQuote || inDoubleQuote || lineContinuationPending

            if !startsInsideQuoteOrContinuation,
               let regex = heredocAssignRegex,
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)),
               let delimRange = Range(match.range(at: 2), in: line) {
                let allowTabStrip = Range(match.range(at: 1), in: line).map { !line[$0].isEmpty } ?? false
                let delimiter = String(line[delimRange])
                idx += 1
                var foundEnd = false
                while idx < lines.count {
                    let candidate = allowTabStrip
                        ? String(lines[idx].drop(while: { $0 == "\t" }))
                        : lines[idx]
                    if candidate == delimiter {
                        foundEnd = true
                        idx += 1
                        break
                    }
                    idx += 1
                }
                guard foundEnd else { return nil }
                guard idx < lines.count else { return nil }
                let closingParen = lines[idx].trimmingCharacters(in: .whitespaces)
                if closingParen == ")" {
                    idx += 1
                } else if closingParen.hasPrefix(")") {
                    let remainder = String(closingParen.dropFirst()).trimmingCharacters(in: .whitespaces)
                    if remainder.hasPrefix(";") || remainder.hasPrefix("&&") || remainder.hasPrefix("||") {
                        let tail = String(remainder.drop(while: { $0 == ";" || $0 == "&" || $0 == "|" }))
                        lineContinuationPending = advanceShellQuoteState(
                            tail,
                            inSingleQuote: &inSingleQuote,
                            inDoubleQuote: &inDoubleQuote,
                            lineContinuationPending: false
                        )
                        kept.append(tail)
                        idx += 1
                    } else {
                        return nil
                    }
                } else {
                    return nil
                }
                continue
            }

            if !startsInsideQuoteOrContinuation,
               let regex = trailingQuotedHeredocRegex,
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)),
               let fullRange = Range(match.range(at: 0), in: line),
               let delimRange = Range(match.range(at: 2), in: line) {
                let prefix = String(line[..<fullRange.lowerBound])
                // Only strip trailing `<<'DELIM'` when the prefix has no unclosed quotes, no `#` comment,
                // no unsafe operators, and forms at least one statement.
                if isSafeHeredocCommandPrefix(prefix) {
                    let allowTabStrip = Range(match.range(at: 1), in: line).map { !line[$0].isEmpty } ?? false
                    let delimiter = String(line[delimRange])
                    idx += 1
                    var foundEnd = false
                    while idx < lines.count {
                        let candidate = allowTabStrip
                            ? String(lines[idx].drop(while: { $0 == "\t" }))
                            : lines[idx]
                        if candidate == delimiter {
                            foundEnd = true
                            idx += 1
                            break
                        }
                        idx += 1
                    }
                    guard foundEnd else { return nil }
                    kept.append(prefix)
                    continue
                }
            }

            lineContinuationPending = advanceShellQuoteState(
                line,
                inSingleQuote: &inSingleQuote,
                inDoubleQuote: &inDoubleQuote,
                lineContinuationPending: lineContinuationPending
            )
            kept.append(line)
            idx += 1
        }
        return kept.joined(separator: "\n")
    }

    private static func isSafeHeredocCommandPrefix(_ prefix: String) -> Bool {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var atTokenBoundary = true
        var idx = prefix.startIndex
        while idx < prefix.endIndex {
            let ch = prefix[idx]
            let nextIdx = prefix.index(after: idx)
            if inSingle {
                if ch == "'" { inSingle = false }
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if inDouble {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if escaped {
                escaped = false
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "\\" {
                escaped = true
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "'" {
                inSingle = true
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "\"" {
                inDouble = true
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "#" && atTokenBoundary {
                // Comment started before `<<'DELIM'`, so the heredoc marker is inside a comment.
                return false
            }
            if ch.isWhitespace || ch == ";" || ch == "&" || ch == "|" {
                atTokenBoundary = true
            } else {
                atTokenBoundary = false
            }
            idx = nextIdx
        }
        guard !inSingle, !inDouble, !escaped,
              let statements = splitSafeShellStatements(prefix),
              !statements.isEmpty else {
            return false
        }
        return true
    }

    private static func advanceShellQuoteState(
        _ line: String,
        inSingleQuote: inout Bool,
        inDoubleQuote: inout Bool,
        lineContinuationPending: Bool
    ) -> Bool {
        var escaped = false
        var atTokenBoundary = !lineContinuationPending
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            let nextIdx = line.index(after: idx)
            if inSingleQuote {
                if ch == "'" { inSingleQuote = false }
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if inDoubleQuote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDoubleQuote = false
                }
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if escaped {
                escaped = false
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "\\" {
                escaped = true
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "'" {
                inSingleQuote = true
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                atTokenBoundary = false
                idx = nextIdx
                continue
            }
            if ch == "#" && atTokenBoundary {
                return false
            }
            if ch.isWhitespace || ch == ";" || ch == "&" || ch == "|" || ch == "(" || ch == ")" {
                atTokenBoundary = true
            } else {
                atTokenBoundary = false
            }
            idx = nextIdx
        }
        return escaped && !inSingleQuote
    }

    private static func splitSafeShellStatements(_ script: String) -> [[String]]? {
        var statements: [[String]] = []
        var currentTokens: [String] = []
        var currentWord = ""
        var hasWordToken = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        func flushWord() {
            if hasWordToken || !currentWord.isEmpty {
                currentTokens.append(currentWord)
                currentWord = ""
                hasWordToken = false
            }
        }

        func flushStatement() {
            flushWord()
            if !currentTokens.isEmpty {
                statements.append(currentTokens)
                currentTokens.removeAll(keepingCapacity: true)
            }
        }

        var idx = script.startIndex
        while idx < script.endIndex {
            let ch = script[idx]
            let nextIdx = script.index(after: idx)
            let nextCh: Character? = nextIdx < script.endIndex ? script[nextIdx] : nil

            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    currentWord.append(ch)
                }
                idx = nextIdx
                continue
            }

            if inDoubleQuote {
                if escaped {
                    if ch == "\n" {
                        // Line continuation inside double quotes.
                    } else if ch == "\r" && nextCh == "\n" {
                        escaped = false
                        idx = script.index(after: nextIdx)
                        continue
                    } else {
                        currentWord.append(ch)
                    }
                    escaped = false
                    idx = nextIdx
                    continue
                }
                if ch == "\\" {
                    escaped = true
                    idx = nextIdx
                    continue
                }
                if ch == "`" || (ch == "$" && nextCh == "(") {
                    return nil
                }
                if ch == "\"" {
                    inDoubleQuote = false
                } else {
                    currentWord.append(ch)
                }
                idx = nextIdx
                continue
            }

            if escaped {
                if ch == "\n" {
                    // Unquoted backslash-newline line continuation is elided by the shell.
                } else if ch == "\r" && nextCh == "\n" {
                    escaped = false
                    idx = script.index(after: nextIdx)
                    continue
                } else {
                    currentWord.append(ch)
                    hasWordToken = true
                }
                escaped = false
                idx = nextIdx
                continue
            }
            if ch == "\\" {
                escaped = true
                idx = nextIdx
                continue
            }
            if ch == "'" {
                inSingleQuote = true
                hasWordToken = true
                idx = nextIdx
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                hasWordToken = true
                idx = nextIdx
                continue
            }
            if ch == "#" && !hasWordToken && currentWord.isEmpty {
                while idx < script.endIndex && script[idx] != "\n" {
                    idx = script.index(after: idx)
                }
                continue
            }
            if ch == ">" || ch == "<" || ch == "`" || (ch == "$" && nextCh == "(") {
                return nil
            }
            if ch == ";" || ch == "\n" || ch == "\r" {
                flushStatement()
                idx = nextIdx
                continue
            }
            if ch == "&" {
                guard nextCh == "&" else { return nil }
                flushStatement()
                idx = script.index(after: nextIdx)
                continue
            }
            if ch == "|" {
                guard nextCh == "|" else { return nil }
                flushStatement()
                idx = script.index(after: nextIdx)
                continue
            }
            if ch.isWhitespace {
                flushWord()
                idx = nextIdx
                continue
            }
            currentWord.append(ch)
            hasWordToken = true
            idx = nextIdx
        }

        if inSingleQuote || inDoubleQuote || escaped {
            return nil
        }
        flushStatement()
        return statements
    }

    private static func isSafeReadOnlyTokens(_ tokens: [String], allowShellWrapper: Bool) -> Bool {
        var idx = 0
        while idx < tokens.count && isEnvAssignmentToken(tokens[idx]) {
            idx += 1
        }
        guard idx < tokens.count else {
            return true
        }
        let cmd = tokens[idx]
        let args = Array(tokens.dropFirst(idx + 1))

        if cmd == "export" {
            return !args.isEmpty && args.allSatisfy { isEnvAssignmentToken($0) || isEnvVariableName($0) }
        }
        if cmd == "cd" {
            return isSafeChangeDirectoryArgs(args)
        }
        if allowShellWrapper && shellWrapperCommands.contains(cmd) {
            return isSafeShellWrapperArgs(args)
        }
        if allowedDifPaths.contains(cmd) {
            return isSafeDifControlArgs(args)
        }
        if cmd == "git" || cmd == "/usr/bin/git" || cmd == "/opt/homebrew/bin/git" || cmd == "/usr/local/bin/git" {
            return isReadOnlyGitTokens(args)
        }
        if cmd == "ls" || cmd == "/bin/ls" {
            return true
        }
        return false
    }

    private static func isSafeShellWrapperArgs(_ args: [String]) -> Bool {
        var idx = 0
        var sawC = false
        while idx < args.count {
            let arg = args[idx]
            if arg == "-c" || arg == "-lc" || arg == "-cl" {
                sawC = true
                idx += 1
                break
            }
            if arg == "-l" {
                idx += 1
                continue
            }
            return false
        }
        guard sawC, idx == args.count - 1 else {
            return false
        }
        return isSafeReadOnlyScript(args[idx], allowShellWrapper: false)
    }

    private static func isSafeChangeDirectoryArgs(_ args: [String]) -> Bool {
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if arg == "-L" || arg == "-P" {
                idx += 1
                continue
            }
            if arg.hasPrefix("-") && arg != "-" {
                return false
            }
            break
        }
        return args.count - idx <= 1
    }

    private static func isSafeDifControlArgs(_ args: [String]) -> Bool {
        let filtered = args.filter { $0 != "--json" }
        guard let sub = filtered.first else {
            return false
        }
        if safeDifTopLevelSubcommands.contains(sub) {
            return true
        }
        if sub == "project" {
            return filtered.dropFirst().first == "show"
        }
        if sub == "vcs" {
            guard let vcsSub = filtered.dropFirst().first else { return false }
            return vcsSub == "status" || vcsSub == "refs"
        }
        if sub == "session" || sub == "thread" {
            guard let sessionSub = filtered.dropFirst().first else { return false }
            return safeDifSessionSubcommands.contains(sessionSub)
        }
        if sub == "schedule" {
            guard let scheduleSub = filtered.dropFirst().first else { return true }
            return safeDifScheduleSubcommands.contains(scheduleSub.lowercased())
        }
        return false
    }

    private static func isEnvVariableName(_ token: String) -> Bool {
        guard let first = token.first, first.isLetter || first == "_" else {
            return false
        }
        return token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func isEnvAssignmentToken(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq > token.startIndex else {
            return false
        }
        return isEnvVariableName(String(token[..<eq]))
    }

    private static func isReadOnlyGitTokens(_ args: [String]) -> Bool {
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "-C" || arg == "--git-dir" || arg == "--work-tree" {
                guard idx + 1 < args.count else { return false }
                idx += 2
                continue
            }
            if arg == "-c" {
                guard idx + 1 < args.count else { return false }
                let kv = args[idx + 1]
                let key = kv.split(separator: "=", maxSplits: 1).first.map { String($0).lowercased() } ?? ""
                guard safeGitConfigKeys.contains(key) else {
                    return false
                }
                idx += 2
                continue
            }
            if arg.hasPrefix("--git-dir=") || arg.hasPrefix("--work-tree=")
                || arg == "--no-pager" || arg == "-p" || arg == "--paginate"
                || arg == "--literal-pathspecs" || arg == "--no-optional-locks" {
                idx += 1
                continue
            }
            if arg.hasPrefix("-") {
                return false
            }
            break
        }
        guard idx < args.count else { return false }
        let subcommand = args[idx]
        guard readOnlyGitSubcommands.contains(subcommand) else {
            return false
        }
        var restIdx = idx + 1
        while restIdx < args.count {
            let rest = args[restIdx]
            if rest == "-o" || rest == "--output" || rest.hasPrefix("--output=")
                || rest == "--ext-diff"
                || rest == "--exec" || rest.hasPrefix("--exec=")
                || rest == "--upload-pack" || rest.hasPrefix("--upload-pack=")
                || rest == "-O" || rest == "--open-files-in-pager" || rest.hasPrefix("--open-files-in-pager=") {
                return false
            }
            restIdx += 1
        }
        return true
    }
}
