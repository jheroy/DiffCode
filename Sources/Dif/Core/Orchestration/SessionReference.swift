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
        self.turnCount = thread.persistedTurnCount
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
                    return "\(ref.title) (diffcode_review_report: \(reportPath), diffcode_session_id: \(ref.id.uuidString))"
                }
                return "\(ref.title) (diffcode_session_id: \(ref.id.uuidString))"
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
        let cliGuide = """
        Note: The items above are live **DiffCode desktop sessions** (managed by the local DiffCode app). You can inspect or interact with them directly via the `dif` CLI:
        - Inspect metadata/status: `dif session show <id>`
        - Read messages / latest output: `dif session messages <id> --full` or `dif session output <id>`
        - View session code diff: `dif session diff <id>`
        - Send a prompt to a session: `dif session send <id> "<prompt>"` (add `--wait` to wait for completion)
        - Wait for a running session to finish: `dif session wait <id>`
        - List all DiffCode sessions / models: `dif sessions` / `dif models` / `dif --help`\(reviewNote)
        """
        return """
        [Referenced Sessions Metadata]
        ```json
        \(payload)
        ```
        \(cliGuide)
        """
    }

    private static let clipboardPayloadKeys: Set<String> = [
        "source", "type", "cli", "cliHint",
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
        if let source = object["source"] {
            guard let sourceStr = source as? String, sourceStr == "DiffCode" else { return nil }
        }
        if let typeVal = object["type"] {
            guard let typeStr = typeVal as? String,
                  typeStr == "diffcode_session" || typeStr == "diffcode_review_report" else { return nil }
        }
        if let cliVal = object["cli"] {
            guard let cliStr = cliVal as? String, cliStr == "dif" else { return nil }
        }
        return try? SharedJSONCodecs.iso8601Decoder.decode(SessionReference.self, from: data)
    }

    /// Formats a single `SessionReference` as self-identifying JSON for plain-text clipboard fallback
    /// so both DiffCode's composer (pill recovery) and external agents immediately recognize it as a DiffCode session
    /// and know how to inspect or control it via `dif`.
    static func clipboardJSONString(for reference: SessionReference) -> String {
        guard let baseData = try? SharedJSONCodecs.iso8601PrettyNoSlashEncoder.encode(reference),
              var dict = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any] else {
            return reference.id.uuidString
        }
        let sid = reference.id.uuidString
        dict["source"] = "DiffCode"
        dict["type"] = reference.isReviewReport ? "diffcode_review_report" : "diffcode_session"
        dict["cli"] = "dif"
        dict["cliHint"] = "DiffCode session (\(sid)). Inspect or control via `dif`: `dif session show \(sid)`, `dif session messages \(sid) --full`, `dif session output \(sid)`, `dif session diff \(sid)`, `dif session send \(sid) \"<prompt>\" --wait` (run `dif --help` for all commands)."
        guard let enrichedData = try? JSONSerialization.data(
            withJSONObject: dict,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ),
              let json = String(data: enrichedData, encoding: .utf8) else {
            return reference.id.uuidString
        }
        return json
    }
}
