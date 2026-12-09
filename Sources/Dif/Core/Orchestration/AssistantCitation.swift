import Foundation

/// Structured inline citation matching `t3code`'s `t3-citation://v1/...` schema,
/// enabling editable comment annotations, clean provider expansion, and jump-back highlight navigation.
struct AssistantCitation: Identifiable, Codable, Equatable, Hashable, Sendable {
    static let maxTextLength = 8_000
    static let maxCommentLength = 8_000
    static let maxContextLength = 32
    static let maxIDLength = 4_096
    static let maxProviderTotalTextLength = 12_000
    static let maxWireHrefLength =
        9 * (maxTextLength + maxCommentLength + 3 * maxIDLength + 2 * maxContextLength) + 1_000
    static let schemePrefix = "t3-citation://v1/"

    var version: Int = 1
    var environmentID: String = "local"
    var threadID: UUID
    var turnID: UUID?
    var messageID: String
    var text: String
    var prefix: String?
    var suffix: String?
    var comment: String?
    var sourceOrigin: AgentThreadOrigin?
    var start: Int? = nil
    var end: Int? = nil

    var id: String {
        "\(threadID.uuidString):\(turnID?.uuidString ?? messageID):\(Self.stableDigest(text))"
    }

    private static func stableDigest(_ text: String) -> String {
        // Deterministic 64-bit FNV-1a digest so `id` remains stable across process launches.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }

    /// Short human-friendly preview label for composer/bubble chips.
    var chipTitle: String {
        let singleLine = Self.collapseWhitespaceToSingleLine(text)
        if singleLine.count <= 44 { return singleLine }
        return String(singleLine.prefix(43)) + "…"
    }

    /// Trimmed annotation comment preserving internal line breaks, or `nil` when empty.
    var trimmedComment: String? {
        Self.nonEmptyTrimmed(comment)
    }

    /// Single-line annotation comment for compact inline pills, or `nil` when empty.
    var singleLineComment: String? {
        guard let trimmed = trimmedComment else { return nil }
        let singleLine = Self.collapseWhitespaceToSingleLine(trimmed)
        return singleLine.isEmpty ? nil : singleLine
    }

    private static func collapseWhitespaceToSingleLine(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let unreservedComponentAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static func encodeURIComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedComponentAllowed) ?? value
    }

    /// Clamps `value` from the start to at most `maxUTF16Units` UTF-16 code units without splitting a surrogate pair.
    static func clampUTF16Prefix(_ value: String, maxUnits: Int) -> String {
        guard maxUnits > 0, value.utf16.count > maxUnits else {
            return maxUnits <= 0 ? "" : value
        }
        let utf16 = value.utf16
        var idx = utf16.index(utf16.startIndex, offsetBy: maxUnits)
        if idx > utf16.startIndex {
            let prev = utf16[utf16.index(before: idx)]
            let curr = utf16[idx]
            if prev >= 0xD800 && prev <= 0xDBFF && curr >= 0xDC00 && curr <= 0xDFFF {
                idx = utf16.index(before: idx)
            }
        }
        return String(utf16[..<idx]) ?? ""
    }

    /// Clamps `value` from the end to at most `maxUTF16Units` UTF-16 code units without splitting a surrogate pair.
    static func clampUTF16Suffix(_ value: String, maxUnits: Int) -> String {
        guard maxUnits > 0, value.utf16.count > maxUnits else {
            return maxUnits <= 0 ? "" : value
        }
        let utf16 = value.utf16
        var idx = utf16.index(utf16.endIndex, offsetBy: -maxUnits)
        if idx > utf16.startIndex && idx < utf16.endIndex {
            let prev = utf16[utf16.index(before: idx)]
            let curr = utf16[idx]
            if prev >= 0xD800 && prev <= 0xDBFF && curr >= 0xDC00 && curr <= 0xDFFF {
                idx = utf16.index(after: idx)
            }
        }
        return String(utf16[idx...]) ?? ""
    }

