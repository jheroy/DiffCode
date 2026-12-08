import XCTest
@testable import DifKit

final class SidebarRowRemoteVisibilityTests: XCTestCase {
    func testHiddenByDefaultWhenIdleAndZeroCounts() {
        let state = SidebarRowRemoteVisibility.resolve(
            hovering: false,
            needsAccess: false,
            gitMissing: false,
            behind: 0,
            ahead: 0,
            hasActivity: false
        )
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.showPull)
        XCTAssertFalse(state.showPush)
        XCTAssertFalse(state.showActivity)
        XCTAssertEqual(state.pullCount, 0)
        XCTAssertEqual(state.pushCount, 0)
    }

    func testShowsOnlyPushButtonWithCountWhenAheadAndNotHovering() {
        let state = SidebarRowRemoteVisibility.resolve(
            hovering: false,
            needsAccess: false,
            gitMissing: false,
            behind: 0,
            ahead: 42,
            hasActivity: false
        )
        XCTAssertTrue(state.isVisible)
        XCTAssertFalse(state.showPull)
        XCTAssertTrue(state.showPush)
        XCTAssertFalse(state.showActivity)
        XCTAssertEqual(state.pullCount, 0)
        XCTAssertEqual(state.pushCount, 42)
    }

    func testShowsOnlyPullButtonWithCountWhenBehindAndNotHovering() {
        let state = SidebarRowRemoteVisibility.resolve(
            hovering: false,
            needsAccess: false,
            gitMissing: false,
            behind: 3,
            ahead: 0,
            hasActivity: false
        )
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.showPull)
        XCTAssertFalse(state.showPush)
        XCTAssertFalse(state.showActivity)
        XCTAssertEqual(state.pullCount, 3)
        XCTAssertEqual(state.pushCount, 0)
    }

    func testShowsBothButtonsWithCountsWhenDivergedAndNotHovering() {
        let state = SidebarRowRemoteVisibility.resolve(
            hovering: false,
            needsAccess: false,
            gitMissing: false,
            behind: 5,
            ahead: 12,
            hasActivity: false
        )
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.showPull)
        XCTAssertTrue(state.showPush)
        XCTAssertEqual(state.pullCount, 5)
        XCTAssertEqual(state.pushCount, 12)
    }

    func testShowsBothButtonsWhenHoveringEvenWithZeroCount() {
        let state = SidebarRowRemoteVisibility.resolve(
            hovering: true,
            needsAccess: false,
            gitMissing: false,
            behind: 0,
            ahead: 42,
            hasActivity: false
        )
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.showPull)
        XCTAssertTrue(state.showPush)
        XCTAssertEqual(state.pullCount, 0)
        XCTAssertEqual(state.pushCount, 42)
    }

    func testShowsActivitySpinnerInsteadOfButtonsWhenBusy() {
        let state = SidebarRowRemoteVisibility.resolve(
            hovering: false,
            needsAccess: false,
            gitMissing: false,
            behind: 0,
            ahead: 42,
            hasActivity: true
        )
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.showActivity)
        XCTAssertFalse(state.showPull)
        XCTAssertFalse(state.showPush)
    }

    func testHiddenWhenNeedsAccessOrGitMissing() {
        let noAccess = SidebarRowRemoteVisibility.resolve(
            hovering: true,
            needsAccess: true,
            gitMissing: false,
            behind: 2,
            ahead: 5,
            hasActivity: false
        )
        XCTAssertFalse(noAccess.isVisible)

        let noGit = SidebarRowRemoteVisibility.resolve(
            hovering: true,
            needsAccess: false,
            gitMissing: true,
            behind: 2,
            ahead: 5,
            hasActivity: false
        )
        XCTAssertFalse(noGit.isVisible)
    }

    func testBadgeTextFormatsZeroPositiveAndOverflowCounts() {
        XCTAssertNil(SidebarRowRemoteVisibility.badgeText(for: 0))
        XCTAssertNil(SidebarRowRemoteVisibility.badgeText(for: -3))
        XCTAssertEqual(SidebarRowRemoteVisibility.badgeText(for: 1), "1")
        XCTAssertEqual(SidebarRowRemoteVisibility.badgeText(for: 42), "42")
        XCTAssertEqual(SidebarRowRemoteVisibility.badgeText(for: 99), "99")
        XCTAssertEqual(SidebarRowRemoteVisibility.badgeText(for: 100), "99+")
    }

    @MainActor
    func testSidebarRelativeTimeLabelReturnsConsistentCachedValues() {
        let now = Date()
        let earlier = now.addingTimeInterval(-300)
        let first = SidebarView.relativeTimeLabel(for: earlier, bucket: 0)
        let second = SidebarView.relativeTimeLabel(for: earlier, bucket: 0)
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, second)
    }

    func testMenuSizedNSImageFastCacheReturnsIdenticalImageForSameData() {
        let image = NSImage(size: NSSize(width: 32, height: 32))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 32, height: 32).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            XCTFail("Failed to synthesize test PNG data")
            return
        }

        let first = EntityIconUtils.menuSizedNSImage(from: png, pointSize: 16, cornerRadiusFraction: 0.28, trimTransparentMargins: true)
        let second = EntityIconUtils.menuSizedNSImage(from: png, pointSize: 16, cornerRadiusFraction: 0.28, trimTransparentMargins: true)
        XCTAssertNotNil(first)
        XCTAssertTrue(first === second)
    }
}
