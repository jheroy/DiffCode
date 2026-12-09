import AppKit
import Foundation
import XCTest
@testable import DifKit

final class GPURenderOptimizationTests: XCTestCase {
    @MainActor
    func testKeepGlassWhenInactiveDefaultsFalseAndMigratesLegacyTrueOnce() {
        let suiteName = "dif.test.gpu.glass.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Simulate a legacy installation that had `keepGlassWhenInactive = true` persisted before migration.
        defaults.set(true, forKey: "keepGlassWhenInactive")

        let firstLaunch = Settings(defaults: defaults)
        XCTAssertFalse(firstLaunch.keepGlassWhenInactive)
        XCTAssertTrue(defaults.bool(forKey: Settings.keepGlassWhenInactiveDefaultV2MigratedKey))
        XCTAssertFalse(defaults.bool(forKey: "keepGlassWhenInactive"))

        // If the user explicitly re-enables it after migration, subsequent launches preserve `true`.
        firstLaunch.keepGlassWhenInactive = true
        firstLaunch.save()
        XCTAssertTrue(defaults.bool(forKey: "keepGlassWhenInactive"))

        let secondLaunch = Settings(defaults: defaults)
        XCTAssertTrue(secondLaunch.keepGlassWhenInactive)
    }

    @MainActor
    func testTitlebarWindowDefaultsToUnfocusedGlassDegradation() {
        let window = TitlebarWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        XCTAssertFalse(window.keepActiveGlassAppearance)
        XCTAssertEqual(window.hasKeyAppearance(), window.isKeyWindow)
        XCTAssertEqual(window._hasActiveAppearance(), window.isKeyWindow || window.isMainWindow)

        window.keepActiveGlassAppearance = true
        XCTAssertTrue(window.hasKeyAppearance())
        XCTAssertTrue(window._hasActiveAppearance())
    }

    func testHostVisibilityPolicyPausesWhenAppInactiveOrWindowOccluded() {
        // Active foreground window, visible & unhidden -> animations run.
        XCTAssertTrue(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: true
            )
        )

        // Switching to another app while unfocused glass is OFF (`pauseWhenAppInactive == true`) -> animations pause.
        XCTAssertFalse(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: false,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: true,
                pauseWhenAppInactive: true
            )
        )

        // Switching to another app while unfocused glass is ON (`pauseWhenAppInactive == false`) -> visible window keeps animating.
        XCTAssertTrue(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: false,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: true,
                pauseWhenAppInactive: false
            )
        )

        // Even with unfocused glass ON, occluded/minimized windows still pause.
        XCTAssertFalse(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: false,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: false,
                pauseWhenAppInactive: false
            )
        )

        // Hidden pooled slot or occluded window -> animations pause.
        XCTAssertFalse(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: true,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: true
            )
        )
        XCTAssertFalse(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: false
            )
        )

        // Detached from window after having been attached -> animations pause.
        XCTAssertFalse(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: false,
                hasBeenAttachedToWindow: true,
                windowIsVisible: false
            )
        )

        // Headless test environment (`appIsRunning == false`) stays visible when not hidden.
        XCTAssertTrue(
            AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: false,
                appIsActive: false,
                appIsHidden: false,
                viewIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                hasBeenAttachedToWindow: true,
                windowIsVisible: true
            )
        )
    }

    @MainActor
    func testWebTimelineSuspensionCoversPooledHiddenSlotsAndBackgroundWindows() {
        // Active foreground visible slot -> running (not suspended).
        XCTAssertFalse(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                windowIsVisible: true
            )
        )

        // Pooled inactive slot (`isSlotVisible == false`) -> suspended.
        XCTAssertTrue(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: false,
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                windowIsVisible: true
            )
        )

        // Hidden AppKit hosting ancestor -> suspended.
        XCTAssertTrue(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: true,
                hasWindow: true,
                windowIsVisible: true
            )
        )

        // App inactive in background while unfocused glass is OFF -> suspended.
        XCTAssertTrue(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: false,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                windowIsVisible: true,
                pauseWhenAppInactive: true
            )
        )

        // App inactive in background while unfocused glass is ON -> stays live when window is visible.
        XCTAssertFalse(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: false,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                windowIsVisible: true,
                pauseWhenAppInactive: false
            )
        )

        // Even with unfocused glass ON, hidden/occluded/pooled slots still suspend.
        XCTAssertTrue(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: false,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                windowIsVisible: false,
                pauseWhenAppInactive: false
            )
        )

        // Window occluded/minimized -> suspended.
        XCTAssertTrue(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: true,
                windowIsVisible: false
            )
        )

        // Detached from window -> suspended.
        XCTAssertTrue(
            AlmaWebTimelineController.resolveSuspendedState(
                isSlotVisible: true,
                appIsRunning: true,
                appIsActive: true,
                appIsHidden: false,
                containerIsHiddenOrHasHiddenAncestor: false,
                hasWindow: false,
                windowIsVisible: false
            )
        )
    }
}
