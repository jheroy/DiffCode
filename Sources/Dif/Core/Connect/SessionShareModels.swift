import Foundation

// MARK: - Expiry Preset

enum SessionShareExpiryPreset: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case oneHour = "1h"
    case sixHours = "6h"
    case twentyFourHours = "24h"
    case sevenDays = "7d"
    case never = "never"

    var id: String { rawValue }

    var durationSeconds: TimeInterval? {
        switch self {
        case .oneHour: return 3600
        case .sixHours: return 6 * 3600
        case .twentyFourHours: return 24 * 3600
        case .sevenDays: return 7 * 24 * 3600
        case .never: return nil
        }
    }

    var displayLabel: String {
        switch self {
        case .oneHour: return L("1 Hour", "1 小时")
        case .sixHours: return L("6 Hours", "6 小时")
        case .twentyFourHours: return L("24 Hours", "24 小时")
        case .sevenDays: return L("7 Days", "7 天")
        case .never: return L("Never (Permanent)", "永久有效")
        }
    }

    var shortLabel: String {
        switch self {
        case .oneHour: return L("1h", "1小时")
        case .sixHours: return L("6h", "6小时")
        case .twentyFourHours: return L("24h", "24小时")
        case .sevenDays: return L("7d", "7天")
        case .never: return L("Permanent", "永久")
        }
    }

    func computeExpiryDate(from now: Date = Date()) -> Date? {
        guard let seconds = durationSeconds else { return nil }
        return now.addingTimeInterval(seconds)
    }

    static func fromRaw(_ raw: String?) -> SessionShareExpiryPreset {
        guard let raw, let preset = SessionShareExpiryPreset(rawValue: raw) else {
            return .twentyFourHours
        }
        return preset
    }
}

// MARK: - Core Persisted Share Models

struct SessionShareVisitor: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var joinedAt: Date
    var lastSeenAt: Date
}

struct SessionShareRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var threadID: UUID
    var secret: String
    var createdAt: Date
    var expiresAt: Date?
    var expiryPreset: SessionShareExpiryPreset
    var enableRiskCheck: Bool
    var riskCheckModelSelection: ModelSelection?
    var isActive: Bool
    var visitors: [SessionShareVisitor] = []

    func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    func isUsable(at now: Date = Date()) -> Bool {
        isActive && !isExpired(at: now)
    }

    func shareURLString(baseURL: String) -> String {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        return "\(trimmedBase)/share#\(id).\(secret)"
    }
}

struct SessionShareRiskVerdict: Codable, Equatable, Hashable, Sendable {
    var isRisky: Bool
    var reason: String
    var category: String? = nil
    var isFallbackError: Bool = false
    var modelDisplayName: String? = nil
    var evaluatedAt: Date = Date()
}

enum SessionShareGuestMessageStatus: String, Codable, Equatable, Hashable, Sendable {
    case checking
    case pendingApproval
    case approved
    case dismissed
}

struct SessionShareGuestQuestionResponse: Codable, Equatable, Hashable, Sendable {
    var requestID: String
    var requestTitle: String
    var answers: [String: [String]]
    var formattedSummary: String
}

struct SessionShareGuestMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var shareID: String
    var threadID: UUID
    var visitorID: String
    var guestName: String
    var text: String
    var attachments: [ChatAttachment] = []
    var createdAt: Date = Date()
    var status: SessionShareGuestMessageStatus
    var riskVerdict: SessionShareRiskVerdict? = nil
    var dispatchedTurnID: UUID? = nil
    var autoApproved: Bool = false
    var questionResponse: SessionShareGuestQuestionResponse? = nil

    var isQuestionResponse: Bool {
        questionResponse != nil
    }
}

struct SessionSharePersistedState: Codable, Equatable, Sendable {
    var shares: [SessionShareRecord] = []
    var guestMessages: [SessionShareGuestMessage] = []
}

/// Summary pushed to UI / AppStore whenever share state changes.
struct SessionShareWorkspaceSnapshot: Equatable, Sendable {
    var sharesByThreadID: [UUID: SessionShareRecord] = [:]
    var pendingMessagesByThreadID: [UUID: [SessionShareGuestMessage]] = [:]
    var allMessagesByThreadID: [UUID: [SessionShareGuestMessage]] = [:]
}

