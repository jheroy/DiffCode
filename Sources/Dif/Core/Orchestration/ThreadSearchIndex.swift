import Foundation

// MARK: - Compression Utilities

/// Lightweight zlib compression helpers backed by Apple's native Foundation `NSData.CompressionAlgorithm.zlib`.
enum ThreadCompression {
    /// Compresses `data` using raw zlib (RFC 1950/1951 via Foundation's `.zlib`).
    static func compress(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .zlib) as Data
    }

    /// Decompresses zlib-compressed `data`.
    static func decompress(_ data: Data) throws -> Data {
        try (data as NSData).decompressed(using: .zlib) as Data
    }
}

// MARK: - Thread Full-Text Search Index

/// Compact per-thread full-text record stored in `threads/search-index.zlib`.
/// Keeps `index.json` tiny at launch while enabling millisecond searches across titles, user prompts, and assistant replies.
struct ThreadSearchDocument: Identifiable, Codable, Equatable, Sendable {
    struct TurnText: Codable, Equatable, Sendable {
        /// Turn identifier for jumping directly to the matched turn; `nil` for queued user messages.
        var turnID: UUID?
        /// Cleaned user-authored text for this turn (primary prompt + any in-flight steer messages).
        var userText: String
        /// Assistant final markdown reply for this turn.
        var assistantText: String
    }

    var id: UUID
    var updatedAt: Date
    var title: String
    var turns: [TurnText]

    /// Builds a search document from a hydrated `AgentThreadRecord`.
    static func make(from record: AgentThreadRecord) -> ThreadSearchDocument {
        var turnEntries: [TurnText] = []
        turnEntries.reserveCapacity(record.turns.count + (record.queuedMessages.isEmpty ? 0 : 1))

        for turn in record.turns {
            var userParts: [String] = []
            let cleanedMain = cleanUserText(turn.userMessage)
            if !cleanedMain.isEmpty {
                userParts.append(cleanedMain)
            }
            for item in turn.items {
                if case .userSteerMessage(let text, _, _, _) = item.kind {
                    let cleanedSteer = cleanUserText(text)
                    if !cleanedSteer.isEmpty {
                        userParts.append(cleanedSteer)
                    }
                }
            }
            let joinedUser = userParts.joined(separator: "\n")
            let cleanedAssistant = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if !joinedUser.isEmpty || !cleanedAssistant.isEmpty {
                turnEntries.append(TurnText(
                    turnID: turn.id,
                    userText: joinedUser,
                    assistantText: cleanedAssistant
                ))
            }
        }

        if !record.queuedMessages.isEmpty {
            let queuedTexts = record.queuedMessages
                .map { cleanUserText($0.text) }
                .filter { !$0.isEmpty }
            if !queuedTexts.isEmpty {
                turnEntries.append(TurnText(
                    turnID: nil,
                    userText: queuedTexts.joined(separator: "\n"),
                    assistantText: ""
                ))
            }
        }

        return ThreadSearchDocument(
            id: record.id,
            updatedAt: record.updatedAt,
            title: record.title,
            turns: turnEntries
        )
    }

