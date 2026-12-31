import AppKit
import Foundation
import XCTest
@testable import DifKit

@MainActor
final class StreamingStabilityAndPopoverTests: XCTestCase {
    private final class MockTransientWindow: NSWindow {
        var simulatedVisible: Bool

        init(frame: NSRect, visible: Bool, alpha: CGFloat = 1.0, ignoresMouseEvents: Bool = false) {
            self.simulatedVisible = visible
            super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
            self.alphaValue = alpha
            self.ignoresMouseEvents = ignoresMouseEvents
        }

        override var isVisible: Bool {
            simulatedVisible
        }
    }

    private func makeThread(
        id: UUID = UUID(),
        title: String = "Test Thread",
        origin: AgentThreadOrigin = .chat,
        isRunning: Bool = true,
        turns: [AgentTurnRecord] = []
    ) -> AgentThreadRecord {
        var record = AgentThreadRecord(
            id: id,
            title: title,
            origin: origin,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5")
        )
        record.isRunning = isRunning
        record.turns = turns
        record.latestTurnStatus = turns.last?.status
        return record
    }

    func testStreamingDeltaClassificationSkipsNoOpAndPreservesSidebarIsolation() {
        XCTAssertFalse(AppStore.deltaMutatesTurnRecord(.sessionStarted(sessionID: "s1", metadata: [:])))
        XCTAssertFalse(AppStore.deltaMutatesTurnRecord(.turnCursor(turnID: "t1", assistantMessageID: "m1")))
        XCTAssertFalse(AppStore.deltaMutatesTurnRecord(.slashCommandsUpdated([])))
        XCTAssertFalse(AppStore.deltaMutatesTurnRecord(.subagentChildEvent(
            subagentID: "sub-1",
            childSessionID: nil,
            event: .messageDelta("hi")
        )))

        XCTAssertTrue(AppStore.deltaMutatesTurnRecord(.messageDelta("hello")))
        XCTAssertTrue(AppStore.deltaMutatesTurnRecord(.thinkingDelta("hmm")))
        XCTAssertTrue(AppStore.deltaMutatesTurnRecord(.toolCallStarted(
            id: "c1", title: "Read", kind: "read", input: nil, segmentKey: nil
        )))
        XCTAssertTrue(AppStore.deltaMutatesTurnRecord(.turnFailed("boom")))

        XCTAssertFalse(AppStore.deltaMayAffectSidebarMetadata(.messageDelta("hello")))
        XCTAssertFalse(AppStore.deltaMayAffectSidebarMetadata(.thinkingDelta("hmm")))
        XCTAssertFalse(AppStore.deltaMayAffectSidebarMetadata(.statusNote("working")))
        XCTAssertTrue(AppStore.deltaMayAffectSidebarMetadata(.toolCallStarted(
            id: "c1", title: "Task", kind: "subagent", input: nil, segmentKey: nil
        )))
        XCTAssertTrue(AppStore.deltaMayAffectSidebarMetadata(.toolCallUpdated(
            id: "c1", title: "Task", status: .outputAvailable, input: nil, output: nil
        )))
        XCTAssertTrue(AppStore.deltaMayAffectSidebarMetadata(.turnFailed("boom")))
    }

