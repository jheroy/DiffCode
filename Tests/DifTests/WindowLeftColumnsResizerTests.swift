import XCTest
@testable import DifKit

final class WindowLeftColumnsResizerTests: XCTestCase {
    private let screenFrame = CGRect(x: 0, y: 25, width: 1728, height: 1092)
    private let minWidth: CGFloat = 880

    func testLeftColumnsStateTotalWidthAndDelta() {
        let none = LeftColumnsState(sidebarVisible: false, projectListVisible: false)
        let sidebarOnly = LeftColumnsState(sidebarVisible: true, projectListVisible: false)
        let listOnly = LeftColumnsState(sidebarVisible: false, projectListVisible: true)
        let both = LeftColumnsState(sidebarVisible: true, projectListVisible: true)

        XCTAssertEqual(none.totalWidth(sidebarWidth: 240, listWidth: 300, gap: 7), 0)
        XCTAssertEqual(sidebarOnly.totalWidth(sidebarWidth: 240, listWidth: 300, gap: 7), 247)
        XCTAssertEqual(listOnly.totalWidth(sidebarWidth: 240, listWidth: 300, gap: 7), 307)
        XCTAssertEqual(both.totalWidth(sidebarWidth: 240, listWidth: 300, gap: 7), 554)

        XCTAssertEqual(
            LeftColumnsWindowGeometry.widthDelta(from: sidebarOnly, to: both, sidebarWidth: 240, listWidth: 300, gap: 7),
            307
        )
        XCTAssertEqual(
            LeftColumnsWindowGeometry.widthDelta(from: both, to: none, sidebarWidth: 240, listWidth: 300, gap: 7),
            -554
        )
        XCTAssertEqual(
            LeftColumnsWindowGeometry.widthDelta(from: none, to: both, sidebarWidth: 240, listWidth: 300, gap: 7),
            554
        )
        XCTAssertEqual(
            LeftColumnsWindowGeometry.widthDelta(from: sidebarOnly, to: listOnly, sidebarWidth: 240, listWidth: 300, gap: 7),
            60
        )
    }

    func testExpandLeftwardFirstAndCollapseBackFromLeft() {
        // Window sits at x=400..1500, leaving 400pt on the left.
        let initial = CGRect(x: 400, y: 120, width: 1100, height: 840)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: initial,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: false
        )
        // Grows directly on the left: origin.x moves 400 -> 153, maxX remains 1500.
        XCTAssertEqual(expanded, CGRect(x: 153, y: 120, width: 1347, height: 840))

