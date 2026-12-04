import AppKit
import CoreGraphics
import SwiftUI

/// Snapshot of which left-side workspace columns (`SidebarView` and `ProjectPanel`) are actually rendered.
struct LeftColumnsState: Equatable, Sendable {
    var sidebarVisible: Bool
    var projectListVisible: Bool

    func totalWidth(sidebarWidth: Double, listWidth: Double, gap: Double) -> Double {
        (sidebarVisible ? sidebarWidth + gap : 0) + (projectListVisible ? listWidth + gap : 0)
    }
}

/// Active window-synchronized open/close animation state for the left columns (`SidebarView` and `ProjectPanel`).
struct LeftColumnsResizeAnimation: Equatable, Sendable {
    let id: UUID
    let startWindowWidth: CGFloat
    let targetFrame: CGRect
    let startSidebarFraction: Double
    let targetSidebarFraction: Double
    let startListFraction: Double
    let targetListFraction: Double

    var animatesSidebar: Bool {
        abs(targetSidebarFraction - startSidebarFraction) > 0.001
    }

    var animatesList: Bool {
        abs(targetListFraction - startListFraction) > 0.001
    }

    func progress(forWindowWidth currentWidth: CGFloat) -> Double {
        let span = targetFrame.width - startWindowWidth
        guard abs(span) >= 0.5 else { return 1 }
        return min(1, max(0, Double((currentWidth - startWindowWidth) / span)))
    }

    func sidebarFraction(forWindowWidth currentWidth: CGFloat) -> Double {
        guard animatesSidebar else { return targetSidebarFraction }
        let t = progress(forWindowWidth: currentWidth)
        return startSidebarFraction + (targetSidebarFraction - startSidebarFraction) * t
    }

    func listFraction(forWindowWidth currentWidth: CGFloat) -> Double {
        guard animatesList else { return targetListFraction }
        let t = progress(forWindowWidth: currentWidth)
        return startListFraction + (targetListFraction - startListFraction) * t
    }
}

/// Pure geometry calculator for resizing the main window horizontally when left columns open or close.
enum LeftColumnsWindowGeometry {
    /// Tolerance in points when comparing window dimensions to `screenVisibleFrame` for filled-screen detection.
    static let screenFillTolerance: CGFloat = 2.0

    /// Duration in seconds for synchronized window + column open/close animation.
    static let animationDuration: TimeInterval = 0.2

