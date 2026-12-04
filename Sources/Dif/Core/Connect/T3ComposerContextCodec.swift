import Foundation

/// Parses, remaps, and projects `t3code` `t3-context://v1/<kind>/<contextId>` references and `OrchestrationMessageContext`.
enum T3ComposerContextCodec {
    static let attachmentOnlyBootstrapPrompt =
        "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]"

    private static let contextHrefPrefix = "t3-context://v1/"
    private static let linkRegex: NSRegularExpression? = {
        let pattern = #"(!?)\[([^\[\]\n]{0,512})\]\((t3-context://v1/([a-z][a-z0-9-]{0,39})/([A-Za-z0-9_-]{1,128}))\)"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    struct ReferenceOccurrence: Equatable, Sendable {
        var kind: String
        var contextID: String
        var label: String
        var isImage: Bool
        var range: NSRange
    }

    /// Collects valid `t3-context://v1/<kind>/<contextId>` links outside fenced code blocks.
    static func collectReferences(in text: String) -> [ReferenceOccurrence] {
        guard text.contains("](t3-context://v1/"), let linkRegex else { return [] }
        let fenceRanges = fencedCodeNSRanges(in: text)
        let nsText = text as NSString
        let matches = linkRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var out: [ReferenceOccurrence] = []
        for match in matches {
            let fullRange = match.range
            if fenceRanges.contains(where: { NSIntersectionRange($0, fullRange).length > 0 }) {
                continue
            }
            let isImage = nsText.substring(with: match.range(at: 1)) == "!"
            let rawLabel = nsText.substring(with: match.range(at: 2))
            let kind = nsText.substring(with: match.range(at: 4))
            let contextID = nsText.substring(with: match.range(at: 5))
            let cleanLabel = sanitizeLabel(rawLabel, fallback: kind)
            out.append(ReferenceOccurrence(
                kind: kind,
                contextID: contextID,
                label: cleanLabel,
                isImage: isImage,
                range: fullRange
            ))
        }
        return out
    }

    /// Updates `attachmentId` inside `context.records` after pending uploads are claimed into durable attachment IDs.
    static func remapAttachments(
        in context: JSONValue?,
        claimedIDByRawID: [String: String]
    ) -> JSONValue? {
        guard let context, !claimedIDByRawID.isEmpty,
              var obj = context.objectValue,
              let records = obj["records"]?.arrayValue else {
            return context
        }
        var changed = false
        let updatedRecords: [JSONValue] = records.map { entry in
            guard var rec = entry.objectValue,
                  let kind = rec["kind"]?.stringValue,
                  kind == "image" || kind == "file",
                  let currentAttachmentID = rec["attachmentId"]?.stringValue else {
                return entry
            }
            let mapped = claimedIDByRawID[currentAttachmentID]
                ?? claimedIDByRawID[currentAttachmentID.lowercased()]
            guard let mapped, mapped != currentAttachmentID else {
                return entry
            }
            rec["attachmentId"] = .string(mapped)
            changed = true
            return .object(rec)
        }
        guard changed else { return context }
        obj["records"] = .array(updatedRecords)
        return .object(obj)
    }

