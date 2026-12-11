import Foundation

extension SessionHunkCommitPlanner {
    // MARK: - Tool-Call Edit Evidence Extraction (Plan B Secondary Attribution)

    private static let writeOnlyToolNames: Set<String> = [
        "write", "write_file", "write file",
        "write_to_file", "write to file",
        "write_file_content", "create_or_update_file",
        "create_file", "create file", "save_file",
    ]

    private static let lowInformationSingleLines: Set<String> = [
        "{", "}", "},", "});", "});,", "(", ")", "),", ");", "[", "]", "],",
        "return", "return nil", "return true", "return false", "return;",
        "break", "continue", "else", "else {", "} else {", "default:",
    ]

    /// Extracts structured edit snippets (old/new line fragments) for `targetPaths` from completed edit tool calls.
    /// Passes `childThreads` directly to `SessionFileAttribution.analyze` so subagent ownership is preserved
    /// without falsely setting `hasUnresolvedEditTools`.
    static func extractToolEditEvidence(
        items: [AgentTurnItem],
        childThreads: [AgentThreadRecord] = [],
        targetPaths: Set<String>,
        repoRoot: URL
    ) -> ToolEditEvidence {
        var evidence = ToolEditEvidence()
        let attr = SessionFileAttribution.analyze(
            items: items,
            childThreads: childThreads,
            repoRoot: repoRoot
        )
        evidence.hasShellCommands = attr.hasShellCommands
        evidence.hasUnresolvedEditTools = attr.hasUnresolvedEditTools

        let allItems = items + childThreads.flatMap { $0.turns.flatMap(\.items) }
        for item in allItems {
            guard case .toolCall(_, let title, let kind, let input, let output, let status, _, _) = item.kind else {
                continue
            }
            // Only successful completed edit tool calls produce valid edit fingerprints:
            // - Skip failed / denied / cancelled calls (`.outputError`, `.outputDenied`, `.permissionDenied`, `.cancelled`)
            // - Skip shell commands (`bash`, `execute`, etc.) so `git diff` / `git show` stdout is NEVER mistaken for edits.
            guard status == .outputAvailable else { continue }
            guard SessionFileAttribution.isEditTool(kind: kind, title: title) else { continue }

            let titlePaths = Set(SessionFileAttribution.extractPathsFromTitle(title, repoRoot: repoRoot))
            let allowFullWrite = isWriteLikeTool(kind: kind, title: title)

            if let input, !input.isEmpty {
                let snippets = extractSnippetsFromPayload(
                    input,
                    fallbackPaths: titlePaths,
                    targetPaths: targetPaths,
                    allowFullWrite: allowFullWrite,
                    repoRoot: repoRoot
                )
                evidence.snippets.append(contentsOf: snippets)
            }
            if let output, !output.isEmpty {
                let outputSnippets = extractSnippetsFromPayload(
                    output,
                    fallbackPaths: titlePaths,
                    targetPaths: targetPaths,
                    allowFullWrite: false,
                    repoRoot: repoRoot
                )
                evidence.snippets.append(contentsOf: outputSnippets)
            }
        }
        return evidence
    }

    private static func isWriteLikeTool(kind: String?, title: String) -> Bool {
        let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if normalizedKind == "write" { return true }
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return writeOnlyToolNames.contains(normalizedTitle)
            || writeOnlyToolNames.contains(where: { normalizedTitle.hasPrefix($0 + " ") || normalizedTitle.hasPrefix($0 + ":") })
    }

