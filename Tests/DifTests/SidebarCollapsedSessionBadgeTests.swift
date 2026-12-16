import XCTest
@testable import DifKit

final class SidebarCollapsedSessionBadgeTests: XCTestCase {
    private func makeSummary(
        id: UUID = UUID(),
        title: String = "Session",
        origin: AgentThreadOrigin = .chat,
        parentThreadID: UUID? = nil,
        isRunning: Bool = false,
        hasUnread: Bool = false,
        latestTurnStatus: AgentTurnStatus? = nil,
        pendingInputKind: AgentThreadPendingInputKind? = nil,
        runStallLevel: AgentRunStallLevel = .healthy,
        subagentStatus: AgentSubagentStatus? = nil
    ) -> (AgentThreadRecord, SidebarThreadSummary) {
        let meta: AgentSubagentMetadata? = origin == .subagent
            ? AgentSubagentMetadata(
                providerSubagentID: "sub-\(id.uuidString.prefix(6))",
                role: "worker",
                status: subagentStatus ?? (isRunning ? .running : .completed)
            )
            : nil
        var record = AgentThreadRecord(
            id: id,
            title: title,
            origin: origin,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet"),
            isRunning: isRunning,
            latestTurnStatus: latestTurnStatus,
            parentThreadID: parentThreadID,
            subagentMetadata: meta
        )
        record.hasUnread = hasUnread
        if let pendingInputKind {
            record.isBodyHydrated = false
            record.indexedPendingInputKind = pendingInputKind
        }
        let summary = SidebarThreadSummary(from: record, runStallLevel: runStallLevel)
        return (record, summary)
    }

    func testIdleWhenAllSessionsCompletedAndRead() {
        let (_, s1) = makeSummary(latestTurnStatus: .completed)
        let (_, s2) = makeSummary(latestTurnStatus: nil)
        let state = SidebarCollapsedSessionBadgeState.resolve(threads: [s1, s2], childThreadsByParent: [:])
        XCTAssertEqual(state, .idle)
    }

    func testUnreadWhenSessionNewlyFinished() {
        let (_, idle) = makeSummary(latestTurnStatus: .completed)
        let (_, unread) = makeSummary(hasUnread: true, latestTurnStatus: .completed)
        let state = SidebarCollapsedSessionBadgeState.resolve(threads: [idle, unread], childThreadsByParent: [:])
        XCTAssertEqual(state, .unread)
    }

    func testRunningTakesPrecedenceOverUnreadAndPicksWorstStallLevel() {
        let (_, unread) = makeSummary(hasUnread: true, latestTurnStatus: .completed)
        let (_, healthy) = makeSummary(isRunning: true, runStallLevel: .healthy)
        let (_, silent) = makeSummary(isRunning: true, runStallLevel: .silent)
        let (_, stalled) = makeSummary(isRunning: true, runStallLevel: .suspectedStall)

        let state1 = SidebarCollapsedSessionBadgeState.resolve(threads: [unread, healthy, silent], childThreadsByParent: [:])
        XCTAssertEqual(state1, .running(phase: silent.dotIndicatorPhase, stallLevel: .silent))

        let state2 = SidebarCollapsedSessionBadgeState.resolve(threads: [healthy, stalled, silent], childThreadsByParent: [:])
        XCTAssertEqual(state2, .running(phase: stalled.dotIndicatorPhase, stallLevel: .suspectedStall))
    }

    func testUnreadFailedTakesPrecedenceOverRunningAndUnread() {
        let (_, running) = makeSummary(isRunning: true)
        let (_, unread) = makeSummary(hasUnread: true, latestTurnStatus: .completed)
        let (_, unreadFailed) = makeSummary(hasUnread: true, latestTurnStatus: .failed("error"))
        let state = SidebarCollapsedSessionBadgeState.resolve(
            threads: [running, unread, unreadFailed],
            childThreadsByParent: [:]
        )
        XCTAssertEqual(state, .failed)
    }