    /// Strips prompt context envelopes and internal inline reference tokens to recover pure user-authored text.
    static func cleanUserText(_ rawMessage: String) -> String {
        let userText = AgentPromptContextEnvelope.extract(from: rawMessage).userMessage
        let plain = ImageReferenceCodec.plainDisplayString(
            from: AssistantCitationCodec.plainDisplayString(
                from: SessionReferenceCodec.plainDisplayString(from: userText)
            )
        )
        return plain.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Top-level versioned envelope persisted to `threads/search-index.zlib`.
struct ThreadSearchIndexEnvelope: Codable, Sendable {
    static let currentVersion = 1
    var version: Int = ThreadSearchIndexEnvelope.currentVersion
    var documents: [ThreadSearchDocument]
}

// MARK: - Attachment Reference Extraction

/// Extracts normalized `"agent-attachments/<filename>"` references from a hydrated thread record so
/// `index.json` preserves attachment ownership even after settled thread payloads are compressed.
enum ThreadAttachmentReferenceExtractor {
    static func extractRelativePaths(from record: AgentThreadRecord) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        func appendFromPath(_ rawPath: String?) {
            guard let rawPath, !rawPath.isEmpty else { return }
            guard let relative = normalizedRelativePath(from: rawPath) else { return }
            if seen.insert(relative).inserted {
                result.append(relative)
            }
        }

        func appendFromAttachments(_ attachments: [ChatAttachment]) {
            for att in attachments {
                appendFromPath(att.path)
            }
        }

        func appendFromText(_ text: String) {
            guard text.contains("agent-attachments") else { return }
            let bytes = Array(text.utf8)
            for name in scanAttachmentFileNames(in: bytes) {
                let relative = "agent-attachments/\(name)"
                if seen.insert(relative).inserted {
                    result.append(relative)
                }
            }
        }

        for turn in record.turns {
            appendFromAttachments(turn.attachments)
            appendFromText(turn.userMessage)
            if let fullPrompt = turn.fullPrompt {
                appendFromText(fullPrompt)
            }
            for item in turn.items {
                if case .userSteerMessage(let text, let fullPrompt, let steerAttachments, _) = item.kind {
                    appendFromAttachments(steerAttachments)
                    appendFromText(text)
                    if let fullPrompt {
                        appendFromText(fullPrompt)
                    }
                }
            }
        }

        for queued in record.queuedMessages {
            appendFromAttachments(queued.attachments)
            appendFromText(queued.text)
        }

        return result.sorted()
    }

    private static func normalizedRelativePath(from rawPath: String) -> String? {
        guard let range = rawPath.range(of: "agent-attachments/") else { return nil }
        let suffix = String(rawPath[range.upperBound...])
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..") else { return nil }
        return "agent-attachments/\(trimmed)"
    }

    private static func scanAttachmentFileNames(in bytes: [UInt8]) -> [String] {
        let prefix = Array("agent-attachments".utf8)
        let prefixCount = prefix.count
        let count = bytes.count
        guard count > prefixCount + 1 else { return [] }
        let prefixFirst = prefix[0]
        var names: [String] = []
        var i = 0
        let maxStart = count - prefixCount - 1
        while i <= maxStart {
            if bytes[i] == prefixFirst {
                var matched = true
                var j = 1
                while j < prefixCount {
                    if bytes[i + j] != prefix[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched {
                    let afterPrefix = i + prefixCount
                    let nameStart: Int?
                    if bytes[afterPrefix] == 0x2F { // '/'
                        nameStart = afterPrefix + 1
                    } else if bytes[afterPrefix] == 0x5C,
                              afterPrefix + 1 < count,
                              bytes[afterPrefix + 1] == 0x2F {
                        nameStart = afterPrefix + 2
                    } else {
                        nameStart = nil
                    }
                    if let start = nameStart, start < count {
                        var end = start
                        while end < count {
                            let b = bytes[end]
                            if b == 0x22 || b == 0x5C || b == 0x0A || b == 0x0D || b == 0x20 || b == 0x09 || b == 0x3C || b == 0x3E {
                                break
                            }
                            end += 1
                        }
                        if end > start {
                            let filename = String(decoding: bytes[start..<end], as: UTF8.self)
                            if !filename.isEmpty, !filename.contains(".."), !filename.contains("/") {
                                names.append(filename)
                            }
                        }
                        i = end
                        continue
                    }
                }
            }
            i += 1
        }
        return names
    }
}

// MARK: - Search Matching & Contextual Snippet Highlighting

/// UTF-16 offset range inside a displayed string (safe to send across concurrency boundaries and map cleanly to `AttributedString`).
struct HighlightRange: Equatable, Hashable, Sendable {
    var location: Int
    var length: Int
}

/// Indicates which part of a thread matched the user's query.
enum ThreadSearchMatchSource: Int, Equatable, Hashable, Sendable {
    case none = 0
    case title = 1
    case metadata = 2
    case userMessage = 3
    case assistantReply = 4
}

/// Ranked candidate produced by `ThreadSearchEngine` for Quick Open / Search Everywhere.
struct ThreadSearchCandidate: Identifiable, Equatable, Sendable {
    var id: UUID { threadID }
    var threadID: UUID
    var title: String
    var titleHighlightRanges: [HighlightRange]
    var projectID: UUID?
    var repoRootPath: String?
    var worktreePath: String?
    var branch: String?
    var isSettled: Bool
    var isArchived: Bool
    var isRunning: Bool
    var pendingInputKind: AgentThreadPendingInputKind?
    var updatedAt: Date
    var matchSource: ThreadSearchMatchSource
    var matchedTurnID: UUID?
    /// Displayed preview text (either a contextual ellipsis snippet around the matched keyword, or a fallback preview).
    var snippetText: String
    /// Highlight ranges within `snippetText`.
    var snippetHighlightRanges: [HighlightRange]
    var score: Int
}

/// Input snapshot describing one searchable thread (metadata + full-text document).
struct ThreadSearchInput: Sendable {
    var entry: ThreadIndexEntry
    var document: ThreadSearchDocument?
    var projectDisplayName: String?
    var worktreeDisplayName: String?
    var resolvedBranch: String?
}

/// Pure, `Sendable` ranking & contextual snippet builder for searching all threads (active + settled).
enum ThreadSearchEngine {
    static let defaultLeadingContextChars = 24
    static let defaultTrailingContextChars = 68

    /// Ranks searchable threads against `rawQuery`.
    /// When `rawQuery` is empty, returns threads ordered by pinned/recency with a compact preview snippet.
    static func search(
        query rawQuery: String,
        in inputs: [ThreadSearchInput],
        limit: Int = 80,
        isCancelled: () -> Bool = { false }
    ) -> [ThreadSearchCandidate] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let sorted = inputs.sorted { lhs, rhs in
                if lhs.entry.isSettled != rhs.entry.isSettled {
                    return !lhs.entry.isSettled && rhs.entry.isSettled
                }
                if lhs.entry.isPinned != rhs.entry.isPinned {
                    return lhs.entry.isPinned && !rhs.entry.isPinned
                }
                if lhs.entry.updatedAt != rhs.entry.updatedAt {
                    return lhs.entry.updatedAt > rhs.entry.updatedAt
                }
                return lhs.entry.id.uuidString < rhs.entry.id.uuidString
            }
            return sorted.prefix(limit).map { input in
                makeFallbackCandidate(from: input, matchSource: .none, titleHighlights: [], score: 0)
            }
        }

        let tokens = tokenize(trimmed)
        guard !tokens.isEmpty else { return [] }

        var results: [ThreadSearchCandidate] = []
        results.reserveCapacity(min(inputs.count, limit))

        for input in inputs {
            if isCancelled() { return [] }
            if let matched = match(input: input, fullQuery: trimmed, tokens: tokens) {
                results.append(matched)
            }
        }

        results.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.threadID.uuidString < rhs.threadID.uuidString
        }
        return Array(results.prefix(limit))
    }