    /// Encodes this citation into the desktop-internal `t3-citation://v1/<env>/<thread>/<message>?...` URL string.
    func encodeURL() -> String {
        var components = URLComponents()
        components.scheme = "t3-citation"
        components.host = "v1"
        let safeEnv = environmentID.isEmpty ? "local" : environmentID
        let safeMessage = messageID.isEmpty ? "assistant" : messageID
        components.path = "/\(safeEnv)/\(threadID.uuidString)/\(safeMessage)"

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "text", value: Self.clampUTF16Prefix(text, maxUnits: Self.maxTextLength))
        ]
        if let turnID {
            queryItems.append(URLQueryItem(name: "turnId", value: turnID.uuidString))
        }
        if let prefix, !prefix.isEmpty {
            queryItems.append(URLQueryItem(name: "prefix", value: String(prefix.prefix(48))))
        }
        if let suffix, !suffix.isEmpty {
            queryItems.append(URLQueryItem(name: "suffix", value: String(suffix.prefix(48))))
        }
        if let comment = comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
            queryItems.append(URLQueryItem(name: "comment", value: comment))
        }
        if let sourceOrigin {
            queryItems.append(URLQueryItem(name: "origin", value: sourceOrigin.rawValue))
        }
        components.queryItems = queryItems
        let raw = components.string ?? "\(Self.schemePrefix)\(safeEnv)/\(threadID.uuidString)/\(safeMessage)"
        // Percent-encode parentheses and `+` so embedded Markdown links stay valid and `+` never decodes as space.
        return raw
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: "+", with: "%2B")
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Encodes this citation into a strict `t3code`-protocol `t3-citation://v1/<env>/<thread>/<message>?...` URL
    /// accepted by `parseAssistantCitationHref` on t3code iOS/web (`text`, `start`, `end`, `prefix`, `suffix`, optional `comment`).
    func encodeT3WireURL(
        environmentID overrideEnvID: String? = nil,
        threadID overrideThreadID: String? = nil,
        messageID overrideMessageID: String? = nil,
        start overrideStart: Int? = nil,
        end overrideEnd: Int? = nil
    ) -> String {
        let rawEnv = Self.nonEmptyTrimmed(overrideEnvID)
            ?? Self.nonEmptyTrimmed(environmentID)
            ?? "local"
        let safeEnv = Self.clampUTF16Prefix(rawEnv, maxUnits: Self.maxIDLength)
        let rawThread = Self.nonEmptyTrimmed(overrideThreadID)
            ?? threadID.uuidString.lowercased()
        let safeThread = Self.clampUTF16Prefix(rawThread, maxUnits: Self.maxIDLength)
        let rawMsg = Self.nonEmptyTrimmed(overrideMessageID)
            ?? Self.nonEmptyTrimmed(messageID)
            ?? "assistant"
        let safeMsg = Self.clampUTF16Prefix(rawMsg, maxUnits: Self.maxIDLength)

        let clampedText = Self.clampUTF16Prefix(text, maxUnits: Self.maxTextLength)
        let clampedPrefix = Self.clampUTF16Suffix(prefix ?? "", maxUnits: Self.maxContextLength)
        let clampedSuffix = Self.clampUTF16Prefix(suffix ?? "", maxUnits: Self.maxContextLength)

        let resolvedStart = max(0, overrideStart ?? start ?? 0)
        let rawEnd = overrideEnd ?? end ?? (resolvedStart + max(1, clampedText.utf16.count))
        let resolvedEnd = max(resolvedStart + 1, rawEnd)

        var pairs: [(String, String)] = [
            ("text", clampedText),
            ("start", String(resolvedStart)),
            ("end", String(resolvedEnd)),
            ("prefix", clampedPrefix),
            ("suffix", clampedSuffix),
        ]
        if let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedComment.isEmpty {
            pairs.append(("comment", Self.clampUTF16Prefix(trimmedComment, maxUnits: Self.maxCommentLength)))
        }

        let path = [safeEnv, safeThread, safeMsg]
            .map(Self.encodeURIComponent)
            .joined(separator: "/")
        let query = pairs
            .map { "\(Self.encodeURIComponent($0.0))=\(Self.encodeURIComponent($0.1))" }
            .joined(separator: "&")
        return "\(Self.schemePrefix)\(path)?\(query)"
    }

    /// Encodes this citation as a Markdown link token embedded in composer text / persisted messages.
    func encodeMarkdownLink() -> String {
        "[Assistant quote](\(encodeURL()))"
    }

    private static func decodeQueryDictionary(from percentEncodedQuery: String) -> [String: String] {
        guard !percentEncodedQuery.isEmpty else { return [:] }
        let rawPairs = percentEncodedQuery.split(separator: "&", omittingEmptySubsequences: false)
        var rawItems: [(key: String, value: String)] = []
        rawItems.reserveCapacity(rawPairs.count)
        for pair in rawPairs {
            if let eqIdx = pair.firstIndex(of: "=") {
                rawItems.append((String(pair[..<eqIdx]), String(pair[pair.index(after: eqIdx)...])))
            } else if !pair.isEmpty {
                rawItems.append((String(pair), ""))
            }
        }

        // JS URLSearchParams encodes spaces as `+` and always emits `start` & `end` without `turnId`/`origin`.
        // Legacy Swift URLComponents encoded spaces as `%20` and left literal `+` unencoded.
        let rawKeys = Set(rawItems.compactMap { $0.key.removingPercentEncoding })
        let usesFormURLEncoding = rawKeys.contains("start")
            && rawKeys.contains("end")
            && !rawKeys.contains("turnId")
            && !rawKeys.contains("origin")

        func decodePart(_ raw: String) -> String {
            let normalized = usesFormURLEncoding ? raw.replacingOccurrences(of: "+", with: "%20") : raw
            return normalized.removingPercentEncoding ?? raw
        }

        var dict: [String: String] = [:]
        for item in rawItems {
            let key = decodePart(item.key)
            guard !key.isEmpty else { continue }
            dict[key] = decodePart(item.value)
        }
        return dict
    }

    static func inferredTurnUUID(fromMessageID messageID: String) -> UUID? {
        for prefix in ["turn-", "msg-asst-"] where messageID.hasPrefix(prefix) {
            let rest = String(messageID.dropFirst(prefix.count))
            if let direct = UUID(uuidString: rest) {
                return direct
            }
            if rest.count >= 36, let prefixUUID = UUID(uuidString: String(rest.prefix(36))) {
                return prefixUUID
            }
        }
        return nil
    }

    /// Parses a `t3-citation://v1/...` URL back into `AssistantCitation`.
    static func decode(from urlString: String) -> AssistantCitation? {
        guard urlString.hasPrefix(schemePrefix),
              let components = URLComponents(string: urlString),
              components.scheme == "t3-citation",
              components.host == "v1" else {
            return nil
        }
        let rawPath = components.percentEncodedPath
        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map {
            String($0).removingPercentEncoding ?? String($0)
        }
        guard rawSegments.count >= 3,
              let threadID = UUID(uuidString: rawSegments[1]) else {
            return nil
        }
        let envID = rawSegments[0]
        let messageID = rawSegments[2...].joined(separator: "/")
        let query = decodeQueryDictionary(from: components.percentEncodedQuery ?? "")
        guard let text = query["text"], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let turnID = query["turnId"].flatMap(UUID.init(uuidString:)) ?? inferredTurnUUID(fromMessageID: messageID)
        let origin = query["origin"].flatMap(AgentThreadOrigin.init(rawValue:))
        let start = query["start"].flatMap(Int.init)
        let end = query["end"].flatMap(Int.init)
        let prefix = query["prefix"].flatMap { $0.isEmpty ? nil : $0 }
        let suffix = query["suffix"].flatMap { $0.isEmpty ? nil : $0 }
        let comment = query["comment"].flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }

        return AssistantCitation(
            version: 1,
            environmentID: envID,
            threadID: threadID,
            turnID: turnID,
            messageID: messageID,
            text: text,
            prefix: prefix,
            suffix: suffix,
            comment: comment,
            sourceOrigin: origin,
            start: start,
            end: end
        )
    }
}

