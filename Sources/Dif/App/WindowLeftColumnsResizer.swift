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

/// Pure geometry calculator for resizing the main window horizontally when left columns open or close.
enum LeftColumnsWindowGeometry {
    /// Tolerance in points when comparing window dimensions to `screenVisibleFrame` for filled-screen detection.
    static let screenFillTolerance: CGFloat = 2.0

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
    ///   - Grows rightward first (`origin.x` unchanged).
    ///   - If the right edge would exceed `visibleFrame.maxX`, shifts `origin.x` leftward (at most down to `visibleFrame.minX`,
    ///     without jumping rightward if `frame.minX` was already left of `visibleFrame.minX`).
    ///   - Clamps width to `max(frame.width, visibleFrame.width)`.
    /// - When shrinking (`widthDelta < 0`):
    ///   - Reduces width from the right edge (`origin.x` unchanged), clamped at `min(minWidth, frame.width)`.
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
            guard targetWidth - frame.width >= 0.5 else { return nil }

            var newOriginX = frame.origin.x
            if newOriginX + targetWidth > visibleFrame.maxX {
                let overflow = (newOriginX + targetWidth) - visibleFrame.maxX
                let maxLeftShift = max(0, newOriginX - visibleFrame.minX)
                newOriginX -= min(overflow, maxLeftShift)
            }
            return CGRect(x: newOriginX, y: frame.origin.y, width: targetWidth, height: frame.height)
        } else {
            let shrinkAmount = -widthDelta
            let effectiveMinWidth = min(minWidth, frame.width)
            let targetWidth = max(effectiveMinWidth, frame.width - shrinkAmount)
            guard frame.width - targetWidth >= 0.5 else { return nil }
            return CGRect(x: frame.origin.x, y: frame.origin.y, width: targetWidth, height: frame.height)
        }
    }
}

extension AppStore {
    /// Whether `ProjectPanel` (the middle Changes/Groups/Log/Files column) is currently rendered in `RootView`.
    var isProjectListShown: Bool {
        !gitMissing && (currentProject.map { !$0.needsAccess && listVisible } ?? false)
    }

    /// Snapshot of which left-side workspace columns are currently rendered in `RootView`.
    var currentLeftColumnsState: LeftColumnsState {
        LeftColumnsState(sidebarVisible: sidebarVisible, projectListVisible: isProjectListShown)
    }

    /// Records the current left-column visibility as the baseline without resizing the window (used at launch).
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

    private func plannedMainWindowFrameForLeftColumns(from previous: LeftColumnsState, to next: LeftColumnsState) -> CGRect? {
        guard let window,
              !window.isMiniaturized,
              let screen = window.screen ?? NSScreen.main else { return nil }
        let nativeFullScreen = isFullScreen || isTransitioningFullScreen || window.styleMask.contains(.fullScreen)
        return plannedWindowFrameForLeftColumns(
            from: previous,
            to: next,
            currentFrame: window.frame,
            visibleFrame: screen.visibleFrame,
            minWidth: window.minSize.width,
            isFullScreen: nativeFullScreen
        )
    }

    private func applyMainWindowFrame(_ targetFrame: CGRect) {
        guard let window else { return }
        window.setFrame(targetFrame, display: false, animate: false)
        window.contentView?.needsLayout = true
        window.viewsNeedDisplay = true
    }

    /// Updates `sidebarVisible` and/or `listVisible`, resizing the main window horizontally when it is not filling
    /// the screen so that center and right panes preserve their widths. When the window resizes, SwiftUI animations
    /// are suppressed so the window and `RootView` update atomically without reflow, clipping, or flicker.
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

        if let targetFrame = plannedMainWindowFrameForLeftColumns(from: previous, to: next) {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
                if listVisible != targetList { listVisible = targetList }
            }
            applyMainWindowFrame(targetFrame)
        } else if animateIfWindowFixed {
            withAnimation(.snappy(duration: 0.2)) {
                if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
                if listVisible != targetList { listVisible = targetList }
            }
        } else {
            if sidebarVisible != targetSidebar { sidebarVisible = targetSidebar }
            if listVisible != targetList { listVisible = targetList }
        }
        lastSyncedLeftColumnsState = currentLeftColumnsState
    }

    /// Updates `listVisible` without changing the main window frame (used when auto-collapsing the list
    /// inside a narrow window to make room for the right-side Agent pane).
    func setListVisibleWithoutWindowResize(_ visible: Bool) {
        if listVisible != visible {
            listVisible = visible
        }
        lastSyncedLeftColumnsState = currentLeftColumnsState
    }

    /// Runs `mutations` (such as switching projects or unlocking folder access) and reconciles the main window width
    /// once for the net left-column visibility change.
    func reconcileLeftColumnsWindowSize(suppressWindowResize: Bool = false, _ mutations: () -> Void) {
        let previous = lastSyncedLeftColumnsState ?? currentLeftColumnsState
        mutations()
        let next = currentLeftColumnsState
        if !suppressWindowResize,
           let targetFrame = plannedMainWindowFrameForLeftColumns(from: previous, to: next) {
            applyMainWindowFrame(targetFrame)
        }
        lastSyncedLeftColumnsState = next
    }
}