    /// Returns true when the window already fills `visibleFrame` (both width and height within tolerance),
    /// meaning the window is maximized/filled on screen and should not change size when panels toggle.
    static func isWindowFillingScreen(
        frame: CGRect,
        visibleFrame: CGRect,
        tolerance: CGFloat = screenFillTolerance
    ) -> Bool {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return false }
        return frame.width >= visibleFrame.width - tolerance
            && frame.height >= visibleFrame.height - tolerance
    }

    /// Returns the inner horizontal width available inside `RootView`'s padded `GeometryReader`.
    /// Note: `.padding(IslandStyle.outerPadding)` is applied outside `GeometryReader`, so `proxyWidth`
    /// already excludes outer padding and must not subtract it a second time.
    nonisolated static func effectiveTotalInnerWidth(proxyWidth: Double) -> Double {
        max(0.0, proxyWidth)
    }

    /// Returns whether a fixed-window column toggle (where the NSWindow cannot resize) should run an animated
    /// SwiftUI transition, avoiding multi-frame Markdown reflow when the Agent conversation pane width changes.
    nonisolated static func shouldAnimateFixedWindowToggle(
        animateIfWindowFixed: Bool,
        isAgentPaneVisible: Bool,
        isReplaceViewerMode: Bool,
        isRightPaneWidthConstrained: Bool
    ) -> Bool {
        guard animateIfWindowFixed else { return false }
        guard isAgentPaneVisible else { return true }
        return !isReplaceViewerMode && !isRightPaneWidthConstrained
    }

    /// Computes the horizontal width delta needed when transitioning between `previous` and `next`.
    /// Positive means columns were added (window should widen); negative means columns were removed (window should narrow).
    static func widthDelta(
        from previous: LeftColumnsState,
        to next: LeftColumnsState,
        sidebarWidth: Double,
        listWidth: Double,
        gap: Double
    ) -> CGFloat {
        let before = previous.totalWidth(sidebarWidth: sidebarWidth, listWidth: listWidth, gap: gap)
        let after = next.totalWidth(sidebarWidth: sidebarWidth, listWidth: listWidth, gap: gap)
        return CGFloat(after - before)
    }

    /// Computes the adjusted window frame for a horizontal `widthDelta`, or `nil` when no resize should occur.
    ///
    /// Rules:
    /// - Skips resizing when `isFullScreen` is true, `abs(widthDelta) < 0.5`, or the window already fills `visibleFrame`.
    /// - When expanding (`widthDelta > 0`):
    ///   - Skips if horizontal space on screen is already exhausted (`frame.width >= visibleFrame.width - tolerance`).
    ///   - Grows leftward first (`origin.x` shifts left toward `visibleFrame.minX`, keeping `maxX` and center/right panes stationary).
    ///     This makes the left sidebar grow directly on the left, and makes the middle column push the left sidebar leftward.
    ///   - Once the left edge reaches `visibleFrame.minX`, any remaining expansion grows rightward up to `visibleFrame.maxX`.
    /// - When shrinking (`widthDelta < 0`):
    ///   - Collapses from the left edge (`origin.x` moves right by the shrunk amount so `maxX` and center/right panes stay stationary),
    ///     clamped at `min(minWidth, frame.width)`.
    static func adjustedWindowFrame(
        currentFrame frame: CGRect,
        visibleFrame: CGRect,
        minWidth: CGFloat,
        widthDelta: CGFloat,
        isFullScreen: Bool
    ) -> CGRect? {
        guard !isFullScreen else { return nil }
        guard abs(widthDelta) >= 0.5 else { return nil }
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return nil }
        guard !isWindowFillingScreen(frame: frame, visibleFrame: visibleFrame) else { return nil }

        if widthDelta > 0 {
            guard frame.width < visibleFrame.width - screenFillTolerance else { return nil }
            let maxWidth = max(frame.width, visibleFrame.width)
            let targetWidth = min(maxWidth, frame.width + widthDelta)
            let actualDelta = targetWidth - frame.width
            guard actualDelta >= 0.5 else { return nil }

            let leftAvailable = max(0, frame.minX - visibleFrame.minX)
            let leftShift = min(actualDelta, leftAvailable)
            var newOriginX = frame.minX - leftShift
            if newOriginX + targetWidth > visibleFrame.maxX {
                let overflow = (newOriginX + targetWidth) - visibleFrame.maxX
                let extraLeftShift = max(0, newOriginX - visibleFrame.minX)
                newOriginX -= min(overflow, extraLeftShift)
            }
            return CGRect(x: newOriginX, y: frame.origin.y, width: targetWidth, height: frame.height)
        } else {
            let shrinkAmount = -widthDelta
            let effectiveMinWidth = min(minWidth, frame.width)
            let targetWidth = max(effectiveMinWidth, frame.width - shrinkAmount)
            let actualShrink = frame.width - targetWidth
            guard actualShrink >= 0.5 else { return nil }
            let newOriginX = frame.minX + actualShrink
            return CGRect(x: newOriginX, y: frame.origin.y, width: targetWidth, height: frame.height)
        }
    }
}

extension AppStore {
    /// Whether `ProjectPanel` (the middle Changes/Graph/Files/Log column) is currently rendered by `RootView`.
    var isProjectListShown: Bool {
        !gitMissing && (currentProject.map { !$0.needsAccess && listVisible } ?? false)
    }

    var currentLeftColumnsState: LeftColumnsState {
        LeftColumnsState(sidebarVisible: sidebarVisible, projectListVisible: isProjectListShown)
    }

    /// Synchronizes the baseline used to compute subsequent left-column width deltas without resizing the window.
    func syncLeftColumnsBaseline() {
        lastSyncedLeftColumnsState = currentLeftColumnsState
    }