/// Codec for parsing, displaying, and expanding `t3-citation://v1/...` links and inline thread references.
enum AssistantCitationCodec {
    enum Segment: Equatable, Sendable {
        case text(String)
        case citation(AssistantCitation)
        case threadRef(ThreadLinkReference)
    }

    struct ThreadLinkReference: Equatable, Hashable, Sendable {
        var title: String
        var contextID: String
        var threadID: UUID?
        var environmentID: String?
    }

    private static let citationRegex: NSRegularExpression? = {
        // Matches percent-encoded URLs cleanly and remains backward-compatible with legacy links containing balanced `()`.
        let pattern = #"\[([^\[\]\n]{0,256})\]\((t3-citation://v1/(?:[^\s\(\)]|\([^\s\(\)]*\))+)\)"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let threadContextRegex: NSRegularExpression? = {
        let pattern = #"\[([^\[\]\n]{0,256})\]\((t3-context://v1/thread/([A-Za-z0-9_-]{1,128}))\)"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    /// Builds a Markdown `t3-context://v1/thread/thread_<uuid>` link token for Bring Back / Add to chat.
    static func encodeThreadReferenceLink(threadID: UUID, title: String) -> String {
        let cleanTitle = title
            .replacingOccurrences(of: "[", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanTitle.isEmpty ? "Side Chat" : cleanTitle
        return "[\(label)](t3-context://v1/thread/thread_\(threadID.uuidString))"
    }

    /// Extracts UUID from a `thread_<uuid>` or raw `<uuid>` context ID.
    static func threadUUID(fromContextID contextID: String) -> UUID? {
        if contextID.hasPrefix("thread_") {
            return UUID(uuidString: String(contextID.dropFirst("thread_".count)))
        }
        return UUID(uuidString: contextID)
    }

    /// Splits `text` into plain text, `AssistantCitation` chips, and `t3-context://v1/thread/...` chips.
    static func parseSegments(from text: String) -> [Segment] {
        guard text.contains("t3-citation://v1/") || text.contains("t3-context://v1/thread/") else {
            return text.isEmpty ? [] : [.text(text)]
        }

        struct MatchItem {
            var range: NSRange
            var segment: Segment
        }

        let nsText = text as NSString
        var matches: [MatchItem] = []

        if let citationRegex {
            for m in citationRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                let url = nsText.substring(with: m.range(at: 2))
                if let citation = AssistantCitation.decode(from: url) {
                    matches.append(MatchItem(range: m.range, segment: .citation(citation)))
                }
            }
        }
        if let threadContextRegex {
            for m in threadContextRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                let label = nsText.substring(with: m.range(at: 1))
                let contextID = nsText.substring(with: m.range(at: 3))
                let ref = ThreadLinkReference(
                    title: label,
                    contextID: contextID,
                    threadID: threadUUID(fromContextID: contextID),
                    environmentID: "local"
                )
                matches.append(MatchItem(range: m.range, segment: .threadRef(ref)))
            }
        }

        matches.sort { $0.range.location < $1.range.location }
        var segments: [Segment] = []
        var cursor = 0
        for item in matches {
            if item.range.location < cursor { continue }
            if item.range.location > cursor {
                segments.append(.text(nsText.substring(with: NSRange(location: cursor, length: item.range.location - cursor))))
            }
            segments.append(item.segment)
            cursor = item.range.location + item.range.length
        }
        if cursor < nsText.length {
            segments.append(.text(nsText.substring(from: cursor)))
        }
        return segments
    }

