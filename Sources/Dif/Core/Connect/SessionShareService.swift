import CryptoKit
import Foundation

struct GuestShareSSEFrame: Sendable {
    var event: String
    var data: String
}

struct SessionShareRuntimePolicy: Sendable {
    var defaultRiskModelSelection: ModelSelection?
    var customRiskRulesPrompt: String
}

enum SessionShareServiceError: Error, LocalizedError, Sendable {
    case threadNotFound
    case threadArchived
    case shareNotFound
    case shareInactiveOrExpired
    case invalidSecret
    case unauthorized
    case invalidGuestName
    case emptyMessage
    case messageTooLong
    case tooManyAttachments
    case attachmentTooLarge
    case unsupportedAttachmentType
    case tooManyPendingMessages
    case messageNotFound
    case messageAlreadyProcessed
    case messageDeleteForbidden
    case questionRequestNotFound
    case questionRequestAlreadyResolved
    case questionContainsSecretField
    case questionMissingRequiredAnswer(String)

    var errorDescription: String? {
        switch self {
        case .threadNotFound: return L("Thread not found.", "未找到对应会话。")
        case .threadArchived: return L("Archived threads cannot be shared.", "已归档的会话无法开启共享。")
        case .shareNotFound: return L("Share link not found.", "共享链接不存在。")
        case .shareInactiveOrExpired: return L("This share link has expired or been stopped.", "该共享链接已失效或已停止共享。")
        case .invalidSecret: return L("Invalid share link credentials.", "共享链接凭证无效。")
        case .unauthorized: return L("Please join with your name first.", "请先输入昵称加入共享会话。")
        case .invalidGuestName: return L("Please enter a valid display name (1–40 chars).", "请输入有效的昵称（1–40 字）。")
        case .emptyMessage: return L("Message cannot be empty.", "消息内容不能为空。")
        case .messageTooLong: return L("Message exceeds the 4,000-character limit.", "消息字数超过 4,000 字上限。")
        case .tooManyAttachments: return L("Up to 4 images can be attached per message.", "单条消息最多附带 4 张图片。")
        case .attachmentTooLarge: return L("Attachments exceed the 10 MB total limit.", "附件总大小不能超过 10 MB。")
        case .unsupportedAttachmentType: return L("Only PNG, JPEG, GIF, and WebP images are supported.", "仅支持 PNG、JPEG、GIF 和 WebP 格式图片。")
        case .tooManyPendingMessages: return L("Too many pending messages awaiting approval.", "当前待确认消息过多，请稍后再试。")
        case .messageNotFound: return L("Guest message not found.", "未找到该访客消息。")
        case .messageAlreadyProcessed: return L("This guest message has already been processed.", "该访客消息已处理。")
        case .messageDeleteForbidden: return L("Only your own rejected messages can be deleted.", "仅支持删除自己被拒绝的未发送消息。")
        case .questionRequestNotFound: return L("Question form not found or does not accept answers.", "未找到对应的提问单。")
        case .questionRequestAlreadyResolved: return L("This question form has already been answered.", "该提问单已完成作答。")
        case .questionContainsSecretField: return L("This question requires sensitive input and must be answered by the host owner.", "该提问单包含敏感信息题，仅限分享者在本机填写。")
        case .questionMissingRequiredAnswer(let title): return L("Please answer required question: \(title)", "请先完成必答题：\(title)")
        }
    }
}

