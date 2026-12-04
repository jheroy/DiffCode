import Foundation

/// Structured session or review-report metadata carried when a user copies it and pastes it into another session prompt.
struct SessionReference: Identifiable, Codable, Equatable, Hashable, Sendable {
    enum ReferenceKind: String, Codable, Equatable, Hashable, Sendable {
        case session
        case reviewReport = "review_report"
    }

    var id: UUID
    var kind: ReferenceKind?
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
    var reportFilePath: String?
    var reviewScope: String?
    var reviewRevision: String?
    var reviewPromptName: String?
    var reviewFileCount: Int?
    var reviewHunkCount: Int?
    var reviewChangedFiles: [String]?

    var isReviewReport: Bool {
        kind == .reviewReport || !(reportFilePath?.isEmpty ?? true)
    }

    init(
        id: UUID,
        kind: ReferenceKind? = nil,
        title: String,
        projectID: UUID? = nil,
        repoRootPath: String? = nil,
        worktreePath: String? = nil,
        provider: String? = nil,
        modelID: String? = nil,
        providerSessionID: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        turnCount: Int? = nil,
        reportFilePath: String? = nil,
        reviewScope: String? = nil,
        reviewRevision: String? = nil,
        reviewPromptName: String? = nil,
        reviewFileCount: Int? = nil,
        reviewHunkCount: Int? = nil,
        reviewChangedFiles: [String]? = nil
    ) {
        self.id = id
        self.kind = kind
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
        self.reportFilePath = reportFilePath
        self.reviewScope = reviewScope
        self.reviewRevision = reviewRevision
        self.reviewPromptName = reviewPromptName
        self.reviewFileCount = reviewFileCount
        self.reviewHunkCount = reviewHunkCount
        self.reviewChangedFiles = reviewChangedFiles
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
        if thread.origin == .review {
            let meta = thread.reviewMetadata
            self.kind = .reviewReport
            self.reportFilePath = meta?.reportFilePath
            self.reviewScope = meta?.reviewScopeTitle ?? thread.title
            self.reviewRevision = meta?.reviewRevisionSummary
            self.reviewPromptName = meta?.reviewPromptName
            self.reviewFileCount = meta?.reviewFileCount
            self.reviewHunkCount = meta?.reviewHunkCount
            self.reviewChangedFiles = meta?.reviewChangedFiles.map { Array($0.prefix(50)) }
        } else {
            self.kind = nil
            self.reportFilePath = nil
            self.reviewScope = nil
            self.reviewRevision = nil
            self.reviewPromptName = nil
            self.reviewFileCount = nil
            self.reviewHunkCount = nil
            self.reviewChangedFiles = nil
        }
    }

    @MainActor
    init(reviewConversation: AgentConversation) {
        let trimmedTitle = reviewConversation.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = reviewConversation.reviewScopeTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = trimmedTitle.isEmpty
            ? (scope?.isEmpty == false ? scope! : L("Code Review Report", "代码审查报告"))
            : trimmedTitle
        let limitedFiles = Array(reviewConversation.reviewChangedFiles.prefix(50))

        self.id = reviewConversation.id
        self.kind = .reviewReport
        self.title = L("Review: \(displayTitle)", "审查：\(displayTitle)")
        self.projectID = reviewConversation.projectID
        self.repoRootPath = reviewConversation.repoRoot.standardizedFileURL.path
        self.worktreePath = nil
        self.provider = reviewConversation.modelSelection?.provider.rawValue ?? reviewConversation.provider.rawValue
        self.modelID = reviewConversation.modelSelection?.modelID ?? reviewConversation.model
        self.providerSessionID = reviewConversation.remoteSessionID
        self.createdAt = reviewConversation.createdAt
        self.updatedAt = reviewConversation.turns.last?.finishedAt ?? reviewConversation.createdAt
        self.turnCount = reviewConversation.turns.count
        self.reportFilePath = reviewConversation.reportFileURL?.standardizedFileURL.path
        self.reviewScope = scope?.isEmpty == false ? scope : displayTitle
        self.reviewRevision = reviewConversation.reviewRevisionSummary
        self.reviewPromptName = reviewConversation.reviewPromptName
        self.reviewFileCount = reviewConversation.reviewFileCount
        self.reviewHunkCount = reviewConversation.reviewHunkCount
        self.reviewChangedFiles = limitedFiles.isEmpty ? nil : limitedFiles
    }