    static func evidenceMatchesHunk(
        _ evidence: ToolEditEvidence,
        oldLines: [String],
        newLines: [String]
    ) -> Bool {
        guard !evidence.snippets.isEmpty else { return false }
        let normOld = oldLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let normNew = newLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let checkOld = normOld.isEmpty ? oldLines : normOld
        let checkNew = normNew.isEmpty ? newLines : normNew

        for snippet in evidence.snippets {
            let snipOld = snippet.oldLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let snipNew = snippet.newLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let cmpOld = snipOld.isEmpty ? snippet.oldLines : snipOld
            let cmpNew = snipNew.isEmpty ? snippet.newLines : snipNew

            if snippet.isFullWrite {
                if !checkNew.isEmpty && linesOverlapSignificantly(hunkLines: checkNew, snippetLines: cmpNew) {
                    return true
                }
                continue
            }

            let newMatches = !checkNew.isEmpty && !cmpNew.isEmpty
                && linesOverlapSignificantly(hunkLines: checkNew, snippetLines: cmpNew)
            let oldMatches = !checkOld.isEmpty && !cmpOld.isEmpty
                && linesOverlapSignificantly(hunkLines: checkOld, snippetLines: cmpOld)

            // Replacement hunk: when snippet provides both old and new sides, require BOTH sides to match
            // so two independent edits that happen to produce the same common replacement (e.g. `return nil`)
            // are cleanly distinguished by their original lines.
            if !checkNew.isEmpty && !checkOld.isEmpty {
                if !cmpOld.isEmpty && !cmpNew.isEmpty {
                    if newMatches && oldMatches {
                        return true
                    }
                } else if !cmpNew.isEmpty {
                    if newMatches && !isLowInformationLines(checkNew) {
                        return true
                    }
                } else if !cmpOld.isEmpty {
                    if oldMatches && !isLowInformationLines(checkOld) {
                        return true
                    }
                }
            } else if !checkNew.isEmpty {
                if newMatches { return true }
            } else if !checkOld.isEmpty {
                if oldMatches { return true }
            }
        }
        return false
    }

    private static func isLowInformationLines(_ lines: [String]) -> Bool {
        guard lines.count == 1, let only = lines.first else { return false }
        let trimmed = only.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= 4 || lowInformationSingleLines.contains(trimmed)
    }

    private static func linesOverlapSignificantly(hunkLines: [String], snippetLines: [String]) -> Bool {
        guard !hunkLines.isEmpty, !snippetLines.isEmpty else { return false }
        // Exact match or hunk contained inside a larger snippet (common when `oldText`/`newText` carry context lines).
        if containsContiguousSubsequence(needle: hunkLines, in: snippetLines) {
            return true
        }
        // Reverse direction (snippet contained inside a larger hunk): guard against generic 1-line boilerplate
        // snippets like `}` or `return nil` matching an unrelated multi-line hunk.
        if !isLowInformationLines(snippetLines)
            && containsContiguousSubsequence(needle: snippetLines, in: hunkLines) {
            return true
        }
        // Fallback: high bag-of-lines overlap ratio (>= 70% of hunk lines appear in snippet), excluding trivial 1-line boilerplate.
        if isLowInformationLines(hunkLines) || isLowInformationLines(snippetLines) {
            return hunkLines == snippetLines
        }
        var snippetCounts: [String: Int] = [:]
        for line in snippetLines {
            snippetCounts[line, default: 0] += 1
        }
        var matched = 0
        for line in hunkLines {
            if let count = snippetCounts[line], count > 0 {
                matched += 1
                snippetCounts[line] = count - 1
            }
        }
        return Double(matched) / Double(hunkLines.count) >= 0.7
    }

    static func containsContiguousSubsequence(needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        for start in 0...(haystack.count - needle.count) {
            var allEqual = true
            for offset in 0..<needle.count {
                if haystack[start + offset] != needle[offset] {
                    allEqual = false
                    break
                }
            }
            if allEqual { return true }
        }
        return false
    }

    private static func extractSnippetsFromPayload(
        _ payload: String,
        fallbackPaths: Set<String>,
        targetPaths: Set<String>,
        allowFullWrite: Bool,
        repoRoot: URL
    ) -> [ToolEditSnippet] {
        var snippets: [ToolEditSnippet] = []

        if let data = payload.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            collectJSONEditSnippets(
                from: json,
                inheritedPaths: fallbackPaths,
                targetPaths: targetPaths,
                allowFullWrite: allowFullWrite,
                repoRoot: repoRoot,
                into: &snippets
            )
            // When payload parsed cleanly as JSON, embedded patch strings were already extracted by `collectJSONEditSnippets`;
            // avoid re-scanning the raw JSON text to prevent duplicate snippets.
            return snippets
        }

        snippets.append(contentsOf: extractPatchSnippets(
            from: payload,
            fallbackPaths: fallbackPaths,
            targetPaths: targetPaths,
            repoRoot: repoRoot
        ))