    /// Builds a contextual snippet around the first match in `rawText`, prefixing/suffixing `"…"` when trimmed,
    /// and returns UTF-16 highlight ranges for every matching keyword inside the snippet.
    static func buildContextualSnippet(
        from rawText: String,
        fullQuery: String,
        tokens: [String],
        leadingChars: Int = defaultLeadingContextChars,
        trailingChars: Int = defaultTrailingContextChars
    ) -> (snippet: String, highlights: [HighlightRange])? {
        let collapsed = collapseWhitespace(rawText)
        guard !collapsed.isEmpty else { return nil }

        let primaryRange = findFirstMatchRange(in: collapsed, fullQuery: fullQuery, tokens: tokens)
        guard let anchor = primaryRange else { return nil }

        let startIdx = collapsed.index(
            anchor.lowerBound,
            offsetBy: -leadingChars,
            limitedBy: collapsed.startIndex
        ) ?? collapsed.startIndex
        let endIdx = collapsed.index(
            anchor.upperBound,
            offsetBy: trailingChars,
            limitedBy: collapsed.endIndex
        ) ?? collapsed.endIndex

        let needsLeadingEllipsis = startIdx > collapsed.startIndex
        let needsTrailingEllipsis = endIdx < collapsed.endIndex

        var core = String(collapsed[startIdx..<endIdx])
        // Trim partial leading/trailing spaces cleanly without touching matched text.
        if needsLeadingEllipsis {
            while core.first == " " {
                core.removeFirst()
            }
        }
        if needsTrailingEllipsis {
            while core.last == " " {
                core.removeLast()
            }
        }

        let snippet = (needsLeadingEllipsis ? "…" : "") + core + (needsTrailingEllipsis ? "…" : "")
        let highlights = findAllHighlightRanges(in: snippet, fullQuery: fullQuery, tokens: tokens)
        return (snippet, highlights)
    }