actor SessionShareService {
    static let maxMessageLength = 4_000
    static let maxAttachmentsPerMessage = 4
    static let maxTotalAttachmentBytes = 10 * 1024 * 1024
    static let maxPendingMessagesPerShare = 20

    typealias RiskPolicyProvider = @Sendable () async -> SessionShareRuntimePolicy
    typealias RiskEvaluatorHandler = @Sendable (
        SessionShareRiskEvaluator.Context,
        ModelSelection?,
        ModelSelection,
        URL?
    ) async -> SessionShareRiskVerdict

    private struct GuestStreamSubscriber {
        let id: UUID
        let shareID: String
        let visitorID: String
        let guestName: String
        let continuation: AsyncStream<GuestShareSSEFrame>.Continuation
    }

    private let orchestration: OrchestrationEngine
    private let storageDirectory: URL
    private let policyProvider: RiskPolicyProvider
    private let riskEvaluator: RiskEvaluatorHandler

    private var sharesByID: [String: SessionShareRecord] = [:]
    private var shareIDByThreadID: [UUID: String] = [:]
    private var guestMessagesByID: [UUID: SessionShareGuestMessage] = [:]
    /// Last hydrated turn IDs observed per active share so rewind/reset detection only fires when turns are actually removed.
    private var lastSeenTurnIDsByShareID: [String: [UUID]] = [:]

    private var desktopContinuations: [UUID: AsyncStream<SessionShareDesktopEvent>.Continuation] = [:]
    private var guestSubscribers: [UUID: GuestStreamSubscriber] = [:]
    private var pendingSnapshotPushTasks: [UUID: Task<Void, Never>] = [:]
    private var orchestrationWatcherTask: Task<Void, Never>?
    private var expiryCleanupTask: Task<Void, Never>?
    private var riskCheckTasks: [UUID: Task<Void, Never>] = [:]

    init(
        orchestration: OrchestrationEngine,
        storageDirectory: URL? = nil,
        policyProvider: @escaping RiskPolicyProvider = {
            SessionShareRuntimePolicy(defaultRiskModelSelection: nil, customRiskRulesPrompt: "")
        },
        riskEvaluator: RiskEvaluatorHandler? = nil
    ) {
        self.orchestration = orchestration
        if let storageDirectory {
            self.storageDirectory = storageDirectory
        } else if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            self.storageDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("SessionShare", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.storageDirectory = appSupport
                .appendingPathComponent("DiffCode/Connect", isDirectory: true)
        }
        self.policyProvider = policyProvider
        self.riskEvaluator = riskEvaluator ?? { context, preferred, threadModel, cwd in
            await SessionShareRiskEvaluator.evaluate(
                context: context,
                preferredModelSelection: preferred,
                threadModelSelection: threadModel,
                cwd: cwd
            )
        }

        let loaded = Self.loadPersistedState(from: self.storageDirectory)
        var sharesMap: [String: SessionShareRecord] = [:]
        var threadMap: [UUID: String] = [:]
        for share in loaded.shares {
            sharesMap[share.id] = share
            if share.isActive {
                threadMap[share.threadID] = share.id
            }
        }
        var msgMap: [UUID: SessionShareGuestMessage] = [:]
        for var msg in loaded.guestMessages {
            // Any message stuck in `.checking` from an abrupt app quit fails closed to `.pendingApproval`.
            if msg.status == .checking {
                msg.status = .pendingApproval
                msg.riskVerdict = SessionShareRiskVerdict(
                    isRisky: true,
                    reason: L("Risk check was interrupted by app restart; manual confirmation required.", "应用重启导致风控审核中断，已转为人工确认。"),
                    category: "fallback",
                    isFallbackError: true
                )
            }
            msgMap[msg.id] = msg
        }
        self.sharesByID = sharesMap
        self.shareIDByThreadID = threadMap
        self.guestMessagesByID = msgMap
    }

    func startWatchingOrchestration() {
        scheduleNextExpiryCleanup()
        guard orchestrationWatcherTask == nil else { return }
        orchestrationWatcherTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.orchestration.eventStream(for: nil)
            for await event in stream {
                if Task.isCancelled { break }
                await self.handleOrchestrationEvent(event)
            }
        }
    }

    func stopWatchingOrchestration() {
        orchestrationWatcherTask?.cancel()
        orchestrationWatcherTask = nil
        expiryCleanupTask?.cancel()
        expiryCleanupTask = nil
        for (_, task) in pendingSnapshotPushTasks {
            task.cancel()
        }
        pendingSnapshotPushTasks.removeAll()
        for (_, task) in riskCheckTasks {
            task.cancel()
        }
        riskCheckTasks.removeAll()
        for (_, sub) in guestSubscribers {
            sub.continuation.finish()
        }
        guestSubscribers.removeAll()
    }

    /// Deactivates all active shares whose `expiresAt` has passed, persisting and notifying desktop subscribers.
    @discardableResult
    func sweepExpiredShares(now: Date = Date()) async -> Int {
        let expiredIDs = shareIDByThreadID.values.filter { shareID in
            guard let share = sharesByID[shareID] else { return false }
            return !share.isUsable(at: now)
        }
        guard !expiredIDs.isEmpty else {
            scheduleNextExpiryCleanup(now: now)
            return 0
        }
        for shareID in expiredIDs {
            await deactivateShareInternal(shareID: shareID, reason: "expired")
        }
        persistState()
        emitDesktopStateChanged()
        scheduleNextExpiryCleanup(now: now)
        return expiredIDs.count
    }

    private func scheduleNextExpiryCleanup(now: Date = Date()) {
        expiryCleanupTask?.cancel()
        expiryCleanupTask = nil

        let earliestExpiry = shareIDByThreadID.values.compactMap { shareID -> Date? in
            guard let share = sharesByID[shareID], share.isActive else { return nil }
            return share.expiresAt
        }.min()

        guard let earliestExpiry else { return }
        let delaySeconds = max(0, earliestExpiry.timeIntervalSince(now))
        // Clamp sleep interval to avoid UInt64 overflow for far-future dates (e.g. 30 days chunk),
        // and add a 50ms cushion when waiting to avoid early wakeup spin before `earliestExpiry`.
        let clampedSeconds = min(delaySeconds, 30 * 24 * 3600)
        let nanos: UInt64 = delaySeconds > 0
            ? UInt64((clampedSeconds + 0.05) * 1_000_000_000)
            : 0

        expiryCleanupTask = Task { [weak self] in
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard !Task.isCancelled, let self else { return }
            _ = await self.sweepExpiredShares()
        }
    }

    // MARK: - Desktop Subscriptions & Snapshots

    func subscribeDesktopEvents() -> AsyncStream<SessionShareDesktopEvent> {
        let id = UUID()
        let initial = currentWorkspaceSnapshot()
        return AsyncStream { continuation in
            continuation.yield(.stateChanged(initial))
            self.desktopContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeDesktopSubscriber(id: id) }
            }
        }
    }

    private func removeDesktopSubscriber(id: UUID) {
        desktopContinuations.removeValue(forKey: id)
    }

    func currentWorkspaceSnapshot(now: Date = Date()) -> SessionShareWorkspaceSnapshot {
        var sharesByThread: [UUID: SessionShareRecord] = [:]
        var pendingByThread: [UUID: [SessionShareGuestMessage]] = [:]
        var allByThread: [UUID: [SessionShareGuestMessage]] = [:]

        for (threadID, shareID) in shareIDByThreadID {
            if let share = sharesByID[shareID], share.isActive {
                if share.isExpired(at: now) {
                    continue
                }
                sharesByThread[threadID] = share
            }
        }

        for msg in guestMessagesByID.values {
            guard let activeShareID = shareIDByThreadID[msg.threadID],
                  activeShareID == msg.shareID,
                  let share = sharesByID[activeShareID],
                  share.isUsable(at: now) else {
                continue
            }
            allByThread[msg.threadID, default: []].append(msg)
            if msg.status == .pendingApproval || msg.status == .checking {
                pendingByThread[msg.threadID, default: []].append(msg)
            }
        }

        for key in pendingByThread.keys {
            pendingByThread[key]?.sort(by: { $0.createdAt < $1.createdAt })
        }
        for key in allByThread.keys {
            allByThread[key]?.sort(by: { $0.createdAt < $1.createdAt })
        }

        return SessionShareWorkspaceSnapshot(
            sharesByThreadID: sharesByThread,
            pendingMessagesByThreadID: pendingByThread,
            allMessagesByThreadID: allByThread
        )
    }

    func activeShare(for threadID: UUID, now: Date = Date()) -> SessionShareRecord? {
        guard let shareID = shareIDByThreadID[threadID],
              let share = sharesByID[shareID],
              share.isUsable(at: now) else {
            return nil
        }
        return share
    }

    // MARK: - Owner Share Management

    func createOrUpdateShare(
        threadID: UUID,
        expiryPreset: SessionShareExpiryPreset,
        enableRiskCheck: Bool,
        riskCheckModelSelection: ModelSelection?,
        regenerateLink: Bool = false,
        now: Date = Date()
    ) async throws -> SessionShareRecord {
        guard let thread = await orchestration.thread(id: threadID) else {
            throw SessionShareServiceError.threadNotFound
        }
        guard !thread.isArchived else {
            throw SessionShareServiceError.threadArchived
        }

        if !regenerateLink,
           let existingID = shareIDByThreadID[threadID],
           var existing = sharesByID[existingID],
           existing.isUsable(at: now) {
            existing.expiryPreset = expiryPreset
            existing.expiresAt = expiryPreset.computeExpiryDate(from: now)
            existing.enableRiskCheck = enableRiskCheck
            existing.riskCheckModelSelection = riskCheckModelSelection
            sharesByID[existingID] = existing
            persistState()
            emitDesktopStateChanged()
            scheduleNextExpiryCleanup(now: now)
            await broadcastSnapshotToShare(shareID: existingID)
            return existing
        }

        // Deactivate any previous share for this thread.
        if let oldID = shareIDByThreadID[threadID] {
            await deactivateShareInternal(shareID: oldID)
        }

        let shareID = Self.randomBase64URL(byteCount: 9)
        let secret = Self.randomBase64URL(byteCount: 16)
        let record = SessionShareRecord(
            id: shareID,
            threadID: threadID,
            secret: secret,
            createdAt: now,
            expiresAt: expiryPreset.computeExpiryDate(from: now),
            expiryPreset: expiryPreset,
            enableRiskCheck: enableRiskCheck,
            riskCheckModelSelection: riskCheckModelSelection,
            isActive: true,
            visitors: []
        )
        sharesByID[shareID] = record
        shareIDByThreadID[threadID] = shareID
        if let currentThread = await orchestration.thread(id: threadID), currentThread.isBodyHydrated {
            lastSeenTurnIDsByShareID[shareID] = currentThread.turns.map(\.id)
        }
        persistState()
        emitDesktopStateChanged()
        scheduleNextExpiryCleanup(now: now)
        return record
    }

    func stopShare(threadID: UUID) async {
        guard let shareID = shareIDByThreadID[threadID] else { return }
        await deactivateShareInternal(shareID: shareID)
        persistState()
        emitDesktopStateChanged()
        scheduleNextExpiryCleanup()
    }

    private func deactivateShareInternal(shareID: String, reason: String = "stopped") async {
        if var share = sharesByID[shareID] {
            share.isActive = false
            sharesByID[shareID] = share
            if shareIDByThreadID[share.threadID] == shareID {
                shareIDByThreadID.removeValue(forKey: share.threadID)
            }
        }
        lastSeenTurnIDsByShareID.removeValue(forKey: shareID)
        // Cancel pending risk tasks and dismiss pending messages for this share.
        for (msgID, var msg) in guestMessagesByID where msg.shareID == shareID {
            riskCheckTasks[msgID]?.cancel()
            riskCheckTasks.removeValue(forKey: msgID)
            if msg.status == .checking || msg.status == .pendingApproval {
                msg.status = .dismissed
                guestMessagesByID[msgID] = msg
            }
        }
        // Close all connected guest SSE streams for this share.
        let matching = guestSubscribers.filter { $0.value.shareID == shareID }
        for (subID, sub) in matching {
            sub.continuation.yield(GuestShareSSEFrame(event: "ended", data: "{\"reason\":\"\(reason)\"}"))
            sub.continuation.finish()
            guestSubscribers.removeValue(forKey: subID)
        }
    }

    // MARK: - Owner Message Approval / Dismissal

    @discardableResult
    func approveGuestMessage(messageID: UUID) async throws -> SessionShareGuestMessage {
        guard var msg = guestMessagesByID[messageID] else {
            throw SessionShareServiceError.messageNotFound
        }
        guard msg.status == .pendingApproval || msg.status == .checking else {
            throw SessionShareServiceError.messageAlreadyProcessed
        }
        riskCheckTasks[messageID]?.cancel()
        riskCheckTasks.removeValue(forKey: messageID)

        let dispatchedTurnID = try await dispatchApprovedGuestMessage(msg)
        msg.status = .approved
        msg.autoApproved = false
        msg.dispatchedTurnID = dispatchedTurnID
        guestMessagesByID[messageID] = msg
        persistState()
        emitDesktopStateChanged()
        await broadcastSnapshotToShare(shareID: msg.shareID)
        return msg
    }

    @discardableResult
    func dismissGuestMessage(messageID: UUID) async throws -> SessionShareGuestMessage {
        guard var msg = guestMessagesByID[messageID] else {
            throw SessionShareServiceError.messageNotFound
        }
        guard msg.status == .pendingApproval || msg.status == .checking else {
            throw SessionShareServiceError.messageAlreadyProcessed
        }
        riskCheckTasks[messageID]?.cancel()
        riskCheckTasks.removeValue(forKey: messageID)

        msg.status = .dismissed
        guestMessagesByID[messageID] = msg
        cleanupAttachments(for: msg)
        persistState()
        emitDesktopStateChanged()
        await broadcastSnapshotToShare(shareID: msg.shareID)
        return msg
    }

    private func dispatchApprovedGuestMessage(_ msg: SessionShareGuestMessage) async throws -> UUID? {
        if let qr = msg.questionResponse {
            guard let thread = await orchestration.thread(id: msg.threadID),
                  let found = Self.findQuestionRequest(requestID: qr.requestID, in: thread) else {
                throw SessionShareServiceError.questionRequestNotFound
            }
            guard found.resolution == nil else {
                throw SessionShareServiceError.questionRequestAlreadyResolved
            }
            let resolution = RuntimeRequestResolution(
                decision: .submitAnswers,
                answers: qr.answers,
                resolvedByClientID: "guest-share:\(msg.guestName)",
                resolvedAt: Date()
            )
            _ = try await orchestration.execute(.resolveRuntimeRequest(
                threadID: msg.threadID,
                requestID: qr.requestID,
                resolution: resolution
            ))
            dismissOtherPendingQuestionResponses(
                shareID: msg.shareID,
                requestID: qr.requestID,
                excludingMessageID: msg.id
            )
            return found.turnID
        }

        let turnID = UUID()
        _ = try await orchestration.dispatchMessage(
            threadID: msg.threadID,
            text: msg.text,
            attachments: msg.attachments,
            mode: .queueAfterActive,
            turnID: turnID,
            clientMessageID: "guest-share-\(msg.id.uuidString.lowercased())",
            composerContext: nil,
            modelSelection: nil,
            guestSenderName: msg.guestName
        )
        return turnID
    }

    private func dismissOtherPendingQuestionResponses(
        shareID: String,
        requestID: String,
        excludingMessageID: UUID?
    ) {
        for (id, var candidate) in guestMessagesByID where candidate.shareID == shareID {
            if let excludingMessageID, id == excludingMessageID { continue }
            guard candidate.questionResponse?.requestID == requestID,
                  candidate.status == .checking || candidate.status == .pendingApproval else {
                continue
            }
            riskCheckTasks[id]?.cancel()
            riskCheckTasks.removeValue(forKey: id)
            candidate.status = .dismissed
            guestMessagesByID[id] = candidate
        }
    }

    private struct LocatedQuestionRequest {
        let turnID: UUID
        let title: String
        let questions: [UserInputQuestion]
        let resolution: RuntimeRequestResolution?
    }

    private static func findQuestionRequest(
        requestID: String,
        in thread: AgentThreadRecord
    ) -> LocatedQuestionRequest? {
        for turn in thread.turns.reversed() {
            for item in turn.items {
                if case let .runtimeRequest(id, title, _, questions, resolution) = item.kind,
                   id == requestID,
                   !questions.isEmpty {
                    return LocatedQuestionRequest(
                        turnID: turn.id,
                        title: title,
                        questions: questions,
                        resolution: resolution
                    )
                }
            }
        }
        return nil
    }

    // MARK: - Guest HTTP Handlers

    func handleSessionCheck(queryItems: [String: String], headers: [String: String]) async -> ConnectHTTPResponsePayload {
        guard let shareID = queryItems["s"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !shareID.isEmpty else {
            return jsonResponse(status: 400, payload: ["error": "missing_share_id"])
        }
        guard let share = sharesByID[shareID] else {
            let resp = GuestShareSessionResponse(
                authenticated: false,
                shareId: shareID,
                threadTitle: nil,
                guestName: nil,
                visitorId: nil,
                expiresAt: nil,
                isPermanent: false,
                riskCheckEnabled: false,
                error: SessionShareServiceError.shareNotFound.localizedDescription
            )
            return encodableJSONResponse(status: 404, payload: resp)
        }
        guard share.isUsable() else {
            if share.isActive {
                await deactivateShareInternal(shareID: shareID, reason: "expired")
                persistState()
                emitDesktopStateChanged()
                scheduleNextExpiryCleanup()
            }
            let resp = GuestShareSessionResponse(
                authenticated: false,
                shareId: shareID,
                threadTitle: nil,
                guestName: nil,
                visitorId: nil,
                expiresAt: share.expiresAt.map { ConnectAuthService.isoString($0) },
                isPermanent: share.expiresAt == nil,
                riskCheckEnabled: share.enableRiskCheck,
                error: SessionShareServiceError.shareInactiveOrExpired.localizedDescription
            )
            return encodableJSONResponse(status: 410, payload: resp)
        }
        guard let thread = await orchestration.thread(id: share.threadID), !thread.isArchived else {
            await deactivateShareInternal(shareID: shareID)
            persistState()
            emitDesktopStateChanged()
            let resp = GuestShareSessionResponse(
                authenticated: false,
                shareId: shareID,
                threadTitle: nil,
                guestName: nil,
                visitorId: nil,
                expiresAt: nil,
                isPermanent: false,
                riskCheckEnabled: false,
                error: SessionShareServiceError.shareInactiveOrExpired.localizedDescription
            )
            return encodableJSONResponse(status: 410, payload: resp)
        }

        if let visitor = authenticateVisitor(share: share, headers: headers) {
            touchVisitor(shareID: shareID, visitorID: visitor.visitorID, guestName: visitor.guestName)
            let resp = GuestShareSessionResponse(
                authenticated: true,
                shareId: shareID,
                threadTitle: thread.title,
                guestName: visitor.guestName,
                visitorId: visitor.visitorID,
                expiresAt: share.expiresAt.map { ConnectAuthService.isoString($0) },
                isPermanent: share.expiresAt == nil,
                riskCheckEnabled: share.enableRiskCheck,
                error: nil
            )
            return encodableJSONResponse(status: 200, payload: resp)
        }

        let resp = GuestShareSessionResponse(
            authenticated: false,
            shareId: shareID,
            threadTitle: thread.title,
            guestName: nil,
            visitorId: nil,
            expiresAt: share.expiresAt.map { ConnectAuthService.isoString($0) },
            isPermanent: share.expiresAt == nil,
            riskCheckEnabled: share.enableRiskCheck,
            error: nil
        )
        return encodableJSONResponse(status: 200, payload: resp)
    }

    func handleJoin(body: Data) async -> ConnectHTTPResponsePayload {
        guard let req = try? JSONDecoder().decode(GuestShareJoinRequest.self, from: body) else {
            return jsonResponse(status: 400, payload: ["error": "Invalid JSON body"])
        }
        let shareID = req.shareId.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = req.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let guestName = req.guestName.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !guestName.isEmpty, guestName.count <= 40 else {
            return jsonResponse(status: 400, payload: ["error": SessionShareServiceError.invalidGuestName.localizedDescription])
        }
        guard var share = sharesByID[shareID] else {
            return jsonResponse(status: 404, payload: ["error": SessionShareServiceError.shareNotFound.localizedDescription])
        }
        guard share.isUsable() else {
            if share.isActive {
                await deactivateShareInternal(shareID: shareID, reason: "expired")
                persistState()
                emitDesktopStateChanged()
                scheduleNextExpiryCleanup()
            }
            return jsonResponse(status: 410, payload: ["error": SessionShareServiceError.shareInactiveOrExpired.localizedDescription])
        }
        guard Self.constantTimeEqual(share.secret, secret) else {
            return jsonResponse(status: 403, payload: ["error": SessionShareServiceError.invalidSecret.localizedDescription])
        }
        guard let thread = await orchestration.thread(id: share.threadID), !thread.isArchived else {
            await deactivateShareInternal(shareID: shareID)
            persistState()
            emitDesktopStateChanged()
            return jsonResponse(status: 410, payload: ["error": SessionShareServiceError.shareInactiveOrExpired.localizedDescription])
        }

        let visitorID = Self.randomBase64URL(byteCount: 12)
        let now = Date()
        share.visitors.append(SessionShareVisitor(id: visitorID, name: guestName, joinedAt: now, lastSeenAt: now))
        // Keep visitor list bounded to latest 100 entries.
        if share.visitors.count > 100 {
            share.visitors.removeFirst(share.visitors.count - 100)
        }
        sharesByID[shareID] = share
        persistState()
        emitDesktopStateChanged()

        let token = Self.signVisitorToken(shareID: shareID, secret: share.secret, visitorID: visitorID, guestName: guestName)
        let cookieName = Self.cookieName(for: shareID)
        var cookieParts = [
            "\(cookieName)=\(token)",
            "Path=/api/share",
            "HttpOnly",
            "SameSite=Lax",
        ]
        if let expiresAt = share.expiresAt {
            let maxAge = max(60, Int(expiresAt.timeIntervalSince(now)))
            cookieParts.append("Max-Age=\(maxAge)")
        } else {
            // Permanent share cookie lasts 1 year on the browser.
            cookieParts.append("Max-Age=\(365 * 24 * 3600)")
        }

        let resp = GuestShareSessionResponse(
            authenticated: true,
            shareId: shareID,
            threadTitle: thread.title,
            guestName: guestName,
            visitorId: visitorID,
            expiresAt: share.expiresAt.map { ConnectAuthService.isoString($0) },
            isPermanent: share.expiresAt == nil,
            riskCheckEnabled: share.enableRiskCheck,
            error: nil
        )
        let encoded = (try? JSONEncoder().encode(resp)) ?? Data()
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store",
                "Set-Cookie": cookieParts.joined(separator: "; "),
            ],
            body: encoded
        )
    }

    func handleSnapshot(queryItems: [String: String], headers: [String: String]) async -> ConnectHTTPResponsePayload {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return jsonResponse(status: 401, payload: ["error": SessionShareServiceError.unauthorized.localizedDescription])
        }
        let snapshot = buildSnapshotDTO(
            thread: auth.thread,
            share: auth.share,
            visitorID: auth.visitorID,
            guestName: auth.guestName
        )
        return encodableJSONResponse(status: 200, payload: snapshot)
    }

    func handleHistory(queryItems: [String: String], headers: [String: String]) async -> ConnectHTTPResponsePayload {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return jsonResponse(status: 401, payload: ["error": SessionShareServiceError.unauthorized.localizedDescription])
        }
        let beforeIndex = Int(queryItems["beforeIndex"] ?? "") ?? auth.thread.turns.count
        let limit = Int(queryItems["limit"] ?? "") ?? SessionShareSanitizer.defaultHistoryPageLimit
        let page = SessionShareSanitizer.makeHistoryPage(
            thread: auth.thread,
            shareID: auth.share.id,
            beforeIndex: beforeIndex,
            limit: limit
        )
        return encodableJSONResponse(status: 200, payload: page)
    }

    func handleSubmitMessage(
        queryItems: [String: String],
        headers: [String: String],
        body: Data
    ) async -> ConnectHTTPResponsePayload {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return jsonResponse(status: 401, payload: ["error": SessionShareServiceError.unauthorized.localizedDescription])
        }
        guard let req = try? JSONDecoder().decode(GuestShareSubmitMessageRequest.self, from: body) else {
            return jsonResponse(status: 400, payload: ["error": "Invalid JSON body"])
        }

        do {
            let created = try await submitGuestMessage(
                share: auth.share,
                thread: auth.thread,
                visitorID: auth.visitorID,
                guestName: auth.guestName,
                text: req.text,
                attachmentInputs: req.attachments ?? []
            )
            let dto = GuestShareGuestMessageDTO(
                id: created.id.uuidString,
                kind: created.questionResponse != nil ? "questionResponse" : "message",
                requestId: created.questionResponse?.requestID,
                requestTitle: created.questionResponse?.requestTitle,
                visitorId: created.visitorID,
                guestName: created.guestName,
                text: created.text,
                attachments: created.attachments.map { att in
                    let mime = att.mimeType ?? "image/png"
                    return GuestShareAttachmentDTO(
                        id: att.id.uuidString,
                        name: att.name,
                        mimeType: mime,
                        byteSize: att.byteSize,
                        isImage: true,
                        url: "/api/share/attachment?s=\(created.shareID)&id=\(att.id.uuidString)"
                    )
                },
                createdAt: ConnectAuthService.isoString(created.createdAt),
                status: created.status.rawValue,
                autoApproved: created.autoApproved,
                riskReason: created.riskVerdict?.isRisky == true ? created.riskVerdict?.reason : nil,
                isMine: true
            )
            return encodableJSONResponse(status: 200, payload: dto)
        } catch let err as SessionShareServiceError {
            return jsonResponse(status: 400, payload: ["error": err.localizedDescription])
        } catch {
            return jsonResponse(status: 500, payload: ["error": error.localizedDescription])
        }
    }

    func handleSubmitQuestionAnswer(
        queryItems: [String: String],
        headers: [String: String],
        body: Data
    ) async -> ConnectHTTPResponsePayload {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return jsonResponse(status: 401, payload: ["error": SessionShareServiceError.unauthorized.localizedDescription])
        }
        guard let req = try? JSONDecoder().decode(GuestShareSubmitQuestionAnswerRequest.self, from: body) else {
            return jsonResponse(status: 400, payload: ["error": "Invalid JSON body"])
        }

        do {
            let created = try await submitGuestQuestionAnswer(
                share: auth.share,
                thread: auth.thread,
                visitorID: auth.visitorID,
                guestName: auth.guestName,
                requestID: req.requestId,
                rawAnswers: req.answers
            )
            let dto = GuestShareGuestMessageDTO(
                id: created.id.uuidString,
                kind: "questionResponse",
                requestId: created.questionResponse?.requestID,
                requestTitle: created.questionResponse?.requestTitle,
                visitorId: created.visitorID,
                guestName: created.guestName,
                text: created.text,
                attachments: [],
                createdAt: ConnectAuthService.isoString(created.createdAt),
                status: created.status.rawValue,
                autoApproved: created.autoApproved,
                riskReason: created.riskVerdict?.isRisky == true ? created.riskVerdict?.reason : nil,
                isMine: true
            )
            return encodableJSONResponse(status: 200, payload: dto)
        } catch let err as SessionShareServiceError {
            return jsonResponse(status: 400, payload: ["error": err.localizedDescription])
        } catch {
            return jsonResponse(status: 500, payload: ["error": error.localizedDescription])
        }
    }

    func handleDeleteMessage(
        queryItems: [String: String],
        headers: [String: String],
        body: Data
    ) async -> ConnectHTTPResponsePayload {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return jsonResponse(status: 401, payload: ["error": SessionShareServiceError.unauthorized.localizedDescription])
        }
        guard let req = try? JSONDecoder().decode(GuestShareDeleteMessageRequest.self, from: body),
              let messageID = UUID(uuidString: req.messageId.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return jsonResponse(status: 400, payload: ["error": "Invalid message ID"])
        }

        do {
            try await deleteDismissedGuestMessage(
                shareID: auth.share.id,
                visitorID: auth.visitorID,
                messageID: messageID
            )
            return jsonResponse(status: 200, payload: ["ok": "true"])
        } catch let err as SessionShareServiceError {
            let status: Int
            switch err {
            case .messageNotFound: status = 404
            case .messageDeleteForbidden: status = 403
            default: status = 400
            }
            return jsonResponse(status: status, payload: ["error": err.localizedDescription])
        } catch {
            return jsonResponse(status: 500, payload: ["error": error.localizedDescription])
        }
    }

    func deleteDismissedGuestMessage(
        shareID: String,
        visitorID: String,
        messageID: UUID
    ) async throws {
        guard let msg = guestMessagesByID[messageID], msg.shareID == shareID else {
            throw SessionShareServiceError.messageNotFound
        }
        guard msg.visitorID == visitorID, msg.status == .dismissed else {
            throw SessionShareServiceError.messageDeleteForbidden
        }
        riskCheckTasks[messageID]?.cancel()
        riskCheckTasks.removeValue(forKey: messageID)
        guestMessagesByID.removeValue(forKey: messageID)
        cleanupAttachments(for: msg)
        persistState()
        emitDesktopStateChanged()
        await broadcastSnapshotToShare(shareID: shareID)
    }

    func handleAttachment(queryItems: [String: String], headers: [String: String]) async -> ConnectHTTPResponsePayload {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return jsonResponse(status: 401, payload: ["error": SessionShareServiceError.unauthorized.localizedDescription])
        }
        guard let idRaw = queryItems["id"], let attID = UUID(uuidString: idRaw) else {
            return jsonResponse(status: 400, payload: ["error": "Invalid attachment ID"])
        }

        // Whitelist lookup: only attachments belonging to this thread's turns or this share's guest messages.
        var matched: ChatAttachment?
        for turn in auth.thread.turns {
            if let found = turn.attachments.first(where: { $0.id == attID }) {
                matched = found
                break
            }
            for item in turn.items {
                if case let .userSteerMessage(_, _, atts, _) = item.kind,
                   let found = atts.first(where: { $0.id == attID }) {
                    matched = found
                    break
                }
            }
            if matched != nil { break }
        }
        if matched == nil {
            for msg in guestMessagesByID.values where msg.shareID == auth.share.id {
                if let found = msg.attachments.first(where: { $0.id == attID }) {
                    matched = found
                    break
                }
            }
        }

        guard let attachment = matched,
              let path = attachment.path,
              !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return jsonResponse(status: 404, payload: ["error": "Attachment not found"])
        }

        let mime = attachment.mimeType ?? Self.detectImageMIME(data) ?? "application/octet-stream"
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: [
                "Content-Type": mime,
                "Cache-Control": "private, max-age=300",
                "X-Content-Type-Options": "nosniff",
            ],
            body: data
        )
    }

    func openGuestSSEStream(
        queryItems: [String: String],
        headers: [String: String]
    ) async -> AsyncStream<GuestShareSSEFrame>? {
        guard let auth = await resolveAuthenticatedRequest(queryItems: queryItems, headers: headers) else {
            return nil
        }

        let subscriberID = UUID()
        let initialSnapshot = buildSnapshotDTO(
            thread: auth.thread,
            share: auth.share,
            visitorID: auth.visitorID,
            guestName: auth.guestName
        )
        let initialJSON = Self.encodeJSONString(initialSnapshot)

        return AsyncStream { continuation in
            if let initialJSON {
                continuation.yield(GuestShareSSEFrame(event: "snapshot", data: initialJSON))
            }
            self.guestSubscribers[subscriberID] = GuestStreamSubscriber(
                id: subscriberID,
                shareID: auth.share.id,
                visitorID: auth.visitorID,
                guestName: auth.guestName,
                continuation: continuation
            )
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeGuestSubscriber(id: subscriberID) }
            }
        }
    }

    private func removeGuestSubscriber(id: UUID) {
        guestSubscribers.removeValue(forKey: id)
    }

    // MARK: - Core Guest Message Submission & Risk Check Pipeline

    func submitGuestMessage(
        share: SessionShareRecord,
        thread: AgentThreadRecord,
        visitorID: String,
        guestName: String,
        text: String,
        attachmentInputs: [GuestShareAttachmentInput]
    ) async throws -> SessionShareGuestMessage {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || !attachmentInputs.isEmpty else {
            throw SessionShareServiceError.emptyMessage
        }
        guard trimmedText.count <= Self.maxMessageLength else {
            throw SessionShareServiceError.messageTooLong
        }
        guard attachmentInputs.count <= Self.maxAttachmentsPerMessage else {
            throw SessionShareServiceError.tooManyAttachments
        }

        let existingPendingCount = guestMessagesByID.values.filter {
            $0.shareID == share.id && ($0.status == .checking || $0.status == .pendingApproval)
        }.count
        guard existingPendingCount < Self.maxPendingMessagesPerShare else {
            throw SessionShareServiceError.tooManyPendingMessages
        }

        let messageID = UUID()
        let savedAttachments = try saveGuestAttachments(
            inputs: attachmentInputs,
            shareID: share.id,
            messageID: messageID
        )

        if thread.isBodyHydrated {
            recordSeenTurnIDs(thread.turns.map(\.id), forShareID: share.id)
        }

        let initialStatus: SessionShareGuestMessageStatus = share.enableRiskCheck ? .checking : .pendingApproval
        let manualVerdict: SessionShareRiskVerdict? = share.enableRiskCheck ? nil : SessionShareRiskVerdict(
            isRisky: false,
            reason: L("Manual approval mode enabled for this share.", "当前共享未开启模型自动风控，需人工确认发送。"),
            category: "manual",
            isFallbackError: false
        )

        let guestMsg = SessionShareGuestMessage(
            id: messageID,
            shareID: share.id,
            threadID: share.threadID,
            visitorID: visitorID,
            guestName: guestName,
            text: trimmedText,
            attachments: savedAttachments,
            createdAt: Date(),
            status: initialStatus,
            riskVerdict: manualVerdict,
            dispatchedTurnID: nil,
            autoApproved: false
        )

        guestMessagesByID[messageID] = guestMsg
        persistState()
        emitDesktopStateChanged()
        await broadcastSnapshotToShare(shareID: share.id)

        if share.enableRiskCheck {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runRiskEvaluationPipeline(
                    messageID: messageID,
                    share: share,
                    thread: thread
                )
            }
            riskCheckTasks[messageID] = task
        } else {
            emitDesktopEvent(.approvalRequired(threadID: share.threadID, message: guestMsg, threadTitle: thread.title))
        }

        return guestMsg
    }

    func submitGuestQuestionAnswer(
        share: SessionShareRecord,
        thread: AgentThreadRecord,
        visitorID: String,
        guestName: String,
        requestID: String,
        rawAnswers: [String: [String]]
    ) async throws -> SessionShareGuestMessage {
        let trimmedReqID = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReqID.isEmpty,
              let located = Self.findQuestionRequest(requestID: trimmedReqID, in: thread) else {
            throw SessionShareServiceError.questionRequestNotFound
        }
        guard located.resolution == nil else {
            throw SessionShareServiceError.questionRequestAlreadyResolved
        }

        let existingPendingCount = guestMessagesByID.values.filter {
            $0.shareID == share.id && ($0.status == .checking || $0.status == .pendingApproval)
        }.count
        guard existingPendingCount < Self.maxPendingMessagesPerShare else {
            throw SessionShareServiceError.tooManyPendingMessages
        }

        let companionIDs = Set(located.questions.compactMap(\.companionOtherFieldID))
        var sanitizedAnswers: [String: [String]] = [:]
        var summaryLines: [String] = []
        var totalChars = 0

        for (idx, q) in located.questions.enumerated() where !companionIDs.contains(q.id) {
            if q.isSecret {
                if q.isRequired {
                    throw SessionShareServiceError.questionContainsSecretField
                }
                continue
            }
            let values = (rawAnswers[q.id] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if values.isEmpty {
                if q.isRequired {
                    throw SessionShareServiceError.questionMissingRequiredAnswer(q.header ?? q.question)
                }
                continue
            }
            for v in values {
                totalChars += v.count
            }
            guard totalChars <= Self.maxMessageLength else {
                throw SessionShareServiceError.messageTooLong
            }

            let normalizedValues = q.isMultiSelect ? values : Array(values.prefix(1))
            sanitizedAnswers[q.id] = normalizedValues

            // If this question has a companion "other" field, mirror custom free-text answers into it as well.
            if let compID = q.companionOtherFieldID {
                let optionTokens = Set(q.options.flatMap { [$0.id, $0.label] })
                let customValues = normalizedValues.filter { !optionTokens.contains($0) }
                if !customValues.isEmpty {
                    sanitizedAnswers[compID] = customValues
                }
            }

            let readable = normalizedValues.map { raw in
                q.options.first(where: { $0.id == raw })?.label ?? raw
            }.joined(separator: "、")
            summaryLines.append("\(idx + 1). \(q.question) → \(readable)")
        }

        guard !sanitizedAnswers.isEmpty else {
            throw SessionShareServiceError.emptyMessage
        }

        let headerLine = L(
            "[Question Form: \(located.title)]",
            "【提问单回答：\(located.title)】"
        )
        let summaryText = ([headerLine] + summaryLines).joined(separator: "\n")

        let messageID = UUID()
        if thread.isBodyHydrated {
            recordSeenTurnIDs(thread.turns.map(\.id), forShareID: share.id)
        }

        let initialStatus: SessionShareGuestMessageStatus = share.enableRiskCheck ? .checking : .pendingApproval
        let manualVerdict: SessionShareRiskVerdict? = share.enableRiskCheck ? nil : SessionShareRiskVerdict(
            isRisky: false,
            reason: L("Manual approval mode enabled for this share.", "当前共享未开启模型自动风控，需人工确认提交。"),
            category: "manual",
            isFallbackError: false
        )

        let guestMsg = SessionShareGuestMessage(
            id: messageID,
            shareID: share.id,
            threadID: share.threadID,
            visitorID: visitorID,
            guestName: guestName,
            text: summaryText,
            attachments: [],
            createdAt: Date(),
            status: initialStatus,
            riskVerdict: manualVerdict,
            dispatchedTurnID: nil,
            autoApproved: false,
            questionResponse: SessionShareGuestQuestionResponse(
                requestID: trimmedReqID,
                requestTitle: located.title,
                answers: sanitizedAnswers,
                formattedSummary: summaryText
            )
        )

        guestMessagesByID[messageID] = guestMsg
        persistState()
        emitDesktopStateChanged()
        await broadcastSnapshotToShare(shareID: share.id)

        if share.enableRiskCheck {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runRiskEvaluationPipeline(
                    messageID: messageID,
                    share: share,
                    thread: thread
                )
            }
            riskCheckTasks[messageID] = task
        } else {
            emitDesktopEvent(.approvalRequired(threadID: share.threadID, message: guestMsg, threadTitle: thread.title))
        }

        return guestMsg
    }

    private func runRiskEvaluationPipeline(
        messageID: UUID,
        share: SessionShareRecord,
        thread: AgentThreadRecord
    ) async {
        defer { riskCheckTasks.removeValue(forKey: messageID) }
        guard let currentMsg = guestMessagesByID[messageID], currentMsg.status == .checking else {
            return
        }

        let policy = await policyProvider()
        let freshThread = await orchestration.thread(id: thread.id) ?? thread
        let context = SessionShareRiskEvaluator.Context(
            threadTitle: freshThread.title,
            recentConversationSummary: SessionShareRiskEvaluator.summarizeRecentTurns(from: freshThread),
            guestName: currentMsg.guestName,
            messageText: currentMsg.text,
            attachmentNames: currentMsg.attachments.map(\.name),
            customRulesPrompt: policy.customRiskRulesPrompt
        )
        let preferredModel = share.riskCheckModelSelection ?? policy.defaultRiskModelSelection
        let cwd: URL? = freshThread.worktreePath.map { URL(fileURLWithPath: $0) }
            ?? freshThread.repoRootPath.map { URL(fileURLWithPath: $0) }

        let verdict = await riskEvaluator(context, preferredModel, freshThread.modelSelection, cwd)

        guard !Task.isCancelled,
              var latestMsg = guestMessagesByID[messageID],
              latestMsg.status == .checking,
              let latestShare = sharesByID[share.id],
              latestShare.isUsable() else {
            return
        }

        latestMsg.riskVerdict = verdict

        if !verdict.isRisky && !verdict.isFallbackError {
            // Safe -> auto-dispatch immediately without requiring owner confirmation!
            do {
                let turnID = try await dispatchApprovedGuestMessage(latestMsg)
                latestMsg.status = .approved
                latestMsg.autoApproved = true
                latestMsg.dispatchedTurnID = turnID
                guestMessagesByID[messageID] = latestMsg
                persistState()
                emitDesktopStateChanged()
                await broadcastSnapshotToShare(shareID: share.id)
                return
            } catch SessionShareServiceError.questionRequestAlreadyResolved,
                    SessionShareServiceError.questionRequestNotFound {
                // Already answered by host owner or another guest while model was checking.
                latestMsg.status = .dismissed
                guestMessagesByID[messageID] = latestMsg
                persistState()
                emitDesktopStateChanged()
                await broadcastSnapshotToShare(shareID: share.id)
                return
            } catch {
                // If dispatching failed unexpectedly, fall back to manual approval with reason.
                latestMsg.riskVerdict = SessionShareRiskVerdict(
                    isRisky: true,
                    reason: L(
                        "Auto-send failed (\(error.localizedDescription)); manual confirmation required.",
                        "自动发送失败（\(error.localizedDescription)），已转为人工确认。"
                    ),
                    category: "fallback",
                    isFallbackError: true,
                    modelDisplayName: verdict.modelDisplayName
                )
            }
        }

        // Risky or fallback -> hold for owner approval and alert desktop!
        latestMsg.status = .pendingApproval
        guestMessagesByID[messageID] = latestMsg
        persistState()
        emitDesktopStateChanged()
        await broadcastSnapshotToShare(shareID: share.id)
        emitDesktopEvent(.approvalRequired(threadID: share.threadID, message: latestMsg, threadTitle: freshThread.title))
    }

    // MARK: - Orchestration Live Sync

    private func handleOrchestrationEvent(_ event: OrchestrationEvent) async {
        let affectedThreadID: UUID?
        var shouldCloseShare = false

        switch event {
        case .threadUpdated(let record):
            affectedThreadID = record.id
            if record.isArchived {
                shouldCloseShare = true
            } else if let activeShareID = shareIDByThreadID[record.id],
                      reconcileGuestMessagesAfterThreadUpdate(record: record, shareID: activeShareID) {
                persistState()
                emitDesktopStateChanged()
            }
        case .threadDeleted(let threadID):
            affectedThreadID = threadID
            shouldCloseShare = true
        case .runtimeRequestResolved(let threadID, let requestID, _):
            affectedThreadID = threadID
            if let activeShareID = shareIDByThreadID[threadID] {
                dismissOtherPendingQuestionResponses(
                    shareID: activeShareID,
                    requestID: requestID,
                    excludingMessageID: nil
                )
                persistState()
                emitDesktopStateChanged()
            }
        case .turnStarted(let threadID, let turn),
             .turnFinished(let threadID, let turn):
            affectedThreadID = threadID
            if let activeShareID = shareIDByThreadID[threadID] {
                recordSeenTurnIDs([turn.id], forShareID: activeShareID)
            }
        case .turnDelta(let threadID, _, _),
             .runtimeRequestOpened(let threadID, _, _, _, _, _),
             .checkpointRestored(let threadID, _, _):
            affectedThreadID = threadID
        case .threadCreated, .threadSnapshot:
            affectedThreadID = nil
        }

        guard let threadID = affectedThreadID,
              let shareID = shareIDByThreadID[threadID] else {
            return
        }

        if shouldCloseShare {
            await deactivateShareInternal(shareID: shareID)
            persistState()
            emitDesktopStateChanged()
            scheduleNextExpiryCleanup()
            return
        }

        // Check expiration lazily.
        if let share = sharesByID[shareID], !share.isUsable() {
            await deactivateShareInternal(shareID: shareID, reason: "expired")
            persistState()
            emitDesktopStateChanged()
            scheduleNextExpiryCleanup()
            return
        }

        guard guestSubscribers.values.contains(where: { $0.shareID == shareID }) else {
            return
        }

        // Coalesce high-frequency streaming deltas (~120ms).
        if pendingSnapshotPushTasks[threadID] != nil {
            return
        }
        pendingSnapshotPushTasks[threadID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self else { return }
            await self.flushScheduledSnapshotPush(threadID: threadID, shareID: shareID)
        }
    }

    private func recordSeenTurnIDs(_ turnIDs: [UUID], forShareID shareID: String) {
        guard !turnIDs.isEmpty else { return }
        var seen = lastSeenTurnIDsByShareID[shareID] ?? []
        var seenSet = Set(seen)
        for id in turnIDs where seenSet.insert(id).inserted {
            seen.append(id)
        }
        lastSeenTurnIDsByShareID[shareID] = seen
    }

    /// Prunes stale guest messages whose dispatched turns or runtime questions were removed by a rewind or daily reset.
    private func reconcileGuestMessagesAfterThreadUpdate(
        record: AgentThreadRecord,
        shareID: String
    ) -> Bool {
        guard record.isBodyHydrated else { return false }
        let currentTurnIDs = record.turns.map(\.id)
        let validTurnIDs = Set(currentTurnIDs)
        let previousTurnIDs = lastSeenTurnIDsByShareID[shareID]
        lastSeenTurnIDsByShareID[shareID] = currentTurnIDs

        var activeRequestIDs = Set<String>()
        for turn in record.turns {
            for item in turn.items {
                if case let .runtimeRequest(reqID, _, _, _, _) = item.kind {
                    activeRequestIDs.insert(reqID)
                }
            }
        }

        // Detect an actual rewind/reset: either a previously seen turn ID disappeared, or (after app restart
        // before seeing a baseline) an approved guest message references a dispatched turn that no longer exists.
        let didRemoveTurns: Bool = {
            if let previousTurnIDs {
                return previousTurnIDs.contains(where: { !validTurnIDs.contains($0) })
            }
            return guestMessagesByID.values.contains { msg in
                msg.shareID == shareID
                    && msg.status == .approved
                    && msg.dispatchedTurnID.map { !validTurnIDs.contains($0) } == true
            }
        }()

        var removedAny = false
        for (msgID, msg) in guestMessagesByID where msg.shareID == shareID {
            let staleApprovedTurn = msg.status == .approved
                && msg.dispatchedTurnID.map { !validTurnIDs.contains($0) } == true
            let staleQuestionResponse = msg.questionResponse.map { !activeRequestIDs.contains($0.requestID) } == true
            let stalePreResetPlainMessage: Bool = {
                guard didRemoveTurns, !msg.isQuestionResponse else { return false }
                switch msg.status {
                case .checking, .pendingApproval, .dismissed:
                    return true
                case .approved:
                    return false
                }
            }()
            if staleApprovedTurn || staleQuestionResponse || stalePreResetPlainMessage {
                riskCheckTasks[msgID]?.cancel()
                riskCheckTasks.removeValue(forKey: msgID)
                guestMessagesByID.removeValue(forKey: msgID)
                cleanupAttachments(for: msg)
                removedAny = true
            }
        }
        return removedAny
    }

    private func flushScheduledSnapshotPush(threadID: UUID, shareID: String) async {
        pendingSnapshotPushTasks.removeValue(forKey: threadID)
        await broadcastSnapshotToShare(shareID: shareID)
    }

    private func broadcastSnapshotToShare(shareID: String) async {
        let subs = guestSubscribers.values.filter { $0.shareID == shareID }
        guard !subs.isEmpty else { return }

        guard let share = sharesByID[shareID], share.isUsable(),
              let thread = await orchestration.thread(id: share.threadID),
              !thread.isArchived else {
            for sub in subs {
                sub.continuation.yield(GuestShareSSEFrame(event: "ended", data: "{\"reason\":\"expired\"}"))
                sub.continuation.finish()
                guestSubscribers.removeValue(forKey: sub.id)
            }
            return
        }

        let now = Date()
        for sub in subs {
            let dto = buildSnapshotDTO(
                thread: thread,
                share: share,
                visitorID: sub.visitorID,
                guestName: sub.guestName,
                now: now
            )
            if let json = Self.encodeJSONString(dto) {
                sub.continuation.yield(GuestShareSSEFrame(event: "snapshot", data: json))
            }
        }
    }

    private func buildSnapshotDTO(
        thread: AgentThreadRecord,
        share: SessionShareRecord,
        visitorID: String,
        guestName: String,
        now: Date = Date()
    ) -> GuestShareSnapshotDTO {
        let msgs = guestMessagesByID.values.filter { $0.shareID == share.id }
        return SessionShareSanitizer.makeSnapshot(
            thread: thread,
            share: share,
            guestMessages: Array(msgs),
            visitorID: visitorID,
            guestName: guestName,
            now: now
        )
    }

    // MARK: - Auth & Cookie Helpers

    private struct AuthenticatedGuestContext {
        let share: SessionShareRecord
        let thread: AgentThreadRecord
        let visitorID: String
        let guestName: String
    }

    private func resolveAuthenticatedRequest(
        queryItems: [String: String],
        headers: [String: String]
    ) async -> AuthenticatedGuestContext? {
        guard let shareID = queryItems["s"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !shareID.isEmpty,
              let share = sharesByID[shareID] else {
            return nil
        }
        guard share.isUsable() else {
            if share.isActive {
                await deactivateShareInternal(shareID: shareID, reason: "expired")
                persistState()
                emitDesktopStateChanged()
                scheduleNextExpiryCleanup()
            }
            return nil
        }
        guard let visitor = authenticateVisitor(share: share, headers: headers) else {
            return nil
        }
        guard let thread = await orchestration.thread(id: share.threadID), !thread.isArchived else {
            await deactivateShareInternal(shareID: shareID)
            persistState()
            emitDesktopStateChanged()
            return nil
        }
        touchVisitor(shareID: shareID, visitorID: visitor.visitorID, guestName: visitor.guestName)
        return AuthenticatedGuestContext(
            share: sharesByID[shareID] ?? share,
            thread: thread,
            visitorID: visitor.visitorID,
            guestName: visitor.guestName
        )
    }

    private func touchVisitor(shareID: String, visitorID: String, guestName: String) {
        guard var share = sharesByID[shareID] else { return }
        let now = Date()
        if let idx = share.visitors.firstIndex(where: { $0.id == visitorID }) {
            share.visitors[idx].lastSeenAt = now
        } else {
            share.visitors.append(SessionShareVisitor(id: visitorID, name: guestName, joinedAt: now, lastSeenAt: now))
        }
        sharesByID[shareID] = share
    }

    private func authenticateVisitor(
        share: SessionShareRecord,
        headers: [String: String]
    ) -> (visitorID: String, guestName: String)? {
        let targetCookie = Self.cookieName(for: share.id)
        guard let cookieHeader = headers["cookie"] else { return nil }
        let cookies = Self.parseCookies(cookieHeader)
        guard let token = cookies[targetCookie] else { return nil }
        return Self.verifyVisitorToken(token, shareID: share.id, secret: share.secret)
    }

    static func cookieName(for shareID: String) -> String {
        "dif_share_\(shareID)"
    }

    static func parseCookies(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    static func signVisitorToken(shareID: String, secret: String, visitorID: String, guestName: String) -> String {
        let vEncoded = base64URLEncode(Data(visitorID.utf8))
        let nEncoded = base64URLEncode(Data(guestName.utf8))
        let payload = "\(shareID).\(vEncoded).\(nEncoded)"
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        let sig = base64URLEncode(Data(mac.prefix(16)))
        return "\(vEncoded).\(nEncoded).\(sig)"
    }

    static func verifyVisitorToken(
        _ token: String,
        shareID: String,
        secret: String
    ) -> (visitorID: String, guestName: String)? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let vEncoded = String(parts[0])
        let nEncoded = String(parts[1])
        let providedSig = String(parts[2])

        let payload = "\(shareID).\(vEncoded).\(nEncoded)"
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        let expectedSig = base64URLEncode(Data(mac.prefix(16)))
        guard constantTimeEqual(providedSig, expectedSig),
              let vData = base64URLDecode(vEncoded),
              let nData = base64URLDecode(nEncoded),
              let visitorID = String(data: vData, encoding: .utf8),
              let guestName = String(data: nData, encoding: .utf8),
              !visitorID.isEmpty,
              !guestName.isEmpty else {
            return nil
        }
        return (visitorID, guestName)
    }

    // MARK: - Attachment Storage & Validation

    private func saveGuestAttachments(
        inputs: [GuestShareAttachmentInput],
        shareID: String,
        messageID: UUID
    ) throws -> [ChatAttachment] {
        guard !inputs.isEmpty else { return [] }
        var totalBytes = 0
        var decodedPayloads: [(name: String, mime: String, ext: String, data: Data)] = []

        for (index, item) in inputs.enumerated() {
            let cleanedBase64: String
            if let commaIdx = item.dataBase64.firstIndex(of: ","), item.dataBase64.hasPrefix("data:") {
                cleanedBase64 = String(item.dataBase64[item.dataBase64.index(after: commaIdx)...])
            } else {
                cleanedBase64 = item.dataBase64
            }
            guard let data = Data(base64Encoded: cleanedBase64, options: .ignoreUnknownCharacters),
                  !data.isEmpty else {
                throw SessionShareServiceError.unsupportedAttachmentType
            }
            totalBytes += data.count
            guard totalBytes <= Self.maxTotalAttachmentBytes else {
                throw SessionShareServiceError.attachmentTooLarge
            }
            guard let detectedMIME = Self.detectImageMIME(data),
                  let ext = Self.fileExtension(forImageMIME: detectedMIME) else {
                throw SessionShareServiceError.unsupportedAttachmentType
            }
            let safeName = Self.sanitizedFilename(item.name, fallback: "image-\(index + 1).\(ext)")
            decodedPayloads.append((safeName, detectedMIME, ext, data))
        }

        let dir = storageDirectory
            .appendingPathComponent("share-attachments", isDirectory: true)
            .appendingPathComponent(shareID, isDirectory: true)
            .appendingPathComponent(messageID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var attachments: [ChatAttachment] = []
        for payload in decodedPayloads {
            let attID = UUID()
            let fileURL = dir.appendingPathComponent("\(attID.uuidString).\(payload.ext)")
            try payload.data.write(to: fileURL, options: .atomic)
            attachments.append(ChatAttachment(
                id: attID,
                kind: .image,
                name: payload.name,
                path: fileURL.path,
                mimeType: payload.mime,
                byteSize: payload.data.count
            ))
        }
        return attachments
    }

    private func cleanupAttachments(for msg: SessionShareGuestMessage) {
        let dir = storageDirectory
            .appendingPathComponent("share-attachments", isDirectory: true)
            .appendingPathComponent(msg.shareID, isDirectory: true)
            .appendingPathComponent(msg.id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    static func detectImageMIME(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        // PNG: 89 50 4E 47 0D 0A 1A 0A
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
            && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A {
            return "image/png"
        }
        // JPEG: FF D8 FF
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "image/jpeg"
        }
        // GIF87a / GIF89a
        if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38
            && (bytes[4] == 0x37 || bytes[4] == 0x39) && bytes[5] == 0x61 {
            return "image/gif"
        }
        // WebP: RIFF....WEBP
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return "image/webp"
        }
        return nil
    }

    private static func fileExtension(forImageMIME mime: String) -> String? {
        switch mime {
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        default: return nil
        }
    }

    private static func sanitizedFilename(_ raw: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != ".", base != ".." else { return fallback }
        return String(base.prefix(80))
    }

    // MARK: - Persistence & Helpers

    private static func stateFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("session-shares.json")
    }

    private static func loadPersistedState(from directory: URL) -> SessionSharePersistedState {
        let url = stateFileURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SessionSharePersistedState.self, from: data) else {
            return SessionSharePersistedState()
        }
        return decoded
    }

    private func persistState() {
        let state = SessionSharePersistedState(
            shares: Array(sharesByID.values),
            guestMessages: Array(guestMessagesByID.values)
        )
        let url = Self.stateFileURL(in: storageDirectory)
        do {
            try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            ConnectDiagLog.error("Failed to persist session shares: \(error.localizedDescription)")
        }
    }

    private func emitDesktopStateChanged() {
        let snap = currentWorkspaceSnapshot()
        emitDesktopEvent(.stateChanged(snap))
    }

    private func emitDesktopEvent(_ event: SessionShareDesktopEvent) {
        for (_, cont) in desktopContinuations {
            cont.yield(event)
        }
    }

    private func jsonResponse(status: Int, payload: [String: String]) -> ConnectHTTPResponsePayload {
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        return ConnectHTTPResponsePayload(
            status: status,
            headers: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store",
            ],
            body: body
        )
    }

    private func encodableJSONResponse<T: Encodable>(status: Int, payload: T) -> ConnectHTTPResponsePayload {
        let body = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
        return ConnectHTTPResponsePayload(
            status: status,
            headers: [
                "Content-Type": "application/json",
                "Cache-Control": "no-store",
            ],
            body: body
        )
    }

    private static func encodeJSONString<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecode(_ str: String) -> Data? {
        var s = str
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 {
            s += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: s)
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}