    /// Expands `t3-context://v1/thread/...` links by loading matching threads from `resolveThread` and
    /// embedding budgeted transcripts (`PortableContextHandoff`) directly into `context.records`.
    static func resolveThreadReferences(
        in text: String,
        context: JSONValue?,
        resolveThread: (UUID) async -> AgentThreadRecord?
    ) async -> JSONValue? {
        let threadOccurrences = collectReferences(in: text).filter { $0.kind == "thread" }
        let existingRecords = context?.objectValue?["records"]?.arrayValue ?? []
        var existingIDs: Set<String> = Set(existingRecords.compactMap { $0.objectValue?["contextId"]?.stringValue })

        var updatedRecords: [JSONValue] = []
        updatedRecords.reserveCapacity(existingRecords.count + threadOccurrences.count)
        var didModify = false

        for item in existingRecords {
            guard var obj = item.objectValue,
                  obj["kind"]?.stringValue == "thread" else {
                updatedRecords.append(item)
                continue
            }
            if obj["resolvedTranscript"] == nil,
               let rawID = obj["threadId"]?.stringValue ?? obj["contextId"]?.stringValue.flatMap({
                   AssistantCitationCodec.threadUUID(fromContextID: $0)?.uuidString
               }),
               let uuid = UUID(uuidString: rawID),
               let thread = await resolveThread(uuid) {
                obj["resolvedTranscript"] = .string(PortableContextHandoff.buildReferencedThreadContext(thread: thread))
                didModify = true
            }
            updatedRecords.append(.object(obj))
        }

        for occ in threadOccurrences where !existingIDs.contains(occ.contextID) {
            existingIDs.insert(occ.contextID)
            guard let uuid = AssistantCitationCodec.threadUUID(fromContextID: occ.contextID) else { continue }
            if let thread = await resolveThread(uuid) {
                let transcript = PortableContextHandoff.buildReferencedThreadContext(thread: thread)
                updatedRecords.append(.object([
                    "version": .int(1),
                    "kind": .string("thread"),
                    "contextId": .string(occ.contextID),
                    "label": .string(occ.label),
                    "title": .string(thread.title),
                    "threadId": .string(thread.id.uuidString),
                    "environmentId": .string("local"),
                    "resolvedTranscript": .string(transcript),
                ]))
                didModify = true
            }
        }

        guard didModify else { return context }
        var root = context?.objectValue ?? [:]
        if root["version"] == nil {
            root["version"] = .int(1)
        }
        root["records"] = .array(updatedRecords)
        return .object(root)
    }

    /// Expands `t3-context://` references into readable markers and an appended `<t3_context version="1">` envelope for providers.
    static func projectForProvider(text: String, context: JSONValue?) -> String {
        let occurrences = collectReferences(in: text)
        guard !occurrences.isEmpty else { return text }

        let records = context?.objectValue?["records"]?.arrayValue ?? []
        var recordsByID: [String: [String: JSONValue]?] = [:]
        for item in records {
            guard let obj = item.objectValue,
                  let contextID = obj["contextId"]?.stringValue else { continue }
            if recordsByID.keys.contains(contextID) {
                recordsByID[contextID] = .some(nil)
            } else {
                recordsByID[contextID] = .some(obj)
            }
        }

        let nsText = text as NSString
        var body = ""
        var cursor = 0
        for occurrence in occurrences {
            if occurrence.range.location > cursor {
                body += nsText.substring(with: NSRange(location: cursor, length: occurrence.range.location - cursor))
            }
            let record = recordsByID[occurrence.contextID] ?? nil
            let effectiveKind = record?["kind"]?.stringValue ?? occurrence.kind
            body += formatProviderMarker(kind: effectiveKind, label: occurrence.label, contextID: occurrence.contextID)
            cursor = occurrence.range.location + occurrence.range.length
        }
        if cursor < nsText.length {
            body += nsText.substring(from: cursor)
        }

        var seen: Set<String> = []
        var entries: [String] = []
        for occurrence in occurrences {
            guard seen.insert(occurrence.contextID).inserted else { continue }
            let record = recordsByID[occurrence.contextID] ?? nil
            let effectiveKind = record?["kind"]?.stringValue ?? occurrence.kind
            entries.append(formatEnvelopeEntry(kind: effectiveKind, contextID: occurrence.contextID, record: record))
        }
        guard !entries.isEmpty else { return body }
        return "\(body)\n\n<t3_context version=\"1\">\n\(entries.joined(separator: "\n"))\n</t3_context>"
    }