        return snippets
    }

    private static func collectJSONEditSnippets(
        from value: Any,
        inheritedPaths: Set<String>,
        targetPaths: Set<String>,
        allowFullWrite: Bool,
        repoRoot: URL,
        into out: inout [ToolEditSnippet]
    ) {
        if let dict = value as? [String: Any] {
            let directPathKeys = [
                "path", "file_path", "filepath", "targetfile", "target_file",
                "absolutepath", "absolute_path", "file", "new_path", "old_path",
            ]
            var localPaths: Set<String> = []
            for (k, v) in dict {
                if directPathKeys.contains(k.lowercased()), let raw = v as? String,
                   let rel = SessionFileAttribution.normalizeToRepoRelative(raw, repoRoot: repoRoot) {
                    localPaths.insert(rel)
                }
            }
            // When a nested object explicitly declares its own file path(s), override inherited parent paths
            // instead of merging them so multi-file tool payloads never cross-contaminate.
            let currentPaths = localPaths.isEmpty ? inheritedPaths : localPaths
            let matchesTarget = !currentPaths.isDisjoint(with: targetPaths)

            // Check embedded patch strings (e.g. `apply_patch` input JSON: `{"patch": "..."}` or diff strings in tool output JSON).
            for patchKey in ["patch", "diff", "input", "unified_diff", "unifieddiff", "patch_text", "output", "result"] {
                if let patchStr = valueIgnoringCase(in: dict, keys: [patchKey]), !patchStr.isEmpty {
                    let parsed = extractPatchSnippets(
                        from: patchStr,
                        fallbackPaths: currentPaths,
                        targetPaths: targetPaths,
                        repoRoot: repoRoot
                    )
                    out.append(contentsOf: parsed)
                }
            }

            if matchesTarget {
                let oldText = valueIgnoringCase(in: dict, keys: [
                    "old_string", "oldstring", "old_text", "oldtext", "old_str", "oldstr",
                    "targetcontent", "target_content", "search",
                ])
                let newText = valueIgnoringCase(in: dict, keys: [
                    "new_string", "newstring", "new_text", "newtext", "new_str", "newstr",
                    "replacementcontent", "replacement_content", "replacement", "replace",
                ])
                // Antigravity `edit_file` uses `Target` / `Replacement`; only treat `Target` as old text
                // when explicitly paired with a replacement field (including `""` for deletions) so standalone
                // metadata keys like `{"target": "Foo.swift:10-20"}` are never misinterpreted as code lines.
                let resolvedOldText: String? = oldText
                    ?? (newText != nil ? valueIgnoringCase(in: dict, keys: ["target"]) : nil)

                if resolvedOldText != nil || newText != nil {
                    out.append(ToolEditSnippet(
                        oldLines: resolvedOldText.map(splitSnippetLines) ?? [],
                        newLines: newText.map(splitSnippetLines) ?? [],
                        isFullWrite: false
                    ))
                } else if allowFullWrite,
                          let content = valueIgnoringCase(in: dict, keys: [
                              "content", "codecontent", "code_content", "file_text",
                          ]), !content.isEmpty {
                    out.append(ToolEditSnippet(
                        oldLines: [],
                        newLines: splitSnippetLines(content),
                        isFullWrite: true
                    ))
                }
            }

            for (_, child) in dict {
                if child is [String: Any] || child is [Any] {
                    collectJSONEditSnippets(
                        from: child,
                        inheritedPaths: currentPaths,
                        targetPaths: targetPaths,
                        allowFullWrite: allowFullWrite,
                        repoRoot: repoRoot,
                        into: &out
                    )
                }
            }
        } else if let array = value as? [Any] {
            for element in array {
                collectJSONEditSnippets(
                    from: element,
                    inheritedPaths: inheritedPaths,
                    targetPaths: targetPaths,
                    allowFullWrite: allowFullWrite,
                    repoRoot: repoRoot,
                    into: &out
                )
            }
        }
    }

    private static func valueIgnoringCase(in dict: [String: Any], keys: [String]) -> String? {
        for wanted in keys {
            for (k, v) in dict where k.lowercased() == wanted {
                if let str = v as? String { return str }
            }
        }
        return nil
    }

    /// Parses both Codex `*** Begin Patch` / `*** Update File: <path>` / `*** Move to: <path>` blocks
    /// and standard unified diffs (including deletions `--- a/X` + `+++ /dev/null` and tab-delimited timestamps).
    static func extractPatchSnippets(
        from text: String,
        fallbackPaths: Set<String>,
        targetPaths: Set<String>,
        repoRoot: URL
    ) -> [ToolEditSnippet] {
        guard text.contains("*** Update File:") || text.contains("*** Add File:")
            || text.contains("*** Delete File:")
            || text.contains("+++ b/") || text.contains("+++ /dev/null")
            || text.contains("@@ ") else {
            return []
        }

        let lines = splitSnippetLines(text)
        var currentFileMatches = !fallbackPaths.isDisjoint(with: targetPaths)
        var pendingMinusPathMatches: Bool? = nil
        var snippets: [ToolEditSnippet] = []
        var curOld: [String] = []
        var curNew: [String] = []

        func flushBlock() {
            if currentFileMatches && (!curOld.isEmpty || !curNew.isEmpty) {
                snippets.append(ToolEditSnippet(oldLines: curOld, newLines: curNew, isFullWrite: false))
            }
            curOld.removeAll(keepingCapacity: true)
            curNew.removeAll(keepingCapacity: true)
        }

        func stripHeaderTimestamp(_ raw: String) -> String {
            let beforeTab = raw.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? raw
            return beforeTab.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func matchesHeaderPath(_ rawPath: String, stripPrefix: String) -> Bool {
            var cleaned = stripHeaderTimestamp(rawPath)
            if cleaned.hasPrefix(stripPrefix) {
                cleaned = String(cleaned.dropFirst(stripPrefix.count))
            }
            guard let rel = SessionFileAttribution.normalizeToRepoRelative(cleaned, repoRoot: repoRoot) else {
                return false
            }
            return targetPaths.contains(rel)
        }

        for line in lines {
            if line.hasPrefix("*** Update File: ") || line.hasPrefix("*** Add File: ") || line.hasPrefix("*** Delete File: ") {
                flushBlock()
                pendingMinusPathMatches = nil
                let raw = line.split(separator: ":", maxSplits: 1).last
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                if let rel = SessionFileAttribution.normalizeToRepoRelative(raw, repoRoot: repoRoot) {
                    currentFileMatches = targetPaths.contains(rel)
                } else {
                    currentFileMatches = false
                }
                continue
            }
            if line.hasPrefix("*** Move to: ") {
                let raw = line.split(separator: ":", maxSplits: 1).last
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                if let rel = SessionFileAttribution.normalizeToRepoRelative(raw, repoRoot: repoRoot),
                   targetPaths.contains(rel) {
                    currentFileMatches = true
                }
                continue
            }
            if line.hasPrefix("diff --git ") {
                flushBlock()
                pendingMinusPathMatches = nil
                currentFileMatches = false
                continue
            }
            if line.hasPrefix("--- ") {
                flushBlock()
                let raw = stripHeaderTimestamp(String(line.dropFirst(4)))
                if raw == "/dev/null" {
                    pendingMinusPathMatches = false
                } else {
                    pendingMinusPathMatches = matchesHeaderPath(raw, stripPrefix: "a/")
                }
                continue
            }
            if line.hasPrefix("+++ ") {
                flushBlock()
                let raw = stripHeaderTimestamp(String(line.dropFirst(4)))
                if raw == "/dev/null" {
                    // Deleted file in unified diff: inherit match status from the preceding `--- a/<path>` header
                    // so unrelated deletions never bleed into a previous target file's snippets.
                    currentFileMatches = pendingMinusPathMatches ?? false
                } else {
                    let plusMatches = matchesHeaderPath(raw, stripPrefix: "b/")
                    currentFileMatches = plusMatches || (pendingMinusPathMatches == true)
                }
                pendingMinusPathMatches = nil
                continue
            }
            if line.hasPrefix("@@") {
                flushBlock()
                continue
            }
            if line.hasPrefix("*** End Patch") {
                flushBlock()
                currentFileMatches = false
                pendingMinusPathMatches = nil
                continue
            }

            guard currentFileMatches else { continue }
            if line.hasPrefix("-") && !line.hasPrefix("---") {
                curOld.append(String(line.dropFirst()))
            } else if line.hasPrefix("+") && !line.hasPrefix("+++") {
                curNew.append(String(line.dropFirst()))
            } else if line.hasPrefix(" ") {
                if !curOld.isEmpty || !curNew.isEmpty {
                    flushBlock()
                }
            }
        }
        flushBlock()
        return snippets
    }

    private static func splitSnippetLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" && normalized.hasSuffix("\n") {
            lines.removeLast()
        }
        return lines
    }
}
