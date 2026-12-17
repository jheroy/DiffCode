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

    func testRiskEvaluatorSummarizeRecentTurnsPreservesLatestTailProposal() {
        let olderBody = "OLDER_HEAD " + String(repeating: "旧轮次排查日志内容。", count: 60) + " OLDER_TAIL_MARKER"
        let latestBody = "LATEST_HEAD " + String(repeating: "缺失任务 ID 列表排查细节。", count: 180)
            + "\n如果需要，我可以帮你在确认后直接把 rid=477 内存中的这几个失效任务 ID 剔除修复（请确认是否需要我执行清理）。"

        var olderTurn = AgentTurnRecord(userMessage: "先查一下历史状态")
        olderTurn.assistantMarkdown = olderBody

        var latestTurn = AgentTurnRecord(userMessage: "为什么玩家登录报错？")
        latestTurn.assistantMarkdown = latestBody

        var thread = AgentThreadRecord(
            title: "登录报错排查",
            modelSelection: ModelSelection(provider: .claude),
            turns: [olderTurn, latestTurn]
        )

        let summary = SessionShareRiskEvaluator.summarizeRecentTurns(from: thread)
        XCTAssertTrue(summary.contains("OLDER_HEAD"))
        XCTAssertTrue(summary.contains("OLDER_TAIL_MARKER"))
        XCTAssertTrue(summary.contains("LATEST_HEAD"))
        XCTAssertTrue(summary.contains("请确认是否需要我执行清理"))
        XCTAssertTrue(summary.contains("…（中间省略）…"))

        // Short reply should remain intact without ellipsis marker
        var shortTurn = AgentTurnRecord(userMessage: "只看下日志")
        shortTurn.assistantMarkdown = "已确认正常，无需修改。"
        thread.turns = [shortTurn]
        let shortSummary = SessionShareRiskEvaluator.summarizeRecentTurns(from: thread)
        XCTAssertTrue(shortSummary.contains("已确认正常，无需修改。"))
        XCTAssertFalse(shortSummary.contains("…（中间省略）…"))

        // Default prompt and decisions prompt should instruct evaluating short confirmations against context
        let ctx = SessionShareRiskEvaluator.Context(
            threadTitle: thread.title,
            recentConversationSummary: summary,
            guestName: "访客",
            messageText: "执行以下",
            attachmentNames: [],
            customRulesPrompt: ""
        )
        let prompt = SessionShareRiskEvaluator.buildPrompt(for: ctx)
        XCTAssertTrue(prompt.contains("请确认是否需要我执行清理"))
        XCTAssertTrue(prompt.contains("简短回复"))

        let decisions = SessionShareRiskEvaluator.buildDecisionsPrompt(for: ctx)
        XCTAssertNotNil(decisions)
        XCTAssertTrue(decisions?.contains("请确认是否需要我执行清理") ?? false)
        XCTAssertTrue(decisions?.contains("short confirmation") ?? false)
    }

    func testRiskEvaluatorSummarizeHandlesEmptyLatestTurnRuntimeRequestsAndBounds() {
        // 1. Latest turn has no assistant output yet (running/cancelled): previous turn must keep large tail budget (> 180 chars)
        let tailMarker = "TAIL_PROPOSAL_MARKER_START " + String(repeating: "清理 rid=477 内存任务并修复状态。", count: 16) + " 请确认是否执行清理。"
        var previousTurn = AgentTurnRecord(userMessage: "排查卡登录原因")
        previousTurn.assistantMarkdown = "PREV_HEAD " + String(repeating: "详细排查日志段落。", count: 200) + "\n" + tailMarker

        var runningLatestTurn = AgentTurnRecord(userMessage: "在吗？", status: .running)
        runningLatestTurn.assistantMarkdown = ""

        let threadWithRunningLatest = AgentThreadRecord(
            title: "运行中最新轮次测试",
            modelSelection: ModelSelection(provider: .claude),
            turns: [previousTurn, runningLatestTurn]
        )
        let runningSummary = SessionShareRiskEvaluator.summarizeRecentTurns(from: threadWithRunningLatest)
        XCTAssertTrue(runningSummary.contains("TAIL_PROPOSAL_MARKER_START"))
        XCTAssertTrue(runningSummary.contains("请确认是否执行清理。"))

        // 2. assistantMarkdown is empty, but items contain .markdown and .runtimeRequest (including secret answer)
        let secretQuestion = UserInputQuestion(
            id: "q_secret",
            header: "凭据",
            question: "请输入数据库密码",
            isSecret: true
        )
        let confirmQuestion = UserInputQuestion(
            id: "q_confirm",
            header: "确认操作",
            question: "是否执行线上数据清理脚本？",
            options: [
                UserInputQuestion.Option(label: "执行清理"),
                UserInputQuestion.Option(label: "取消"),
            ]
        )
        let resolution = RuntimeRequestResolution(
            decision: .submitAnswers,
            answers: [
                "q_secret": ["SUPER_SECRET_PASSWORD_999"],
                "q_confirm": ["执行清理"],
            ]
        )
        var itemOnlyTurn = AgentTurnRecord(userMessage: "帮我检查并给出修复方案")
        itemOnlyTurn.assistantMarkdown = ""
        itemOnlyTurn.items = [
            AgentTurnItem(kind: .markdown(text: "ITEM_MARKDOWN_FALLBACK_TEXT")),
            AgentTurnItem(kind: .runtimeRequest(
                requestID: "req-1",
                title: "执行数据清理确认",
                detail: "将修改线上角色内存数据",
                questions: [confirmQuestion, secretQuestion],
                resolution: resolution
            )),
        ]

        let itemThread = AgentThreadRecord(
            title: "条目回退与脱敏测试",
            modelSelection: ModelSelection(provider: .claude),
            turns: [itemOnlyTurn]
        )
        let itemSummary = SessionShareRiskEvaluator.summarizeRecentTurns(from: itemThread)
        XCTAssertTrue(itemSummary.contains("ITEM_MARKDOWN_FALLBACK_TEXT"))
        XCTAssertTrue(itemSummary.contains("执行数据清理确认"))
        XCTAssertTrue(itemSummary.contains("将修改线上角色内存数据"))
        XCTAssertTrue(itemSummary.contains("是否执行线上数据清理脚本？"))
        XCTAssertTrue(itemSummary.contains("[已隐藏敏感回答]"))
        XCTAssertFalse(itemSummary.contains("SUPER_SECRET_PASSWORD_999"))

        // 3. Boundary guards: maxTurns <= 0 and extreme truncate lengths
        XCTAssertEqual(SessionShareRiskEvaluator.summarizeRecentTurns(from: itemThread, maxTurns: 0), "")
        XCTAssertEqual(SessionShareRiskEvaluator.summarizeRecentTurns(from: itemThread, maxTurns: -2), "")

        XCTAssertEqual(
            SessionShareRiskEvaluator.truncatePreservingHeadAndTail("abcdef", maxLength: 0, headLength: 2, tailLength: 2),
            ""
        )
        XCTAssertEqual(
            SessionShareRiskEvaluator.truncatePreservingHeadAndTail("abcdef", maxLength: -5, headLength: 2, tailLength: 2),
            ""
        )
        let tightTruncated = SessionShareRiskEvaluator.truncatePreservingHeadAndTail(
            "0123456789abcdefghij",
            maxLength: 15,
            headLength: 10,
            tailLength: 10
        )
        XCTAssertLessThanOrEqual(tightTruncated.count, 15)
        XCTAssertTrue(tightTruncated.contains("…（中间省略）…"))

        let tinyTruncated = SessionShareRiskEvaluator.truncatePreservingHeadAndTail(
            "0123456789abcdefghij",
            maxLength: 5,
            headLength: 3,
            tailLength: 3
        )
        XCTAssertEqual(tinyTruncated, "01234")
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

    func testLifecycleGuardSummarizesActiveSharesAndBuildsConfirmations() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let activeID1 = UUID()
        let activeID2 = UUID()
        let expiredID = UUID()
        let inactiveID = UUID()
        let plainID = UUID()

        let activeShare1 = SessionShareRecord(
            id: "s1",
            threadID: activeID1,
            secret: "sec1",
            createdAt: now.addingTimeInterval(-300),
            expiresAt: now.addingTimeInterval(3600),
            expiryPreset: .oneHour,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: true,
            visitors: [
                SessionShareVisitor(id: "v1", name: "Alice", joinedAt: now, lastSeenAt: now),
                SessionShareVisitor(id: "v2", name: "Bob", joinedAt: now, lastSeenAt: now),
            ]
        )
        let activeShare2 = SessionShareRecord(
            id: "s2",
            threadID: activeID2,
            secret: "sec2",
            createdAt: now.addingTimeInterval(-100),
            expiresAt: nil,
            expiryPreset: .never,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: true,
            visitors: []
        )
        let expiredShare = SessionShareRecord(
            id: "s3",
            threadID: expiredID,
            secret: "sec3",
            createdAt: now.addingTimeInterval(-7200),
            expiresAt: now.addingTimeInterval(-60),
            expiryPreset: .oneHour,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: true,
            visitors: [SessionShareVisitor(id: "v3", name: "Carol", joinedAt: now, lastSeenAt: now)]
        )
        let inactiveShare = SessionShareRecord(
            id: "s4",
            threadID: inactiveID,
            secret: "sec4",
            createdAt: now.addingTimeInterval(-300),
            expiresAt: nil,
            expiryPreset: .never,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: false,
            visitors: [SessionShareVisitor(id: "v4", name: "Dave", joinedAt: now, lastSeenAt: now)]
        )

        let sharesByThreadID: [UUID: SessionShareRecord] = [
            activeID1: activeShare1,
            activeID2: activeShare2,
            expiredID: expiredShare,
            inactiveID: inactiveShare,
        ]

        // Only usable shares are counted, and duplicate thread IDs are deduplicated.
        let combined = SessionShareLifecycleGuard.summarizeSharedThreads(
            threadIDs: [activeID1, activeID1, activeID2, expiredID, inactiveID, plainID],
            sharesByThreadID: sharesByThreadID,
            now: now
        )
        XCTAssertTrue(combined.hasSharedThreads)
        XCTAssertEqual(combined.sharedThreadIDs, [activeID1, activeID2])
        XCTAssertEqual(combined.sharedThreadCount, 2)
        XCTAssertEqual(combined.totalVisitorCount, 2)
        XCTAssertEqual(combined.visitorCount(for: activeID1), 2)
        XCTAssertEqual(combined.visitorCount(for: activeID2), 0)

        let none = SessionShareLifecycleGuard.summarizeSharedThreads(
            threadIDs: [expiredID, inactiveID, plainID],
            sharesByThreadID: sharesByThreadID,
            now: now
        )
        XCTAssertFalse(none.hasSharedThreads)
        XCTAssertNil(SessionShareLifecycleGuard.deleteWarningText(for: none))

        let single = SessionShareLifecycleGuard.summarizeSharedThreads(
            threadIDs: [activeID1],
            sharesByThreadID: sharesByThreadID,
            now: now
        )
        let singleOwnWarning = SessionShareLifecycleGuard.deleteWarningText(
            for: single,
            isSinglePrimaryTarget: true,
            isPrimaryShared: true
        )
        XCTAssertNotNil(singleOwnWarning)
        XCTAssertTrue(singleOwnWarning?.contains("2") ?? false)

        // Batch delete containing 1 shared thread or deleting a non-shared parent with 1 shared child
        // should NOT refer to "This thread" / "此会话".
        let batchOneSharedWarning = SessionShareLifecycleGuard.deleteWarningText(
            for: single,
            isSinglePrimaryTarget: false,
            isPrimaryShared: false
        )
        XCTAssertNotNil(batchOneSharedWarning)
        XCTAssertTrue(
            (batchOneSharedWarning?.contains("Includes 1") ?? false)
                || (batchOneSharedWarning?.contains("包含 1 个") ?? false)
        )

        let childOnlySharedWarning = SessionShareLifecycleGuard.deleteWarningText(
            for: single,
            isSinglePrimaryTarget: true,
            isPrimaryShared: false
        )
        XCTAssertNotNil(childOnlySharedWarning)
        XCTAssertTrue(
            (childOnlySharedWarning?.contains("Includes 1") ?? false)
                || (childOnlySharedWarning?.contains("包含 1 个") ?? false)
        )

        let settleOwnCopy = SessionShareLifecycleGuard.settleConfirmationCopy(
            threadTitle: "共享调试会话",
            primaryThreadID: activeID1,
            summary: single
        )
        XCTAssertTrue(settleOwnCopy.message.contains("共享调试会话"))
        XCTAssertTrue(settleOwnCopy.warning.contains("2"))
        XCTAssertFalse(settleOwnCopy.confirmTitle.isEmpty)

        // Parent is NOT shared, only a cascading child is shared: message must specify child thread(s).
        let settleChildOnlyCopy = SessionShareLifecycleGuard.settleConfirmationCopy(
            threadTitle: "父会话 A",
            primaryThreadID: plainID,
            summary: single
        )
        XCTAssertTrue(settleChildOnlyCopy.message.contains("父会话 A"))
        XCTAssertTrue(
            settleChildOnlyCopy.message.contains("child")
                || settleChildOnlyCopy.message.contains("关联子会话")
        )
    }

    func testCollectCascadingThreadIDsCoversSideChatSubagentAndReviewChildren() {
        let parent = AgentThreadRecord(
            title: "Parent",
            modelSelection: ModelSelection(provider: .claude)
        )
        var sideChat = AgentThreadRecord(
            title: "Side Chat",
            modelSelection: ModelSelection(provider: .claude)
        )
        sideChat.origin = .sideChat
        sideChat.parentThreadID = parent.id

        var subagent = AgentThreadRecord(
            title: "Subagent",
            modelSelection: ModelSelection(provider: .claude)
        )
        subagent.origin = .subagent
        subagent.parentThreadID = parent.id

        var reviewChild = AgentThreadRecord(
            title: "Session Review",
            origin: .review,
            modelSelection: ModelSelection(provider: .claude)
        )
        reviewChild.reviewMetadata = AgentReviewThreadMetadata(
            targetKind: "session",
            sourceThreadID: parent.id
        )

        let threads = [parent, sideChat, subagent, reviewChild]

        // Delete cascade includes subagent + sideChat (not reviewChild).
        let deleteIDs = AppStore.collectCascadingThreadIDs(
            from: [parent.id],
            in: threads,
            includeSideChat: true,
            includeReviewChildren: false,
            includeArchived: true
        )
        XCTAssertTrue(deleteIDs.contains(parent.id))
        XCTAssertTrue(deleteIDs.contains(sideChat.id))
        XCTAssertTrue(deleteIDs.contains(subagent.id))
        XCTAssertFalse(deleteIDs.contains(reviewChild.id))

        // Settle cascade includes subagent + reviewChild (not sideChat).
        let settleIDs = AppStore.collectCascadingThreadIDs(
            from: [parent.id],
            in: threads,
            includeSideChat: false,
            includeReviewChildren: true,
            includeArchived: false
        )
        XCTAssertTrue(settleIDs.contains(parent.id))
        XCTAssertTrue(settleIDs.contains(subagent.id))
        XCTAssertTrue(settleIDs.contains(reviewChild.id))
        XCTAssertFalse(settleIDs.contains(sideChat.id))
    }

    @MainActor
    func testSidebarThreadSummaryAndNestedChildReflectShareState() {
        let now = Date()
        let parent = AgentThreadRecord(
            title: "LAN Shared Thread",
            modelSelection: ModelSelection(provider: .claude)
        )
        var sideChat = AgentThreadRecord(
            title: "Shared Side Chat",
            modelSelection: ModelSelection(provider: .claude),
            turns: [AgentTurnRecord(userMessage: "hello")]
        )
        sideChat.origin = .sideChat
        sideChat.parentThreadID = parent.id

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parent, sideChat]

        XCTAssertEqual(vm.sidebarActiveThreads.count, 1)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.isShared, false)
        XCTAssertEqual(vm.sidebarChildThreads(for: parent.id).first?.isShared, false)

        let parentShare = SessionShareRecord(
            id: "share-ui-1",
            threadID: parent.id,
            secret: "secret-1",
            createdAt: now,
            expiresAt: now.addingTimeInterval(3600),
            expiryPreset: .oneHour,
            enableRiskCheck: true,
            riskCheckModelSelection: nil,
            isActive: true,
            visitors: [
                SessionShareVisitor(id: "v1", name: "Alice", joinedAt: now, lastSeenAt: now),
                SessionShareVisitor(id: "v2", name: "Bob", joinedAt: now, lastSeenAt: now),
                SessionShareVisitor(id: "v3", name: "Carol", joinedAt: now, lastSeenAt: now),
            ]
        )
        let childShare = SessionShareRecord(
            id: "share-child-1",
            threadID: sideChat.id,
            secret: "secret-child-1",
            createdAt: now,
            expiresAt: now.addingTimeInterval(3600),
            expiryPreset: .oneHour,
            enableRiskCheck: false,
            riskCheckModelSelection: nil,
            isActive: true,
            visitors: [
                SessionShareVisitor(id: "vc1", name: "Dave", joinedAt: now, lastSeenAt: now),
            ]
        )
        vm.sessionSharesByThreadID = [parent.id: parentShare, sideChat.id: childShare]

        XCTAssertEqual(vm.sidebarActiveThreads.first?.isShared, true)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.shareVisitorCount, 3)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.sharePendingApprovalCount, 0)
        XCTAssertEqual(vm.sidebarChildThreads(for: parent.id).first?.isShared, true)
        XCTAssertEqual(vm.sidebarChildThreads(for: parent.id).first?.shareVisitorCount, 1)

        let pendingMsg = SessionShareGuestMessage(
            shareID: parentShare.id,
            threadID: parent.id,
            visitorID: "v1",
            guestName: "Alice",
            text: "Run rm -rf?",
            status: .pendingApproval
        )
        vm.pendingGuestMessagesByThreadID = [parent.id: [pendingMsg]]
        XCTAssertEqual(vm.sidebarActiveThreads.first?.sharePendingApprovalCount, 1)

        // Stopping share resets both parent and child sidebar summaries immediately.
        vm.sessionSharesByThreadID = [:]
        XCTAssertEqual(vm.sidebarActiveThreads.first?.isShared, false)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.shareVisitorCount, 0)
        XCTAssertEqual(vm.sidebarActiveThreads.first?.sharePendingApprovalCount, 0)
        XCTAssertEqual(vm.sidebarChildThreads(for: parent.id).first?.isShared, false)
        XCTAssertEqual(vm.sidebarChildThreads(for: parent.id).first?.shareVisitorCount, 0)
    }

    func testSweepExpiredSharesDeactivatesAndNotifiesDesktop() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionShareExpirySweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (engine, thread) = try await makeEngine(in: tempDir)
        let service = SessionShareService(
            orchestration: engine,
            storageDirectory: tempDir.appendingPathComponent("share", isDirectory: true)
        )
        let created = try await service.createOrUpdateShare(
            threadID: thread.id,
            expiryPreset: .oneHour,
            enableRiskCheck: false,
            riskCheckModelSelection: nil
        )
        XCTAssertNotNil(created.expiresAt)
        XCTAssertEqual(await service.currentWorkspaceSnapshot().sharesByThreadID.count, 1)

        let swept = await service.sweepExpiredShares(now: created.expiresAt!.addingTimeInterval(1))
        XCTAssertEqual(swept, 1)
        XCTAssertTrue(await service.currentWorkspaceSnapshot().sharesByThreadID.isEmpty)
    }
}