    /// Computes the target main-window frame for a transition between two left-column states, or `nil` if no resize applies.
    func plannedWindowFrameForLeftColumns(
        from previous: LeftColumnsState,
        to next: LeftColumnsState,
        currentFrame: CGRect,
        visibleFrame: CGRect,
        minWidth: CGFloat,
        isFullScreen: Bool
    ) -> CGRect? {
        let delta = LeftColumnsWindowGeometry.widthDelta(
            from: previous,
            to: next,
            sidebarWidth: settings.sidebarWidth,
            listWidth: settings.listWidth,
            gap: Double(IslandStyle.gap)
        )
        return LeftColumnsWindowGeometry.adjustedWindowFrame(
            currentFrame: currentFrame,
            visibleFrame: visibleFrame,
            minWidth: minWidth,
            widthDelta: delta,
            isFullScreen: isFullScreen
        )
    }

    private func plannedMainWindowFrameForLeftColumns(
        from previous: LeftColumnsState,
        to next: LeftColumnsState,
        baseFrame: CGRect? = nil
    ) -> CGRect? {
        guard let window,
              !window.isMiniaturized,
              let screen = window.screen ?? NSScreen.main else { return nil }
        let nativeFullScreen = isFullScreen || isTransitioningFullScreen || window.styleMask.contains(.fullScreen)
        return plannedWindowFrameForLeftColumns(
            from: previous,
            to: next,
            currentFrame: baseFrame ?? window.frame,
            visibleFrame: screen.visibleFrame,
            minWidth: window.minSize.width,
            isFullScreen: nativeFullScreen
        )
    }

    private func applyMainWindowFrameImmediately(_ targetFrame: CGRect) {
        guard let window else { return }
        leftColumnsAnimation = nil
        window.setFrame(targetFrame, display: false, animate: false)
        window.contentView?.needsLayout = true
        window.viewsNeedDisplay = true
    }

