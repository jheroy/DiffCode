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

    func testExpandAndShrinkRightWithPlentyOfSpace() {
        let initial = CGRect(x: 120, y: 120, width: 1100, height: 840)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: initial,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: false
        )
        XCTAssertEqual(expanded, CGRect(x: 120, y: 120, width: 1347, height: 840))

        let shrunk = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: expanded!,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        )
        XCTAssertEqual(shrunk, initial)
    }

    func testExpandNearRightEdgeShiftsOriginLeftToKeepPanelWidths() {
        // Window right edge is at 1700 (only 28pt to visibleFrame.maxX = 1728).
        let nearRight = CGRect(x: 700, y: 120, width: 1000, height: 840)

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearRight,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: 307,
            isFullScreen: false
        )
        // New width = 1307, maxX = 1728 -> origin.x = 1728 - 1307 = 421.
        XCTAssertEqual(expanded, CGRect(x: 421, y: 120, width: 1307, height: 840))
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

        // Within 2pt tolerance still counts as filling screen.
        let nearlyFilled = CGRect(x: 1, y: 26, width: 1726.5, height: 1090.5)
        XCTAssertTrue(LeftColumnsWindowGeometry.isWindowFillingScreen(frame: nearlyFilled, visibleFrame: screenFrame))
        XCTAssertNil(LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearlyFilled,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -307,
            isFullScreen: false
        ))

        // Native full screen never resizes even if dimensions differ.
        let windowed = CGRect(x: 120, y: 120, width: 1100, height: 840)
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
        XCTAssertEqual(shrunk, CGRect(x: 0, y: 120, width: 1481, height: 800))
    }

    func testShrinkClampsAtMinWidthAndSkipsWhenAlreadyAtMinWidth() {
        let nearMin = CGRect(x: 120, y: 120, width: 960, height: 840)
        let shrunk = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearMin,
            visibleFrame: screenFrame,
            minWidth: minWidth,
            widthDelta: -247,
            isFullScreen: false
        )
        XCTAssertEqual(shrunk, CGRect(x: 120, y: 120, width: 880, height: 840))

        let atMin = CGRect(x: 120, y: 120, width: 880, height: 840)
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
        let nearSecondaryRight = CGRect(x: 3200, y: 100, width: 1080, height: 900) // maxX = 4280, right edge = 4288

        let expanded = LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: nearSecondaryRight,
            visibleFrame: secondaryScreen,
            minWidth: minWidth,
            widthDelta: 247,
            isFullScreen: false
        )
        // 4288 - (1080 + 247) = 2961
        XCTAssertEqual(expanded, CGRect(x: 2961, y: 100, width: 1327, height: 900))
    }
}