/// Alert payload presented in the desktop UI when a shared guest message requires manual confirmation.
struct GuestRiskAlertInfo: Equatable, Sendable {
    var threadID: UUID
    var threadTitle: String
    var message: SessionShareGuestMessage
}

/// Event emitted by `SessionShareService` to the desktop app for UI sync and risk alerts.
enum SessionShareDesktopEvent: Sendable {
    case stateChanged(SessionShareWorkspaceSnapshot)
    case approvalRequired(threadID: UUID, message: SessionShareGuestMessage, threadTitle: String)
}

/// Pure helpers for evaluating active shares before destructive or settlement actions on threads.
enum SessionShareLifecycleGuard: Sendable {
    struct SharedThreadsSummary: Equatable, Sendable {
        var sharedThreadIDs: [UUID]
        var visitorCountByThreadID: [UUID: Int]
        var totalVisitorCount: Int

        var hasSharedThreads: Bool { !sharedThreadIDs.isEmpty }
        var sharedThreadCount: Int { sharedThreadIDs.count }

        func visitorCount(for threadID: UUID) -> Int {
            visitorCountByThreadID[threadID] ?? 0
        }
    }

    struct SettleConfirmationCopy: Equatable, Sendable {
        var title: String
        var message: String
        var warning: String
        var confirmTitle: String
    }

    static func summarizeSharedThreads(
        threadIDs: [UUID],
        sharesByThreadID: [UUID: SessionShareRecord],
        now: Date = Date()
    ) -> SharedThreadsSummary {
        var seen = Set<UUID>()
        var sharedIDs: [UUID] = []
        var counts: [UUID: Int] = [:]
        var totalVisitors = 0

        for id in threadIDs where seen.insert(id).inserted {
            guard let share = sharesByThreadID[id], share.isUsable(at: now) else {
                continue
            }
            let visitorCount = share.visitors.count
            sharedIDs.append(id)
            counts[id] = visitorCount
            totalVisitors += visitorCount
        }

        return SharedThreadsSummary(
            sharedThreadIDs: sharedIDs,
            visitorCountByThreadID: counts,
            totalVisitorCount: totalVisitors
        )
    }

    static func deleteWarningText(
        for summary: SharedThreadsSummary,
        isSinglePrimaryTarget: Bool = true,
        isPrimaryShared: Bool = true
    ) -> String? {
        guard summary.hasSharedThreads else { return nil }
        let isSingleOwnShare = isSinglePrimaryTarget && isPrimaryShared && summary.sharedThreadCount == 1
        let subject: String
        if isSingleOwnShare {
            subject = summary.totalVisitorCount > 0
                ? L("This thread is currently shared on LAN (\(summary.totalVisitorCount) participant(s)).", "此会话正在局域网共享中（当前 \(summary.totalVisitorCount) 人参与）。")
                : L("This thread is currently shared on LAN.", "此会话正在局域网共享中。")
        } else {
            subject = summary.totalVisitorCount > 0
                ? L("Includes \(summary.sharedThreadCount) actively shared thread(s) (\(summary.totalVisitorCount) participant(s) total).", "包含 \(summary.sharedThreadCount) 个正在局域网共享的会话（共 \(summary.totalVisitorCount) 人参与）。")
                : L("Includes \(summary.sharedThreadCount) actively shared thread(s).", "包含 \(summary.sharedThreadCount) 个正在局域网共享的会话。")
        }
        let consequence: String
        if summary.totalVisitorCount > 0 {
            consequence = isSingleOwnShare
                ? L("Deleting it will stop sharing and disconnect all guests immediately.", "删除将立即停止共享并断开所有访客连接。")
                : L("Deleting them will stop sharing and disconnect all guests immediately.", "删除将立即停止共享并断开所有访客连接。")
        } else {
            consequence = isSingleOwnShare
                ? L("Deleting it will immediately invalidate its share link.", "删除将立即停止共享并使共享链接失效。")
                : L("Deleting them will immediately invalidate their share links.", "删除将立即停止共享并使共享链接失效。")
        }
        return "\(subject) \(consequence)"
    }