    /// Plain readable text with citation/thread tokens stripped or replaced with concise labels.
    static func plainDisplayString(from text: String) -> String {
        let segments = parseSegments(from: text)
        guard !segments.isEmpty else { return "" }
        return segments.map { seg in
            switch seg {
            case .text(let s):
                return s
            case .citation(let c):
                if let comment = c.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                    return "\"\(c.chipTitle)\" (\(comment))"
                }
                return "\"\(c.chipTitle)\""
            case .threadRef(let ref):
                return ref.title
            }
        }.joined()
    }

    /// Expands all `t3-citation://v1/...` links into `[assistant-quote-N]` markers + `<assistant_citations>` JSON block for providers.
    static func projectCitationsForProvider(in text: String) -> (text: String, hasCitations: Bool) {
        guard text.contains("t3-citation://v1/"), let citationRegex else {
            return (text, false)
        }
        let nsText = text as NSString
        let matches = citationRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return (text, false) }

        struct EncodedCitation: Encodable {
            var id: String
            var sourceThreadId: String
            var turnId: String?
            var messageId: String
            var text: String
            var truncated: Bool?
            var comment: String?
        }

        var out = ""
        var cursor = 0
        var counter = 0
        var remainingBudget = AssistantCitation.maxProviderTotalTextLength
        var payloadEntries: [EncodedCitation] = []

        for match in matches {
            let url = nsText.substring(with: match.range(at: 2))
            guard let citation = AssistantCitation.decode(from: url) else { continue }
            if match.range.location > cursor {
                out += nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            counter += 1
            let markerID = "assistant-quote-\(counter)"
            out += "[\(markerID)]"

            let budgetForThis = max(120, remainingBudget)
            let wasTruncated = citation.text.count > budgetForThis
            let finalText = wasTruncated
                ? PortableContextHandoff.compactPreservingEnds(citation.text, maxChars: budgetForThis)
                : citation.text
            remainingBudget = max(0, remainingBudget - finalText.count)

            payloadEntries.append(EncodedCitation(
                id: markerID,
                sourceThreadId: citation.threadID.uuidString,
                turnId: citation.turnID?.uuidString,
                messageId: citation.messageID,
                text: finalText,
                truncated: wasTruncated ? true : nil,
                comment: citation.comment
            ))
            cursor = match.range.location + match.range.length
        }

        guard !payloadEntries.isEmpty else { return (text, false) }
        if cursor < nsText.length {
            out += nsText.substring(from: cursor)
        }

        let jsonString = (try? SharedJSONCodecs.sortedEncoder.encode(payloadEntries))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let block = "<assistant_citations>\n\(jsonString)\n</assistant_citations>"
        let combined = out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? block
            : "\(out)\n\n\(block)"
        return (combined, true)
    }

    /// Rewrites `t3-citation://v1/...` links outside fenced code blocks into strict canonical `t3code` wire URLs
    /// so t3code iOS/web parses quote snippets, context, comments, and target message IDs reliably.
    static func projectCitationsForT3Wire(
        in text: String,
        environmentID: String,
        turnsByID: [UUID: AgentTurnRecord] = [:]
    ) -> String {
        guard text.contains("t3-citation://v1/"), let citationRegex else {
            return text
        }
        let fenceRanges = T3ComposerContextCodec.fencedCodeNSRanges(in: text)
        let nsText = text as NSString
        let matches = citationRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var out = ""
        var cursor = 0
        var didRewrite = false

        for match in matches {
            let fullRange = match.range
            if fenceRanges.contains(where: { NSIntersectionRange($0, fullRange).length > 0 }) {
                continue
            }
            let rawURL = nsText.substring(with: match.range(at: 2))
            guard let citation = AssistantCitation.decode(from: rawURL) else { continue }

            let resolvedEnv: String = {
                let trimmed = citation.environmentID.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed == "local" {
                    let envTrimmed = environmentID.trimmingCharacters(in: .whitespacesAndNewlines)
                    return envTrimmed.isEmpty ? "local" : envTrimmed
                }
                return trimmed
            }()
            let resolvedThreadID = citation.threadID.uuidString.lowercased()
            let targetTurnID = citation.turnID ?? AssistantCitation.inferredTurnUUID(fromMessageID: citation.messageID)

            let resolvedTarget = resolveWireTarget(
                citation: citation,
                targetTurnID: targetTurnID,
                turnsByID: turnsByID
            )

            let wireURL = citation.encodeT3WireURL(
                environmentID: resolvedEnv,
                threadID: resolvedThreadID,
                messageID: resolvedTarget.messageID,
                start: resolvedTarget.start,
                end: resolvedTarget.end
            )

            if fullRange.location > cursor {
                out += nsText.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            out += "[Assistant quote](\(wireURL))"
            cursor = fullRange.location + fullRange.length
            didRewrite = true
        }

        guard didRewrite else { return text }
        if cursor < nsText.length {
            out += nsText.substring(from: cursor)
        }
        return out
    }

    private static func resolveWireTarget(
        citation: AssistantCitation,
        targetTurnID: UUID?,
        turnsByID: [UUID: AgentTurnRecord]
    ) -> (messageID: String, start: Int?, end: Int?) {
        let candidates = targetTurnID.flatMap { turnsByID[$0] }.map(projectedAssistantMessages(for:)) ?? []
        let matchedCandidate: (id: String, text: String)? = {
            if let exactIDMatch = candidates.first(where: { $0.id == citation.messageID }) {
                return exactIDMatch
            }
            if let textMatch = candidates.first(where: { findUTF16OffsetRange(of: citation.text, in: $0.text) != nil }) {
                return textMatch
            }
            return candidates.first
        }()

        let resolvedMessageID: String = {
            if let matchedCandidate {
                return matchedCandidate.id
            }
            if let targetTurnID {
                let raw = citation.messageID.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty || raw.lowercased() == "turn-\(targetTurnID.uuidString.lowercased())" {
                    return "msg-asst-\(targetTurnID.uuidString.lowercased())"
                }
            }
            let trimmed = citation.messageID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "assistant" : trimmed
        }()

        if let s = citation.start, let e = citation.end, s >= 0, e > s {
            return (resolvedMessageID, s, e)
        }
        if let matchedCandidate,
           let range = findUTF16OffsetRange(of: citation.text, in: matchedCandidate.text) {
            return (resolvedMessageID, range.start, range.end)
        }
        return (resolvedMessageID, nil, nil)
    }

    private static func projectedAssistantMessages(for turn: AgentTurnRecord) -> [(id: String, text: String)] {
        let runID = turn.id.uuidString.lowercased()
        let markdownItems: [(id: UUID, text: String)] = turn.items.compactMap { item in
            if case let .markdown(text) = item.kind {
                return (item.id, text)
            }
            return nil
        }
        if !markdownItems.isEmpty {
            return markdownItems.enumerated().map { idx, entry in
                let msgID = idx == 0 ? "msg-asst-\(runID)" : "msg-asst-\(runID)-\(entry.id.uuidString.lowercased())"
                return (msgID, entry.text)
            }
        }
        if !turn.assistantMarkdown.isEmpty {
            return [("msg-asst-\(runID)", turn.assistantMarkdown)]
        }
        return []
    }

    private static func findUTF16OffsetRange(of snippet: String, in source: String) -> (start: Int, end: Int)? {
        guard !snippet.isEmpty, !source.isEmpty else { return nil }
        if let range = source.range(of: snippet) {
            let start = source.utf16.distance(from: source.startIndex, to: range.lowerBound)
            let end = source.utf16.distance(from: source.startIndex, to: range.upperBound)
            return (start, max(start + 1, end))
        }
        let normSnippet = snippet.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normSource = source.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if !normSnippet.isEmpty, let range = normSource.range(of: normSnippet) {
            let start = normSource.utf16.distance(from: normSource.startIndex, to: range.lowerBound)
            let end = normSource.utf16.distance(from: normSource.startIndex, to: range.upperBound)
            return (start, max(start + 1, end))
        }
        return nil
    }

    // MARK: - Timeline Jump Target Resolution & Highlight Range Matching

    struct TimelineCitationMatch: Equatable, Sendable {
        let turnID: UUID
        let turnIndex: Int
        let markdownItemID: UUID?
        let usesFallbackMarkdown: Bool
        let isExplicitItemMatch: Bool

        var preferredScrollTargetID: UUID {
            if let markdownItemID {
                return markdownItemID
            }
            if usesFallbackMarkdown {
                return AssistantCitationCodec.fallbackMarkdownAnchorID(forTurnID: turnID)
            }
            return turnID
        }
    }

    static func fallbackMarkdownAnchorID(forTurnID turnID: UUID) -> UUID {
        var bytes = turnID.uuid
        // Flip distinct bytes outside RFC 4122 version/variant bits so fallback markdown anchors never collide with turn/item UUIDs.
        bytes.0 ^= 0xA5
        bytes.15 ^= 0x5A
        return UUID(uuid: bytes)
    }

    /// Resolves which turn and specific assistant markdown block a citation points to,
    /// supporting both newly created and historically persisted `turn-<uuid>` citations.
    static func resolveTimelineMatch(
        turnID: UUID?,
        messageID: String,
        snippetText: String,
        prefix: String?,
        suffix: String?,
        in turns: [AgentTurnRecord]
    ) -> TimelineCitationMatch? {
        guard !turns.isEmpty else { return nil }

        let trimmedSnippet = snippetText.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetTurnUUID = turnID ?? AssistantCitation.inferredTurnUUID(fromMessageID: messageID)
        let resolvedTurnIndex: Int? = {
            if let targetTurnUUID,
               let idx = turns.firstIndex(where: { $0.id == targetTurnUUID }) {
                if trimmedSnippet.isEmpty
                    || bestMarkdownScore(snippet: trimmedSnippet, prefix: prefix, suffix: suffix, in: turns[idx]) > 0
                    || matchedUserTargetID(snippet: trimmedSnippet, in: turns[idx]) != nil {
                    return idx
                }
                if let fallbackIdx = turns.lastIndex(where: { turn in
                    bestMarkdownScore(snippet: trimmedSnippet, prefix: prefix, suffix: suffix, in: turn) > 0
                        || matchedUserTargetID(snippet: trimmedSnippet, in: turn) != nil
                }) {
                    return fallbackIdx
                }
                return idx
            }
            if !trimmedSnippet.isEmpty {
                return turns.lastIndex { turn in
                    bestMarkdownScore(
                        snippet: trimmedSnippet,
                        prefix: prefix,
                        suffix: suffix,
                        in: turn
                    ) > 0 || matchedUserTargetID(snippet: trimmedSnippet, in: turn) != nil
                }
            }
            return turns.indices.last
        }()

        guard let turnIdx = resolvedTurnIndex, turns.indices.contains(turnIdx) else {
            return nil
        }
        let turn = turns[turnIdx]

        let markdownItems: [(id: UUID, text: String)] = turn.items.compactMap { item in
            if case let .markdown(text) = item.kind {
                return (item.id, text)
            }
            return nil
        }

        if let explicitItemID = inferredMarkdownItemUUID(fromMessageID: messageID, turnID: turn.id),
           let exactItem = markdownItems.first(where: { $0.id == explicitItemID }) {
            let score = markdownMatchScore(
                snippet: snippetText,
                prefix: prefix,
                suffix: suffix,
                inMarkdown: exactItem.text
            )
            if score > 0 || snippetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return TimelineCitationMatch(
                    turnID: turn.id,
                    turnIndex: turnIdx,
                    markdownItemID: exactItem.id,
                    usesFallbackMarkdown: false,
                    isExplicitItemMatch: true
                )
            }
        }

        var bestItemID: UUID?
        var bestScore = 0
        for item in markdownItems {
            let score = markdownMatchScore(
                snippet: snippetText,
                prefix: prefix,
                suffix: suffix,
                inMarkdown: item.text
            )
            if score > bestScore {
                bestScore = score
                bestItemID = item.id
            }
        }

        if let bestItemID, bestScore > 0 {
            return TimelineCitationMatch(
                turnID: turn.id,
                turnIndex: turnIdx,
                markdownItemID: bestItemID,
                usesFallbackMarkdown: false,
                isExplicitItemMatch: false
            )
        }

        let trimmedFallback = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFallback.isEmpty {
            let fallbackScore = markdownMatchScore(
                snippet: snippetText,
                prefix: prefix,
                suffix: suffix,
                inMarkdown: turn.assistantMarkdown
            )
            if fallbackScore > 0 || markdownItems.isEmpty {
                return TimelineCitationMatch(
                    turnID: turn.id,
                    turnIndex: turnIdx,
                    markdownItemID: nil,
                    usesFallbackMarkdown: markdownItems.isEmpty || fallbackScore > 0,
                    isExplicitItemMatch: false
                )
            }
        }

        if !trimmedSnippet.isEmpty,
           let userTarget = matchedUserTargetID(snippet: trimmedSnippet, in: turn) {
            return TimelineCitationMatch(
                turnID: turn.id,
                turnIndex: turnIdx,
                markdownItemID: userTarget == turn.id ? nil : userTarget,
                usesFallbackMarkdown: false,
                isExplicitItemMatch: false
            )
        }

        // If the turn only has one markdown item and snippet couldn't match (e.g., heavily formatted table),
        // prefer targeting that assistant reply block instead of jumping to the user bubble header.
        if let singleItem = markdownItems.first, markdownItems.count == 1 {
            return TimelineCitationMatch(
                turnID: turn.id,
                turnIndex: turnIdx,
                markdownItemID: singleItem.id,
                usesFallbackMarkdown: false,
                isExplicitItemMatch: false
            )
        }

        return TimelineCitationMatch(
            turnID: turn.id,
            turnIndex: turnIdx,
            markdownItemID: nil,
            usesFallbackMarkdown: false,
            isExplicitItemMatch: false
        )
    }

    private static func matchedUserTargetID(snippet: String, in turn: AgentTurnRecord) -> UUID? {
        let normSnippet = stripInlineMarkdownAndCollapseWhitespace(snippet)
        guard !normSnippet.isEmpty else { return nil }
        for item in turn.items {
            if case let .userSteerMessage(text, _, _, _) = item.kind,
               stripInlineMarkdownAndCollapseWhitespace(text).contains(normSnippet) {
                return item.id
            }
        }
        if stripInlineMarkdownAndCollapseWhitespace(turn.userMessage).contains(normSnippet) {
            return turn.id
        }
        return nil
    }

    private static func inferredMarkdownItemUUID(fromMessageID messageID: String, turnID: UUID) -> UUID? {
        let trimmed = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = UUID(uuidString: trimmed), direct != turnID {
            return direct
        }
        let lowerTurn = turnID.uuidString.lowercased()
        let lowerMsg = trimmed.lowercased()
        let wirePrefix = "msg-asst-\(lowerTurn)-"
        if lowerMsg.hasPrefix(wirePrefix) {
            return UUID(uuidString: String(lowerMsg.dropFirst(wirePrefix.count)))
        }
        return nil
    }

    private static func bestMarkdownScore(
        snippet: String,
        prefix: String?,
        suffix: String?,
        in turn: AgentTurnRecord
    ) -> Int {
        var best = 0
        for item in turn.items {
            if case let .markdown(text) = item.kind {
                best = max(best, markdownMatchScore(snippet: snippet, prefix: prefix, suffix: suffix, inMarkdown: text))
            }
        }
        if !turn.assistantMarkdown.isEmpty {
            best = max(best, markdownMatchScore(snippet: snippet, prefix: prefix, suffix: suffix, inMarkdown: turn.assistantMarkdown))
        }
        return best
    }

    static func markdownMatchScore(
        snippet: String,
        prefix: String?,
        suffix: String?,
        inMarkdown markdown: String
    ) -> Int {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !markdown.isEmpty else { return 0 }
        let p = prefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let s = suffix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !p.isEmpty, !s.isEmpty, markdown.contains(p + trimmed + s) { return 40 }
        if !p.isEmpty, markdown.contains(p + trimmed) { return 30 }
        if !s.isEmpty, markdown.contains(trimmed + s) { return 30 }
        if markdown.contains(trimmed) { return 20 }

        let strippedSource = stripInlineMarkdownAndCollapseWhitespace(markdown)
        let strippedSnippet = stripInlineMarkdownAndCollapseWhitespace(trimmed)
        guard !strippedSnippet.isEmpty, !strippedSource.isEmpty else { return 0 }
        let strippedPrefix = stripInlineMarkdownAndCollapseWhitespace(p)
        let strippedSuffix = stripInlineMarkdownAndCollapseWhitespace(s)

        if !strippedPrefix.isEmpty, !strippedSuffix.isEmpty,
           strippedSource.contains("\(strippedPrefix) \(strippedSnippet) \(strippedSuffix)")
            || strippedSource.contains(strippedPrefix + strippedSnippet + strippedSuffix) {
            return 28
        }
        if !strippedPrefix.isEmpty,
           strippedSource.contains(strippedPrefix + strippedSnippet)
            || strippedSource.contains("\(strippedPrefix) \(strippedSnippet)") {
            return 22
        }
        if !strippedSuffix.isEmpty,
           strippedSource.contains(strippedSnippet + strippedSuffix)
            || strippedSource.contains("\(strippedSnippet) \(strippedSuffix)") {
            return 22
        }
        if strippedSource.contains(strippedSnippet) {
            return 14
        }

        // Anchor on the first substantial line/chunk if the citation spans across adjacent blocks.
        let anchorChunks = trimmed
            .components(separatedBy: .newlines)
            .map { stripInlineMarkdownAndCollapseWhitespace($0) }
            .filter { $0.count >= 12 }
        for chunk in anchorChunks where strippedSource.contains(chunk) {
            return 6
        }
        if strippedSnippet.count >= 24 {
            let head = String(strippedSnippet.prefix(24))
            if strippedSource.contains(head) {
                return 4
            }
        }
        return 0
    }

    private static func stripInlineMarkdownAndCollapseWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var s = text
        // Convert markdown links `[label](url)` into `label`
        s = s.replacingOccurrences(of: #"\[([^\[\]\n]+)\]\([^\)\n]+\)"#, with: "$1", options: .regularExpression)
        // Strip common inline formatting markers
        for token in ["**", "__", "~~", "`"] {
            s = s.replacingOccurrences(of: token, with: "")
        }
        return s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Finds the exact UTF-16 `NSRange` of `snippet` (disambiguated via `prefix`/`suffix`) inside rendered plain `text`.
    static func findHighlightNSRange(
        snippet: String,
        prefix: String?,
        suffix: String?,
        in renderedText: String
    ) -> NSRange? {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !renderedText.isEmpty else { return nil }
        let nsRendered = renderedText as NSString
        let p = prefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let s = suffix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 1. Exact context-disambiguated matches in raw rendered text
        if !p.isEmpty, !s.isEmpty {
            let full = p + trimmed + s
            let r = nsRendered.range(of: full)
            if r.location != NSNotFound {
                let loc = r.location + (p as NSString).length
                let len = (trimmed as NSString).length
                if loc + len <= nsRendered.length {
                    return NSRange(location: loc, length: len)
                }
            }
        }
        if !p.isEmpty {
            let combined = p + trimmed
            let r = nsRendered.range(of: combined)
            if r.location != NSNotFound {
                let loc = r.location + (p as NSString).length
                let len = (trimmed as NSString).length
                if loc + len <= nsRendered.length {
                    return NSRange(location: loc, length: len)
                }
            }
        }
        if !s.isEmpty {
            let combined = trimmed + s
            let r = nsRendered.range(of: combined)
            if r.location != NSNotFound {
                let len = (trimmed as NSString).length
                if r.location + len <= nsRendered.length {
                    return NSRange(location: r.location, length: len)
                }
            }
        }
        let direct = nsRendered.range(of: trimmed)
        if direct.location != NSNotFound {
            return direct
        }

        // 2. Whitespace-collapsed matching mapped back to exact UTF-16 offsets in `renderedText`
        if let mapped = findCollapsedWhitespaceRange(snippet: trimmed, prefix: p, suffix: s, in: nsRendered) {
            return mapped
        }

        // 3. Partial fallback for multi-block selections where this text view renders one leading/middle line
        let candidateLines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 }
        for line in candidateLines {
            let r = nsRendered.range(of: line)
            if r.location != NSNotFound {
                return r
            }
            if let mapped = findCollapsedWhitespaceRange(snippet: line, prefix: "", suffix: "", in: nsRendered) {
                return mapped
            }
        }
        return nil
    }

    private static func findCollapsedWhitespaceRange(
        snippet: String,
        prefix: String,
        suffix: String,
        in nsSource: NSString
    ) -> NSRange? {
        // Build a compact representation of `nsSource` with single spaces and a parallel UTF-16 offset map.
        var compactUnits: [unichar] = []
        var unitOffsets: [Int] = []
        compactUnits.reserveCapacity(nsSource.length)
        unitOffsets.reserveCapacity(nsSource.length)

        var lastWasSpace = true
        for i in 0..<nsSource.length {
            let u = nsSource.character(at: i)
            let isWS = (u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D || u == 0x00A0)
            if isWS {
                if !lastWasSpace {
                    compactUnits.append(0x20)
                    unitOffsets.append(i)
                    lastWasSpace = true
                }
            } else {
                compactUnits.append(u)
                unitOffsets.append(i)
                lastWasSpace = false
            }
        }
        if compactUnits.last == 0x20 {
            compactUnits.removeLast()
            unitOffsets.removeLast()
        }
        guard !compactUnits.isEmpty else { return nil }
        let compactStr = String(utf16CodeUnits: compactUnits, count: compactUnits.count) as NSString

        func collapse(_ input: String) -> String {
            input.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let cSnippet = collapse(snippet)
        guard !cSnippet.isEmpty else { return nil }
        let cPrefix = collapse(prefix)
        let cSuffix = collapse(suffix)

        let matchedCompactRange: NSRange? = {
            let candidates: [(needle: String, skipPrefixUTF16: Int, snippetLenUTF16: Int)] = [
                cPrefix.isEmpty || cSuffix.isEmpty ? nil : ("\(cPrefix) \(cSnippet) \(cSuffix)", (cPrefix as NSString).length + 1, (cSnippet as NSString).length),
                cPrefix.isEmpty || cSuffix.isEmpty ? nil : (cPrefix + cSnippet + cSuffix, (cPrefix as NSString).length, (cSnippet as NSString).length),
                cPrefix.isEmpty ? nil : ("\(cPrefix) \(cSnippet)", (cPrefix as NSString).length + 1, (cSnippet as NSString).length),
                cPrefix.isEmpty ? nil : (cPrefix + cSnippet, (cPrefix as NSString).length, (cSnippet as NSString).length),
                cSuffix.isEmpty ? nil : ("\(cSnippet) \(cSuffix)", 0, (cSnippet as NSString).length),
                cSuffix.isEmpty ? nil : (cSnippet + cSuffix, 0, (cSnippet as NSString).length),
                (cSnippet, 0, (cSnippet as NSString).length),
            ].compactMap { $0 }

            for cand in candidates {
                let r = compactStr.range(of: cand.needle)
                if r.location != NSNotFound {
                    let start = r.location + cand.skipPrefixUTF16
                    if start + cand.snippetLenUTF16 <= compactStr.length {
                        return NSRange(location: start, length: cand.snippetLenUTF16)
                    }
                }
            }
            return nil
        }()

        guard let r = matchedCompactRange,
              r.length > 0,
              r.location < unitOffsets.count,
              r.location + r.length - 1 < unitOffsets.count else {
            return nil
        }

        let origStart = unitOffsets[r.location]
        let lastUnitIndex = r.location + r.length - 1
        var origEnd = unitOffsets[lastUnitIndex] + 1
        // Include trailing half of a surrogate pair if `lastUnitIndex` landed on a high surrogate
        if origEnd < nsSource.length {
            let prev = nsSource.character(at: origEnd - 1)
            let next = nsSource.character(at: origEnd)
            if prev >= 0xD800 && prev <= 0xDBFF && next >= 0xDC00 && next <= 0xDFFF {
                origEnd += 1
            }
        }
        return NSRange(location: origStart, length: max(1, origEnd - origStart))
    }
}
