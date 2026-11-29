import Foundation

/// Pure tool-call attribution analyzer used to isolate a turn's modified files from concurrent or interleaved sessions
/// sharing the same repository/worktree directory.
enum SessionFileAttribution {
    struct TurnAttribution: Equatable, Sendable {
        var editedPaths: Set<String> = []
        var hasShellCommands: Bool = false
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
        "replace_file_content", "multi_replace_file_content",
        "multiedit", "multi_edit",
        "notebookedit", "notebook_edit",
        "apply_patch", "file changes", "file_change", "filechange",
        "delete_file", "remove_file", "move_file", "rename_file",
    ]

    private static let editPathKeys: Set<String> = [
        "path", "file_path", "filepath",
        "targetfile", "target_file",
        "absolutepath", "absolute_path",
        "notebook_path", "notebookpath",
        "destination", "dest",
        "new_path", "newpath", "old_path", "oldpath",
        "file",
    ]

    private static let editPathArrayKeys: Set<String> = [
        "paths", "files", "changes", "targets",
    ]

    /// Analyzes `items` (and any spawned child subagent threads) to identify explicitly edited repo-relative file paths
    /// and whether any shell/command tool ran during the turn.
    static func analyze(
        items: [AgentTurnItem],
        childThreads: [AgentThreadRecord] = [],
        repoRoot: URL
    ) -> TurnAttribution {
        var result = TurnAttribution()
        analyzeItems(items, repoRoot: repoRoot, into: &result)
        for child in childThreads {
            for turn in child.turns {
                analyzeItems(turn.items, repoRoot: repoRoot, into: &result)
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

        if !selfAttribution.editedPaths.isEmpty && !selfAttribution.hasShellCommands {
            return files.filter { file in
                selfAttribution.editedPaths.contains(file.path)
                    || (file.oldPath.map { selfAttribution.editedPaths.contains($0) } ?? false)
            }
        }

        let excluded = peerExcludedPaths.subtracting(selfAttribution.editedPaths)
        if !excluded.isEmpty {
            return files.filter { file in
                !excluded.contains(file.path)
                    && !(file.oldPath.map { excluded.contains($0) } ?? false)
            }
        }

        if hasOverlappingPeerRuns && !selfAttribution.editedPaths.isEmpty {
            return files.filter { file in
                selfAttribution.editedPaths.contains(file.path)
                    || (file.oldPath.map { selfAttribution.editedPaths.contains($0) } ?? false)
            }
        }

        return files
    }

    // MARK: - Helpers

    private static func analyzeItems(
        _ items: [AgentTurnItem],
        repoRoot: URL,
        into attribution: inout TurnAttribution
    ) {
        for item in items {
            guard case .toolCall(_, let title, let kind, let input, _, _, _, _) = item.kind else {
                continue
            }
            let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if shellKinds.contains(normalizedKind) || CommandToolFormatter.isGenericCommandToolName(title) {
                attribution.hasShellCommands = true
            }

            let isEditTool = editKinds.contains(normalizedKind)
                || editToolNames.contains(normalizedTitle)
                || editToolNames.contains(where: { normalizedTitle.hasPrefix($0 + " ") || normalizedTitle.hasPrefix($0 + ":") })

            guard isEditTool, let input, !input.isEmpty else { continue }
            for path in extractNormalizedPaths(from: input, repoRoot: repoRoot) {
                attribution.editedPaths.insert(path)
            }
        }
    }

    static func extractNormalizedPaths(from input: String, repoRoot: URL) -> [String] {
        var rawPaths: [String] = []
        if let data = input.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            collectJSONPaths(from: json, currentKey: nil, into: &rawPaths)
        }
        if rawPaths.isEmpty {
            collectTextPaths(from: input, into: &rawPaths)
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
        let keyAlternation = "path|file_path|filePath|TargetFile|target_file|targetFile|AbsolutePath|absolutePath|notebook_path|destination|new_path|old_path|file"
        let pattern = "(?:\"(?:" + keyAlternation + ")\"\\s*:\\s*\"([^\"]+)\")|(?:(?:" + keyAlternation + ")\\s*[:=]\\s*([^\\s,;\"'\\]}]+))"
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                for group in 1..<match.numberOfRanges {
                    let r = match.range(at: group)
                    if r.location != NSNotFound, r.length > 0 {
                        out.append(ns.substring(with: r))
                    }
                }
            }
        }
        if out.isEmpty {
            for rawLine in text.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      !trimmed.contains("{"),
                      !trimmed.contains("}"),
                      trimmed.contains("/") || trimmed.contains(".") else { continue }
                if !trimmed.contains(" ") {
                    out.append(trimmed)
                }
            }
        }
    }

    static func normalizeToRepoRelative(_ rawPath: String, repoRoot: URL) -> String? {
        var trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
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
