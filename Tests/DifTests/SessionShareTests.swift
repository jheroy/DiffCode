import Foundation
import XCTest
@testable import DifKit

final class SessionShareTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionShareTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeEngine(in dir: URL) async throws -> (OrchestrationEngine, AgentThreadRecord) {
        let store = ThreadStore(directoryURL: dir.appendingPathComponent("threads", isDirectory: true))
        let engine = OrchestrationEngine(
            threadStore: store,
            driverLookup: { _ in nil },
            configLookup: { kind, _ in ProviderInstanceConfig(id: kind.rawValue, kind: kind) }
        )
        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Shared Discussion",
            origin: .chat,
            projectID: nil,
            repoRootPath: dir.path,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet-4-5"),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(created)
        return (engine, thread)
    }

    func testExpiryPresetsAndPermanentPersistence() async throws {
        let dir = try makeTempDir("permanent")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (engine, thread) = try await makeEngine(in: dir)
        let shareDir = dir.appendingPathComponent("share-data", isDirectory: true)
        let service1 = SessionShareService(orchestration: engine, storageDirectory: shareDir)

        let share = try await service1.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .never,
            enableRiskCheck: true,
            riskCheckModelSelection: nil
        )
        XCTAssertNil(share.expiresAt)
        XCTAssertTrue(share.isUsable(at: Date().addingTimeInterval(365 * 24 * 3600)))

        // Simulate app restart with new service reading from same directory
        let service2 = SessionShareService(orchestration: engine, storageDirectory: shareDir)
        let restored = await service2.activeShare(for: thread.id)
        XCTAssertEqual(restored?.id, share.id)
        XCTAssertNil(restored?.expiresAt)
        XCTAssertTrue(restored?.enableRiskCheck ?? false)
    }

    func testMultiGuestJoinCookiesAndLinkRegeneration() async throws {
        let dir = try makeTempDir("multiguest")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (engine, thread) = try await makeEngine(in: dir)
        let service = SessionShareService(
            orchestration: engine,
            storageDirectory: dir.appendingPathComponent("share", isDirectory: true)
        )
        let share = try await service.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .twentyFourHours,
            enableRiskCheck: false,
            riskCheckModelSelection: nil
        )

        // Two different colleagues join with the same LAN link
        let joinA = try JSONEncoder().encode(GuestShareJoinRequest(shareId: share.id, secret: share.secret, guestName: "Alice"))
        let respA = await service.handleJoin(body: joinA)
        XCTAssertEqual(respA.status, 200)
        let cookieA = try XCTUnwrap(respA.headers["Set-Cookie"]?.components(separatedBy: ";").first)

        let joinB = try JSONEncoder().encode(GuestShareJoinRequest(shareId: share.id, secret: share.secret, guestName: "Bob"))
        let respB = await service.handleJoin(body: joinB)
        XCTAssertEqual(respB.status, 200)
        let cookieB = try XCTUnwrap(respB.headers["Set-Cookie"]?.components(separatedBy: ";").first)
        XCTAssertNotEqual(cookieA, cookieB)

        // Both cookies can fetch session & snapshot independently
        let checkA = await service.handleSessionCheck(queryItems: ["s": share.id], headers: ["cookie": cookieA])
        let checkB = await service.handleSessionCheck(queryItems: ["s": share.id], headers: ["cookie": cookieB])
        XCTAssertEqual(checkA.status, 200)
        XCTAssertEqual(checkB.status, 200)
        let decodedA = try JSONDecoder().decode(GuestShareSessionResponse.self, from: checkA.body)
        let decodedB = try JSONDecoder().decode(GuestShareSessionResponse.self, from: checkB.body)
        XCTAssertTrue(decodedA.authenticated)
        XCTAssertEqual(decodedA.guestName, "Alice")
        XCTAssertTrue(decodedB.authenticated)
        XCTAssertEqual(decodedB.guestName, "Bob")

        // Regenerating link invalidates old share & cookies
        let regenerated = try await service.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .never,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            regenerateLink: true
        )
        XCTAssertNotEqual(regenerated.id, share.id)
        let staleSnap = await service.handleSnapshot(queryItems: ["s": share.id], headers: ["cookie": cookieA])
        XCTAssertEqual(staleSnap.status, 401)
    }

    func testSanitizerStripsCodeDiffsAndKeepsFileStats() {
        let editPayload = SessionShareSanitizer.sanitizeToolPayload(
            title: "edit_file",
            kind: "edit",
            input: #"{"Path":"/repo/Secret.swift","Target":"secretKey = 123","Replacement":"secretKey = 456"}"#,
            output: "diff --git a/Secret.swift b/Secret.swift\n--- a/Secret.swift\n+++ b/Secret.swift\n@@ -1 +1 @@\n-secretKey = 123\n+secretKey = 456"
        )
        XCTAssertFalse(editPayload.input?.contains("secretKey") ?? false)
        XCTAssertFalse(editPayload.output?.contains("secretKey") ?? false)

        let bashDiff = SessionShareSanitizer.sanitizeToolPayload(
            title: "run_command",
            kind: "command",
            input: "git diff",
            output: "Summary header\ndiff --git a/App.swift b/App.swift\n--- a/App.swift\n+++ b/App.swift\n@@ -1,2 +1,2 @@\n-let secret = 1\n+let secret = 2\nDone."
        )
        XCTAssertTrue(bashDiff.output?.contains("Summary header") ?? false)
        XCTAssertFalse(bashDiff.output?.contains("let secret") ?? false)
        XCTAssertTrue(bashDiff.output?.contains("code diff lines hidden") ?? false)
    }

    func testRiskEvaluatorParsingCustomPromptAndFailClosed() async {
        let ctx = SessionShareRiskEvaluator.Context(
            threadTitle: "API Design",
            recentConversationSummary: "",
            guestName: "Charlie",
            messageText: "Please explain how the router works",
            attachmentNames: [],
            customRulesPrompt: "CUSTOM_RULE_MARKER_123"
        )
        let built = SessionShareRiskEvaluator.buildPrompt(for: ctx)
        XCTAssertTrue(built.contains("CUSTOM_RULE_MARKER_123"))

        // Safe JSON inside markdown code fence
        let safeVerdict = await SessionShareRiskEvaluator.evaluate(
            context: ctx,
            preferredModelSelection: nil,
            threadModelSelection: ModelSelection(provider: .claude),
            textGenerator: { _, _, _, _ in
                "```json\n{\"risky\": false, \"category\": \"safe\", \"reason\": \"Pure code explanation question\"}\n```"
            }
        )
        XCTAssertFalse(safeVerdict.isRisky)
        XCTAssertFalse(safeVerdict.isFallbackError)

        // Risky JSON
        let riskyVerdict = await SessionShareRiskEvaluator.evaluate(
            context: ctx,
            preferredModelSelection: nil,
            threadModelSelection: ModelSelection(provider: .claude),
            textGenerator: { _, _, _, _ in
                "{\"risky\": true, \"category\": \"command_exec\", \"reason\": \"Requests deleting files\"}"
            }
        )
        XCTAssertTrue(riskyVerdict.isRisky)
        XCTAssertFalse(riskyVerdict.isFallbackError)

        // Error -> fail closed to risky fallback
        struct DummyErr: Error {}
        let fallbackVerdict = await SessionShareRiskEvaluator.evaluate(
            context: ctx,
            preferredModelSelection: nil,
            threadModelSelection: ModelSelection(provider: .claude),
            textGenerator: { _, _, _, _ in
                throw DummyErr()
            }
        )
        XCTAssertTrue(fallbackVerdict.isRisky)
        XCTAssertTrue(fallbackVerdict.isFallbackError)

        // Decisions envelope + calibrated probability verdicts
        let decisionsEnvelope = SessionShareRiskEvaluator.buildDecisionsPrompt(for: ctx)
        XCTAssertNotNil(decisionsEnvelope)
        XCTAssertTrue(decisionsEnvelope?.contains("CUSTOM_RULE_MARKER_123") ?? false)
        XCTAssertTrue(decisionsEnvelope?.contains("\"risky\"") ?? false)
        XCTAssertTrue(decisionsEnvelope?.contains("\"category\"") ?? false)

        let decisionsSafeRaw = """
        {
          "answers": {
            "risky": { "type": "noul", "probability": 0.08 },
            "category": { "type": "choice", "choice": "safe", "confidence": 0.94, "probabilities": { "safe": 0.94, "other": 0.06 } }
          }
        }
        """
        let decisionsSafeVerdict = SessionShareRiskEvaluator.parseDecisionsVerdict(
            from: decisionsSafeRaw,
            modelDisplayName: "OpenAI API / mercury-decide"
        )
        XCTAssertEqual(decisionsSafeVerdict?.isRisky, false)
        XCTAssertEqual(decisionsSafeVerdict?.isFallbackError, false)
        XCTAssertEqual(decisionsSafeVerdict?.category, "safe")

        // Borderline confidence must fail-closed to manual confirmation
        let decisionsBorderlineRaw = """
        {
          "answers": {
            "risky": { "type": "noul", "probability": 0.42 },
            "category": { "type": "choice", "choice": "safe", "confidence": 0.58 }
          }
        }
        """
        let decisionsBorderlineVerdict = SessionShareRiskEvaluator.parseDecisionsVerdict(
            from: decisionsBorderlineRaw,
            modelDisplayName: "OpenAI API / mercury-decide"
        )
        XCTAssertEqual(decisionsBorderlineVerdict?.isRisky, true)
        XCTAssertEqual(decisionsBorderlineVerdict?.category, "uncertain")

        // Low risk probability (e.g. 2%) must auto-approve even if topic category differs
        let decisionsLowRiskTopicRaw = """
        {
          "answers": {
            "risky": 0.02,
            "category": { "type": "choice", "choice": "command_exec", "confidence": 0.61 }
          }
        }
        """
        let decisionsLowRiskTopicVerdict = SessionShareRiskEvaluator.parseDecisionsVerdict(
            from: decisionsLowRiskTopicRaw,
            modelDisplayName: "OpenAI API / mercury-decide"
        )
        XCTAssertEqual(decisionsLowRiskTopicVerdict?.isRisky, false)
        XCTAssertEqual(decisionsLowRiskTopicVerdict?.category, "safe")

        let decisionsRiskyRaw = """
        {
          "answers": {
            "risky": { "type": "noul", "noul": true, "confidence": 0.91 },
            "category": { "type": "choice", "value": "command_exec", "confidence": 0.89 }
          }
        }
        """
        let decisionsRiskyVerdict = SessionShareRiskEvaluator.parseDecisionsVerdict(
            from: decisionsRiskyRaw,
            modelDisplayName: "OpenAI API / mercury-decide"
        )
        XCTAssertEqual(decisionsRiskyVerdict?.isRisky, true)
        XCTAssertEqual(decisionsRiskyVerdict?.category, "command_exec")
    }

    func testTurnRecordGuestFlagAndCodableBackwardsCompatibility() throws {
        let guestTurn = AgentTurnRecord(
            userMessage: "Explain this endpoint",
            guestSenderName: "Alice"
        )
        XCTAssertTrue(guestTurn.isFromGuestShare)
        let encoded = try JSONEncoder().encode(guestTurn)
        let decoded = try JSONDecoder().decode(AgentTurnRecord.self, from: encoded)
        XCTAssertEqual(decoded.guestSenderName, "Alice")
        XCTAssertTrue(decoded.isFromGuestShare)

        let ownerTurn = AgentTurnRecord(userMessage: "Run tests")
        XCTAssertFalse(ownerTurn.isFromGuestShare)
    }

    @MainActor
    func testWebTimelineUserBubbleRendersGuestNicknameBadge() {
        let guestTurn = AgentTurnRecord(userMessage: "帮我看下这个接口", guestSenderName: "老王")
        let guestRow = AlmaWebTimelineRow(
            rowKey: "hdr-\(guestTurn.id.uuidString)",
            turnID: guestTurn.id,
            scrollUUID: guestTurn.id,
            topSpacing: 0,
            contentSignature: 1,
            kind: .turnHeader(turn: guestTurn, turnNumber: 1, handover: nil, isHighlighted: false)
        )
        let guestHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            guestRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: MermaidTextStyle(),
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(guestHTML.contains("tl-guest-sender-badge"))
        XCTAssertTrue(guestHTML.contains("tl-guest-bubble"))
        XCTAssertTrue(guestHTML.contains("老王"))

        let ownerTurn = AgentTurnRecord(userMessage: "自己发的消息")
        let ownerRow = AlmaWebTimelineRow(
            rowKey: "hdr-\(ownerTurn.id.uuidString)",
            turnID: ownerTurn.id,
            scrollUUID: ownerTurn.id,
            topSpacing: 0,
            contentSignature: 2,
            kind: .turnHeader(turn: ownerTurn, turnNumber: 2, handover: nil, isHighlighted: false)
        )
        let ownerHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            ownerRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: MermaidTextStyle(),
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        XCTAssertFalse(ownerHTML.contains("tl-guest-sender-badge"))
        XCTAssertFalse(ownerHTML.contains("tl-guest-bubble"))
    }

    func testSanitizerPreservesQuestionFormAndRedactsSecretAnswers() {
        let q1 = UserInputQuestion(
            id: "q-deploy",
            header: "部署方式",
            question: "希望发布到哪个环境？",
            isMultiSelect: false,
            isSecret: false,
            options: [
                UserInputQuestion.Option(id: "staging", label: "预发环境", description: "先做灰度验证"),
                UserInputQuestion.Option(id: "prod", label: "生产环境", description: "直接上线")
            ]
        )
        let q2 = UserInputQuestion(
            id: "q-token",
            header: "鉴权",
            question: "请输入密钥",
            isMultiSelect: false,
            isSecret: true,
            options: []
        )
        let resolution = RuntimeRequestResolution(
            decision: .submitAnswers,
            answers: [
                "q-deploy": ["staging"],
                "q-token": ["sk-super-secret-token"]
            ]
        )
        let turn = AgentTurnRecord(
            userMessage: "帮我准备发布",
            items: [
                AgentTurnItem(kind: .runtimeRequest(
                    requestID: "req-1",
                    title: "发布确认单",
                    detail: "请先确认发布参数",
                    questions: [q1, q2],
                    resolution: resolution
                ))
            ],
            status: .completed
        )
        let thread = AgentThreadRecord(
            title: "发布流程",
            modelSelection: ModelSelection(provider: .claude),
            turns: [turn]
        )
        let share = SessionShareRecord(
            id: "share123",
            threadID: thread.id,
            secret: "sec",
            createdAt: Date(),
            expiresAt: nil,
            expiryPreset: .never,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: true
        )
        let snap = SessionShareSanitizer.makeSnapshot(
            thread: thread,
            share: share,
            guestMessages: [],
            visitorID: "v1",
            guestName: "测试同事"
        )
        let formItem = snap.turns.first?.items.first
        XCTAssertEqual(formItem?.kind, "questionForm")
        XCTAssertEqual(formItem?.requestTitle, "发布确认单")
        XCTAssertEqual(formItem?.requestDecision, "submitAnswers")
        XCTAssertEqual(formItem?.questions?.count, 2)
        XCTAssertEqual(formItem?.questions?.first?.options.count, 2)
        XCTAssertEqual(formItem?.questions?.first?.selectedAnswers, ["staging"])
        XCTAssertFalse(formItem?.questions?.last?.selectedAnswers.contains("sk-super-secret-token") ?? true)
        XCTAssertEqual(formItem?.questions?.last?.selectedAnswers.count, 1)
    }

    func testGuestQuestionAnswerRiskCheckAutoApproveAndManualConfirm() async throws {
        let dir = try makeTempDir("guest-q-answer")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ThreadStore(directoryURL: dir.appendingPathComponent("threads", isDirectory: true))
        let engine = OrchestrationEngine(
            threadStore: store,
            driverLookup: { _ in nil },
            configLookup: { kind, _ in ProviderInstanceConfig(id: kind.rawValue, kind: kind) }
        )
        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Question Answer Test",
            origin: .chat,
            projectID: nil,
            repoRootPath: dir.path,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .claude),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(created)

        let q1 = UserInputQuestion(
            id: "env",
            header: "环境",
            question: "选择目标环境",
            isMultiSelect: false,
            isSecret: false,
            options: [
                UserInputQuestion.Option(id: "staging", label: "预发环境"),
                UserInputQuestion.Option(id: "prod", label: "正式环境")
            ]
        )
        let pendingTurn = AgentTurnRecord(
            userMessage: "准备发布",
            items: [
                AgentTurnItem(kind: .runtimeRequest(
                    requestID: "req-risky",
                    title: "发布确认单",
                    detail: nil,
                    questions: [q1],
                    resolution: nil
                ))
            ],
            status: .waitingApproval
        )
        _ = try await store.mutate(id: thread.id) { record in
            record.turns.append(pendingTurn)
        }

        let service = SessionShareService(
            orchestration: engine,
            storageDirectory: dir.appendingPathComponent("share", isDirectory: true),
            riskEvaluator: { ctx, _, _, _ in
                if ctx.messageText.contains("正式环境") {
                    return SessionShareRiskVerdict(isRisky: true, reason: "涉及正式环境发布", category: "other")
                }
                return SessionShareRiskVerdict(isRisky: false, reason: "低风险选项", category: "safe")
            }
        )
        let share = try await service.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .never,
            enableRiskCheck: true,
            riskCheckModelSelection: nil
        )
        let joinBody = try JSONEncoder().encode(GuestShareJoinRequest(shareId: share.id, secret: share.secret, guestName: "老李"))
        let joinResp = await service.handleJoin(body: joinBody)
        let cookie = try XCTUnwrap(joinResp.headers["Set-Cookie"]?.components(separatedBy: ";").first)

        // Risky choice ("prod") -> held for owner confirmation
        let desktopEvents = await service.subscribeDesktopEvents()
        let waitAlert = Task<SessionShareGuestMessage?, Never> {
            for await ev in desktopEvents {
                if case let .approvalRequired(_, msg, _) = ev, msg.isQuestionResponse {
                    return msg
                }
            }
            return nil
        }
        let riskyAnsBody = try JSONEncoder().encode(GuestShareSubmitQuestionAnswerRequest(
            requestId: "req-risky",
            answers: ["env": ["prod"]]
        ))
        let submitResp = await service.handleSubmitQuestionAnswer(
            queryItems: ["s": share.id],
            headers: ["cookie": cookie],
            body: riskyAnsBody
        )
        XCTAssertEqual(submitResp.status, 200)
        let held = try XCTUnwrap(await waitAlert.value)
        XCTAssertEqual(held.status, .pendingApproval)
        XCTAssertTrue(held.riskVerdict?.isRisky ?? false)

        // Owner approves -> resolves runtimeRequest in thread
        let approved = try await service.approveGuestMessage(messageID: held.id)
        XCTAssertEqual(approved.status, .approved)

        let updatedThread = try XCTUnwrap(await engine.thread(id: thread.id))
        var resolvedAnswers: [String: [String]]?
        var resolvedBy: String?
        for turn in updatedThread.turns {
            for item in turn.items {
                if case let .runtimeRequest(id, _, _, _, res) = item.kind, id == "req-risky" {
                    resolvedAnswers = res?.answers
                    resolvedBy = res?.resolvedByClientID
                }
            }
        }
        XCTAssertEqual(resolvedAnswers?["env"], ["prod"])
        XCTAssertEqual(resolvedBy, "guest-share:老李")
    }

    func testBoundedSnapshotAndHistoryPaginationForLongThread() {
        let turns: [AgentTurnRecord] = (1...35).map { idx in
            AgentTurnRecord(
                userMessage: "第 \(idx) 轮提问",
                assistantMarkdown: "第 \(idx) 轮回答",
                status: .completed
            )
        }
        let thread = AgentThreadRecord(
            title: "超长会话",
            modelSelection: ModelSelection(provider: .claude),
            turns: turns
        )
        let share = SessionShareRecord(
            id: "long123",
            threadID: thread.id,
            secret: "sec",
            createdAt: Date(),
            expiresAt: nil,
            expiryPreset: .never,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: true
        )

        let snap = SessionShareSanitizer.makeSnapshot(
            thread: thread,
            share: share,
            guestMessages: [],
            visitorID: "v1",
            guestName: "访客"
        )
        XCTAssertEqual(snap.totalTurnsCount, 35)
        XCTAssertEqual(snap.turns.count, SessionShareSanitizer.defaultRecentTurnLimit)
        XCTAssertEqual(snap.startTurnIndex, 35 - SessionShareSanitizer.defaultRecentTurnLimit)
        XCTAssertTrue(snap.hasOlderTurns)
        XCTAssertEqual(snap.turns.last?.userMessage, "第 35 轮提问")

        let page1 = SessionShareSanitizer.makeHistoryPage(
            thread: thread,
            shareID: share.id,
            beforeIndex: snap.startTurnIndex,
            limit: 15
        )
        XCTAssertEqual(page1.turns.count, 15)
        XCTAssertEqual(page1.startTurnIndex, 8)
        XCTAssertEqual(page1.endTurnIndex, 23)
        XCTAssertTrue(page1.hasOlderTurns)
        XCTAssertEqual(page1.turns.first?.userMessage, "第 9 轮提问")
        XCTAssertEqual(page1.turns.last?.userMessage, "第 23 轮提问")

        let page2 = SessionShareSanitizer.makeHistoryPage(
            thread: thread,
            shareID: share.id,
            beforeIndex: page1.startTurnIndex,
            limit: 15
        )
        XCTAssertEqual(page2.turns.count, 8)
        XCTAssertEqual(page2.startTurnIndex, 0)
        XCTAssertEqual(page2.endTurnIndex, 8)
        XCTAssertFalse(page2.hasOlderTurns)
        XCTAssertEqual(page2.turns.first?.userMessage, "第 1 轮提问")
    }

    func testDismissedGuestMessageVisibilityAndDeletion() async throws {
        let dir = try makeTempDir("dismissed-delete")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (engine, thread) = try await makeEngine(in: dir)
        let service = SessionShareService(
            orchestration: engine,
            storageDirectory: dir.appendingPathComponent("share", isDirectory: true)
        )
        let share = try await service.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .twentyFourHours,
            enableRiskCheck: false,
            riskCheckModelSelection: nil
        )

        let joinAlice = try JSONEncoder().encode(GuestShareJoinRequest(shareId: share.id, secret: share.secret, guestName: "Alice"))
        let respAlice = await service.handleJoin(body: joinAlice)
        let cookieAlice = try XCTUnwrap(respAlice.headers["Set-Cookie"]?.components(separatedBy: ";").first)

        let joinBob = try JSONEncoder().encode(GuestShareJoinRequest(shareId: share.id, secret: share.secret, guestName: "Bob"))
        let respBob = await service.handleJoin(body: joinBob)
        let cookieBob = try XCTUnwrap(respBob.headers["Set-Cookie"]?.components(separatedBy: ";").first)

        // Alice submits two messages
        let msg1Body = try JSONEncoder().encode(GuestShareSubmitMessageRequest(text: "停掉服务", attachments: nil))
        let msg1Resp = await service.handleSubmitMessage(queryItems: ["s": share.id], headers: ["cookie": cookieAlice], body: msg1Body)
        XCTAssertEqual(msg1Resp.status, 200)
        let msg1DTO = try JSONDecoder().decode(GuestShareGuestMessageDTO.self, from: msg1Resp.body)
        let msg1ID = try XCTUnwrap(UUID(uuidString: msg1DTO.id))

        let msg2Body = try JSONEncoder().encode(GuestShareSubmitMessageRequest(text: "待确认消息", attachments: nil))
        let msg2Resp = await service.handleSubmitMessage(queryItems: ["s": share.id], headers: ["cookie": cookieAlice], body: msg2Body)
        XCTAssertEqual(msg2Resp.status, 200)
        let msg2DTO = try JSONDecoder().decode(GuestShareGuestMessageDTO.self, from: msg2Resp.body)

        // Cannot delete a pending message before it is dismissed
        let delPendingBody = try JSONEncoder().encode(GuestShareDeleteMessageRequest(messageId: msg2DTO.id))
        let delPendingResp = await service.handleDeleteMessage(queryItems: ["s": share.id], headers: ["cookie": cookieAlice], body: delPendingBody)
        XCTAssertEqual(delPendingResp.status, 403)

        // Host dismisses msg1
        let dismissed = try await service.dismissGuestMessage(messageID: msg1ID)
        XCTAssertEqual(dismissed.status, .dismissed)

        // Alice sees her dismissed message, Bob does NOT see Alice's dismissed message
        let snapAliceResp = await service.handleSnapshot(queryItems: ["s": share.id], headers: ["cookie": cookieAlice])
        let snapAlice = try JSONDecoder().decode(GuestShareSnapshotDTO.self, from: snapAliceResp.body)
        XCTAssertTrue(snapAlice.guestMessages.contains(where: { $0.id == msg1DTO.id && $0.status == "dismissed" && $0.isMine }))

        let snapBobResp = await service.handleSnapshot(queryItems: ["s": share.id], headers: ["cookie": cookieBob])
        let snapBob = try JSONDecoder().decode(GuestShareSnapshotDTO.self, from: snapBobResp.body)
        XCTAssertFalse(snapBob.guestMessages.contains(where: { $0.id == msg1DTO.id }))
        XCTAssertTrue(snapBob.guestMessages.contains(where: { $0.id == msg2DTO.id && $0.status == "pendingApproval" }))

        // Bob cannot delete Alice's dismissed message
        let delMsg1Body = try JSONEncoder().encode(GuestShareDeleteMessageRequest(messageId: msg1DTO.id))
        let delByBob = await service.handleDeleteMessage(queryItems: ["s": share.id], headers: ["cookie": cookieBob], body: delMsg1Body)
        XCTAssertEqual(delByBob.status, 403)

        // Alice deletes her own dismissed message
        let delByAlice = await service.handleDeleteMessage(queryItems: ["s": share.id], headers: ["cookie": cookieAlice], body: delMsg1Body)
        XCTAssertEqual(delByAlice.status, 200)

        let snapAfterResp = await service.handleSnapshot(queryItems: ["s": share.id], headers: ["cookie": cookieAlice])
        let snapAfter = try JSONDecoder().decode(GuestShareSnapshotDTO.self, from: snapAfterResp.body)
        XCTAssertFalse(snapAfter.guestMessages.contains(where: { $0.id == msg1DTO.id }))
    }

    func testWebPageIncludesDeleteEndpointAndListRenderingSupport() {
        let html = SessionShareWebPage.html
        XCTAssertTrue(html.contains("/api/share/messages/delete"))
        XCTAssertTrue(html.contains("data-del-msg"))
        XCTAssertTrue(html.contains("<ol start=\""))
    }

    func testWebPageIncludesTableRenderingSupport() {
        let html = SessionShareWebPage.html
        XCTAssertTrue(html.contains("function parseTableRow("))
        XCTAssertTrue(html.contains("function parseTableDelimiterRow("))
        XCTAssertTrue(html.contains("function renderTableHtml("))
        XCTAssertTrue(html.contains("<div class=\"table-wrap\"><table><thead><tr>"))
        XCTAssertTrue(html.contains(".md .table-wrap"))
    }
}
