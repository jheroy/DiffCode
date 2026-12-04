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

    func testFixedWindowToggleSkipsAnimatedAgentReflowWhenWidthChanges() {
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
        XCTAssertFalse(
            LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: true,
                isAgentPaneVisible: true,
                isReplaceViewerMode: true,
                isRightPaneWidthConstrained: false
            )
        )
        XCTAssertFalse(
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
}
