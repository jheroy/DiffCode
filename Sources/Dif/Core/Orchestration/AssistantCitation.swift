import Foundation

/// Structured inline citation matching `t3code`'s `t3-citation://v1/...` schema,
/// enabling editable comment annotations, clean provider expansion, and jump-back highlight navigation.
struct AssistantCitation: Identifiable, Codable, Equatable, Hashable, Sendable {
    static let maxTextLength = 8_000
    static let maxProviderTotalTextLength = 12_000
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
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 44 { return singleLine }
        return String(singleLine.prefix(43)) + "…"
    }

    /// Encodes this citation into a `t3-citation://v1/<env>/<thread>/<message>?...` URL string.
    func encodeURL() -> String {
        var components = URLComponents()
        components.scheme = "t3-citation"
        components.host = "v1"
        let safeEnv = environmentID.isEmpty ? "local" : environmentID
        let safeMessage = messageID.isEmpty ? "assistant" : messageID
        components.path = "/\(safeEnv)/\(threadID.uuidString)/\(safeMessage)"

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "text", value: String(text.prefix(Self.maxTextLength)))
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
        // Percent-encode parentheses so embedded Markdown links `[label](t3-citation://...)` never truncate on `foo()`.
        return raw
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
    }

    /// Encodes this citation as a Markdown link token embedded in composer text / persisted messages.
    func encodeMarkdownLink() -> String {
        "[Assistant quote](\(encodeURL()))"
    }

    /// Parses a `t3-citation://v1/...` URL back into `AssistantCitation`.
    static func decode(from urlString: String) -> AssistantCitation? {
        guard urlString.hasPrefix(schemePrefix),
              let components = URLComponents(string: urlString),
              components.scheme == "t3-citation",
              components.host == "v1" else {
            return nil
        }
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 3,
              let threadID = UUID(uuidString: segments[1]) else {
            return nil
        }
        let envID = segments[0]
        let messageID = segments[2...].joined(separator: "/")
        let query = Dictionary(
            (components.queryItems ?? []).compactMap { item in
                item.value.map { (item.name, $0) }
            },
            uniquingKeysWith: { _, latest in latest }
        )
        guard let text = query["text"], !text.isEmpty else { return nil }
        let turnID = query["turnId"].flatMap(UUID.init(uuidString:))
        let origin = query["origin"].flatMap(AgentThreadOrigin.init(rawValue:))

        return AssistantCitation(
            version: 1,
            environmentID: envID,
            threadID: threadID,
            turnID: turnID,
            messageID: messageID,
            text: text,
            prefix: query["prefix"],
            suffix: query["suffix"],
            comment: query["comment"],
            sourceOrigin: origin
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
}