    /// Formats `t3-context://` links and attachment-only bootstrap text cleanly for the desktop user bubble.
    static func displayTextForDesktop(_ rawText: String, hasAttachments: Bool) -> String {
        var working = rawText
        if hasAttachments {
            if working == attachmentOnlyBootstrapPrompt {
                return ""
            }
            if working.hasSuffix(attachmentOnlyBootstrapPrompt) {
                let prefix = String(working.dropLast(attachmentOnlyBootstrapPrompt.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.caseInsensitiveCompare("Ultrathink:") == .orderedSame {
                    return "Ultrathink:"
                }
            }
        }

        let occurrences = collectReferences(in: working)
        guard !occurrences.isEmpty else { return working }

        let nsText = working as NSString
        var out = ""
        var cursor = 0
        for occurrence in occurrences {
            if occurrence.range.location > cursor {
                out += nsText.substring(with: NSRange(location: cursor, length: occurrence.range.location - cursor))
            }
            if hasAttachments && (occurrence.isImage || occurrence.kind == "image") {
                // The desktop bubble renders uploaded images in `AgentMessageImageGallery` above the text.
            } else {
                out += occurrence.label
            }
            cursor = occurrence.range.location + occurrence.range.length
        }
        if cursor < nsText.length {
            out += nsText.substring(from: cursor)
        }
        working = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return working
    }

    /// Normalizes and supplements `OrchestrationMessageContext` for wire projection to `t3code` clients
    /// (e.g. resolving desktop `"local"` / missing `thread` context records so mobile never renders `(unavailable)`).
    static func projectContextForT3Wire(
        text: String,
        context: JSONValue?,
        environmentID: String
    ) -> JSONValue? {
        let trimmedEnv = environmentID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveEnv = trimmedEnv.isEmpty ? "local" : trimmedEnv
        let threadRefs = collectReferences(in: text).filter { $0.kind == "thread" }

        let existingRecords = context?.objectValue?["records"]?.arrayValue ?? []
        var updatedRecords: [JSONValue] = []
        updatedRecords.reserveCapacity(existingRecords.count + threadRefs.count)
        var seenIDs: Set<String> = []
        var didModify = false

        for item in existingRecords {
            guard var obj = item.objectValue else {
                updatedRecords.append(item)
                continue
            }
            if let contextID = obj["contextId"]?.stringValue {
                seenIDs.insert(contextID)
            }
            if obj["kind"]?.stringValue == "thread" {
                if let env = obj["environmentId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   env.isEmpty || env == "local" {
                    obj["environmentId"] = .string(effectiveEnv)
                    didModify = true
                } else if obj["environmentId"] == nil {
                    obj["environmentId"] = .string(effectiveEnv)
                    didModify = true
                }
                if let rawThreadID = obj["threadId"]?.stringValue,
                   let uuid = UUID(uuidString: rawThreadID) {
                    let lower = uuid.uuidString.lowercased()
                    if lower != rawThreadID {
                        obj["threadId"] = .string(lower)
                        didModify = true
                    }
                }
                if obj["resolvedTranscript"] != nil {
                    obj.removeValue(forKey: "resolvedTranscript")
                    didModify = true
                }
            }
            updatedRecords.append(.object(obj))
        }

        for ref in threadRefs where !seenIDs.contains(ref.contextID) {
            seenIDs.insert(ref.contextID)
            let resolvedThreadID = AssistantCitationCodec.threadUUID(fromContextID: ref.contextID)?
                .uuidString.lowercased() ?? ref.contextID
            let label = AssistantCitation.clampUTF16Prefix(ref.label, maxUnits: 200)
            updatedRecords.append(.object([
                "version": .int(1),
                "kind": .string("thread"),
                "contextId": .string(ref.contextID),
                "label": .string(label),
                "environmentId": .string(effectiveEnv),
                "threadId": .string(resolvedThreadID),
                "title": .string(label),
            ]))
            didModify = true
        }

        guard didModify else { return context }
        var root = context?.objectValue ?? [:]
        if root["version"] == nil {
            root["version"] = .int(1)
        }
        root["records"] = .array(updatedRecords)
        return .object(root)
    }

    private static func sanitizeLabel(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "[", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "\\", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(120))
    }

    private static func formatProviderMarker(kind: String, label: String, contextID: String) -> String {
        let spaced = kind.replacingOccurrences(of: "-", with: " ")
        let displayKind = spaced.prefix(1).uppercased() + spaced.dropFirst()
        let cleanLabel = label
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: ";", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return "[\(displayKind): \(escapeEnvelopeTags(cleanLabel)); ref=\(contextID)]"
    }

    private static func formatEnvelopeEntry(
        kind: String,
        contextID: String,
        record: [String: JSONValue]?
    ) -> String {
        let open = "<context kind=\"\(escapeAttribute(kind))\" id=\"\(escapeAttribute(contextID))\""
        guard let record else {
            return "\(open) unavailable=\"true\"/>"
        }
        let body: String
        if let payload = record["payload"] {
            if let data = try? payload.encodedData(),
               let encoded = String(data: data, encoding: .utf8) {
                body = encoded
            } else {
                body = "{}"
            }
        } else {
            body = formatRecordPayload(kind: kind, record: record)
        }
        return "\(open)>\n\(escapeEnvelopeTags(body))\n</context>"
    }

    private static func formatRecordPayload(kind: String, record: [String: JSONValue]) -> String {
        switch kind {
        case "image", "file":
            return [
                "name: \(record["name"]?.stringValue ?? "")",
                "mimeType: \(record["mimeType"]?.stringValue ?? "")",
                "sizeBytes: \(record["sizeBytes"]?.intValue ?? 0)",
                "attachmentId: \(record["attachmentId"]?.stringValue ?? "")",
            ].joined(separator: "\n")
        case "mention":
            return "path: \(record["path"]?.stringValue ?? "")"
        case "skill":
            return "name: \(record["name"]?.stringValue ?? "")"
        case "terminal":
            let label = record["terminalLabel"]?.stringValue ?? "Terminal"
            let start = record["lineStart"]?.intValue ?? 1
            let text = record["text"]?.stringValue ?? ""
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { idx, line in
                "\(start + idx) | \(line)"
            }
            return (["terminal: \(label)"] + lines).joined(separator: "\n")
        case "thread":
            if let transcript = record["resolvedTranscript"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !transcript.isEmpty {
                return transcript
            }
            let title = record["title"]?.stringValue ?? ""
            let threadID = record["threadId"]?.stringValue ?? ""
            let envID = record["environmentId"]?.stringValue ?? ""
            return [
                "title: \(title)",
                "threadId: \(threadID)",
                "environmentId: \(envID)",
            ].joined(separator: "\n")
        case "review-comment":
            var lines = [
                "file: \(record["filePath"]?.stringValue ?? "")",
                "range: \(record["rangeLabel"]?.stringValue ?? "") (\(record["startIndex"]?.intValue ?? 0)-\(record["endIndex"]?.intValue ?? 0))",
                "section: \(record["sectionTitle"]?.stringValue ?? "")",
            ]
            if let comment = record["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                lines.append("comment:\n  \(comment.replacingOccurrences(of: "\n", with: "\n  "))")
            }
            if let diff = record["diff"]?.stringValue?.trimmingCharacters(in: .newlines), !diff.isEmpty {
                let lang = record["fenceLanguage"]?.stringValue ?? "diff"
                lines.append("\(lang):\n  \(diff.replacingOccurrences(of: "\n", with: "\n  "))")
            }
            return lines.joined(separator: "\n")
        default:
            if let data = try? JSONValue.object(record).encodedData(),
               let encoded = String(data: data, encoding: .utf8) {
                return encoded
            }
            return "{}"
        }
    }

    private static let envelopeTagRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"<(?=/?(?:t3_context|context)\b)"#, options: [.caseInsensitive])
    }()

    private static func escapeEnvelopeTags(_ text: String) -> String {
        guard let regex = envelopeTagRegex else {
            return text
        }
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "&lt;")
    }