    func testReadHistoricalFailureDoesNotLockRedOrMaskRunning() {
        let (_, readFailed) = makeSummary(hasUnread: false, latestTurnStatus: .failed("old error"))
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [readFailed], childThreadsByParent: [:]),
            .idle
        )

        let (_, running) = makeSummary(isRunning: true, runStallLevel: .suspectedStall)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [readFailed, running], childThreadsByParent: [:]),
            .running(phase: running.dotIndicatorPhase, stallLevel: .suspectedStall)
        )

        let (_, unread) = makeSummary(hasUnread: true, latestTurnStatus: .completed)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [readFailed, unread], childThreadsByParent: [:]),
            .unread
        )
    }

    func testApprovalAndQuestionPrecedence() {
        let (_, unreadFailed) = makeSummary(hasUnread: true, latestTurnStatus: .failed("error"))
        let (_, waitingTurn) = makeSummary(latestTurnStatus: .waitingApproval)
        let (_, approval) = makeSummary(pendingInputKind: .approval)
        let (_, question) = makeSummary(pendingInputKind: .question)

        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [unreadFailed, waitingTurn], childThreadsByParent: [:]),
            .pendingApproval
        )
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [unreadFailed, approval], childThreadsByParent: [:]),
            .pendingApproval
        )
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(threads: [unreadFailed, approval, question], childThreadsByParent: [:]),
            .pendingQuestion
        )
    }

    func testChildThreadStatusesPropagateToCollapsedBadge() {
        let (parentRec, parent) = makeSummary(latestTurnStatus: .completed)

        // Historical read failed subagent must NOT pollute a completed parent
        let (readFailedChildRec, _) = makeSummary(
            origin: .subagent,
            parentThreadID: parentRec.id,
            hasUnread: false,
            latestTurnStatus: .failed("old child error"),
            subagentStatus: .failed
        )
        let readFailedChild = SidebarChildThreadItem(from: readFailedChildRec, parentThreadID: parentRec.id)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(
                threads: [parent],
                childThreadsByParent: [parentRec.id: [readFailedChild]]
            ),
            .idle
        )

        // Unread completed child -> .unread
        let (unreadChildRec, _) = makeSummary(
            origin: .subagent,
            parentThreadID: parentRec.id,
            hasUnread: true,
            latestTurnStatus: .completed,
            subagentStatus: .completed
        )
        let unreadChild = SidebarChildThreadItem(from: unreadChildRec, parentThreadID: parentRec.id)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(
                threads: [parent],
                childThreadsByParent: [parentRec.id: [readFailedChild, unreadChild]]
            ),
            .unread
        )

        // Unread failed child -> .failed (also via latestTurnStatus.isFailed even if subagentStatus != .failed)
        let (unreadFailedChildRec, _) = makeSummary(
            origin: .subagent,
            parentThreadID: parentRec.id,
            hasUnread: true,
            latestTurnStatus: .failed("child failed"),
            subagentStatus: .failed
        )
        let unreadFailedChild = SidebarChildThreadItem(from: unreadFailedChildRec, parentThreadID: parentRec.id)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(
                threads: [parent],
                childThreadsByParent: [parentRec.id: [unreadChild, unreadFailedChild]]
            ),
            .failed
        )

        // Child waitingApproval via latestTurnStatus -> .pendingApproval
        let (waitingChildRec, _) = makeSummary(
            origin: .subagent,
            parentThreadID: parentRec.id,
            latestTurnStatus: .waitingApproval,
            subagentStatus: .waiting
        )
        let waitingChild = SidebarChildThreadItem(from: waitingChildRec, parentThreadID: parentRec.id)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(
                threads: [parent],
                childThreadsByParent: [parentRec.id: [unreadFailedChild, waitingChild]]
            ),
            .pendingApproval
        )

        // Child pending question -> .pendingQuestion
        let (questionChildRec, _) = makeSummary(
            origin: .subagent,
            parentThreadID: parentRec.id,
            isRunning: true,
            pendingInputKind: .question,
            subagentStatus: .waiting
        )
        let questionChild = SidebarChildThreadItem(from: questionChildRec, parentThreadID: parentRec.id)
        XCTAssertEqual(
            SidebarCollapsedSessionBadgeState.resolve(
                threads: [parent],
                childThreadsByParent: [parentRec.id: [waitingChild, questionChild]]
            ),
            .pendingQuestion
        )
    }
}
