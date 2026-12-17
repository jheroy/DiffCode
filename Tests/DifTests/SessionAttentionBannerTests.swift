import XCTest
@testable import DifKit

final class SessionAttentionBannerTests: XCTestCase {

    func testAlertQueueDeduplicatesByThreadAndPreservesOrder() {
        var queue = SessionAttentionAlertQueue()
        let threadA = UUID()
        let threadB = UUID()

        let q1 = SessionAttentionAlertInfo(
            threadID: threadA,
            threadTitle: "Thread A",
            reason: .question(requestID: "req-1"),
            detail: "Pick an option"
        )
        let failB = SessionAttentionAlertInfo(
            threadID: threadB,
            threadTitle: "Thread B",
            reason: .abnormalExit,
            detail: "Process crashed"
        )

        queue.enqueue(q1)
        queue.enqueue(failB)
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue.activeAlert, q1)

        // Updating Thread A replaces in place without changing FIFO order.
        let q2 = SessionAttentionAlertInfo(
            threadID: threadA,
            threadTitle: "Thread A",
            reason: .question(requestID: "req-2"),
            detail: "Second question"
        )
        queue.enqueue(q2)
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue.activeAlert, q2)

        // Clearing an unrelated requestID does not remove q2.
        queue.clearRequest(threadID: threadA, requestID: "req-1")
        XCTAssertEqual(queue.count, 2)

        // Clearing matching requestID promotes Thread B.
        queue.clearRequest(threadID: threadA, requestID: "req-2")
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(queue.activeAlert, failB)

        // clearNonFailureAlerts preserves abnormalExit alerts.
        queue.clearNonFailureAlerts(threadID: threadB)
        XCTAssertEqual(queue.count, 1)

        queue.dismiss(alertID: failB.id)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.activeAlert)
    }

    @MainActor
    func testRuntimeRequestAndAbnormalExitPopBannerOnlyWhenNotViewingThread() {
        let store = AppStore.shared
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedPaneVisible = store.agentPaneVisible
        let savedLayoutMode = store.settings.agentLayoutMode
        let savedQueue = store.agentWorkspace.sessionAttentionAlertQueue
        defer {
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentPaneVisible = savedPaneVisible
            store.settings.agentLayoutMode = savedLayoutMode
            store.agentWorkspace.sessionAttentionAlertQueue = savedQueue
        }
        store.agentWorkspace.sessionAttentionAlertQueue = SessionAttentionAlertQueue()
        let coordinator = AgentServicesCoordinator(settings: store.settings)

        let threadA = AgentThreadRecord(
            id: UUID(),
            title: "Session A",
            modelSelection: ModelSelection(provider: .codex)
        )
        let threadB = AgentThreadRecord(
            id: UUID(),
            title: "Session B",
            modelSelection: ModelSelection(provider: .codex)
        )
        let subagent = AgentThreadRecord(
            id: UUID(),
            title: "Helper Subagent",
            origin: .subagent,
            modelSelection: ModelSelection(provider: .codex),
            parentThreadID: threadA.id
        )
        store.agentWorkspace.threads = [threadA, threadB, subagent]
        store.agentWorkspace.selectedThreadID = threadA.id
        store.agentPaneVisible = true
        store.settings.agentLayoutMode = .rightPane

        // User is viewing Thread A -> question on Thread A must NOT pop top banner.
        store.handleRuntimeRequestBanner(
            threadID: threadA.id,
            turnID: UUID(),
            requestID: "req-a",
            title: "Question A",
            questions: [UserInputQuestion(id: "q1", question: "Continue?", options: [])],
            hasQuestions: true,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        XCTAssertNil(store.agentWorkspace.activeSessionAttentionAlert)

        // Question on Thread B while viewing Thread A -> MUST pop top banner.
        store.handleRuntimeRequestBanner(
            threadID: threadB.id,
            turnID: UUID(),
            requestID: "req-b",
            title: "Question B",
            questions: [UserInputQuestion(id: "q2", question: "Choose database?", options: [])],
            hasQuestions: true,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        XCTAssertEqual(store.agentWorkspace.activeSessionAttentionAlert?.threadID, threadB.id)
        XCTAssertEqual(store.agentWorkspace.activeSessionAttentionAlert?.reason, .question(requestID: "req-b"))
        XCTAssertEqual(store.agentWorkspace.activeSessionAttentionAlert?.detail, "Choose database?")

        // Hiding Agent pane means user is no longer on Thread A's page -> failure on Thread A MUST pop banner.
        store.agentPaneVisible = false
        var failedTurnA = AgentTurnRecord(userMessage: "Run build")
        failedTurnA.status = .failed("Provider process exited unexpectedly")
        store.handleTurnFinishedBanner(
            threadID: threadA.id,
            turn: failedTurnA,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        XCTAssertEqual(store.agentWorkspace.sessionAttentionAlertQueue.count, 2)
        XCTAssertTrue(store.agentWorkspace.sessionAttentionAlertQueue.alerts.contains {
            $0.threadID == threadA.id && $0.reason == .abnormalExit
        })

        // Subagent runtime requests and failures should not pop top banner.
        store.handleRuntimeRequestBanner(
            threadID: subagent.id,
            turnID: UUID(),
            requestID: "req-sub",
            title: "Subagent Question",
            questions: [UserInputQuestion(id: "qs", question: "Sub?", options: [])],
            hasQuestions: true,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        XCTAssertEqual(store.agentWorkspace.sessionAttentionAlertQueue.count, 2)

        var failedSubagentTurn = AgentTurnRecord(userMessage: "Subtask")
        failedSubagentTurn.status = .failed("Subagent error")
        store.handleTurnFinishedBanner(
            threadID: subagent.id,
            turn: failedSubagentTurn,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        XCTAssertEqual(store.agentWorkspace.sessionAttentionAlertQueue.count, 2)

        // Making Agent pane visible again clears alert for currently viewed Thread A, keeping Thread B.
        store.agentPaneVisible = true
        store.clearSessionAttentionAlertsForCurrentlyViewedThreads()
        XCTAssertEqual(store.agentWorkspace.sessionAttentionAlertQueue.count, 1)
        XCTAssertEqual(store.agentWorkspace.activeSessionAttentionAlert?.threadID, threadB.id)
    }

    @MainActor
    func testVisibilityRecoveryPathsAndDetachedWindowStateClearAlerts() {
        let store = AppStore.shared
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedSideChat = store.agentWorkspace.activeSideChatThreadID
        let savedMinimized = store.agentWorkspace.isSideChatMinimizedToOrb
        let savedPaneVisible = store.agentPaneVisible
        let savedLayoutMode = store.settings.agentLayoutMode
        let savedDetachedVisible = store.isDetachedAgentWindowVisible
        let savedPopup = store.popup
        let savedQueue = store.agentWorkspace.sessionAttentionAlertQueue
        defer {
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentWorkspace.activeSideChatThreadID = savedSideChat
            store.agentWorkspace.isSideChatMinimizedToOrb = savedMinimized
            store.agentPaneVisible = savedPaneVisible
            store.settings.agentLayoutMode = savedLayoutMode
            store.isDetachedAgentWindowVisible = savedDetachedVisible
            store.popup = savedPopup
            store.agentWorkspace.sessionAttentionAlertQueue = savedQueue
        }

        let threadA = AgentThreadRecord(id: UUID(), title: "Main A", modelSelection: ModelSelection(provider: .codex))
        let sideS = AgentThreadRecord(
            id: UUID(),
            title: "Side S",
            origin: .sideChat,
            modelSelection: ModelSelection(provider: .codex),
            parentThreadID: threadA.id
        )
        store.agentWorkspace.threads = [threadA, sideS]
        store.agentWorkspace.selectedThreadID = threadA.id
        store.settings.agentLayoutMode = .rightPane
        store.agentPaneVisible = true
        store.agentWorkspace.sessionAttentionAlertQueue = SessionAttentionAlertQueue()

        // 1. Popup covering integrated pane -> Thread A is NOT considered viewed; dismissing popup clears its alert.
        store.popup = .quickOpen
        XCTAssertFalse(store.isCurrentlyViewingAgentThreadInApp(threadA.id))
        store.agentWorkspace.sessionAttentionAlertQueue.enqueue(SessionAttentionAlertInfo(
            threadID: threadA.id,
            threadTitle: threadA.title,
            reason: .question(requestID: "r-popup"),
            detail: "Waiting behind popup"
        ))
        store.dismissPopup(restoreFocus: false)
        XCTAssertNil(store.agentWorkspace.activeSessionAttentionAlert)

        // 2. Switching activeSideChatThreadID while expanded clears side chat's alert.
        store.agentWorkspace.isSideChatMinimizedToOrb = false
        store.agentWorkspace.activeSideChatThreadID = nil
        store.agentWorkspace.sessionAttentionAlertQueue.enqueue(SessionAttentionAlertInfo(
            threadID: sideS.id,
            threadTitle: sideS.title,
            reason: .question(requestID: "r-side"),
            detail: "Side question"
        ))
        store.agentWorkspace.activeSideChatThreadID = sideS.id
        XCTAssertNil(store.agentWorkspace.activeSessionAttentionAlert)

        // 3. Detached window visibility state drives isCurrentlyViewingAgentThreadInApp.
        store.settings.agentLayoutMode = .detachedWindow
        store.isDetachedAgentWindowVisible = false
        XCTAssertFalse(store.isCurrentlyViewingAgentThreadInApp(threadA.id))
        store.isDetachedAgentWindowVisible = true
        XCTAssertTrue(store.isCurrentlyViewingAgentThreadInApp(threadA.id))
    }

    @MainActor
    func testBootstrapRecoveryAlertsUnresumedAndPendingQuestionThreads() {
        let store = AppStore.shared
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedPaneVisible = store.agentPaneVisible
        let savedLayoutMode = store.settings.agentLayoutMode
        let savedQueue = store.agentWorkspace.sessionAttentionAlertQueue
        defer {
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentPaneVisible = savedPaneVisible
            store.settings.agentLayoutMode = savedLayoutMode
            store.agentWorkspace.sessionAttentionAlertQueue = savedQueue
        }
        store.agentWorkspace.sessionAttentionAlertQueue = SessionAttentionAlertQueue()
        let resumedThread = AgentThreadRecord(
            id: UUID(),
            title: "Resumed Thread",
            modelSelection: ModelSelection(provider: .codex)
        )
        let unrecoveredThread = AgentThreadRecord(
            id: UUID(),
            title: "Unrecovered Thread",
            modelSelection: ModelSelection(provider: .codex)
        )
        var questionTurn = AgentTurnRecord(userMessage: "Help")
        questionTurn.status = .waitingApproval
        questionTurn.items = [
            AgentTurnItem(kind: .runtimeRequest(
                requestID: "req-boot",
                title: "Need confirmation",
                detail: nil,
                questions: [UserInputQuestion(id: "q1", question: "Proceed with migration?", options: [])],
                resolution: nil
            ))
        ]
        let waitingQuestionThread = AgentThreadRecord(
            id: UUID(),
            title: "Waiting Question Thread",
            modelSelection: ModelSelection(provider: .codex),
            turns: [questionTurn]
        )

        store.agentWorkspace.threads = [resumedThread, unrecoveredThread, waitingQuestionThread]
        store.agentWorkspace.selectedThreadID = resumedThread.id
        store.agentPaneVisible = true
        store.settings.agentLayoutMode = .rightPane

        store.enqueueBootstrapRecoveryAttentionAlerts(
            recoveredThreads: [resumedThread, unrecoveredThread, waitingQuestionThread],
            resumedThreadIDs: [resumedThread.id],
            windowVisibleOverride: true
        )

        let alerts = store.agentWorkspace.sessionAttentionAlertQueue.alerts
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(alerts[0].threadID, unrecoveredThread.id)
        XCTAssertEqual(alerts[0].reason, .abnormalExit)
        XCTAssertEqual(alerts[1].threadID, waitingQuestionThread.id)
        XCTAssertEqual(alerts[1].reason, .question(requestID: "req-boot"))
        XCTAssertEqual(alerts[1].detail, "Proceed with migration?")
    }

    private struct FixedIdleProvider: SystemIdleTimeProviding, Sendable {
        let idleSeconds: TimeInterval?
        func systemIdleSeconds() -> TimeInterval? { idleSeconds }
    }

    @MainActor
    func testForegroundTurnCompletedToastConditionsAndDuration() {
        let store = AppStore.shared
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedPaneVisible = store.agentPaneVisible
        let savedLayoutMode = store.settings.agentLayoutMode
        let savedRouting = store.settings.notificationRoutingConfig
        defer {
            store.dismissToast()
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentPaneVisible = savedPaneVisible
            store.settings.agentLayoutMode = savedLayoutMode
            store.settings.notificationRoutingConfig = savedRouting
        }
        store.dismissToast()
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: false,
            idleThresholdSeconds: 60
        )
        store.settings.agentLayoutMode = .rightPane
        store.agentPaneVisible = true

        let threadA = AgentThreadRecord(
            id: UUID(),
            title: "Active Session",
            modelSelection: ModelSelection(provider: .codex)
        )
        let threadB = AgentThreadRecord(
            id: UUID(),
            title: "Background Session",
            modelSelection: ModelSelection(provider: .codex)
        )
        store.agentWorkspace.threads = [threadA, threadB]
        store.agentWorkspace.selectedThreadID = threadA.id

        let recentCoordinator = AgentServicesCoordinator(
            settings: store.settings,
            systemIdleTimeProvider: FixedIdleProvider(idleSeconds: 5)
        )
        let idleCoordinator = AgentServicesCoordinator(
            settings: store.settings,
            systemIdleTimeProvider: FixedIdleProvider(idleSeconds: 120)
        )

        // 1. Not frontmost app -> should NOT show toast.
        XCTAssertFalse(store.showForegroundTurnCompletedToastIfEligible(
            threadID: threadB.id,
            title: threadB.title,
            viewingIDs: [threadB.id],
            coordinator: recentCoordinator,
            isAppActiveOverride: false,
            windowVisibleOverride: true
        ))
        XCTAssertNil(store.toast)

        // 2. Idle user -> should NOT show toast.
        XCTAssertFalse(store.showForegroundTurnCompletedToastIfEligible(
            threadID: threadB.id,
            title: threadB.title,
            viewingIDs: [threadB.id],
            coordinator: idleCoordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        ))
        XCTAssertNil(store.toast)

        // 3. Actively viewing the completed thread -> should NOT show toast.
        XCTAssertFalse(store.showForegroundTurnCompletedToastIfEligible(
            threadID: threadA.id,
            title: threadA.title,
            viewingIDs: [threadA.id],
            coordinator: recentCoordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        ))
        XCTAssertNil(store.toast)

        // 4. Frontmost + recent input + background thread -> MUST show 5s clickable toast.
        let firstToastID = store.toastID
        XCTAssertTrue(store.showForegroundTurnCompletedToastIfEligible(
            threadID: threadB.id,
            title: threadB.title,
            viewingIDs: [threadB.id],
            coordinator: recentCoordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        ))
        XCTAssertNotNil(store.toast)
        XCTAssertEqual(store.toastDuration, 5.0)
        XCTAssertNotEqual(store.toastID, firstToastID)
        XCTAssertEqual(store.toastAction?.triggersOnBodyTap, true)

        // Cleanup pending timer.
        store.dismissToast()
    }
}