    func testApplyStreamingTurnDeltasUpdatesTurnInPlaceAndSyncsGroupingAndSidebarPhase() {
        let vm = AgentWorkspaceViewModel()
        let chatTurnID = UUID()
        let chatTurn = AgentTurnRecord(id: chatTurnID, userMessage: "Hi", status: .running)
        let chatThread = makeThread(title: "Chat", origin: .chat, isRunning: true, turns: [chatTurn])

        let groupingTurnID = UUID()
        let groupingTurn = AgentTurnRecord(id: groupingTurnID, userMessage: "Group", status: .running)
        let groupingThread = makeThread(title: "Grouping", origin: .grouping, isRunning: true, turns: [groupingTurn])

        vm.threads = [chatThread, groupingThread]
        XCTAssertEqual(vm.thread(forID: chatThread.id)?.title, "Chat")
        XCTAssertEqual(vm.groupingThreads.map(\.id), [groupingThread.id])
        XCTAssertEqual(vm.sidebarActiveThreads.count, 2)
        XCTAssertEqual(
            vm.sidebarActiveThreads.first(where: { $0.id == chatThread.id })?.dotIndicatorPhase,
            .analyzingMorph
        )

        // Plain markdown streaming updates turn in place without needing a sidebar refresh.
        let applied = vm.applyStreamingTurnDeltas(
            threadID: chatThread.id,
            turnID: chatTurnID,
            mayAffectSidebarMetadata: false
        ) { turn in
            AppStore.applyDelta(.messageDelta("Streaming token"), to: &turn)
        }
        XCTAssertTrue(applied)
        XCTAssertEqual(vm.thread(forID: chatThread.id)?.turns.first?.assistantMarkdown, "Streaming token")
        XCTAssertEqual(vm.groupingThreads.map(\.id), [groupingThread.id])
        XCTAssertEqual(vm.sidebarActiveThreads.count, 2)

        // Tool call start on a running thread transitions dotIndicatorPhase and refreshes sidebar summary.
        let toolApplied = vm.applyStreamingTurnDeltas(
            threadID: chatThread.id,
            turnID: chatTurnID,
            mayAffectSidebarMetadata: true
        ) { turn in
            AppStore.applyDelta(
                .toolCallStarted(id: "tool-1", title: "Read file", kind: "read", input: nil, segmentKey: nil),
                to: &turn
            )
        }
        XCTAssertTrue(toolApplied)
        XCTAssertEqual(
            vm.sidebarActiveThreads.first(where: { $0.id == chatThread.id })?.dotIndicatorPhase,
            .triangleMorph
        )

        // turnFailed delta appends an error item (turn.status stays .running until lifecycle finalization).
        let failedApplied = vm.applyStreamingTurnDeltas(
            threadID: chatThread.id,
            turnID: chatTurnID,
            mayAffectSidebarMetadata: true
        ) { turn in
            AppStore.applyDelta(.turnFailed("error"), to: &turn)
        }
        XCTAssertTrue(failedApplied)
        let mutatedTurn = vm.thread(forID: chatThread.id)?.turns.first
        XCTAssertEqual(mutatedTurn?.status, .running)
        let hasErrorItem = mutatedTurn?.items.contains { item in
            if case .error(let msg) = item.kind {
                return msg == "error"
            }
            return false
        } ?? false
        XCTAssertTrue(hasErrorItem)

        // Streaming delta on a grouping thread updates groupingThreads in-place.
        let groupingApplied = vm.applyStreamingTurnDeltas(
            threadID: groupingThread.id,
            turnID: groupingTurnID,
            mayAffectSidebarMetadata: false
        ) { turn in
            AppStore.applyDelta(.messageDelta("Grouping chunk"), to: &turn)
        }
        XCTAssertTrue(groupingApplied)
        XCTAssertEqual(
            vm.groupingThreads.first(where: { $0.id == groupingThread.id })?.turns.first?.assistantMarkdown,
            "Grouping chunk"
        )
    }

