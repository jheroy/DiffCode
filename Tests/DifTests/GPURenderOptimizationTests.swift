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

    @MainActor
    func testWebTimelineControllerBreaksCallbackRetainCycleOnClearForReuseOrDismantle() {
        @MainActor
        final class MockHost {
            let controller = AlmaWebTimelineController()
        }

        weak var weakHost: MockHost?
        weak var weakController: AlmaWebTimelineController?

        autoreleasepool {
            let host = MockHost()
            weakHost = host
            weakController = host.controller

            var cb = AlmaWebTimelineController.Callbacks()
            cb.onOpenURL = { _ in
                _ = host
                return .systemAction
            }
            cb.onLoadEarlierTurns = {
                _ = host
            }
            cb.onScrollMetricsChanged = { _, _, _, _, _, _ in
                _ = host
            }
            host.controller.callbacks = cb
            host.controller.selectionCoordinator.onAskSelection = { _ in
                _ = host
            }

            host.controller.clearForReuseOrDismantle()
            XCTAssertNil(host.controller.webView.navigationDelegate)
            XCTAssertNil(host.controller.selectionCoordinator.documentHostView)
        }

        XCTAssertNil(weakHost, "Callbacks must not retain host after clearForReuseOrDismantle()")
        XCTAssertNil(weakController, "AlmaWebTimelineController must deallocate after clearForReuseOrDismantle()")
    }

    @MainActor
    func testWebMarkdownPreviewControllerBreaksCallbackRetainCycleOnDismantle() {
        @MainActor
        final class MockHost {
            let controller = AlmaWebMarkdownPreviewController()
        }

        weak var weakHost: MockHost?
        weak var weakController: AlmaWebMarkdownPreviewController?

        autoreleasepool {
            let host = MockHost()
            weakHost = host
            weakController = host.controller

            host.controller.onOpenURL = { _ in
                _ = host
                return .systemAction
            }
            host.controller.onExternalSelectionChanged = { _ in
                _ = host
            }
            host.controller.onViewerAskSelection = { _, _ in
                _ = host
            }
            host.controller.onViewerQuoteSelection = { _, _ in
                _ = host
            }
            host.controller.makeDocumentContextMenuItems = {
                _ = host
                return []
            }

            // prepareForHide keeps callbacks intact for pooled slot re-show.
            host.controller.prepareForHide()
            XCTAssertNotNil(weakController)

            // dismantle clears callbacks & delegates so the controller deallocates cleanly.
            host.controller.dismantle()
            XCTAssertNil(host.controller.webView.navigationDelegate)
            XCTAssertEqual(host.controller.webView.alphaValue, 1.0)
        }

        XCTAssertNil(weakHost, "Callbacks must not retain host after dismantle()")
        XCTAssertNil(weakController, "AlmaWebMarkdownPreviewController must deallocate after dismantle()")
    }

    @MainActor
    func testWebControllersIgnoreStaleBlankNavigationOnImmediateReuse() {
        let timeline = AlmaWebTimelineController()
        timeline.clearForReuseOrDismantle()
        // Re-attach delegate as `apply(...)` does before loading real shell HTML.
        timeline.webView.navigationDelegate = timeline
        let staleBlankNav = timeline.webView.loadHTMLString("", baseURL: nil)
        if let staleBlankNav {
            timeline.webView(timeline.webView, didFinish: staleBlankNav)
        }
        // Stale blank navigation must not mark shell ready or dispatch patches.
        timeline.scrollToBottom(animated: false)
        timeline.clearForReuseOrDismantle()
        XCTAssertEqual(timeline.webView.alphaValue, 1.0)

        let preview = AlmaWebMarkdownPreviewController()
        let viewer = ViewerModel()
        let restoreTarget = ViewerModel.MarkdownPreviewScrollState(offsetY: 180, anchorRowIndex: 3, anchorRowDeltaY: 12)
        preview.restoreScrollState(restoreTarget)
        preview.dismantle()
        XCTAssertEqual(preview.webView.alphaValue, 1.0)
        preview.webView.navigationDelegate = preview
        preview.restoreScrollState(restoreTarget)
        let previewStaleNav = preview.webView.loadHTMLString("", baseURL: nil)
        if let previewStaleNav {
            preview.webView(preview.webView, didFinish: previewStaleNav)
        }
        // If stale blank nav were accepted, `revealWebView()` would immediately unhide alphaValue to 1.
        XCTAssertEqual(preview.webView.alphaValue, 0.0)
        _ = viewer
        preview.dismantle()
        XCTAssertEqual(preview.webView.alphaValue, 1.0)
    }

    @MainActor
    func testConicFlowBorderViewConfiguresGPUConicGradientLayersAndLifecycle() {
        weak var weakView: AlmaConicFlowBorderView.ConicBorderNSView?
        autoreleasepool {
            let nsView = AlmaConicFlowBorderView.ConicBorderNSView(frame: CGRect(x: 0, y: 0, width: 600, height: 80))
            weakView = nsView
            nsView.apply(cornerRadius: 16, isDark: true, isPaused: false)
            nsView.layout()

            let gradientLayers = nsView.layer?.sublayers?.compactMap { $0 as? CAGradientLayer } ?? []
            XCTAssertEqual(gradientLayers.count, 2)
            for layer in gradientLayers {
                XCTAssertEqual(layer.type, .conic)
                XCTAssertNotNil(layer.mask as? CAShapeLayer)
                XCTAssertEqual(layer.locations?.count, 7)
            }

            // Tiny transient bounds should not produce invalid CGRect.null paths.
            nsView.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
            nsView.layout()

            nsView.apply(cornerRadius: 16, isDark: false, isPaused: true)
            nsView.dismantle()
        }
        XCTAssertNil(weakView, "ConicBorderNSView must deallocate after dismantle()")
    }

    func testUnitSpacePerimeterAngleEliminatesAspectRatioSquashing() {
        let wideSize = CGSize(width: 600, height: 80)
        let cornerRadius: CGFloat = 16
        let (startAngle, locations) = AlmaComposerFlowPerimeter.unitSpaceGradientStopLocations(
            tailStartProgress: 0.0,
            arcOffsets: [0.09, 0.17, 0.24, 0.285, 0.36],
            size: wideSize,
            cornerRadius: cornerRadius
        )
        XCTAssertEqual(locations.count, 5)
        for i in 1..<locations.count {
            XCTAssertGreaterThan(locations[i], locations[i - 1])
        }
        // Top-right corner in unit space is near -45 deg (-pi/4), unlike pixel-space (-7.8 deg).
        let topCornerAngle = AlmaComposerFlowPerimeter.unitSpacePolarAngleRadians(
            progress: 0.42,
            size: wideSize,
            cornerRadius: cornerRadius
        )
        XCTAssertTrue(startAngle.isFinite)
        XCTAssertGreaterThan(abs(topCornerAngle), 0.7)
    }

    @MainActor
    func testScrollGateCallbackClearBreaksTimelineHostRetainCycle() {
        @MainActor
        final class MockScrollBodyHost {
            let scrollGate = AlmaScrollInteractionGate()
            let webTimelineController = AlmaWebTimelineController()
        }

        weak var weakHost: MockScrollBodyHost?
        weak var weakGate: AlmaScrollInteractionGate?
        weak var weakController: AlmaWebTimelineController?

        autoreleasepool {
            let host = MockScrollBodyHost()
            weakHost = host
            weakGate = host.scrollGate
            weakController = host.webTimelineController

            host.scrollGate.onScrollBegan = {
                _ = host
            }
            host.scrollGate.onScrollSettled = {
                _ = host
            }

            host.scrollGate.onScrollBegan = nil
            host.scrollGate.onScrollSettled = nil
            host.scrollGate.resetImmediately()
            host.webTimelineController.clearForReuseOrDismantle()
        }

        XCTAssertNil(weakHost, "Scroll body host must not be retained by scrollGate callbacks")
        XCTAssertNil(weakGate, "AlmaScrollInteractionGate must deallocate")
        XCTAssertNil(weakController, "AlmaWebTimelineController must deallocate")
    }

    @MainActor
    func testPanelLiquidGlassDefaultsTrueAndPersistsClassicSolidChoice() {
        let suiteName = "dif.test.panel.glass.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertTrue(initial.panelLiquidGlass)

        initial.panelLiquidGlass = false
        initial.save()
        XCTAssertEqual(defaults.object(forKey: "panelLiquidGlass") as? Bool, false)

        let reloaded = Settings(defaults: defaults)
        XCTAssertFalse(reloaded.panelLiquidGlass)

        reloaded.panelLiquidGlass = true
        reloaded.save()
        XCTAssertEqual(defaults.object(forKey: "panelLiquidGlass") as? Bool, true)

        let restored = Settings(defaults: defaults)
        XCTAssertTrue(restored.panelLiquidGlass)
    }

    @MainActor
    func testWindowGlassStateSwitchesBetweenLiquidGlassAndClassicSolid() {
        let store = AppStore.shared
        let settings = store.settings
        let defaults = UserDefaults.standard
        let hadSavedPanelGlass = defaults.object(forKey: "panelLiquidGlass")
        let hadSavedKeepGlass = defaults.object(forKey: "keepGlassWhenInactive")
        let originalWindow = store.window
        let originalEffectView = store.mainWindowEffectView
        let originalPanelGlass = settings.panelLiquidGlass
        let originalKeepGlass = settings.keepGlassWhenInactive
        defer {
            store.window = originalWindow
            store.mainWindowEffectView = originalEffectView
            settings.panelLiquidGlass = originalPanelGlass
            settings.keepGlassWhenInactive = originalKeepGlass
            if let hadSavedPanelGlass {
                defaults.set(hadSavedPanelGlass, forKey: "panelLiquidGlass")
            } else {
                defaults.removeObject(forKey: "panelLiquidGlass")
            }
            if let hadSavedKeepGlass {
                defaults.set(hadSavedKeepGlass, forKey: "keepGlassWhenInactive")
            } else {
                defaults.removeObject(forKey: "keepGlassWhenInactive")
            }
            store.applyWindowGlassState()
        }

        let window = TitlebarWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        window.contentView?.addSubview(effect)
        store.window = window
        store.mainWindowEffectView = effect

        // Default Liquid Glass with unfocused glass OFF -> followsWindowActiveState
        settings.panelLiquidGlass = true
        settings.keepGlassWhenInactive = false
        store.applyWindowGlassState()
        XCTAssertFalse(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .clear)
        XCTAssertFalse(effect.isHidden)
        XCTAssertEqual(effect.state, .followsWindowActiveState)
        XCTAssertFalse(window.keepActiveGlassAppearance)

        // Liquid Glass with unfocused glass ON -> active
        settings.keepGlassWhenInactive = true
        store.applyWindowGlassState()
        XCTAssertFalse(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .clear)
        XCTAssertFalse(effect.isHidden)
        XCTAssertEqual(effect.state, .active)
        XCTAssertTrue(window.keepActiveGlassAppearance)

        // Classic Solid -> opaque window with Palette.islandFrame, hidden inactive effect
        settings.panelLiquidGlass = false
        store.applyWindowGlassState()
        XCTAssertTrue(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, Palette.islandFrame)
        XCTAssertTrue(effect.isHidden)
        XCTAssertEqual(effect.state, .inactive)
        XCTAssertFalse(window.keepActiveGlassAppearance)
    }
}