    private func startMainWindowFrameAnimation(
        to targetFrame: CGRect,
        animID: UUID
    ) {
        // Defer starting the wall-clock animation until the current turn's SwiftUI mount/layout
        // (and any caller follow-ups like syncViewer/loadTree) finish, so opening and closing
        // animate over the same full 0.2s duration instead of losing frames to initial mount cost.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.leftColumnsAnimation?.id == animID,
                  let window = self.window else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = LeftColumnsWindowGeometry.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = false
                window.animator().setFrame(targetFrame, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.leftColumnsAnimation?.id == animID else { return }
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        self.leftColumnsAnimation = nil
                    }
                }
            }
        }
    }

    /// Updates `sidebarVisible` and/or `listVisible`, resizing the main window horizontally when it is not filling
    /// the screen so that center and right panes preserve their widths. Window growth/shrink animates in lockstep
    /// with the left column slot widths so open/close transitions stay smooth without center-pane reflow.
    func applyLeftColumnsChange(
        sidebar newSidebar: Bool? = nil,
        list newList: Bool? = nil,
        animateIfWindowFixed: Bool = true
    ) {
        let previous = lastSyncedLeftColumnsState ?? currentLeftColumnsState
        let targetSidebar = newSidebar ?? sidebarVisible
        let targetList = newList ?? listVisible
        let targetProjectListShown = !gitMissing && (currentProject.map { !$0.needsAccess && targetList } ?? false)
        let next = LeftColumnsState(sidebarVisible: targetSidebar, projectListVisible: targetProjectListShown)

        let activeAnim = leftColumnsAnimation
        let currentWidth = window?.frame.width ?? activeAnim?.startWindowWidth ?? 0
        let startSidebarFraction = activeAnim?.sidebarFraction(forWindowWidth: currentWidth) ?? (previous.sidebarVisible ? 1 : 0)
        let startListFraction = activeAnim?.listFraction(forWindowWidth: currentWidth) ?? (previous.projectListVisible ? 1 : 0)
        let targetSidebarFraction: Double = next.sidebarVisible ? 1 : 0
        let targetListFraction: Double = next.projectListVisible ? 1 : 0

        if let targetFrame = plannedMainWindowFrameForLeftColumns(
            from: previous,
            to: next,
            baseFrame: activeAnim?.targetFrame
        ) {
            if let window, window.isVisible {
                let animID = UUID()
                let anim = LeftColumnsResizeAnimation(
                    id: animID,
                    startWindowWidth: window.frame.width,
                    targetFrame: targetFrame,
                    startSidebarFraction: startSidebarFraction,
                    targetSidebarFraction: targetSidebarFraction,
                    startListFraction: startListFraction,
                    targetListFraction: targetListFraction
                )
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    leftColumnsAnimation = anim
                    if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
                    if listVisible != targetList { listVisible = targetList }
                }
                startMainWindowFrameAnimation(to: targetFrame, animID: animID)
            } else {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    leftColumnsAnimation = nil
                    if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
                    if listVisible != targetList { listVisible = targetList }
                }
                applyMainWindowFrameImmediately(targetFrame)
            }
        } else {
            let shouldAnimateFixed = LeftColumnsWindowGeometry.shouldAnimateFixedWindowToggle(
                animateIfWindowFixed: animateIfWindowFixed,
                isAgentPaneVisible: !AppEnvironment.isAppStore && agentPaneVisible && settings.agentLayoutMode != .detachedWindow,
                isReplaceViewerMode: settings.agentLayoutMode == .replaceViewer,
                isRightPaneWidthConstrained: isRightAgentPaneWidthConstrained(for: next)
            )
            if shouldAnimateFixed {
                leftColumnsAnimation = nil
                withAnimation(.snappy(duration: LeftColumnsWindowGeometry.animationDuration)) {
                    if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
                    if listVisible != targetList { listVisible = targetList }
                }
            } else {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    leftColumnsAnimation = nil
                    if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
                    if listVisible != targetList { listVisible = targetList }
                }
            }
        }
        lastSyncedLeftColumnsState = currentLeftColumnsState
    }

    private func isRightAgentPaneWidthConstrained(for state: LeftColumnsState) -> Bool {
        guard settings.agentLayoutMode == .rightPane, let window else { return false }
        let innerWidth = LeftColumnsWindowGeometry.effectiveTotalInnerWidth(
            proxyWidth: Double(window.frame.width) - Double(IslandStyle.outerPadding * 2)
        )
        let leftWidth = state.totalWidth(
            sidebarWidth: settings.sidebarWidth,
            listWidth: settings.listWidth,
            gap: Double(IslandStyle.gap)
        )
        let centerRemaining = max(0.0, innerWidth - leftWidth)
        let minPrimary = min(320.0, max(180.0, centerRemaining * 0.45))
        let availableForAgent = centerRemaining - minPrimary - Double(IslandStyle.gap)
        let effectiveLowerBound = min(Settings.agentPaneRange.lowerBound, max(180.0, availableForAgent))
        let maxAgentPaneWidth = max(
            effectiveLowerBound,
            min(Settings.agentPaneRange.upperBound, availableForAgent)
        )
        return settings.agentPaneWidth > maxAgentPaneWidth + 0.5
    }

    /// Updates `listVisible` without changing the main window frame (used when auto-collapsing the list
    /// inside a narrow window to make room for the right-side Agent pane).
    func setListVisibleWithoutWindowResize(_ visible: Bool) {
        leftColumnsAnimation = nil
        if listVisible != visible {
            listVisible = visible
        }
        lastSyncedLeftColumnsState = currentLeftColumnsState
    }

    /// Runs `mutations` (such as switching projects or unlocking folder access) and reconciles the main window width
    /// once for the net left-column visibility change.
    func reconcileLeftColumnsWindowSize(suppressWindowResize: Bool = false, _ mutations: () -> Void) {
        let previous = lastSyncedLeftColumnsState ?? currentLeftColumnsState
        let activeTargetFrame = leftColumnsAnimation?.targetFrame
        mutations()
        let next = currentLeftColumnsState
        if !suppressWindowResize,
           let targetFrame = plannedMainWindowFrameForLeftColumns(from: previous, to: next, baseFrame: activeTargetFrame) {
            applyMainWindowFrameImmediately(targetFrame)
        }
        lastSyncedLeftColumnsState = next
    }
}