    private static func escapeAttribute(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func fencedCodeNSRanges(in text: String) -> [NSRange] {
        guard text.contains("```") || text.contains("~~~") else { return [] }
        let nsText = text as NSString
        let totalLength = nsText.length
        var ranges: [NSRange] = []
        var offset = 0
        var openChar: Character?
        var openCount = 0
        var openOffset = 0

        while offset < totalLength {
            let lineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
            let rawLine = nsText.substring(with: lineRange)
            let contentLine = rawLine.trimmingCharacters(in: .newlines)
            let trimmed = contentLine.drop(while: { $0 == " " || $0 == "\t" })
            if openChar == nil {
                if let first = trimmed.first, first == "`" || first == "~" {
                    let count = trimmed.prefix(while: { $0 == first }).count
                    if count >= 3 {
                        openChar = first
                        openCount = count
                        openOffset = lineRange.location
                    }
                }
            } else if let active = openChar {
                let closer = trimmed.prefix(while: { $0 == active })
                let remainder = trimmed.dropFirst(closer.count).trimmingCharacters(in: .whitespaces)
                if closer.count >= openCount && remainder.isEmpty {
                    let endOffset = lineRange.location + lineRange.length
                    ranges.append(NSRange(location: openOffset, length: endOffset - openOffset))
                    openChar = nil
                    openCount = 0
                }
            }
            offset = lineRange.location + lineRange.length
        }
        if openChar != nil && openOffset < totalLength {
            ranges.append(NSRange(location: openOffset, length: totalLength - openOffset))
        }
        return ranges
    }
}