    func testHeaderSnapshotIgnoresSteadyStreamingDeltasButReactsToMetadataAndDraftChanges() {
        let turnID = UUID()
        var initialTurn = AgentTurnRecord(id: turnID, userMessage: "Hello", status: .running)
        _ = initialTurn.apply(delta: .messageDelta("Initial chunk"))
        var thread = makeThread(title: "Session A", isRunning: true, turns: [initialTurn])

        let before = AgentThreadHeaderSnapshot(
            thread: thread,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: true,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false
        )

        // Steady 30Hz markdown streaming deltas must not invalidate the header snapshot.
        _ = thread.turns[0].apply(delta: .messageDelta(" more tokens"))
        let afterStreaming = AgentThreadHeaderSnapshot(
            thread: thread,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: true,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false
        )
        XCTAssertEqual(before, afterStreaming, "Steady streaming body deltas must not invalidate header snapshot")

        // Phase transition into active tool call changes dotIndicatorPhase and must invalidate header snapshot.
        _ = thread.turns[0].apply(delta: .toolCallStarted(
            id: "tool-2", title: "Search", kind: "search", input: nil, segmentKey: nil
        ))
        let afterToolCall = AgentThreadHeaderSnapshot(
            thread: thread,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: true,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false
        )
        XCTAssertNotEqual(afterStreaming, afterToolCall)

        // Unread indicator, pin, and mute changes must invalidate the snapshot immediately.
        thread.hasUnread = true
        let afterUnread = AgentThreadHeaderSnapshot(
            thread: thread,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: true,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false
        )
        XCTAssertNotEqual(afterToolCall, afterUnread)

        thread.isPinned = true
        let afterPin = AgentThreadHeaderSnapshot(
            thread: thread,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: true,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false
        )
        XCTAssertNotEqual(afterUnread, afterPin)

        thread.isMuted = true
        let afterMute = AgentThreadHeaderSnapshot(
            thread: thread,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: true,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false
        )
        XCTAssertNotEqual(afterPin, afterMute)

        // Draft and closed-session states (when thread == nil) must also invalidate the snapshot.
        let draftID1 = UUID()
        let draftID2 = UUID()
        let draftEmpty = AgentThreadHeaderSnapshot(
            thread: nil,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: false,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false,
            activeDraftID: draftID1,
            activeDraftHasUserContent: false,
            activeDraftHeaderTitle: nil,
            hasClosedActiveSession: false
        )
        let draftWithContent = AgentThreadHeaderSnapshot(
            thread: nil,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: false,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false,
            activeDraftID: draftID1,
            activeDraftHasUserContent: true,
            activeDraftHeaderTitle: "New Task",
            hasClosedActiveSession: false
        )
        let draftSwitched = AgentThreadHeaderSnapshot(
            thread: nil,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: false,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false,
            activeDraftID: draftID2,
            activeDraftHasUserContent: true,
            activeDraftHeaderTitle: "New Task",
            hasClosedActiveSession: false
        )
        let closedState = AgentThreadHeaderSnapshot(
            thread: nil,
            layoutMode: .replaceViewer,
            chatWidthMode: .comfortable,
            hasClosePanel: true,
            hasForkHandler: false,
            changedFiles: [],
            changedFilesAIState: AgentChangedFilesAITaskState(),
            showChangedFilesPopover: false,
            activeDraftID: nil,
            activeDraftHasUserContent: false,
            activeDraftHeaderTitle: nil,
            hasClosedActiveSession: true
        )
        XCTAssertNotEqual(draftEmpty, draftWithContent)
        XCTAssertNotEqual(draftWithContent, draftSwitched)
        XCTAssertNotEqual(draftEmpty, closedState)
    }

    func testDelayedHoverTooltipTransientWindowFilterIgnoresNonInteractiveWindows() {
        let tooltipPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 28),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        let visibleInteractive = MockTransientWindow(
            frame: NSRect(x: 100, y: 100, width: 220, height: 180),
            visible: true,
            alpha: 1.0,
            ignoresMouseEvents: false
        )
        let hiddenWindow = MockTransientWindow(
            frame: NSRect(x: 100, y: 100, width: 220, height: 180),
            visible: false,
            alpha: 1.0,
            ignoresMouseEvents: false
        )
        let transparentWindow = MockTransientWindow(
            frame: NSRect(x: 100, y: 100, width: 220, height: 180),
            visible: true,
            alpha: 0.005,
            ignoresMouseEvents: false
        )
        let emptyFrameWindow = MockTransientWindow(
            frame: .zero,
            visible: true,
            alpha: 1.0,
            ignoresMouseEvents: false
        )
        let clickThroughWindow = MockTransientWindow(
            frame: NSRect(x: 100, y: 100, width: 220, height: 180),
            visible: true,
            alpha: 1.0,
            ignoresMouseEvents: true
        )

        XCTAssertTrue(
            DelayedHoverTooltipPresenter.isBlockingTransientWindow(visibleInteractive, ignoring: tooltipPanel)
        )
        XCTAssertFalse(
            DelayedHoverTooltipPresenter.isBlockingTransientWindow(tooltipPanel, ignoring: tooltipPanel)
        )
        XCTAssertFalse(
            DelayedHoverTooltipPresenter.isBlockingTransientWindow(hiddenWindow, ignoring: tooltipPanel)
        )
        XCTAssertFalse(
            DelayedHoverTooltipPresenter.isBlockingTransientWindow(transparentWindow, ignoring: tooltipPanel)
        )
        XCTAssertFalse(
            DelayedHoverTooltipPresenter.isBlockingTransientWindow(emptyFrameWindow, ignoring: tooltipPanel)
        )
        XCTAssertFalse(
            DelayedHoverTooltipPresenter.isBlockingTransientWindow(clickThroughWindow, ignoring: tooltipPanel)
        )
    }
}
