import Foundation
import XCTest
@testable import DifKit

final class SideChatAndCitationTests: XCTestCase {
    private var tempRoot: URL!
    private var repoDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dif-sidechat-\(UUID().uuidString)", isDirectory: true)
        tempRoot = base
        repoDir = base.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1. PortableContextHandoff Budget & Formatting

    func testPortableHistoryBudgetPrioritizesFirstAndNewestTurns() {
        var turns: [AgentTurnRecord] = []
        for idx in 1...8 {
            let padding = String(repeating: "detail-\(idx)-", count: 160)
            turns.append(AgentTurnRecord(
                userMessage: "User goal \(idx): \(padding)",
                assistantMarkdown: "Assistant answer \(idx): \(padding)",
                status: .completed
            ))
        }

        let selected = PortableContextHandoff.selectHistory(
            from: turns,
            tokenCap: 1_500,
            byteCap: 6_000
        )
        XCTAssertGreaterThan(selected.omittedTurnCount, 0)
        XCTAssertEqual(selected.totalTurnCount, 8)
        let joined = selected.entries.joined(separator: "\n")
        XCTAssertTrue(joined.contains("Turn 1"), "Should anchor the very first user turn")
        XCTAssertTrue(joined.contains("Turn 8"), "Should preserve the newest turn")
    }

    func testSideChatContextScopesDeltaWhenNativeForkUsed() {
        let turns = [
            AgentTurnRecord(userMessage: "Initial goal", assistantMarkdown: "Initial plan", status: .completed),
            AgentTurnRecord(userMessage: "Step 2 work", assistantMarkdown: "Step 2 done", status: .completed),
            AgentTurnRecord(userMessage: "Post-fork step 3", assistantMarkdown: "Post-fork output", status: .completed),
        ]
        let parent = AgentThreadRecord(title: "Main Thread", turns: turns)

        let nativeContext = PortableContextHandoff.buildSideChatContext(
            parentThread: parent,
            quote: "Step 2 done",
            forkBoundaryTurnCount: 2,
            usedNativeFork: true
        )
        XCTAssertTrue(nativeContext.contains("# Side Chat Context"))
        XCTAssertTrue(nativeContext.contains("Step 2 done"))
        XCTAssertTrue(nativeContext.contains("Post-fork step 3"))
        XCTAssertFalse(nativeContext.contains("Initial goal"), "Native fork already has pre-boundary history")

        let portableContext = PortableContextHandoff.buildSideChatContext(
            parentThread: parent,
            quote: "Step 2 done",
            forkBoundaryTurnCount: 2,
            usedNativeFork: false
        )
        XCTAssertTrue(portableContext.contains("Initial goal"))
        XCTAssertTrue(portableContext.contains("Post-fork step 3"))
        XCTAssertTrue(portableContext.contains("# Portable Conversation Context (portable_context)"))
    }

    // MARK: - 2. AssistantCitation & T3ComposerContextCodec Thread Expansion

    func testCitationRoundTripAndProviderProjection() throws {
        let threadID = UUID()
        let turnID = UUID()
        let citation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: threadID,
            turnID: turnID,
            messageID: "turn-\(turnID.uuidString)",
            text: "func handleRollbackCheckpoint()",
            prefix: "calls ",
            suffix: " on reset",
            comment: "Check if this preserves turns",
            sourceOrigin: .sideChat
        )

        let link = citation.encodeMarkdownLink()
        let decoded = AssistantCitation.decode(from: citation.encodeURL())
        XCTAssertEqual(decoded?.threadID, threadID)
        XCTAssertEqual(decoded?.turnID, turnID)
        XCTAssertEqual(decoded?.text, "func handleRollbackCheckpoint()")
        XCTAssertEqual(decoded?.comment, "Check if this preserves turns")
        XCTAssertEqual(decoded?.sourceOrigin, .sideChat)