        let shrunk = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: expanded!,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        )
        // Collapses back from the left edge: origin.x moves 153 -> 400, maxX remains 1500.
        XCTAssertEqual(shrunk, initial)
    }

    func testExpandNearLeftEdgePushesToMinXThenExpandsRightward() {
        // Only 100pt available on the left (minX = 100, visibleFrame.minX = 0).
        let nearLeft = CGRect(x: 100, y: 120, width: 1000, height: 840)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearLeft,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 307,
            isFullScreen: false
        )
        // Left edge stops at 0 (used 100pt left), remaining 207pt grows rightward (maxX 1100 -> 1307).
        XCTAssertEqual(expanded, CGRect(x: 0, y: 120, width: 1307, height: 840))
    }

    func testExpandFromLeftScreenEdgeGrowsRightward() {
        let atLeftEdge = CGRect(x: 0, y: 120, width: 1000, height: 840)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: atLeftEdge,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 307,
            isFullScreen: false
        )
        XCTAssertEqual(expanded, CGRect(x: 0, y: 120, width: 1307, height: 840))
    }

    func testExpandClampsToScreenWidthWhenAvailableSpaceIsInsufficient() {
        let wide = CGRect(x: 100, y: 120, width: 1550, height: 840)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: wide,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 307,
            isFullScreen: false
        )
        XCTAssertEqual(expanded, CGRect(x: 0, y: 120, width: 1728, height: 840))
    }

    func testDoesNotResizeWhenFullScreenOrFillingScreen() {
        let filled = CGRect(x: 0, y: 25, width: 1728, height: 1092)
        XCTAssertTrue(LeftColumnsWindowGeometry.isWindowFillingScreen(frame: filled, visibleFrame: screenFrame))
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: filled,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: false
        ))
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: filled,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        ))

        let nearlyFilled = CGRect(x: 1, y: 26, width: 1726.5, height: 1090.5)
        XCTAssertTrue(LeftColumnsWindowGeometry.isWindowFillingScreen(frame: nearlyFilled, visibleFrame: screenFrame))
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearlyFilled,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -307,
            isFullScreen: false
        ))

        let windowed = CGRect(x: 400, y: 120, width: 1100, height: 840)
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: windowed,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: true
        ))
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: windowed,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: true
        ))
    }

    func testHorizontallyFullWindowDoesNotExpandFurtherButCanShrinkWhenNotFullHeight() {
        let fullWidthShortHeight = CGRect(x: 0, y: 120, width: 1728, height: 800)

        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: fullWidthShortHeight,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: false
        ))

        let shrunk = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: fullWidthShortHeight,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        )
        XCTAssertEqual(shrunk, CGRect(x: 247, y: 120, width: 1481, height: 800))
    }

    func testShrinkClampsAtMinWidthAndKeepsRightEdgeAnchored() {
        let nearMin = CGRect(x: 120, y: 120, width: 960, height: 840) // maxX = 1080
        let shrunk = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearMin,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        )
        // Actual shrink = 80pt, so origin.x = 200, width = 880, maxX remains 1080.
        XCTAssertEqual(shrunk, CGRect(x: 200, y: 120, width: 880, height: 840))

        let atMin = CGRect(x: 200, y: 120, width: 880, height: 840)
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: atMin,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        ))
    }

    func testSecondaryDisplayNonZeroOrigin() {
        let secondaryScreen = CGRect(x: 1728, y: 0, width: 2560, height: 1415)
        let nearSecondaryLeft = CGRect(x: 1828, y: 100, width: 1080, height: 900)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearSecondaryLeft,
            visibleFrame: secondaryScreen,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: false
        )
        // 100pt left to 1728, remaining 147pt grows rightward.
        XCTAssertEqual(expanded, CGRect(x: 1728, y: 100, width: 1327, height: 900))
    }

    func testResizeAnimationFractionInterpolation() {
        let opening = LeftColumnsResizeAnimation(
            id: UUID(),
            startWindowWidth: 1000,
            targetFrame: CGRect(x: 153, y: 120, width: 1247, height: 840),
            startSidebarFraction: 0,
            targetSidebarFraction: 1,
            startListFraction: 0,
            targetListFraction: 0
        )
        XCTAssertTrue(opening.animatesSidebar)
        XCTAssertFalse(opening.animatesList)
        XCTAssertEqual(opening.sidebarFraction(forWindowWidth: 1000), 0, accuracy: 0.0001)
        XCTAssertEqual(opening.sidebarFraction(forWindowWidth: 1123.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(opening.sidebarFraction(forWindowWidth: 1247), 1, accuracy: 0.0001)

        let closingList = LeftColumnsResizeAnimation(
            id: UUID(),
            startWindowWidth: 1554,
            targetFrame: CGRect(x: 460, y: 120, width: 1247, height: 840),
            startSidebarFraction: 1,
            targetSidebarFraction: 1,
            startListFraction: 1,
            targetListFraction: 0
        )
        XCTAssertFalse(closingList.animatesSidebar)
        XCTAssertTrue(closingList.animatesList)
        XCTAssertEqual(closingList.listFraction(forWindowWidth: 1554), 1, accuracy: 0.0001)
        XCTAssertEqual(closingList.listFraction(forWindowWidth: 1400.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(closingList.listFraction(forWindowWidth: 1247), 0, accuracy: 0.0001)
    }

    func testEffectiveTotalInnerWidthDoesNotDoubleSubtractOuterPadding() {
        XCTAssertEqual(LeftColumnsWindowGeometry.effectiveTotalInnerWidth(proxyWidth: 1346), 1346)
        XCTAssertEqual(LeftColumnsWindowGeometry.effectiveTotalInnerWidth(proxyWidth: -10), 0)
    }

    func testFixedWindowToggleAnimatesConsistentlyWhenAgentPaneIsVisible() {
        XCTAssertTrue(
            LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: true,
                isAgentPaneVisible: false,
                isReplaceViewerMode: true,
                isRightPaneWidthConstrained: true
            )
        )
        XCTAssertTrue(
            LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: true,
                isAgentPaneVisible: true,
                isReplaceViewerMode: false,
                isRightPaneWidthConstrained: false
            )
        )
        XCTAssertTrue(
            LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: true,
                isAgentPaneVisible: true,
                isReplaceViewerMode: true,
                isRightPaneWidthConstrained: false
            )
        )
        XCTAssertTrue(
            LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: true,
                isAgentPaneVisible: true,
                isReplaceViewerMode: false,
                isRightPaneWidthConstrained: true
            )
        )
        XCTAssertFalse(
            LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: false,
                isAgentPaneVisible: true,
                isReplaceViewerMode: false,
                isRightPaneWidthConstrained: false
            )
        )
    }

    func testTimelineViewportWidthChangeKeepsBottomPinned() {
        XCTAssertTrue(
            AgentTimelineScrollView.shouldKeepBottomOnViewportSizeChange(
                previous: CGSize(width: 600, height: 700),
                current: CGSize(width: 580, height: 700)
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.shouldKeepBottomOnViewportSizeChange(
                previous: CGSize(width: 600, height: 700),
                current: CGSize(width: 600, height: 650)
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldKeepBottomOnViewportSizeChange(
                previous: CGSize(width: 600, height: 700),
                current: CGSize(width: 600.2, height: 720)
            )
        )
    }

    @MainActor
    func testLeftSidebarAndMiddleColumnNeverResizeWindowRegardlessOfScreenRatio() {
        let store = AppStore.shared
        let smallWindowFrame = CGRect(x: 320, y: 120, width: 1000, height: 760)
        let smallScreen = CGRect(x: 0, y: 25, width: 1920, height: 1055)

        let transitions: [(LeftColumnsState, LeftColumnsState)] = [
            (LeftColumnsState(sidebarVisible: true, projectListVisible: false), LeftColumnsState(sidebarVisible: true, projectListVisible: true)),
            (LeftColumnsState(sidebarVisible: true, projectListVisible: true), LeftColumnsState(sidebarVisible: true, projectListVisible: false)),
            (LeftColumnsState(sidebarVisible: false, projectListVisible: false), LeftColumnsState(sidebarVisible: false, projectListVisible: true)),
            (LeftColumnsState(sidebarVisible: false, projectListVisible: false), LeftColumnsState(sidebarVisible: true, projectListVisible: false)),
            (LeftColumnsState(sidebarVisible: true, projectListVisible: false), LeftColumnsState(sidebarVisible: false, projectListVisible: false)),
            (LeftColumnsState(sidebarVisible: true, projectListVisible: true), LeftColumnsState(sidebarVisible: false, projectListVisible: false)),
            (LeftColumnsState(sidebarVisible: false, projectListVisible: false), LeftColumnsState(sidebarVisible: true, projectListVisible: true))
        ]
        for (previous, next) in transitions {
            XCTAssertNil(
                store.plannedWindowFrameForLeftColumns(
                    from: previous,
                    to: next,
                    currentFrame: smallWindowFrame,
                    visibleFrame: smallScreen,
                    minWidth: minWidth,
                    isFullScreen: false
                )
            )
        }
    }

    @MainActor
    func testOpeningMiddleColumnPreservesDisplayedMainWindowContent() throws {
        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevListVisible = store.listVisible
        let prevAgentVisible = store.agentPaneVisible
        let prevLayoutMode = store.settings.agentLayoutMode
        let prevExternal = store.externalRequest
        let prevSuppressSync = store.suppressPassiveViewerSync

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("dif-middle-preserve-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("A.swift")
        let fileB = dir.appendingPathComponent("B.swift")
        let fileC = dir.appendingPathComponent("C.swift")
        try "let a = 1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "let b = 2\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "let c = 3\n".write(to: fileC, atomically: true, encoding: .utf8)

        let project = Project(url: dir)
        project.hasLoaded = true
        project.status = RepoStatus(
            branch: "main",
            headOID: "head123",
            changes: [
                FileChange(path: "A.swift", oldPath: nil, kind: .modified),
                FileChange(path: "B.swift", oldPath: nil, kind: .modified)
            ]
        )

        defer {
            store.viewer.clear()
            store.externalRequest = prevExternal
            store.suppressPassiveViewerSync = prevSuppressSync
            store.agentPaneVisible = prevAgentVisible
            store.settings.agentLayoutMode = prevLayoutMode
            store.listVisible = prevListVisible
            store.projects = prevProjects
            store.selectedProjectID = prevSelectedID
            try? fm.removeItem(at: dir)
        }

        store.projects = [project]
        store.selectedProjectID = project.id
        store.listVisible = false

        // 1. Existing plain file in viewer must not be overwritten by openChanges or tab switches.
        store.openFile(in: project, path: "C.swift", line: nil)
        XCTAssertTrue(store.hasDisplayedMainWindowContent)
        XCTAssertEqual(project.browsedPath, "C.swift")
        XCTAssertEqual(store.viewer.request?.path, "C.swift")

        store.openChanges(for: project)
        XCTAssertTrue(store.listVisible)
        XCTAssertEqual(project.tab, .changes)
        XCTAssertNil(project.selectedChangeID)
        XCTAssertEqual(project.browsedPath, "C.swift")
        XCTAssertEqual(store.viewer.request?.path, "C.swift")

        project.treeSelectedID = TreeRow.fileID("A.swift")
        store.setTab(.files)
        XCTAssertEqual(project.tab, .files)
        XCTAssertEqual(project.browsedPath, "C.swift")
        XCTAssertEqual(store.viewer.request?.path, "C.swift")

        store.setTab(.groups)
        XCTAssertEqual(project.tab, .groups)
        XCTAssertEqual(project.browsedPath, "C.swift")

        store.setTab(.log)
        XCTAssertEqual(project.tab, .log)
        XCTAssertEqual(project.browsedPath, "C.swift")
        XCTAssertTrue(project.suppressPassiveLogViewerSync)

        // 2. Agent in replaceViewer main-window mode must remain active when opening middle columns.
        store.viewer.clear()
        project.browsedPath = nil
        store.settings.agentLayoutMode = .replaceViewer
        store.agentPaneVisible = true
        store.lastFocusedContentSurface = .agent
        store.listVisible = false
        project.selectedChangeID = nil
        XCTAssertTrue(store.isAgentReplacingMainViewer)
        XCTAssertTrue(store.hasDisplayedMainWindowContent)

        store.openChanges(for: project)
        XCTAssertTrue(store.isAgentReplacingMainViewer)
        XCTAssertEqual(store.lastFocusedContentSurface, .agent)
        XCTAssertNil(project.selectedChangeID)

        store.focusTree()
        XCTAssertTrue(store.isAgentReplacingMainViewer)
        XCTAssertEqual(project.tab, .files)

        // 3. When main window has no displayed content, openChanges still selects the first change.
        store.agentPaneVisible = false
        store.viewer.clear()
        project.browsedPath = nil
        store.externalRequest = nil
        project.selectedChangeID = nil
        XCTAssertFalse(store.hasDisplayedMainWindowContent)

        store.openChanges(for: project)
        XCTAssertEqual(project.selectedChangeID, ChangeRow.fileID("A.swift"))
    }

    @MainActor
    func testAgentLayoutModeCoverDirectionTracksRightPaneAndReplaceViewerTransitions() {
        let store = AppStore.shared
        let prevMode = store.settings.agentLayoutMode
        let prevVisible = store.agentPaneVisible
        let prevDirection = store.agentLayoutCoverDirection
        defer {
            store.settings.agentLayoutMode = prevMode
            store.agentWorkspace.layoutMode = prevMode
            store.agentPaneVisible = prevVisible
            store.agentLayoutCoverDirection = prevDirection
        }

        store.agentPaneVisible = true
        store.settings.agentLayoutMode = .rightPane
        store.agentWorkspace.layoutMode = .rightPane
        store.agentLayoutCoverDirection = nil

        store.setAgentLayoutMode(.replaceViewer)
        XCTAssertEqual(store.agentLayoutCoverDirection, .toReplaceViewer)
        XCTAssertEqual(store.settings.agentLayoutMode, .replaceViewer)

        store.setAgentLayoutMode(.rightPane)
        XCTAssertEqual(store.agentLayoutCoverDirection, .toRightPane)
        XCTAssertEqual(store.settings.agentLayoutMode, .rightPane)
    }

    @MainActor
    func testOverlayScrollerStaysPinnedToRightEdgeAndSuppressesFlashOnResize() {
        let controller = AlmaWebTimelineController()
        let container = controller.containerView
        container.frame = CGRect(x: 0, y: 0, width: 600, height: 500)
        container.layoutSubtreeIfNeeded()

        // Simulate widening when a sidebar hides (600 -> 1000).
        container.frame = CGRect(x: 0, y: 0, width: 1000, height: 500)
        container.layoutSubtreeIfNeeded()

        let scrollers = container.subviews.compactMap { $0 as? AlmaWebTimelineController.OverlayScrollerView }
        XCTAssertEqual(scrollers.count, 1)
        if let scroller = scrollers.first {
            XCTAssertEqual(scroller.frame.maxX, container.bounds.maxX, accuracy: 0.5)
            scroller.updateMetrics(scrollTop: 400, scrollHeight: 2000, clientHeight: 500, isUserScroll: false)
            XCTAssertNil(scroller.hitTest(NSPoint(x: scroller.bounds.midX, y: scroller.bounds.midY)))
        }
    }
}