    static func settleConfirmationCopy(
        threadTitle: String,
        primaryThreadID: UUID? = nil,
        summary: SharedThreadsSummary
    ) -> SettleConfirmationCopy {
        let isPrimaryShared = primaryThreadID.map { summary.visitorCountByThreadID[$0] != nil } ?? true
        let title = summary.sharedThreadCount > 1
            ? L("Settle Shared Threads?", "确认收尾共享中的会话？")
            : L("Settle Shared Thread?", "确认收尾共享中的会话？")

        let message: String
        if isPrimaryShared && summary.sharedThreadCount == 1 {
            message = L(
                "“\(threadTitle)” is currently being shared on LAN. Are you sure you want to move it to Settled?",
                "「\(threadTitle)」当前正在局域网共享中，确认将其标记为已收尾吗？"
            )
        } else if !isPrimaryShared {
            message = L(
                "Cascading child thread(s) of “\(threadTitle)” include \(summary.sharedThreadCount) active LAN share(s). Are you sure you want to move them to Settled?",
                "「\(threadTitle)」的关联子会话中包含 \(summary.sharedThreadCount) 个正在局域网共享的会话，确认将其标记为已收尾吗？"
            )
        } else {
            message = L(
                "“\(threadTitle)” and its cascading child thread(s) include \(summary.sharedThreadCount) active LAN share(s). Are you sure you want to move them to Settled?",
                "「\(threadTitle)」及其关联子会话中包含 \(summary.sharedThreadCount) 个正在局域网共享的会话，确认将其标记为已收尾吗？"
            )
        }

        let statusPrefix = summary.totalVisitorCount > 0
            ? L("Currently shared with \(summary.totalVisitorCount) participant(s).", "当前有 \(summary.totalVisitorCount) 位访客参与共享。")
            : L("Share link is currently active (0 participants).", "当前共享链接生效中（0 人参与）。")
        let settleNote = L(
            "Settling moves the thread to the Settled list while keeping its share link active until stopped.",
            "收尾后会话将移入已收尾列表，共享链接仍保持有效直到手动停止。"
        )

        return SettleConfirmationCopy(
            title: title,
            message: message,
            warning: "\(statusPrefix) \(settleNote)",
            confirmTitle: L("Settle Thread", "确认收尾")
        )
    }

    static func sidebarShareTooltip(
        visitorCount: Int,
        pendingApprovalCount: Int = 0
    ) -> String {
        let base = L("Shared on LAN · \(visitorCount) participant(s)", "局域网共享中 · \(visitorCount) 人参与")
        guard pendingApprovalCount > 0 else { return base }
        return base + L(" · \(pendingApprovalCount) message(s) awaiting confirmation", " · \(pendingApprovalCount) 条访客消息待确认")
    }
}

// MARK: - Guest HTTP / SSE DTOs

struct GuestShareSessionResponse: Codable, Sendable {
    var authenticated: Bool
    var shareId: String
    var threadTitle: String?
    var guestName: String?
    var visitorId: String?
    var expiresAt: String?
    var isPermanent: Bool
    var riskCheckEnabled: Bool
    var error: String?
}

struct GuestShareJoinRequest: Codable, Sendable {
    var shareId: String
    var secret: String
    var guestName: String
}

struct GuestShareAttachmentInput: Codable, Sendable {
    var name: String
    var mimeType: String
    var dataBase64: String
}

struct GuestShareSubmitMessageRequest: Codable, Sendable {
    var text: String
    var attachments: [GuestShareAttachmentInput]?
}

struct GuestShareSubmitQuestionAnswerRequest: Codable, Sendable {
    var requestId: String
    var answers: [String: [String]]
}

struct GuestShareDeleteMessageRequest: Codable, Sendable {
    var messageId: String
}

struct GuestShareAttachmentDTO: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var mimeType: String
    var byteSize: Int
    var isImage: Bool
    var url: String
}

struct GuestShareChangedFileSummary: Codable, Equatable, Sendable {
    var path: String
    var status: String
    var additions: Int
    var deletions: Int
}

struct GuestShareQuestionOptionDTO: Codable, Equatable, Sendable {
    var id: String
    var label: String
    var description: String?
}

struct GuestShareQuestionDTO: Codable, Equatable, Sendable {
    var id: String
    var header: String?
    var question: String
    var isMultiSelect: Bool
    var isSecret: Bool
    var isRequired: Bool
    var allowCustomAnswer: Bool
    var options: [GuestShareQuestionOptionDTO]
    var selectedAnswers: [String]
}