        let composed = "Please review \(link) carefully."
        let projected = AssistantCitationCodec.projectCitationsForProvider(in: composed)
        XCTAssertTrue(projected.hasCitations)
        XCTAssertTrue(projected.text.contains("Please review [assistant-quote-1] carefully."))
        XCTAssertTrue(projected.text.contains("<assistant_citations>"))
        XCTAssertTrue(projected.text.contains("Check if this preserves turns"))
        XCTAssertFalse(projected.text.contains("t3-citation://"))
    }

    func testCitationWithParenthesesRoundTripAndDeterministicID() throws {
        let threadID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let turnID = UUID(uuidString: "66666666-7777-8888-9999-AAAAAAAAAAAA")!
        let citation = AssistantCitation(
            threadID: threadID,
            turnID: turnID,
            messageID: "m-paren",
            text: "func foo(bar: Int) -> (Bool, String)",
            comment: "Check tuple return (a, b)"
        )

        let url = citation.encodeURL()
        XCTAssertFalse(url.contains("("))
        XCTAssertFalse(url.contains(")"))
        XCTAssertTrue(url.contains("%28"))
        XCTAssertTrue(url.contains("%29"))

        let md = "Inspect \(citation.encodeMarkdownLink()) right now."
        let segments = AssistantCitationCodec.parseSegments(from: md)
        let parsed = segments.compactMap { seg -> AssistantCitation? in
            if case .citation(let c) = seg { return c }
            return nil
        }
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.text, "func foo(bar: Int) -> (Bool, String)")
        XCTAssertEqual(parsed.first?.comment, "Check tuple return (a, b)")
        XCTAssertEqual(parsed.first?.id, citation.id)
        XCTAssertEqual(citation.id, citation.id)
    }

    func testPortableHistoryChineseLongMessagesAndTwoTurnCompaction() {
        // 1. Long Chinese messages must fit UTF-8 byte cap instead of being dropped empty
        let longChinese = String(repeating: "这是一段包含多字节汉字的超长上下文内容，用于测试压缩保留首尾。", count: 80)
        let turns = [
            AgentTurnRecord(userMessage: longChinese, assistantMarkdown: longChinese, status: .completed),
        ]
        let selectedSingle = PortableContextHandoff.selectHistory(
            from: turns,
            tokenCap: 400,
            byteCap: 900
        )
        XCTAssertEqual(selectedSingle.entries.count, 1)
        XCTAssertLessThanOrEqual(selectedSingle.entries[0].utf8.count, 900)
        XCTAssertTrue(selectedSingle.entries[0].contains("这是一段"))

        // 2. Exactly two oversized turns must also be compacted rather than skipping compaction
        let twoTurns = [
            AgentTurnRecord(userMessage: "第一轮：" + longChinese, assistantMarkdown: "回复一：" + longChinese, status: .completed),
            AgentTurnRecord(userMessage: "第二轮：" + longChinese, assistantMarkdown: "回复二：" + longChinese, status: .completed),
        ]
        let selectedTwo = PortableContextHandoff.selectHistory(
            from: twoTurns,
            tokenCap: 600,
            byteCap: 1_400
        )
        XCTAssertFalse(selectedTwo.entries.isEmpty)
        let totalBytes = selectedTwo.entries.reduce(0) { $0 + $1.utf8.count }
        XCTAssertLessThanOrEqual(totalBytes, 1_400)
    }

    func testThreadReferenceResolvesAndExpandsSideChatTranscript() async {
        let sideID = UUID()
        let sideThread = AgentThreadRecord(
            id: sideID,
            title: "Side Chat: Mutex Check",
            origin: .sideChat,
            turns: [
                AgentTurnRecord(
                    userMessage: "Why did it deadlock?",
                    assistantMarkdown: "Because lock A and lock B were acquired out of order.",
                    status: .completed
                ),
            ],
            sideChatSourceQuote: "acquireLockA(); acquireLockB();"
        )

        let link = AssistantCitationCodec.encodeThreadReferenceLink(threadID: sideID, title: sideThread.title)
        let prompt = "Apply the fix discussed in \(link)"
        let resolvedContext = await T3ComposerContextCodec.resolveThreadReferences(
            in: prompt,
            context: nil,
            resolveThread: { id in id == sideID ? sideThread : nil }
        )

        let extracted = AgentPromptContextEnvelope.extract(from: prompt, composerContext: resolvedContext)
        let full = extracted.fullPrompt ?? ""
        XCTAssertTrue(full.contains("<t3_context version=\"1\">"))
        XCTAssertTrue(full.contains("Why did it deadlock?"))
        XCTAssertTrue(full.contains("lock A and lock B were acquired out of order"))
        XCTAssertTrue(full.contains("acquireLockA(); acquireLockB();"))
    }

    // MARK: - 3. Slash Commands & Citation Editing

    func testSideChatSlashCommandParsingAndCitationUpdates() {
        XCTAssertEqual(AgentComposerTriggerParser.parseSideChatCommand("/side").matched, true)
        XCTAssertEqual(AgentComposerTriggerParser.parseSideChatCommand("/side").body, "")
        XCTAssertEqual(AgentComposerTriggerParser.parseSideChatCommand("/btw explain this").matched, true)
        XCTAssertEqual(AgentComposerTriggerParser.parseSideChatCommand("/btw explain this").body, "explain this")
        XCTAssertEqual(AgentComposerTriggerParser.parseSideChatCommand("/sides not matched").matched, false)

        let c = AssistantCitation(
            threadID: UUID(),
            turnID: UUID(),
            messageID: "m1",
            text: "let x = 42",
            comment: nil
        )
        let draft = "Look at \(c.encodeMarkdownLink()) here"
        let withComment = AgentWorkspaceViewModel.updatingCitation(c, newComment: "why 42?", in: draft)
        let segments = AssistantCitationCodec.parseSegments(from: withComment)
        let updatedCitation = segments.compactMap { seg -> AssistantCitation? in
            if case .citation(let parsed) = seg { return parsed }
            return nil
        }.first
        XCTAssertEqual(updatedCitation?.comment, "why 42?")

        let removed = AgentWorkspaceViewModel.removingCitation(try XCTUnwrap(updatedCitation), from: withComment)
        XCTAssertFalse(removed.contains("t3-citation://"))
    }

    func testCitationT3WireProjectionAndMobileFormURLRoundTrip() throws {
        let threadID = UUID()
        let turnID = UUID()
        let secondItemID = UUID()
        let secondMarkdown = "Helper: func sum(a: Int, b: Int) { return a + b } // done"
        let turn = AgentTurnRecord(
            id: turnID,
            userMessage: "Write sum",
            items: [
                AgentTurnItem(id: UUID(), kind: .markdown(text: "First commentary block")),
                AgentTurnItem(id: secondItemID, kind: .markdown(text: secondMarkdown)),
            ],
            assistantMarkdown: secondMarkdown,
            status: .completed
        )
        let citation = AssistantCitation(
            version: 1,
            environmentID: "local",
            threadID: threadID,
            turnID: turnID,
            messageID: "turn-\(turnID.uuidString)",
            text: "func sum(a: Int, b: Int) { return a + b }",
            prefix: String(repeating: "前", count: 28) + "🚀Helper: ",
            suffix: " // " + String(repeating: "後", count: 40),
            comment: "Check overflow (a + b) & edge case",
            sourceOrigin: .chat
        )
        let desktopText = "Please inspect \(citation.encodeMarkdownLink()) carefully."
        let wireText = AssistantCitationCodec.projectCitationsForT3Wire(
            in: desktopText,
            environmentID: "env-mac-123",
            turnsByID: [turnID: turn]
        )

        let segments = AssistantCitationCodec.parseSegments(from: wireText)
        let wireCitations = segments.compactMap { seg -> AssistantCitation? in
            if case .citation(let c) = seg { return c }
            return nil
        }
        XCTAssertEqual(wireCitations.count, 1)
        let decoded = try XCTUnwrap(wireCitations.first)
        XCTAssertEqual(decoded.environmentID, "env-mac-123")
        XCTAssertEqual(decoded.threadID, threadID)
        XCTAssertEqual(decoded.messageID, "msg-asst-\(turnID.uuidString.lowercased())-\(secondItemID.uuidString.lowercased())")
        XCTAssertEqual(decoded.text, "func sum(a: Int, b: Int) { return a + b }")
        XCTAssertEqual(decoded.comment, "Check overflow (a + b) & edge case")
        XCTAssertEqual(decoded.start, 8)
        XCTAssertEqual(decoded.end, 49)
        XCTAssertLessThanOrEqual(decoded.prefix?.utf16.count ?? 0, 32)
        XCTAssertLessThanOrEqual(decoded.suffix?.utf16.count ?? 0, 32)

        // Verify query key count and absence of turnId/origin on the wire URL
        let wireURLStart = try XCTUnwrap(wireText.range(of: "t3-citation://v1/"))
        let wireURLEnd = try XCTUnwrap(wireText[wireURLStart.lowerBound...].firstIndex(of: ")"))
        let wireURLString = String(wireText[wireURLStart.lowerBound..<wireURLEnd])
        XCTAssertFalse(wireURLString.contains("+"))
        XCTAssertFalse(wireURLString.contains("("))
        XCTAssertFalse(wireURLString.contains(")"))
        let comps = try XCTUnwrap(URLComponents(string: wireURLString))
        let keys = (comps.queryItems ?? []).map(\.name)
        XCTAssertEqual(Set(keys), ["text", "start", "end", "prefix", "suffix", "comment"])
        XCTAssertEqual(keys.count, 6)

        // Verify iOS URLSearchParams-encoded citation (`+` for spaces, `%2B` for literal `+`) decodes cleanly
        let iosURL = "t3-citation://v1/env-mac-123/\(threadID.uuidString.lowercased())/msg-asst-\(turnID.uuidString.lowercased())?text=a+%2B+b&start=0&end=5&prefix=&suffix=+end&comment=why+%2B+now%3F"
        let iosDecoded = try XCTUnwrap(AssistantCitation.decode(from: iosURL))
        XCTAssertEqual(iosDecoded.text, "a + b")
        XCTAssertEqual(iosDecoded.comment, "why + now?")
        XCTAssertEqual(iosDecoded.suffix, " end")
        XCTAssertEqual(iosDecoded.start, 0)
        XCTAssertEqual(iosDecoded.end, 5)
        XCTAssertEqual(iosDecoded.turnID, turnID)
    }

    // MARK: - 4. OrchestrationEngine: SideChat Native Fork, Fallback & Non-Native Rollback Recovery

    func testSideChatUsesNativeForkAndInjectsOnlyPostForkDelta() async throws {
        let driver = CapabilityMockDriver(
            kind: .codex,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: true,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            )
        )
        let engine = makeEngine(driver: driver)

        let createdParent = try await engine.execute(.createThread(
            id: nil,
            title: "Parent",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let parent = try XCTUnwrap(createdParent)
        _ = try await engine.execute(.dispatchMessage(
            threadID: parent.id,
            text: "Build login flow",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: parent.id)?.isRunning == false }

        let side = try await engine.createSideChatThread(
            parentThreadID: parent.id,
            quote: "Token refresh helper",
            personaID: nil
        )
        _ = try await engine.execute(.dispatchMessage(
            threadID: side.id,
            text: "Should we use PKCE?",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: side.id)?.isRunning == false }

        XCTAssertEqual(driver.forkedSourceSessionIDs.count, 1)
        let sideFetched = try XCTUnwrap(await engine.thread(id: side.id))
        XCTAssertEqual(sideFetched.sideChatUsedNativeFork, true)
        let prompt = try XCTUnwrap(sideFetched.turns.first?.fullPrompt)
        XCTAssertTrue(prompt.contains("# Side Chat Context"))
        XCTAssertTrue(prompt.contains("Token refresh helper"))
        XCTAssertFalse(prompt.contains("# Portable Conversation Context"))
    }

    func testNonNativeRollbackPreservesKeptTurnsViaPortableContext() async throws {
        let driver = CapabilityMockDriver(
            kind: .agy,
            capabilities: .none
        )
        let engine = makeEngine(driver: driver)

        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Rollback Thread",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(created)

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Remember secret code ALPHA-99",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "Wrong experiment turn",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let beforeRewind = try XCTUnwrap(await engine.thread(id: thread.id))
        let turn2ID = beforeRewind.turns[1].id
        _ = try await engine.execute(.rewindThread(threadID: thread.id, upToTurnID: turn2ID))

        let rewound = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(rewound.turns.count, 1)
        XCTAssertNil(rewound.providerSessionID)
        XCTAssertEqual(rewound.pendingSessionRebuildReason, "rewind")

        _ = try await engine.execute(.dispatchMessage(
            threadID: thread.id,
            text: "What was the secret code?",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let afterContinue = try XCTUnwrap(await engine.thread(id: thread.id))
        let continuationPrompt = try XCTUnwrap(afterContinue.turns.last?.fullPrompt)
        XCTAssertTrue(continuationPrompt.contains("# Portable Conversation Context (rewind)"))
        XCTAssertTrue(continuationPrompt.contains("ALPHA-99"))
        XCTAssertFalse(continuationPrompt.contains("Wrong experiment turn"))
    }

    func testDeferredNativeRollbackPassesResumeAtMessageID() async throws {
        let driver = CapabilityMockDriver(
            kind: .claude,
            capabilities: ProviderNativeCapabilities(
                supportsNativeFork: true,
                supportsNativeForkFromTurn: false,
                supportsNativeRollback: true,
                supportsForkWhileRunning: true
            ),
            rollbackOutcome: .deferredResumeAt(sessionID: "claude-s1", resumeAtMessageID: "asst-uuid-1")
        )
        let engine = makeEngine(driver: driver)

        let created = try await engine.execute(.createThread(
            id: nil,
            title: "Claude Rollback",
            origin: .chat,
            projectID: nil,
            repoRootPath: repoDir.path,
            worktreePath: repoDir.path,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet-4-6"),
            runtimeMode: .autoAcceptEdits,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(created)

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 1", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }
        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Turn 2", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        let pre = try XCTUnwrap(await engine.thread(id: thread.id))
        _ = try await engine.execute(.rewindThread(threadID: thread.id, upToTurnID: pre.turns[1].id))

        let rewound = try XCTUnwrap(await engine.thread(id: thread.id))
        XCTAssertEqual(rewound.pendingNativeRollbackAssistantMessageID, "asst-uuid-1")

        _ = try await engine.execute(.dispatchMessage(threadID: thread.id, text: "Continue cleanly", attachments: [], mode: .startImmediately))
        try await waitUntil { await engine.thread(id: thread.id)?.isRunning == false }

        XCTAssertEqual(driver.startedResumeAtIDs.last ?? nil, "asst-uuid-1")
    }

    // MARK: - 5. Viewer Selection Citation Project Isolation

    @MainActor
    func testQuoteViewerSelectionDoesNotLeakIntoAnotherProjectsDraft() async throws {
        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevReq = store.viewer.request
        let prevDoc = store.viewer.document
        let prevOverlay = store.viewer.selectionOverlay
        let prevAgentVisible = store.agentPaneVisible
        let prevDrafts = store.agentWorkspace.draftThreads
        let prevPendingDraft = store.agentWorkspace.pendingDraft
        let prevActiveDraftID = store.agentWorkspace.activeDraftID
        let prevSelectedThreadID = store.agentWorkspace.selectedThreadID
        let prevDraftText = store.agentWorkspace.draftText
        let prevHasClosed = store.agentWorkspace.hasClosedActiveSession
        let prevRenderMarkdown = store.settings.renderMarkdownPreview
        let prevPaneVisibleSetting = store.settings.agentPaneVisible

        defer {
            store.viewer.loadTask?.cancel()
            store.viewer.request = prevReq
            store.viewer.document = prevDoc
            store.viewer.selectionOverlay = prevOverlay
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            store.agentPaneVisible = prevAgentVisible
            store.agentWorkspace.draftThreads = prevDrafts
            store.agentWorkspace.pendingDraft = prevPendingDraft
            store.agentWorkspace.activeDraftID = prevActiveDraftID
            store.agentWorkspace.selectedThreadID = prevSelectedThreadID
            store.agentWorkspace.draftText = prevDraftText
            store.agentWorkspace.hasClosedActiveSession = prevHasClosed
            store.settings.renderMarkdownPreview = prevRenderMarkdown
            store.settings.agentPaneVisible = prevPaneVisibleSetting
            store.settings.save()
        }

        let myDiffCodeDir = tempRoot.appendingPathComponent("MyDiffCode", isDirectory: true)
        let titanDir = tempRoot.appendingPathComponent("titan", isDirectory: true)
        try FileManager.default.createDirectory(at: myDiffCodeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: titanDir, withIntermediateDirectories: true)
        try "# Titan Docs\n\nTitan selection text\n".write(
            to: titanDir.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )

        let myDiffCode = Project(url: myDiffCodeDir)
        let titan = Project(url: titanDir)
        store.projects = [myDiffCode, titan]
        store.selectedProjectID = titan.id

        // Simulate an active draft belonging to MyDiffCode.
        let now = Date()
        let existingDraft = AgentDraftThread(
            id: UUID(),
            projectID: myDiffCode.id,
            repoRootPath: myDiffCode.url.path,
            worktreePath: myDiffCode.url.path,
            createNewWorktree: false,
            draftText: "MyDiffCode existing draft",
            pendingAttachments: [],
            modelSelection: store.agentWorkspace.selectedModelSelection,
            runtimeMode: store.agentWorkspace.selectedRuntimeMode,
            interactionMode: store.agentWorkspace.selectedInteractionMode,
            createdAt: now,
            updatedAt: now
        )
        store.agentWorkspace.draftThreads = [existingDraft]
        store.agentWorkspace.pendingDraft = nil
        store.agentWorkspace.selectedThreadID = nil
        store.agentWorkspace.activeDraftID = existingDraft.id
        store.agentWorkspace.draftText = existingDraft.draftText
        store.agentWorkspace.hasClosedActiveSession = false

        // Simulate viewing README.md in titan.
        store.viewer.request = DiffRequest(
            root: titan.url,
            path: "README.md",
            source: .file
        )

        let overlay = ViewerSelectionOverlay(
            text: "Titan selection text",
            lineRange: 3...3,
            pane: .right,
            anchorRect: CGRect(x: 20, y: 40, width: 120, height: 20)
        )
        store.quoteViewerSelectionIntoCurrentThread(overlay: overlay, targetProject: titan)

        // MyDiffCode's draft must remain completely untouched.
        let preservedMyDiffCodeDraft = try XCTUnwrap(store.agentWorkspace.draftThreads.first { $0.id == existingDraft.id })
        XCTAssertEqual(preservedMyDiffCodeDraft.draftText, "MyDiffCode existing draft")
        XCTAssertFalse(preservedMyDiffCodeDraft.draftText.contains("Titan selection text"))

        // A new draft bound to titan must be active and contain the quoted selection.
        let activeTitanDraft = try XCTUnwrap(store.agentWorkspace.activeDraft)
        XCTAssertNotEqual(activeTitanDraft.id, existingDraft.id)
        XCTAssertEqual(activeTitanDraft.projectID, titan.id)
        XCTAssertEqual(activeTitanDraft.repoRootPath, titan.url.path)
        XCTAssertTrue(store.agentWorkspace.draftText.contains("@README.md (L3)"))
        XCTAssertTrue(store.agentWorkspace.draftText.contains("Titan selection text"))
        XCTAssertNil(store.viewer.selectionOverlay)

        // Quoting a second snippet while titan's draft is active appends into titan's same draft.
        let secondOverlay = ViewerSelectionOverlay(
            text: "Second titan snippet",
            lineRange: 5...6,
            pane: .right,
            anchorRect: CGRect(x: 20, y: 80, width: 120, height: 20)
        )
        store.quoteViewerSelectionIntoCurrentThread(overlay: secondOverlay, targetProject: titan)
        XCTAssertEqual(store.agentWorkspace.activeDraft?.id, activeTitanDraft.id)
        XCTAssertTrue(store.agentWorkspace.draftText.contains("Titan selection text"))
        XCTAssertTrue(store.agentWorkspace.draftText.contains("Second titan snippet"))
    }

    func testResolveTimelineMatchTargetsAssistantMarkdownBlockAndHighlightRange() {
        let turn1ID = UUID()
        let turn2ID = UUID()
        let firstBlockID = UUID()
        let secondBlockID = UUID()

        let turns = [
            AgentTurnRecord(
                id: turn1ID,
                userMessage: "First question",
                items: [AgentTurnItem(id: UUID(), kind: .markdown(text: "First answer"))],
                assistantMarkdown: "First answer",
                status: .completed
            ),
            AgentTurnRecord(
                id: turn2ID,
                userMessage: "Second question",
                items: [
                    AgentTurnItem(id: firstBlockID, kind: .markdown(text: "Preliminary note: same phrase appears here.")),
                    AgentTurnItem(
                        id: secondBlockID,
                        kind: .markdown(text: "2. **文件位置缓存上限 30 条**此前按`文件+查看模式+提交键`去重，同一文件在切换时会占用多条配额。")
                    ),
                    AgentTurnItem(
                        id: UUID(),
                        kind: .userSteerMessage(text: "Steer citing above", fullPrompt: nil, attachments: [], timestamp: Date())
                    ),
                ],
                assistantMarkdown: "",
                status: .completed
            ),
        ]

        // Historical `turn-<uuid>` citation must resolve directly to the matching assistant markdown block, not the turn header.
        let match = AssistantCitationCodec.resolveTimelineMatch(
            turnID: turn2ID,
            messageID: "turn-\(turn2ID.uuidString)",
            snippetText: "文件位置缓存上限 30 条此前按文件+查看模式+提交键去重",
            prefix: nil,
            suffix: "，同一文件在切换时",
            in: turns
        )
        XCTAssertEqual(match?.turnID, turn2ID)
        XCTAssertEqual(match?.turnIndex, 1)
        XCTAssertEqual(match?.markdownItemID, secondBlockID)
        XCTAssertEqual(match?.preferredScrollTargetID, secondBlockID)
        XCTAssertFalse(match?.usesFallbackMarkdown ?? true)

        // Fallback markdown turn without structured markdown items resolves to deterministic fallback anchor distinct from turnID.
        let legacyTurnID = UUID()
        let legacyMatch = AssistantCitationCodec.resolveTimelineMatch(
            turnID: legacyTurnID,
            messageID: "turn-\(legacyTurnID.uuidString)",
            snippetText: "legacy answer text",
            prefix: nil,
            suffix: nil,
            in: [
                AgentTurnRecord(
                    id: legacyTurnID,
                    userMessage: "Legacy user prompt",
                    items: [],
                    assistantMarkdown: "Here is the legacy answer text inside assistantMarkdown.",
                    status: .completed
                ),
            ]
        )
        XCTAssertNil(legacyMatch?.markdownItemID)
        XCTAssertEqual(legacyMatch?.usesFallbackMarkdown, true)
        XCTAssertNotEqual(legacyMatch?.preferredScrollTargetID, legacyTurnID)

        // Highlight range disambiguates repeated phrases via prefix/suffix and handles collapsed whitespace + emoji safely.
        let rendered = "Intro 🚀 same phrase first.\n\nSecond paragraph:  same   phrase  target! Tail."
        let range = AssistantCitationCodec.findHighlightNSRange(
            snippet: "same phrase",
            prefix: "Second paragraph:",
            suffix: "target!",
            in: rendered
        )
        XCTAssertNotNil(range)
        if let range {
            let extracted = (rendered as NSString).substring(with: range)
            XCTAssertTrue(extracted.contains("same") && extracted.contains("phrase"))
            let introRange = (rendered as NSString).range(of: "same phrase")
            XCTAssertGreaterThan(range.location, introRange.location)
        }

        // If a stored citation carries a wrong turnID (e.g., turns.last) whose content lacks the snippet,
        // resolveTimelineMatch recovers the actual earlier turn containing the snippet.
        let turn1BlockID = turns[0].items.first?.id
        let healedMatch = AssistantCitationCodec.resolveTimelineMatch(
            turnID: turn2ID,
            messageID: "turn-\(turn2ID.uuidString)",
            snippetText: "Initial answer",
            prefix: nil,
            suffix: nil,
            in: turns
        )
        XCTAssertEqual(healedMatch?.turnID, turn1ID)
        XCTAssertEqual(healedMatch?.turnIndex, 0)
        XCTAssertEqual(healedMatch?.markdownItemID, turn1BlockID)

        // Citations pointing to user prompt text or steer messages resolve to the bubble target rather than assistant markdown.
        let userMatch = AssistantCitationCodec.resolveTimelineMatch(
            turnID: turn1ID,
            messageID: "turn-\(turn1ID.uuidString)",
            snippetText: "First question",
            prefix: nil,
            suffix: nil,
            in: turns
        )
        XCTAssertEqual(userMatch?.turnID, turn1ID)
        XCTAssertNil(userMatch?.markdownItemID)
        XCTAssertEqual(userMatch?.preferredScrollTargetID, turn1ID)

        let steerID = turns[1].items[2].id
        let steerMatch = AssistantCitationCodec.resolveTimelineMatch(
            turnID: turn2ID,
            messageID: "turn-\(turn2ID.uuidString)",
            snippetText: "Steer citing above",
            prefix: nil,
            suffix: nil,
            in: turns
        )
        XCTAssertEqual(steerMatch?.turnID, turn2ID)
        XCTAssertEqual(steerMatch?.preferredScrollTargetID, steerID)
    }

    func testCitationComposerCellAndHelpersIncludeAnnotationComment() {
        let threadID = UUID()
        let citedWithComment = AssistantCitation(
            threadID: threadID,
            turnID: UUID(),
            messageID: "msg-1",
            text: "助手正文占 2.88 MB",
            comment: "这里为什么\n  占这么大？"
        )
        let citedWithoutComment = AssistantCitation(
            threadID: threadID,
            turnID: UUID(),
            messageID: "msg-2",
            text: "助手正文占 2.88 MB",
            comment: "   \n  "
        )

        XCTAssertEqual(citedWithComment.trimmedComment, "这里为什么\n  占这么大？")
        XCTAssertEqual(citedWithComment.singleLineComment, "这里为什么 占这么大？")
        XCTAssertNil(citedWithoutComment.trimmedComment)
        XCTAssertNil(citedWithoutComment.singleLineComment)

        let cellWithComment = CitationReferenceAttachmentCell(citation: citedWithComment, fontScale: 1.0)
        let partsWithComment = cellWithComment.pillDisplayParts()
        XCTAssertEqual(partsWithComment.text, "助手正文占 2.88 MB")
        XCTAssertTrue(partsWithComment.suffix.contains("这里为什么 占这么大？"))

        let cellWithoutComment = CitationReferenceAttachmentCell(citation: citedWithoutComment, fontScale: 1.0)
        let partsWithoutComment = cellWithoutComment.pillDisplayParts()
        XCTAssertEqual(partsWithoutComment.text, "助手正文占 2.88 MB")
        XCTAssertEqual(partsWithoutComment.suffix, "")
        XCTAssertGreaterThan(cellWithComment.cellSize().width, cellWithoutComment.cellSize().width)
    }

    // MARK: - Helpers

    private func makeEngine(driver: CapabilityMockDriver) -> OrchestrationEngine {
        let storeURL = tempRoot.appendingPathComponent("threads-\(UUID().uuidString)", isDirectory: true)
        let store = ThreadStore(directoryURL: storeURL)
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints-\(UUID().uuidString)", isDirectory: true))
        return OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == driver.kind ? driver : nil }
        )
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 5, _ predicate: @escaping @Sendable () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await predicate() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }
}

private final class CapabilityMockDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .jsonRpcStdio
    let nativeCapabilities: ProviderNativeCapabilities
    let rollbackOutcome: ProviderNativeRollbackOutcome

    private let lock = NSLock()
    var forkedSourceSessionIDs: [String] = []
    var startedResumeAtIDs: [String?] = []

    init(
        kind: T3ProviderKind,
        capabilities: ProviderNativeCapabilities,
        rollbackOutcome: ProviderNativeRollbackOutcome = .unsupported
    ) {
        self.kind = kind
        self.nativeCapabilities = capabilities
        self.rollbackOutcome = rollbackOutcome
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        [ProviderModelDescriptor(id: "mock", name: "Mock", provider: kind, isDefault: true)]
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            resumeAtMessageID: nil,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        lock.withLock { startedResumeAtIDs.append(resumeAtMessageID) }
        return CapabilityMockSession(provider: kind, sessionID: resumeSessionID ?? "sess-\(UUID().uuidString)")
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        guard nativeCapabilities.supportsNativeFork else { return nil }
        lock.withLock { forkedSourceSessionIDs.append(sourceSessionID) }
        return CapabilityMockSession(provider: kind, sessionID: "fork-\(UUID().uuidString)")
    }

    func rollbackSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sessionID: String,
        beforeTurnID: String?,
        upToAssistantMessageID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeRollbackOutcome {
        rollbackOutcome
    }
}

private final class CapabilityMockSession: T3ProviderSession, @unchecked Sendable {
    let sessionID: String
    let provider: T3ProviderKind

    init(provider: T3ProviderKind, sessionID: String) {
        self.provider = provider
        self.sessionID = sessionID
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))
        onDelta(.turnCursor(turnID: "turn-\(UUID().uuidString)", assistantMessageID: "asst-\(UUID().uuidString)"))
        onDelta(.messageDelta("ok"))
        onDelta(.turnCompleted(stopReason: "end_turn"))
    }

    func steer(_ prompt: String) async throws {}
    func interrupt() async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {}
}