    /// Finds UTF-16 highlight ranges for all occurrences of `fullQuery` (or each token) in `text`.
    static func findAllHighlightRanges(
        in text: String,
        fullQuery: String,
        tokens: [String]
    ) -> [HighlightRange] {
        guard !text.isEmpty else { return [] }
        var rawRanges: [Range<String.Index>] = []

        // Prefer full phrase matches; also highlight individual tokens when query has multiple words.
        let searchTerms: [String] = {
            if tokens.count <= 1 {
                return [fullQuery]
            }
            var terms = [fullQuery]
            terms.append(contentsOf: tokens)
            return terms
        }()

        for term in searchTerms where !term.isEmpty {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex) {
                rawRanges.append(found)
                searchStart = found.upperBound
            }
        }

        guard !rawRanges.isEmpty else { return [] }

        // Convert to UTF-16 ranges and merge overlapping intervals.
        let nsText = text as NSString
        var utf16Ranges = rawRanges.map { range -> (Int, Int) in
            let nsRange = NSRange(range, in: text)
            let loc = max(0, min(nsRange.location, nsText.length))
            let end = max(loc, min(nsRange.location + nsRange.length, nsText.length))
            return (loc, end)
        }
        utf16Ranges.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }

        var merged: [HighlightRange] = []
        for (start, end) in utf16Ranges where end > start {
            if let last = merged.last, start <= last.location + last.length {
                let newEnd = max(last.location + last.length, end)
                merged[merged.count - 1] = HighlightRange(location: last.location, length: newEnd - last.location)
            } else {
                merged.append(HighlightRange(location: start, length: end - start))
            }
        }
        return merged
    }

    // MARK: - Private Matching

    private static func match(
        input: ThreadSearchInput,
        fullQuery: String,
        tokens: [String]
    ) -> ThreadSearchCandidate? {
        let title = input.entry.title
        let titleExact = matchesAllTokens(in: title, fullQuery: fullQuery, tokens: tokens)
        let titleHighlights = titleExact ? findAllHighlightRanges(in: title, fullQuery: fullQuery, tokens: tokens) : []

        // Search turns from newest to oldest so the most recent matching prompt/reply is shown first.
        var bestUserMatch: (turnID: UUID?, snippet: String, highlights: [HighlightRange], isExactPhrase: Bool)?
        var bestAssistantMatch: (turnID: UUID?, snippet: String, highlights: [HighlightRange], isExactPhrase: Bool)?

        if let doc = input.document {
            for turn in doc.turns.reversed() {
                if bestUserMatch == nil, !turn.userText.isEmpty,
                   matchesAllTokens(in: turn.userText, fullQuery: fullQuery, tokens: tokens),
                   let built = buildContextualSnippet(from: turn.userText, fullQuery: fullQuery, tokens: tokens) {
                    let isPhrase = turn.userText.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    bestUserMatch = (turn.turnID, built.snippet, built.highlights, isPhrase)
                }
                if bestAssistantMatch == nil, !turn.assistantText.isEmpty,
                   matchesAllTokens(in: turn.assistantText, fullQuery: fullQuery, tokens: tokens),
                   let built = buildContextualSnippet(from: turn.assistantText, fullQuery: fullQuery, tokens: tokens) {
                    let isPhrase = turn.assistantText.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    bestAssistantMatch = (turn.turnID, built.snippet, built.highlights, isPhrase)
                }
                if bestUserMatch != nil && bestAssistantMatch != nil {
                    break
                }
            }
        } else if let preview = input.entry.latestMessagePreview, !preview.isEmpty,
                  matchesAllTokens(in: preview, fullQuery: fullQuery, tokens: tokens),
                  let built = buildContextualSnippet(from: preview, fullQuery: fullQuery, tokens: tokens) {
            let isPhrase = preview.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            if input.entry.latestMessageRole == "user" {
                bestUserMatch = (input.entry.latestTurnID, built.snippet, built.highlights, isPhrase)
            } else {
                bestAssistantMatch = (input.entry.latestTurnID, built.snippet, built.highlights, isPhrase)
            }
        }

        // Metadata match (project name, worktree directory, branch name).
        let metadataFields = [
            input.projectDisplayName,
            input.worktreeDisplayName,
            input.resolvedBranch,
            input.entry.worktreePath.map { ($0 as NSString).lastPathComponent },
            input.entry.repoRootPath.map { ($0 as NSString).lastPathComponent },
            input.entry.branch,
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        let metadataMatched = !metadataFields.isEmpty && matchesAllTokens(in: metadataFields, fullQuery: fullQuery, tokens: tokens)

        // Tiered scoring: Title > User Message > Assistant Reply > Metadata.
        // Note: if title matched AND content also matched, still show the contextual content match snippet so user sees where it hit!
        if titleExact {
            let isExactPhrase = title.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            let isPrefix = title.lowercased().hasPrefix(fullQuery.lowercased())
            var score = 10_000 + (isExactPhrase ? 800 : 0) + (isPrefix ? 500 : 0)
            if bestUserMatch != nil { score += 200 }
            if bestAssistantMatch != nil { score += 100 }
            if !input.entry.isSettled { score += 60 }

            if let u = bestUserMatch {
                return makeCandidate(
                    from: input,
                    titleHighlights: titleHighlights,
                    matchSource: .userMessage,
                    matchedTurnID: u.turnID,
                    snippetText: u.snippet,
                    snippetHighlights: u.highlights,
                    score: score
                )
            }
            if let a = bestAssistantMatch {
                return makeCandidate(
                    from: input,
                    titleHighlights: titleHighlights,
                    matchSource: .assistantReply,
                    matchedTurnID: a.turnID,
                    snippetText: a.snippet,
                    snippetHighlights: a.highlights,
                    score: score
                )
            }
            return makeFallbackCandidate(
                from: input,
                matchSource: .title,
                titleHighlights: titleHighlights,
                score: score
            )
        }

        if let u = bestUserMatch {
            var score = 6_000 + (u.isExactPhrase ? 600 : 0)
            if metadataMatched { score += 200 }
            if !input.entry.isSettled { score += 60 }
            return makeCandidate(
                from: input,
                titleHighlights: [],
                matchSource: .userMessage,
                matchedTurnID: u.turnID,
                snippetText: u.snippet,
                snippetHighlights: u.highlights,
                score: score
            )
        }

        if let a = bestAssistantMatch {
            var score = 3_500 + (a.isExactPhrase ? 500 : 0)
            if metadataMatched { score += 200 }
            if !input.entry.isSettled { score += 60 }
            return makeCandidate(
                from: input,
                titleHighlights: [],
                matchSource: .assistantReply,
                matchedTurnID: a.turnID,
                snippetText: a.snippet,
                snippetHighlights: a.highlights,
                score: score
            )
        }

        if metadataMatched {
            let isExactPhrase = metadataFields.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            let score = 2_000 + (isExactPhrase ? 300 : 0) + (input.entry.isSettled ? 0 : 60)
            return makeFallbackCandidate(
                from: input,
                matchSource: .metadata,
                titleHighlights: [],
                score: score
            )
        }

        return nil
    }

    private static func makeFallbackCandidate(
        from input: ThreadSearchInput,
        matchSource: ThreadSearchMatchSource,
        titleHighlights: [HighlightRange],
        score: Int
    ) -> ThreadSearchCandidate {
        let previewText: String = {
            if let doc = input.document {
                if let lastUser = doc.turns.reversed().first(where: { !$0.userText.isEmpty })?.userText {
                    return truncatePreview(collapseWhitespace(lastUser))
                }
                if let lastAssistant = doc.turns.reversed().first(where: { !$0.assistantText.isEmpty })?.assistantText {
                    return truncatePreview(collapseWhitespace(lastAssistant))
                }
            }
            if let raw = input.entry.latestMessagePreview, !raw.isEmpty {
                let cleaned = input.entry.latestMessageRole == "user"
                    ? ThreadSearchDocument.cleanUserText(raw)
                    : raw
                return truncatePreview(collapseWhitespace(cleaned))
            }
            return ""
        }()

        return makeCandidate(
            from: input,
            titleHighlights: titleHighlights,
            matchSource: matchSource,
            matchedTurnID: nil,
            snippetText: previewText,
            snippetHighlights: [],
            score: score
        )
    }

    private static func makeCandidate(
        from input: ThreadSearchInput,
        titleHighlights: [HighlightRange],
        matchSource: ThreadSearchMatchSource,
        matchedTurnID: UUID?,
        snippetText: String,
        snippetHighlights: [HighlightRange],
        score: Int
    ) -> ThreadSearchCandidate {
        ThreadSearchCandidate(
            threadID: input.entry.id,
            title: input.entry.title,
            titleHighlightRanges: titleHighlights,
            projectID: input.entry.projectID,
            repoRootPath: input.entry.repoRootPath,
            worktreePath: input.entry.worktreePath,
            branch: input.resolvedBranch ?? input.entry.branch,
            isSettled: input.entry.isSettled,
            isArchived: input.entry.isArchived,
            isRunning: input.entry.isRunning,
            pendingInputKind: input.entry.pendingInputKind,
            updatedAt: input.entry.updatedAt,
            matchSource: matchSource,
            matchedTurnID: matchedTurnID,
            snippetText: snippetText,
            snippetHighlightRanges: snippetHighlights,
            score: score
        )
    }

    private static func tokenize(_ query: String) -> [String] {
        query
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func matchesAllTokens(in text: String, fullQuery: String, tokens: [String]) -> Bool {
        if text.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        guard tokens.count > 1 else { return false }
        for token in tokens {
            if text.range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                return false
            }
        }
        return true
    }

    private static func findFirstMatchRange(
        in text: String,
        fullQuery: String,
        tokens: [String]
    ) -> Range<String.Index>? {
        if let exact = text.range(of: fullQuery, options: [.caseInsensitive, .diacriticInsensitive]) {
            return exact
        }
        var earliest: Range<String.Index>?
        for token in tokens {
            if let found = text.range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) {
                if earliest == nil || found.lowerBound < earliest!.lowerBound {
                    earliest = found
                }
            }
        }
        return earliest
    }

    private static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(min(text.count, 512))
        var previousWasSpace = true
        for ch in text {
            if ch.isWhitespace || ch.isNewline {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.append(ch)
                previousWasSpace = false
            }
        }
        if result.last == " " {
            result.removeLast()
        }
        return result
    }

    private static func truncatePreview(_ text: String, maxChars: Int = 110) -> String {
        guard text.count > maxChars else { return text }
        let idx = text.index(text.startIndex, offsetBy: maxChars)
        return String(text[..<idx]).trimmingCharacters(in: .whitespaces) + "…"
    }
}