struct GuestShareTurnItemDTO: Codable, Equatable, Sendable {
    var id: String
    var kind: String
    var createdAt: String
    var text: String?
    var isStreaming: Bool?
    var durationSeconds: Double?
    var toolId: String?
    var toolTitle: String?
    var toolKind: String?
    var toolInput: String?
    var toolOutput: String?
    var toolStatus: String?
    var durationMs: Int?
    var isError: Bool?
    var attachments: [GuestShareAttachmentDTO]?
    var requestId: String?
    var requestTitle: String?
    var requestDetail: String?
    var requestDecision: String?
    var resolvedByLabel: String?
    var questions: [GuestShareQuestionDTO]?
}

struct GuestShareTurnDTO: Codable, Equatable, Sendable {
    var id: String
    var userMessage: String
    var guestSenderName: String?
    var attachments: [GuestShareAttachmentDTO]
    var items: [GuestShareTurnItemDTO]
    var assistantMarkdown: String
    var status: String
    var errorMessage: String?
    var startedAt: String
    var finishedAt: String?
    var changedFiles: [GuestShareChangedFileSummary]
}

struct GuestShareGuestMessageDTO: Codable, Equatable, Sendable {
    var id: String
    var kind: String
    var requestId: String?
    var requestTitle: String?
    var visitorId: String
    var guestName: String
    var text: String
    var attachments: [GuestShareAttachmentDTO]
    var createdAt: String
    var status: String
    var autoApproved: Bool
    var riskReason: String?
    var isMine: Bool
}

struct GuestShareSnapshotDTO: Codable, Equatable, Sendable {
    var shareId: String
    var threadTitle: String
    var modelLabel: String
    var isRunning: Bool
    var expiresAt: String?
    var isPermanent: Bool
    var riskCheckEnabled: Bool
    var guestName: String
    var visitorId: String
    var visitorCount: Int
    var totalTurnsCount: Int
    var startTurnIndex: Int
    var hasOlderTurns: Bool
    var turns: [GuestShareTurnDTO]
    var guestMessages: [GuestShareGuestMessageDTO]
    var serverTime: String
}

struct GuestShareHistoryPageDTO: Codable, Equatable, Sendable {
    var shareId: String
    var totalTurnsCount: Int
    var startTurnIndex: Int
    var endTurnIndex: Int
    var hasOlderTurns: Bool
    var turns: [GuestShareTurnDTO]
}

// MARK: - Sanitizer (Strips Code Diffs, Preserves Conversation & Tool Outputs)

enum SessionShareSanitizer {
    static let defaultRecentTurnLimit = 12
    static let defaultHistoryPageLimit = 15
    static let maxHistoryPageLimit = 30

    private static let fileEditToolKeywords: [String] = [
        "edit", "write_file", "writefile", "replace", "patch", "apply_patch",
        "create_file", "modify_file", "multi_replace", "str_replace", "insert_text"
    ]

    /// Determines whether a tool call represents a code/file edit whose diff payload must be stripped.
    static func isFileEditTool(title: String, kind: String?) -> Bool {
        let lowerTitle = title.lowercased()
        let lowerKind = (kind ?? "").lowercased()
        if lowerKind == "edit" || lowerKind == "write" || lowerKind == "file_change" || lowerKind == "patch" {
            return true
        }
        return fileEditToolKeywords.contains { keyword in
            lowerTitle.contains(keyword) || lowerKind.contains(keyword)
        }
    }

    /// Strips raw diff/patch/code-change bodies from tool inputs/outputs while keeping safe metadata.
    static func sanitizeToolPayload(
        title: String,
        kind: String?,
        input: String?,
        output: String?
    ) -> (input: String?, output: String?) {
        if isFileEditTool(title: title, kind: kind) {
            let safePath = extractSafeFilePathHint(from: input) ?? extractSafeFilePathHint(from: title)
            let summaryInput: String? = safePath.map { "File: \($0) (code diff hidden in shared view)" }
                ?? "(code edit details hidden in shared view)"
            let summaryOutput: String? = output.flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if containsDiffLikeContent(trimmed) {
                    return "(diff output hidden in shared view)"
                }
                return String(trimmed.prefix(300))
            }
            return (summaryInput, summaryOutput)
        }

