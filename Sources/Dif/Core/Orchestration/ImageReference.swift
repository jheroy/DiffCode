import Foundation

/// Structured inline reference linking a position in the composer text to a pending/sent image attachment.
struct ImageReference: Codable, Equatable, Hashable, Sendable {
    var attachmentID: UUID
    var name: String
    var index: Int?

    init(attachmentID: UUID, name: String, index: Int? = nil) {
        self.attachmentID = attachmentID
        self.name = name
        self.index = index
    }

    init(attachment: ChatAttachment, index: Int? = nil) {
        self.attachmentID = attachment.id
        self.name = attachment.name
        self.index = index
    }
}

/// Encodes, decodes, remaps, and interleaves inline `⟪dif:image:...⟫` tokens
/// so text references map accurately to multi-image provider content blocks.
enum ImageReferenceCodec {
    enum Segment: Equatable, Sendable {
        case text(String)
        case image(ImageReference)
    }

    enum PromptContentItem: Equatable, Sendable {
        case text(String)
        case attachment(ChatAttachment)
    }

    static let tokenPrefix = "⟪dif:image:"
    static let tokenSuffix = "⟫"

    static func containsImageReferences(in text: String) -> Bool {
        text.contains(tokenPrefix)
    }

    /// Encodes `reference` as a self-contained inline token safe for plain-text storage and persistence.
    static func encodeToken(_ reference: ImageReference) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(reference) else {
            if let index = reference.index {
                return "[Image #\(index)]"
            }
            return "[Image: \(reference.name)]"
        }
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(tokenPrefix)\(b64)\(tokenSuffix)"
    }

    /// Decodes a single `⟪dif:image:...⟫` token back into `ImageReference`.
    static func decodeToken(_ token: String) -> ImageReference? {
        guard token.hasPrefix(tokenPrefix), token.hasSuffix(tokenSuffix) else {
            return nil
        }
        let payloadStart = token.index(token.startIndex, offsetBy: tokenPrefix.count)
        let payloadEnd = token.index(token.endIndex, offsetBy: -tokenSuffix.count)
        guard payloadStart < payloadEnd else { return nil }
        return decodePayload(String(token[payloadStart..<payloadEnd]))
    }

    private static func decodePayload(_ payload: String) -> ImageReference? {
        var b64 = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder != 0 {
            b64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONDecoder().decode(ImageReference.self, from: data)
    }

    /// Splits `text` into plain-text runs and decoded `ImageReference` tokens.
    static func parseSegments(from text: String) -> [Segment] {
        guard text.contains(tokenPrefix) else {
            return text.isEmpty ? [] : [.text(text)]
        }
        var segments: [Segment] = []
        var cursor = text.startIndex

        while cursor < text.endIndex {
            guard let startRange = text.range(of: tokenPrefix, range: cursor..<text.endIndex) else {
                let tail = String(text[cursor...])
                if !tail.isEmpty { segments.append(.text(tail)) }
                break
            }
            if startRange.lowerBound > cursor {
                segments.append(.text(String(text[cursor..<startRange.lowerBound])))
            }
            guard let endRange = text.range(of: tokenSuffix, range: startRange.upperBound..<text.endIndex) else {
                segments.append(.text(String(text[startRange.lowerBound...])))
                break
            }
            let payload = String(text[startRange.upperBound..<endRange.lowerBound])
            if let ref = decodePayload(payload) {
                segments.append(.image(ref))
            } else {
                segments.append(.text(String(text[startRange.lowerBound..<endRange.upperBound])))
            }
            cursor = endRange.upperBound
        }
        return segments
    }

    /// Computes the 1-based image index among `.image` attachments in `attachments`, falling back to `fallbackIndex`.
    static func displayIndex(
        for attachmentID: UUID,
        fallbackIndex: Int? = nil,
        in attachments: [ChatAttachment]
    ) -> Int? {
        var imageOrdinal = 0
        for att in attachments where att.kind == .image {
            imageOrdinal += 1
            if att.id == attachmentID {
                return imageOrdinal
            }
        }
        return fallbackIndex
    }

    /// Replaces inline image tokens with human-readable labels for titles, previews, and plain-text clipboard fallback.
    static func plainDisplayString(from text: String, attachments: [ChatAttachment] = []) -> String {
        let segments = parseSegments(from: text)
        guard !segments.isEmpty else { return "" }
        return segments.map { segment in
            switch segment {
            case .text(let s):
                return s
            case .image(let ref):
                if let index = displayIndex(for: ref.attachmentID, fallbackIndex: ref.index, in: attachments) {
                    return "[Image #\(index)]"
                }
                return "[Image: \(ref.name)]"
            }
        }.joined()
    }

    /// Removes inline image tokens whose `attachmentID` belongs to `removedIDs`, tidying adjacent spaces.
    static func removingReferences(for removedIDs: Set<UUID>, from text: String) -> String {
        guard !removedIDs.isEmpty, text.contains(tokenPrefix) else { return text }
        let segments = parseSegments(from: text)
        var out = ""
        var removedAny = false
        for segment in segments {
            switch segment {
            case .text(let chunk):
                var cleanChunk = chunk
                if removedAny {
                    // Collapse a single separator space left immediately after a removed pill.
                    if cleanChunk.hasPrefix(" "), out.isEmpty || out.hasSuffix(" ") || out.hasSuffix("\n") {
                        cleanChunk.removeFirst()
                    }
                    removedAny = false
                }
                out.append(cleanChunk)
            case .image(let ref):
                if removedIDs.contains(ref.attachmentID) {
                    removedAny = true
                } else {
                    removedAny = false
                    out.append(encodeToken(ref))
                }
            }
        }
        return out
    }

    /// Remaps `ImageReference.attachmentID` values when copied messages are pasted into a new session with new UUIDs.
    static func remappingAttachmentIDs(
        in text: String,
        from originalAttachments: [ChatAttachment],
        to restoredAttachments: [ChatAttachment]
    ) -> String {
        guard text.contains(tokenPrefix), !originalAttachments.isEmpty, !restoredAttachments.isEmpty else {
            return text
        }
        let origImages = originalAttachments.filter { $0.kind == .image }
        let restoredImages = restoredAttachments.filter { $0.kind == .image }
        var idMap: [UUID: ChatAttachment] = [:]
        for (idx, orig) in origImages.enumerated() where idx < restoredImages.count {
            idMap[orig.id] = restoredImages[idx]
        }
        guard !idMap.isEmpty else { return text }

        let segments = parseSegments(from: text)
        return segments.map { segment in
            switch segment {
            case .text(let chunk):
                return chunk
            case .image(var ref):
                if let mapped = idMap[ref.attachmentID] {
                    ref.attachmentID = mapped.id
                    ref.name = mapped.name
                }
                return encodeToken(ref)
            }
        }.joined()
    }

    /// Projects `prompt` and `attachments` into an ordered stream of text and attachment blocks.
    /// When `prompt` contains no inline image tokens, preserves the legacy `[.text(prompt)] + attachments` layout.
    static func buildInterleavedPromptItems(
        prompt: String,
        attachments: [ChatAttachment]
    ) -> [PromptContentItem] {
        guard containsImageReferences(in: prompt) else {
            var legacy: [PromptContentItem] = [.text(prompt)]
            for att in attachments {
                legacy.append(.attachment(att))
            }
            return legacy
        }

        var imageNumberByID: [UUID: Int] = [:]
        var attachmentByID: [UUID: ChatAttachment] = [:]
        var imageOrdinal = 0
        for att in attachments {
            attachmentByID[att.id] = att
            if att.kind == .image {
                imageOrdinal += 1
                imageNumberByID[att.id] = imageOrdinal
            }
        }

        let segments = parseSegments(from: prompt)
        var items: [PromptContentItem] = []
        var textBuffer = ""
        var emittedAttachmentIDs: Set<UUID> = []

        func flushTextBuffer() {
            guard !textBuffer.isEmpty else { return }
            if case .text(let prev)? = items.last {
                items[items.count - 1] = .text(prev + textBuffer)
            } else {
                items.append(.text(textBuffer))
            }
            textBuffer = ""
        }

        for segment in segments {
            switch segment {
            case .text(let chunk):
                textBuffer.append(chunk)
            case .image(let ref):
                if let att = attachmentByID[ref.attachmentID], att.kind == .image {
                    let number = imageNumberByID[att.id] ?? ref.index ?? 1
                    textBuffer.append("[Image #\(number): \(att.name)]")
                    if emittedAttachmentIDs.insert(att.id).inserted {
                        flushTextBuffer()
                        items.append(.attachment(att))
                    }
                } else {
                    if let fallbackIndex = ref.index {
                        textBuffer.append("[Image #\(fallbackIndex): \(ref.name)]")
                    } else {
                        textBuffer.append("[Image: \(ref.name)]")
                    }
                }
            }
        }
        flushTextBuffer()

        for att in attachments where !emittedAttachmentIDs.contains(att.id) {
            if att.kind == .image, let number = imageNumberByID[att.id] {
                let marker = "[Image #\(number): \(att.name)]"
                if case .text(let prev)? = items.last {
                    let sep = prev.hasSuffix("\n") || prev.isEmpty ? "" : "\n"
                    items[items.count - 1] = .text(prev + sep + marker)
                } else {
                    items.append(.text(marker))
                }
            }
            items.append(.attachment(att))
        }

        return items
    }
}
