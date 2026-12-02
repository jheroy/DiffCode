import Foundation

/// Structured session metadata carried when a user copies a session and pastes it into a prompt.
struct SessionReference: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var title: String
    var projectID: UUID?
    var repoRootPath: String?
    var worktreePath: String?
    var provider: String?
    var modelID: String?
    var providerSessionID: String?
    var createdAt: Date?
    var updatedAt: Date?
    var turnCount: Int?

    init(
        id: UUID,
        title: String,
        projectID: UUID? = nil,
        repoRootPath: String? = nil,
        worktreePath: String? = nil,
        provider: String? = nil,
        modelID: String? = nil,
        providerSessionID: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        turnCount: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.projectID = projectID
        self.repoRootPath = repoRootPath
        self.worktreePath = worktreePath
        self.provider = provider
        self.modelID = modelID
        self.providerSessionID = providerSessionID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.turnCount = turnCount
    }

    init(thread: AgentThreadRecord) {
        self.id = thread.id
        self.title = thread.title
        self.projectID = thread.projectID
        self.repoRootPath = thread.repoRootPath
        self.worktreePath = thread.worktreePath
        self.provider = thread.modelSelection.provider.rawValue
        self.modelID = thread.modelSelection.modelID
        self.providerSessionID = thread.providerSessionID
        self.createdAt = thread.createdAt
        self.updatedAt = thread.updatedAt
        self.turnCount = thread.turns.count
    }
}

/// Encodes, decodes, and expands inline `⟪dif:session:...⟫` tokens used to display session names
/// cleanly in composer/bubbles while preserving full session metadata for agents.
enum SessionReferenceCodec {
    enum Segment: Equatable, Sendable {
        case text(String)
        case session(SessionReference)
    }

    static let tokenPrefix = "⟪dif:session:"
    static let tokenSuffix = "⟫"

    /// Encodes `reference` as a self-contained inline token safe for plain-text storage and persistence.
    static func encodeToken(_ reference: SessionReference) -> String {
        InlineTokenCodec.encode(
            reference,
            prefix: tokenPrefix,
            suffix: tokenSuffix,
            iso8601Dates: true
        ) ?? reference.title
    }

    /// Decodes a single `⟪dif:session:...⟫` token back into `SessionReference`.
    static func decodeToken(_ token: String) -> SessionReference? {
        InlineTokenCodec.decodeToken(
            token,
            as: SessionReference.self,
            prefix: tokenPrefix,
            suffix: tokenSuffix,
            iso8601Dates: true
        )
    }

    /// Splits `text` into plain-text runs and decoded `SessionReference` tokens.
    static func parseSegments(from text: String) -> [Segment] {
        InlineTokenCodec.parseSegments(
            from: text,
            as: SessionReference.self,
            prefix: tokenPrefix,
            suffix: tokenSuffix,
            iso8601Dates: true,
            makeText: Segment.text,
            makeValue: Segment.session
        )
    }

    /// Returns unique referenced sessions in order of appearance.
    static func extractReferences(from text: String) -> [SessionReference] {
        var refs: [SessionReference] = []
        var seen: Set<UUID> = []
        for segment in parseSegments(from: text) {
            if case .session(let ref) = segment, seen.insert(ref.id).inserted {
                refs.append(ref)
            }
        }
        return refs
    }

    /// Replaces inline session tokens with each session's display name (for titles, previews, plain clipboard).
    static func plainDisplayString(from text: String) -> String {
        let segments = parseSegments(from: text)
        guard !segments.isEmpty else { return "" }
        return segments.map { seg in
            switch seg {
            case .text(let s): return s
            case .session(let ref): return ref.title
            }
        }.joined()
    }

    /// Replaces inline session tokens with name + session ID for the prompt body sent to agents.
    static func agentPromptUserText(from text: String) -> String {
        let segments = parseSegments(from: text)
        guard !segments.isEmpty else { return "" }
        return segments.map { seg in
            switch seg {
            case .text(let s): return s
            case .session(let ref): return "\(ref.title) (session_id: \(ref.id.uuidString))"
            }
        }.joined()
    }

    /// Builds a structured JSON metadata block for referenced sessions to attach to agent prompts.
    static func agentPromptContext(for references: [SessionReference]) -> String {
        guard !references.isEmpty else { return "" }
        let payload = (try? SharedJSONCodecs.iso8601PrettyNoSlashEncoder.encode(references))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return """
        [Referenced Sessions Metadata]
        ```json
        \(payload)
        ```
        """
    }

    /// Formats a single `SessionReference` as readable JSON for plain-text clipboard fallback.
    static func clipboardJSONString(for reference: SessionReference) -> String {
        guard let data = try? SharedJSONCodecs.iso8601PrettyNoSlashEncoder.encode(reference),
              let json = String(data: data, encoding: .utf8) else {
            return reference.id.uuidString
        }
        return json
    }
}