        // For non-edit tools (e.g. bash / git diff), still scrub unified diff hunks if present.
        let safeInput = input.map { String($0.prefix(4000)) }
        let safeOutput: String? = output.map { raw in
            if containsDiffLikeContent(raw) {
                return stripUnifiedDiffHunks(from: raw)
            }
            return String(raw.prefix(16000))
        }
        return (safeInput, safeOutput)
    }

    static func containsDiffLikeContent(_ text: String) -> Bool {
        if text.contains("\ndiff --git ") || text.hasPrefix("diff --git ") {
            return true
        }
        if text.contains("\n@@ ") && (text.contains("\n--- ") || text.contains("\n+++ ")) {
            return true
        }
        return false
    }

    /// Replaces unified diff hunk bodies with a compact notice while preserving surrounding summary lines.
    static func stripUnifiedDiffHunks(from text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var result: [String] = []
        var skippingHunk = false
        var hiddenLineCount = 0

        func flushHidden() {
            if hiddenLineCount > 0 {
                result.append("... [\(hiddenLineCount) code diff lines hidden in shared view] ...")
                hiddenLineCount = 0
            }
        }

        for line in lines {
            if line.hasPrefix("diff --git ") {
                flushHidden()
                skippingHunk = true
                result.append(line)
                continue
            }
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("@@ ") {
                skippingHunk = true
                hiddenLineCount += 1
                continue
            }
            if skippingHunk {
                if line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix(" ") || line.hasPrefix("\\") || line.isEmpty {
                    hiddenLineCount += 1
                    continue
                } else {
                    flushHidden()
                    skippingHunk = false
                }
            }
            result.append(line)
        }
        flushHidden()
        return String(result.joined(separator: "\n").prefix(16000))
    }

    private static func extractSafeFilePathHint(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["Path", "path", "file_path", "filePath", "TargetFile", "target_file", "filename"] {
                if let val = obj[key] as? String, !val.isEmpty {
                    return URL(fileURLWithPath: val).lastPathComponent
                }
            }
        }
        return nil
    }

    static func makeSnapshot(
        thread: AgentThreadRecord,
        share: SessionShareRecord,
        guestMessages: [SessionShareGuestMessage],
        visitorID: String,
        guestName: String,
        recentTurnLimit: Int = SessionShareSanitizer.defaultRecentTurnLimit,
        now: Date = Date()
    ) -> GuestShareSnapshotDTO {
        let shareID = share.id
        let totalTurns = thread.turns.count
        let clampedLimit = max(1, recentTurnLimit)
        let startIdx = max(0, totalTurns - clampedLimit)
        let windowTurns = thread.turns[startIdx..<totalTurns]
        let turnDTOs = windowTurns.map { makeTurnDTO($0, shareID: shareID) }

        // Expose checking/pending messages and only the caller's own dismissed messages (hide rejected messages from other visitors).
        let visibleGuestMessages = guestMessages
            .filter { msg in
                if msg.status == .approved { return false }
                if msg.status == .dismissed && msg.visitorID != visitorID { return false }
                return true
            }
            .sorted(by: { $0.createdAt < $1.createdAt })
            .map { msg in
                GuestShareGuestMessageDTO(
                    id: msg.id.uuidString,
                    kind: msg.questionResponse != nil ? "questionResponse" : "message",
                    requestId: msg.questionResponse?.requestID,
                    requestTitle: msg.questionResponse?.requestTitle,
                    visitorId: msg.visitorID,
                    guestName: msg.guestName,
                    text: msg.text,
                    attachments: msg.attachments.map { attachmentDTO($0, shareID: shareID) },
                    createdAt: ConnectAuthService.isoString(msg.createdAt),
                    status: msg.status.rawValue,
                    autoApproved: msg.autoApproved,
                    riskReason: msg.riskVerdict?.isRisky == true ? msg.riskVerdict?.reason : nil,
                    isMine: msg.visitorID == visitorID
                )
            }

        let modelLabel: String = {
            if let mid = thread.modelSelection.modelID, !mid.isEmpty {
                return "\(thread.modelSelection.provider.displayName) · \(mid)"
            }
            return thread.modelSelection.provider.displayName
        }()

        return GuestShareSnapshotDTO(
            shareId: shareID,
            threadTitle: thread.title,
            modelLabel: modelLabel,
            isRunning: thread.isRunning,
            expiresAt: share.expiresAt.map { ConnectAuthService.isoString($0) },
            isPermanent: share.expiresAt == nil,
            riskCheckEnabled: share.enableRiskCheck,
            guestName: guestName,
            visitorId: visitorID,
            visitorCount: share.visitors.count,
            totalTurnsCount: totalTurns,
            startTurnIndex: startIdx,
            hasOlderTurns: startIdx > 0,
            turns: turnDTOs,
            guestMessages: visibleGuestMessages,
            serverTime: ConnectAuthService.isoString(now)
        )
    }

    static func makeHistoryPage(
        thread: AgentThreadRecord,
        shareID: String,
        beforeIndex: Int,
        limit: Int = SessionShareSanitizer.defaultHistoryPageLimit
    ) -> GuestShareHistoryPageDTO {
        let total = thread.turns.count
        let clampedEnd = min(max(0, beforeIndex), total)
        let clampedLimit = min(max(1, limit), maxHistoryPageLimit)
        let startIdx = max(0, clampedEnd - clampedLimit)
        let slice = thread.turns[startIdx..<clampedEnd]
        return GuestShareHistoryPageDTO(
            shareId: shareID,
            totalTurnsCount: total,
            startTurnIndex: startIdx,
            endTurnIndex: clampedEnd,
            hasOlderTurns: startIdx > 0,
            turns: slice.map { makeTurnDTO($0, shareID: shareID) }
        )
    }

    private static func makeTurnDTO(_ turn: AgentTurnRecord, shareID: String) -> GuestShareTurnDTO {
        let attDTOs = turn.attachments.map { att in
            attachmentDTO(att, shareID: shareID)
        }
        var itemDTOs: [GuestShareTurnItemDTO] = []
        for item in turn.items {
            switch item.kind {
            case let .thinking(text, isStreaming, durationSeconds):
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "thinking",
                    createdAt: ConnectAuthService.isoString(item.createdAt),
                    text: text,
                    isStreaming: isStreaming,
                    durationSeconds: durationSeconds
                ))
            case let .toolCall(toolID, title, kind, input, output, status, _, durationMs):
                let sanitized = sanitizeToolPayload(title: title, kind: kind, input: input, output: output)
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "toolCall",
                    createdAt: ConnectAuthService.isoString(item.createdAt),
                    toolId: toolID,
                    toolTitle: title,
                    toolKind: kind,
                    toolInput: sanitized.input,
                    toolOutput: sanitized.output,
                    toolStatus: status.rawValue,
                    durationMs: durationMs
                ))
            case let .markdown(text):
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "markdown",
                    createdAt: ConnectAuthService.isoString(item.createdAt),
                    text: text
                ))
            case let .userSteerMessage(text, _, attachments, timestamp):
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "userSteerMessage",
                    createdAt: ConnectAuthService.isoString(timestamp),
                    text: text,
                    attachments: attachments.map { attachmentDTO($0, shareID: shareID) }
                ))
            case let .statusNote(text, isError):
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "statusNote",
                    createdAt: ConnectAuthService.isoString(item.createdAt),
                    text: text,
                    isError: isError
                ))
            case let .runtimeRequest(requestID, title, detail, questions, resolution):
                if !questions.isEmpty {
                    let companionIDs = Set(questions.compactMap(\.companionOtherFieldID))
                    let answersMap = resolution?.answers ?? [:]
                    let questionDTOs: [GuestShareQuestionDTO] = questions.compactMap { q in
                        if companionIDs.contains(q.id) {
                            return nil
                        }
                        var combinedAnswers = answersMap[q.id] ?? []
                        if let compID = q.companionOtherFieldID,
                           let compAnswers = answersMap[compID],
                           !compAnswers.isEmpty {
                            for ans in compAnswers where !ans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if !combinedAnswers.contains(ans) {
                                    combinedAnswers.append(ans)
                                }
                            }
                        }
                        let safeAnswers: [String]
                        if q.isSecret {
                            safeAnswers = combinedAnswers.isEmpty ? [] : [L("Hidden sensitive answer", "敏感回答已隐藏")]
                        } else {
                            safeAnswers = combinedAnswers
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                        }
                        let optionDTOs = q.options.map { opt in
                            GuestShareQuestionOptionDTO(
                                id: opt.id,
                                label: opt.label,
                                description: opt.description
                            )
                        }
                        return GuestShareQuestionDTO(
                            id: q.id,
                            header: q.header,
                            question: q.question,
                            isMultiSelect: q.isMultiSelect,
                            isSecret: q.isSecret,
                            isRequired: q.isRequired,
                            allowCustomAnswer: q.allowCustomAnswer,
                            options: optionDTOs,
                            selectedAnswers: safeAnswers
                        )
                    }
                    let resolvedByLabel: String? = resolution.map { res in
                        if let client = res.resolvedByClientID, client.hasPrefix("guest-share:") {
                            let name = String(client.dropFirst("guest-share:".count))
                            return L("Answered by guest \(name)", "已由访客 \(name) 回答")
                        }
                        return L("Answered by owner", "分享者已回答")
                    }
                    itemDTOs.append(GuestShareTurnItemDTO(
                        id: item.id.uuidString,
                        kind: "questionForm",
                        createdAt: ConnectAuthService.isoString(item.createdAt),
                        requestId: requestID,
                        requestTitle: title,
                        requestDetail: detail,
                        requestDecision: resolution?.decision.rawValue,
                        resolvedByLabel: resolvedByLabel,
                        questions: questionDTOs
                    ))
                } else {
                    let note = resolution == nil
                        ? "Waiting for host owner approval: \(title)"
                        : "Host owner handled request: \(title)"
                    itemDTOs.append(GuestShareTurnItemDTO(
                        id: item.id.uuidString,
                        kind: "statusNote",
                        createdAt: ConnectAuthService.isoString(item.createdAt),
                        text: detail.map { "\(note) — \($0.prefix(120))" } ?? note,
                        isError: false
                    ))
                }
            case let .subagent(_, title, role, _, _, status, _, resultText, errorMessage, _, _, _, durationMs):
                let label = role.map { "\(title) (\($0))" } ?? title
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "toolCall",
                    createdAt: ConnectAuthService.isoString(item.createdAt),
                    toolTitle: label,
                    toolKind: "subagent",
                    toolOutput: errorMessage ?? resultText.map { String($0.prefix(2000)) },
                    toolStatus: status.rawValue,
                    durationMs: durationMs
                ))
            case let .error(message):
                itemDTOs.append(GuestShareTurnItemDTO(
                    id: item.id.uuidString,
                    kind: "error",
                    createdAt: ConnectAuthService.isoString(item.createdAt),
                    text: message,
                    isError: true
                ))
            }
        }

        let statusString: String
        let errorMsg: String?
        switch turn.status {
        case .running:
            statusString = "running"
            errorMsg = nil
        case .waitingApproval:
            statusString = "waitingApproval"
            errorMsg = nil
        case .completed:
            statusString = "completed"
            errorMsg = nil
        case .cancelled:
            statusString = "cancelled"
            errorMsg = nil
        case .failed(let msg):
            statusString = "failed"
            errorMsg = msg
        }

        // Strictly strip any diff content — expose only filename and line count stats.
        let fileSummaries = turn.changedFiles.map { file in
            GuestShareChangedFileSummary(
                path: file.path,
                status: file.statusCode,
                additions: file.additions,
                deletions: file.deletions
            )
        }

        return GuestShareTurnDTO(
            id: turn.id.uuidString,
            userMessage: turn.userMessage,
            guestSenderName: turn.guestSenderName,
            attachments: attDTOs,
            items: itemDTOs,
            assistantMarkdown: turn.assistantMarkdown,
            status: statusString,
            errorMessage: errorMsg,
            startedAt: ConnectAuthService.isoString(turn.startedAt),
            finishedAt: turn.finishedAt.map { ConnectAuthService.isoString($0) },
            changedFiles: fileSummaries
        )
    }

    private static func attachmentDTO(_ att: ChatAttachment, shareID: String) -> GuestShareAttachmentDTO {
        let mime = att.mimeType ?? (att.kind == .image ? "image/png" : "application/octet-stream")
        let isImg = att.kind == .image || mime.lowercased().hasPrefix("image/")
        let encodedShare = shareID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? shareID
        let encodedID = att.id.uuidString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? att.id.uuidString
        return GuestShareAttachmentDTO(
            id: att.id.uuidString,
            name: att.name,
            mimeType: mime,
            byteSize: att.byteSize,
            isImage: isImg,
            url: "/api/share/attachment?s=\(encodedShare)&id=\(encodedID)"
        )
    }
}