    static func reviewReport(
        id: UUID = UUID(),
        title: String,
        projectID: UUID? = nil,
        repoRootPath: String? = nil,
        reportFilePath: String? = nil,
        reviewScope: String? = nil,
        reviewRevision: String? = nil,
        reviewPromptName: String? = nil,
        provider: String? = nil,
        modelID: String? = nil,
        providerSessionID: String? = nil,
        fileCount: Int? = nil,
        hunkCount: Int? = nil,
        changedFiles: [String] = [],
        generatedAt: Date? = nil
    ) -> SessionReference {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseTitle = trimmedTitle.isEmpty ? L("Code Review Report", "代码审查报告") : trimmedTitle
        let limitedFiles = Array(changedFiles.prefix(50))
        return SessionReference(
            id: id,
            kind: .reviewReport,
            title: baseTitle.hasPrefix("Review:") || baseTitle.hasPrefix("审查：")
                ? baseTitle
                : L("Review: \(baseTitle)", "审查：\(baseTitle)"),
            projectID: projectID,
            repoRootPath: repoRootPath,
            provider: provider,
            modelID: modelID,
            providerSessionID: providerSessionID,
            createdAt: generatedAt,
            updatedAt: generatedAt,
            reportFilePath: reportFilePath,
            reviewScope: reviewScope ?? baseTitle,
            reviewRevision: reviewRevision,
            reviewPromptName: reviewPromptName,
            reviewFileCount: fileCount ?? (limitedFiles.isEmpty ? nil : limitedFiles.count),
            reviewHunkCount: hunkCount,
            reviewChangedFiles: limitedFiles.isEmpty ? nil : limitedFiles
        )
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

    /// Replaces inline session/review-report tokens with name + identifier for the prompt body sent to agents.
    static func agentPromptUserText(from text: String) -> String {
        let segments = parseSegments(from: text)
        guard !segments.isEmpty else { return "" }
        return segments.map { seg in
            switch seg {
            case .text(let s): return s
            case .session(let ref):
                if ref.isReviewReport, let reportPath = ref.reportFilePath, !reportPath.isEmpty {
                    return "\(ref.title) (review_report: \(reportPath))"
                }
                return "\(ref.title) (session_id: \(ref.id.uuidString))"
            }
        }.joined()
    }

    /// Builds a structured JSON metadata block for referenced sessions / review reports to attach to agent prompts.
    static func agentPromptContext(for references: [SessionReference]) -> String {
        guard !references.isEmpty else { return "" }
        let payload = (try? SharedJSONCodecs.iso8601PrettyNoSlashEncoder.encode(references))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let reviewNote = references.contains(where: \.isReviewReport)
            ? "\nNote: Entries with `\"kind\": \"review_report\"` refer to AI code review reports. Read the Markdown report at `reportFilePath` (when present) to inspect the full review findings and continue the discussion."
            : ""
        return """
        [Referenced Sessions Metadata]
        ```json
        \(payload)
        ```\(reviewNote)
        """
    }

    private static let clipboardPayloadKeys: Set<String> = [
        "id", "kind", "title", "projectID", "repoRootPath", "worktreePath",
        "provider", "modelID", "providerSessionID", "createdAt", "updatedAt",
        "turnCount", "reportFilePath", "reviewScope", "reviewRevision",
        "reviewPromptName", "reviewFileCount", "reviewHunkCount", "reviewChangedFiles"
    ]

    /// Decodes the plain-text JSON fallback written by `copySessionReference`.
    /// Clipboard managers usually strip custom pasteboard flavors and keep only `public.utf8-plain-text`,
    /// so recovering the reference from text keeps the composer pill alive on that round trip.
    /// Unknown top-level keys bail out, so a larger JSON document is pasted as-is instead of collapsing into a pill.
    static func decodeClipboardPayload(_ text: String) -> SessionReference? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: clipboardPayloadKeys) else { return nil }
        return try? SharedJSONCodecs.iso8601Decoder.decode(SessionReference.self, from: data)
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
