import AppKit
import SwiftUI

// MARK: - Pure Layout Model (O(log N) Virtualized Row Offsets & Height Cache)

/// Row reuse bucket for pooling `NSHostingView` cells inside `AlmaVirtualTimelineNSView`.
enum AlmaVirtualTimelineReuseBucket: String, Hashable, CaseIterable, Sendable {
    case earlierBanner
    case turnHeader
    case activity
    case markdown
    case markdownCode
    case markdownRich
    case mermaid
    case userSteer
    case subagent
    case runtimeRequest
    case statusNote
    case error
    case assistantFooter
}

/// Lightweight layout descriptor fed into `AlmaVirtualTimelineLayoutModel` (pure value type, unit-testable without AppKit).
struct AlmaVirtualRowLayoutInput: Equatable, Sendable {
    let rowKey: String
    let turnID: UUID
    let scrollUUID: UUID?
    let bucket: AlmaVirtualTimelineReuseBucket
    let topSpacing: CGFloat
    let estimatedHeight: CGFloat
}

/// Result of updating a single row's measured height inside `AlmaVirtualTimelineLayoutModel`.
struct AlmaVirtualHeightUpdateResult: Equatable, Sendable {
    let changed: Bool
    let heightDelta: CGFloat
    let previousRowBottomY: CGFloat
    let previousTotalHeight: CGFloat
    let newTotalHeight: CGFloat
}

/// Target scroll origin and temporary floor resolved when a tool/activity block collapses.
struct AlmaTimelineCollapseAnchorPlan: Equatable, Sendable {
    let targetOriginY: CGFloat
    let requiredTransientBottomPadding: CGFloat
    let alignedHeaderToFirstLine: Bool
}

/// Maintains O(1) prefix offsets and O(log N) visible-range queries for a virtualized vertical timeline.
/// Supports persistent width-scoped measured-height caches so recycled rows restore exact heights on re-entry.
struct AlmaVirtualTimelineLayoutModel: Sendable {
    private(set) var items: [AlmaVirtualRowLayoutInput] = []
    /// Height of each row *excluding* its `topSpacing`.
    private(set) var contentHeights: [CGFloat] = []
    private(set) var isMeasured: [Bool] = []
    /// Top Y coordinate (in flipped document coordinates) of each row's content (after `topSpacing`).
    private(set) var contentTopY: [CGFloat] = []
    /// Total bottom edge of the document including top/bottom chrome padding.
    private(set) var totalDocumentHeight: CGFloat = 0

    private(set) var topPadding: CGFloat = 14
    private(set) var bottomSpacerHeight: CGFloat = 30
    /// Temporary bottom floor maintained after tool collapse or transient streaming contraction so
    /// older content above never drops downward; automatically consumed by subsequent growth and
    /// reclaimed silently once the user scrolls away.
    private(set) var transientBottomPadding: CGFloat = 0
    private(set) var layoutWidthHalfPt: Int = 0

    /// Document height excluding any `transientBottomPadding`.
    var naturalDocumentHeight: CGFloat {
        max(1, totalDocumentHeight - transientBottomPadding)
    }

    /// Bottom Y of the last real content row (excluding trailing bottom spacer and transient floor).
    var naturalContentBottomY: CGFloat {
        guard let lastTop = contentTopY.last, let lastH = contentHeights.last else { return 0 }
        return lastTop + lastH
    }

    /// Top Y of the last real content row in the timeline (0 when empty).
    var lastRowTopY: CGFloat {
        contentTopY.last ?? 0
    }

    /// Cached measured heights keyed by `rowKey` for the current quantized width.
    private(set) var measuredHeightByRowKey: [String: CGFloat] = [:]
    private var rowIndexByRowKey: [String: Int] = [:]
    private var rowIndexByScrollUUID: [UUID: Int] = [:]
    private var firstRowIndexByTurnID: [UUID: Int] = [:]
    private var lastRowIndexByTurnID: [UUID: Int] = [:]

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    mutating func invalidateMeasurementsForWidthChange(newWidthHalfPt: Int) {
        guard layoutWidthHalfPt != newWidthHalfPt else { return }
        layoutWidthHalfPt = newWidthHalfPt
        transientBottomPadding = 0
        measuredHeightByRowKey.removeAll(keepingCapacity: true)
        for idx in isMeasured.indices {
            isMeasured[idx] = false
        }
    }

    mutating func clearMeasurements() {
        transientBottomPadding = 0
        measuredHeightByRowKey.removeAll(keepingCapacity: true)
        for idx in isMeasured.indices {
            isMeasured[idx] = false
        }
    }

    /// Rebuilds the row array and prefix offsets while preserving all previously measured heights for matching `rowKey`s.
    mutating func update(
        items newItems: [AlmaVirtualRowLayoutInput],
        topPadding: CGFloat,
        bottomSpacerHeight: CGFloat,
        widthHalfPt: Int
    ) {
        if layoutWidthHalfPt != 0 && layoutWidthHalfPt != widthHalfPt {
            measuredHeightByRowKey.removeAll(keepingCapacity: true)
            transientBottomPadding = 0
        }
        if newItems.isEmpty {
            transientBottomPadding = 0
        }
        self.layoutWidthHalfPt = widthHalfPt
        self.topPadding = max(0, topPadding)
        self.bottomSpacerHeight = max(0, bottomSpacerHeight)
        self.items = newItems

        let n = newItems.count
        contentHeights.removeAll(keepingCapacity: true)
        contentHeights.reserveCapacity(n)
        isMeasured.removeAll(keepingCapacity: true)
        isMeasured.reserveCapacity(n)
        contentTopY.removeAll(keepingCapacity: true)
        contentTopY.reserveCapacity(n)
        rowIndexByRowKey.removeAll(keepingCapacity: true)
        rowIndexByRowKey.reserveCapacity(n)
        rowIndexByScrollUUID.removeAll(keepingCapacity: true)
        firstRowIndexByTurnID.removeAll(keepingCapacity: true)
        lastRowIndexByTurnID.removeAll(keepingCapacity: true)

        var cursorY = self.topPadding
        for idx in 0..<n {
            let item = newItems[idx]
            cursorY += max(0, item.topSpacing)
            contentTopY.append(cursorY)

            let height: CGFloat
            if let measured = measuredHeightByRowKey[item.rowKey], measured > 0.5 {
                height = measured
                isMeasured.append(true)
            } else {
                height = max(12, item.estimatedHeight)
                isMeasured.append(false)
            }
            contentHeights.append(height)
            cursorY += height

            rowIndexByRowKey[item.rowKey] = idx
            if let uuid = item.scrollUUID {
                rowIndexByScrollUUID[uuid] = idx
            }
            if firstRowIndexByTurnID[item.turnID] == nil {
                firstRowIndexByTurnID[item.turnID] = idx
            }
            lastRowIndexByTurnID[item.turnID] = idx
        }

        totalDocumentHeight = max(1, cursorY + self.bottomSpacerHeight + self.transientBottomPadding)
    }

    /// Sets the temporary bottom floor used to prevent downward jumps during collapse/streaming contraction.
    @discardableResult
    mutating func setTransientBottomPadding(_ rawPadding: CGFloat) -> CGFloat {
        let clamped: CGFloat = (rawPadding.isFinite && rawPadding > 0.25)
            ? ceil(rawPadding * 2.0) / 2.0
            : 0
        let delta = clamped - transientBottomPadding
        guard abs(delta) > 0.25 else { return 0 }
        transientBottomPadding = clamped
        totalDocumentHeight = max(1, totalDocumentHeight + delta)
        return delta
    }

    /// Absorbs positive natural height growth into any active `transientBottomPadding` before growing `totalDocumentHeight`.
    @discardableResult
    mutating func consumeTransientBottomPadding(forGrowth positiveDelta: CGFloat) -> CGFloat {
        guard positiveDelta > 0.25, transientBottomPadding > 0.25 else { return 0 }
        let consumed = min(transientBottomPadding, positiveDelta)
        _ = setTransientBottomPadding(transientBottomPadding - consumed)
        return consumed
    }

    /// Updates only the bottom spacer (e.g. composer dock height change) without touching any row heights.
    @discardableResult
    mutating func updateBottomSpacer(_ newBottomSpacerHeight: CGFloat) -> CGFloat {
        let clamped = max(0, newBottomSpacerHeight)
        let delta = clamped - bottomSpacerHeight
        guard abs(delta) > 0.25 else { return 0 }
        bottomSpacerHeight = clamped
        totalDocumentHeight = max(1, totalDocumentHeight + delta)
        return delta
    }

    /// Commits an actual measured height for `rowKey` and shifts all subsequent row offsets in O(N - index).
    @discardableResult
    mutating func commitMeasuredHeight(_ rawHeight: CGFloat, forRowKey rowKey: String, tolerance: CGFloat = 0.5) -> AlmaVirtualHeightUpdateResult {
        guard let idx = rowIndexByRowKey[rowKey] else {
            return AlmaVirtualHeightUpdateResult(
                changed: false,
                heightDelta: 0,
                previousRowBottomY: 0,
                previousTotalHeight: totalDocumentHeight,
                newTotalHeight: totalDocumentHeight
            )
        }
        return commitMeasuredHeight(rawHeight, at: idx, tolerance: tolerance)
    }

    @discardableResult
    mutating func commitMeasuredHeight(_ rawHeight: CGFloat, at index: Int, tolerance: CGFloat = 0.5) -> AlmaVirtualHeightUpdateResult {
        guard items.indices.contains(index), rawHeight.isFinite else {
            return AlmaVirtualHeightUpdateResult(
                changed: false,
                heightDelta: 0,
                previousRowBottomY: 0,
                previousTotalHeight: totalDocumentHeight,
                newTotalHeight: totalDocumentHeight
            )
        }
        let clamped = max(1, ceil(rawHeight * 2.0) / 2.0)
        let oldHeight = contentHeights[index]
        let oldBottomY = contentTopY[index] + oldHeight
        let oldTotal = totalDocumentHeight
        let key = items[index].rowKey

        isMeasured[index] = true
        measuredHeightByRowKey[key] = clamped

        let delta = clamped - oldHeight
        if abs(delta) <= tolerance {
            return AlmaVirtualHeightUpdateResult(
                changed: false,
                heightDelta: 0,
                previousRowBottomY: oldBottomY,
                previousTotalHeight: oldTotal,
                newTotalHeight: oldTotal
            )
        }

        contentHeights[index] = clamped
        if index + 1 < contentTopY.count {
            for nextIdx in (index + 1)..<contentTopY.count {
                contentTopY[nextIdx] += delta
            }
        }
        totalDocumentHeight = max(1, totalDocumentHeight + delta)
        return AlmaVirtualHeightUpdateResult(
            changed: true,
            heightDelta: delta,
            previousRowBottomY: oldBottomY,
            previousTotalHeight: oldTotal,
            newTotalHeight: totalDocumentHeight
        )
    }

    /// Commits a sorted batch of measured row heights in a single O(N) prefix-sum pass,
    /// returning the count of changed rows and scroll compensation delta above `viewportTopY`.
    @discardableResult
    mutating func commitMeasuredHeightsBatch(
        _ sortedUpdates: [(index: Int, height: CGFloat)],
        viewportTopY: CGFloat,
        isPinnedToBottom: Bool,
        tolerance: CGFloat = 0.5
    ) -> (changedCount: Int, aboveDelta: CGFloat) {
        guard !sortedUpdates.isEmpty, !items.isEmpty else { return (0, 0) }
        var changedCount = 0
        var aboveDelta: CGFloat = 0
        var runningShift: CGFloat = 0
        var updateCursor = 0

        for idx in items.indices {
            let oldTopY = contentTopY[idx]
            let oldHeight = contentHeights[idx]
            let oldBottomY = oldTopY + oldHeight

            if runningShift != 0 {
                contentTopY[idx] = oldTopY + runningShift
            }

            while updateCursor < sortedUpdates.count && sortedUpdates[updateCursor].index < idx {
                updateCursor += 1
            }
            if updateCursor < sortedUpdates.count && sortedUpdates[updateCursor].index == idx {
                let rawHeight = sortedUpdates[updateCursor].height
                updateCursor += 1
                if rawHeight.isFinite {
                    let clamped = max(1, ceil(rawHeight * 2.0) / 2.0)
                    isMeasured[idx] = true
                    measuredHeightByRowKey[items[idx].rowKey] = clamped
                    let delta = clamped - oldHeight
                    if abs(delta) > tolerance {
                        contentHeights[idx] = clamped
                        changedCount += 1
                        let shiftedPrevBottom = oldBottomY + runningShift
                        aboveDelta += Self.anchoredScrollCompensationDelta(
                            previousRowBottomY: shiftedPrevBottom,
                            heightDelta: delta,
                            currentViewportTopY: viewportTopY + aboveDelta,
                            isUserPinnedToBottom: isPinnedToBottom
                        )
                        runningShift += delta
                    }
                }
            }
        }

        if runningShift != 0 {
            totalDocumentHeight = max(1, totalDocumentHeight + runningShift)
        }
        return (changedCount, aboveDelta)
    }

    func rowIndex(forRowKey rowKey: String) -> Int? {
        rowIndexByRowKey[rowKey]
    }

    func rowIndex(forScrollUUID uuid: UUID) -> Int? {
        rowIndexByScrollUUID[uuid] ?? firstRowIndexByTurnID[uuid]
    }

    func frameYRange(at index: Int) -> (minY: CGFloat, maxY: CGFloat, height: CGFloat)? {
        guard items.indices.contains(index) else { return nil }
        let y = contentTopY[index]
        let h = contentHeights[index]
        return (y, y + h, h)
    }

    func topOffset(forRowIndex index: Int) -> CGFloat? {
        guard items.indices.contains(index) else { return nil }
        return max(0, contentTopY[index])
    }

    func topOffset(forTargetUUID uuid: UUID) -> CGFloat? {
        guard let idx = rowIndex(forScrollUUID: uuid) else { return nil }
        return topOffset(forRowIndex: idx)
    }

    func turnUnionYRange(forTurnID turnID: UUID) -> (minY: CGFloat, maxY: CGFloat)? {
        guard let first = firstRowIndexByTurnID[turnID],
              let last = lastRowIndexByTurnID[turnID],
              items.indices.contains(first),
              items.indices.contains(last) else {
            return nil
        }
        let minY = contentTopY[first]
        let maxY = contentTopY[last] + contentHeights[last]
        return (minY, maxY)
    }

    /// O(log N) binary search returning the half-open index range of rows intersecting
    /// `[visibleMinY - overscanTop, visibleMaxY + overscanBottom]`.
    func visibleIndexRange(
        visibleMinY: CGFloat,
        visibleMaxY: CGFloat,
        overscanTop: CGFloat = 420,
        overscanBottom: CGFloat = 420
    ) -> Range<Int> {
        let n = items.count
        guard n > 0 else { return 0..<0 }

        let targetMin = max(0, visibleMinY - max(0, overscanTop))
        let targetMax = max(targetMin, visibleMaxY + max(0, overscanBottom))

        // First index whose bottom edge > targetMin
        var lo = 0
        var hi = n
        while lo < hi {
            let mid = (lo + hi) >> 1
            if contentTopY[mid] + contentHeights[mid] <= targetMin {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let start = lo
        if start >= n {
            return n..<n
        }

        // First index whose top edge > targetMax
        lo = start
        hi = n
        while lo < hi {
            let mid = (lo + hi) >> 1
            if contentTopY[mid] <= targetMax {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let end = max(start, lo)
        return start..<end
    }

    /// O(log N) row index containing or immediately nearest `y`.
    func rowIndex(atDocumentY y: CGFloat) -> Int? {
        let n = items.count
        guard n > 0 else { return nil }
        if y <= contentTopY[0] { return 0 }
        if y >= contentTopY[n - 1] { return n - 1 }
        var lo = 0
        var hi = n - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let top = contentTopY[mid]
            let bottom = top + contentHeights[mid]
            if y < top {
                hi = mid - 1
            } else if y > bottom {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return min(max(0, hi), n - 1)
    }

    /// O(log N) active minimap marker resolution purely from cached row geometry (zero NSView traversal).
    func resolveActiveMarkerIndex(
        markers: [MinimapUserMarker],
        viewportTopY: CGFloat,
        viewportHeight: CGFloat,
        isNearBottom: Bool,
        pinnedTargetID: UUID? = nil
    ) -> Int? {
        guard !markers.isEmpty else { return nil }
        let safeHeight = max(1, viewportHeight)
        let viewportBottomY = viewportTopY + safeHeight

        if isNearBottom {
            if let pinnedTargetID,
               let pinnedIdx = markers.firstIndex(where: { $0.scrollTargetID == pinnedTargetID }),
               let targetY = topOffset(forTargetUUID: pinnedTargetID),
               targetY < viewportBottomY && targetY >= viewportTopY - safeHeight {
                return pinnedIdx
            }
            return markers.count - 1
        }

        let probeDocY = viewportTopY + min(115, safeHeight * 0.28)
        // Binary search markers by their top Y in the layout model (markers are monotonically ordered).
        var resolvedOffsets: [CGFloat] = []
        resolvedOffsets.reserveCapacity(markers.count)
        var lastKnownY: CGFloat = topPadding
        for marker in markers {
            if let y = topOffset(forTargetUUID: marker.scrollTargetID) {
                lastKnownY = y
                resolvedOffsets.append(y)
            } else if let turnRange = turnUnionYRange(forTurnID: marker.turnID) {
                lastKnownY = turnRange.minY
                resolvedOffsets.append(turnRange.minY)
            } else {
                resolvedOffsets.append(lastKnownY)
            }
        }

        // Last marker whose start Y <= probeDocY
        var lo = 0
        var hi = resolvedOffsets.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if resolvedOffsets[mid] <= probeDocY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo > 0 {
            return lo - 1
        }
        return 0
    }

    /// Computes anchored top-scroll compensation when a row strictly above the current viewport changes height.
    /// Applies even while pinned to the bottom so offscreen height refinement above the reading edge never
    /// shifts visible older content downward before bottom-follow catches up.
    nonisolated static func anchoredScrollCompensationDelta(
        previousRowBottomY: CGFloat,
        heightDelta: CGFloat,
        currentViewportTopY: CGFloat,
        isUserPinnedToBottom: Bool
    ) -> CGFloat {
        _ = isUserPinnedToBottom
        guard abs(heightDelta) > 0.25 else { return 0 }
        // Only compensate when the resized row sits strictly above the current reading edge.
        guard previousRowBottomY <= currentViewportTopY + 2.0 else { return 0 }
        return heightDelta
    }

    /// Resolves scroll origin and temporary bottom floor when a tool/activity block collapses:
    /// - If the collapsed header is within (or below) the viewport top AND real content remains visible,
    ///   keep `currentViewportTopY` stationary so content below pulls upward while older content above
    ///   never drops down.
    /// - If the expanded tools pushed the collapsed header above the first visible line
    ///   (`headerDocY < currentViewportTopY`) OR keeping `currentViewportTopY` would leave the screen
    ///   blank with less than one collapsed header row visible, align the collapsed header cleanly to
    ///   the first visible line so the viewport is never blank.
    nonisolated static func resolveCollapseScrollAnchor(
        headerDocY: CGFloat,
        currentViewportTopY: CGFloat,
        viewportHeight: CGFloat,
        naturalNewDocumentHeight: CGFloat,
        firstLineTopInset: CGFloat = 14,
        naturalContentBottomY: CGFloat? = nil,
        minVisibleRowHeight: CGFloat = 32
    ) -> AlmaTimelineCollapseAnchorPlan {
        let safeViewportHeight = max(1, viewportHeight)
        let safeCurrentTop = max(0, currentViewportTopY)
        let safeNaturalHeight = max(1, naturalNewDocumentHeight)
        let safeTopInset = max(0, firstLineTopInset)

        let headerAboveViewport = headerDocY < safeCurrentTop - 0.5
        let viewportWouldBeBlank: Bool = {
            guard let contentBottom = naturalContentBottomY else { return false }
            return contentBottom < safeCurrentTop + max(24, minVisibleRowHeight) - 0.5
        }()
        let alignedHeaderToFirstLine = headerAboveViewport || viewportWouldBeBlank
        let targetOriginY: CGFloat = alignedHeaderToFirstLine
            ? max(0, headerDocY - safeTopInset)
            : safeCurrentTop

        let neededBottomEdge = targetOriginY + safeViewportHeight
        let requiredPadding: CGFloat = (targetOriginY > 0.5 && safeNaturalHeight < neededBottomEdge)
            ? ceil((neededBottomEdge - safeNaturalHeight) * 2.0) / 2.0
            : 0

        return AlmaTimelineCollapseAnchorPlan(
            targetOriginY: targetOriginY,
            requiredTransientBottomPadding: requiredPadding,
            alignedHeaderToFirstLine: alignedHeaderToFirstLine
        )
    }
}

// MARK: - Native AppKit Virtualized Cell Host & Reuse Pool

/// Environment values explicitly bridged across `NSHostingView` cell boundaries so recycled cells receive
/// every timeline environment value without losing SwiftUI context.
struct AlmaVirtualCellEnvironmentSnapshot: Equatable {
    var colorScheme: ColorScheme
    var markdownMaxWidth: CGFloat?
    var timelineViewportHeight: CGFloat?
    var useFlatConversation: Bool
    var useFlatSurface: Bool
    var panelLiquidGlassEnabled: Bool = true
    var liquidGlassEnabled: Bool = false
    var coalescedProse: Bool
    var animationsPaused: Bool
    var repoRootPath: String? = nil
}

private struct AlmaVirtualCellRootView: View {
    let contentVersion: UInt64
    let rowKey: String
    let contentWidth: CGFloat
    let env: AlmaVirtualCellEnvironmentSnapshot
    let viewBuilder: () -> AnyView
    let turnAnchorRegistry: TimelineTurnAnchorRegistry
    let selectionPillHost: AlmaSelectionPillHost
    let footerPinState: AlmaActiveFooterPinState
    let flightCoordinator: AgentMessageFlightCoordinator?
    let scrollGate: AlmaScrollInteractionGate
    let rowStateStore: AlmaTimelineRowStateStore
    let collapseCoordinator: AlmaTimelineCollapseCoordinator?
    let onIntrinsicHeightChanged: (CGFloat) -> Void

    var body: some View {
        let _ = contentVersion
        viewBuilder()
            .frame(width: max(1, contentWidth), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                guard newHeight.isFinite, newHeight > 1 else { return }
                onIntrinsicHeightChanged(newHeight)
            }
            .environment(\.colorScheme, env.colorScheme)
            .environment(\.almaMarkdownMaxWidth, env.markdownMaxWidth)
            .environment(\.almaTimelineViewportHeight, env.timelineViewportHeight)
            .environment(\.almaUseFlatConversation, env.useFlatConversation)
            .environment(\.almaUseFlatSurface, env.useFlatSurface)
            .environment(\.almaLiquidGlassEnabled, env.liquidGlassEnabled)
            .environment(\.panelLiquidGlassEnabled, env.panelLiquidGlassEnabled)
            .environment(\.almaCoalescedProse, env.coalescedProse)
            .environment(\.almaAnimationsPaused, env.animationsPaused)
            .environment(\.timelineTurnAnchorRegistry, turnAnchorRegistry)
            .environment(\.almaSelectionPillHost, selectionPillHost)
            .environment(\.almaActiveFooterPinState, footerPinState)
            .environment(\.agentMessageFlightCoordinator, flightCoordinator)
            .environment(\.almaScrollInteractionGate, scrollGate)
            .environment(\.almaTimelineRowStateStore, rowStateStore)
            .environment(\.almaTimelineCollapseCoordinator, collapseCoordinator)
            .environment(\.almaTimelineCellRowKey, rowKey.isEmpty ? nil : rowKey)
    }
}

/// Native AppKit cell container wrapping a pooled `NSHostingController` and reporting live height changes cleanly.
@MainActor
final class AlmaVirtualCellHostView: NSView {
    let bucket: AlmaVirtualTimelineReuseBucket
    private let hostingController: NSHostingController<AlmaVirtualCellRootView>
    private var hostingView: NSView { hostingController.view }
    private let turnAnchorRegistry: TimelineTurnAnchorRegistry
    private let selectionPillHost: AlmaSelectionPillHost
    private let footerPinState: AlmaActiveFooterPinState
    private weak var flightCoordinator: AgentMessageFlightCoordinator?
    private let scrollGate: AlmaScrollInteractionGate
    private let rowStateStore: AlmaTimelineRowStateStore
    private weak var collapseCoordinator: AlmaTimelineCollapseCoordinator?

    private var contentVersion: UInt64 = 0
    private var currentContentWidth: CGFloat = 600
    private var currentEnv: AlmaVirtualCellEnvironmentSnapshot
    private var currentViewBuilder: () -> AnyView = { AnyView(EmptyView()) }

    var boundRowKey: String = ""
    var boundTurnID: UUID = UUID()
    var boundScrollUUID: UUID? = nil
    var lastReportedHeight: CGFloat = 0
    var isSuppressingHeightCallbacks: Bool = false
    private(set) var hasMaterializedContent: Bool = false
    var onMeasuredHeightChanged: ((String, CGFloat) -> Void)?
    /// Preferred pre-commit route owned by `AlmaVirtualTimelineController` (flushes inside a
    /// pre-registered `.beforeWaiting` observer at order `1_999_500`, strictly before CA commit).
    var onPendingIntrinsicHeight: ((String, CGFloat) -> Void)?

    private var pendingHeightReportWork: DispatchWorkItem?
    nonisolated(unsafe) private var preCommitHeightObserver: CFRunLoopObserver?
    private var pendingHeightCommit: (rowKey: String, height: CGFloat)?
    private var skipNextLayoutDynamicCheck: Bool = false
    private var needsSubtreeLayoutPass: Bool = false

    override var isFlipped: Bool { true }

    deinit {
        if let observer = preCommitHeightObserver {
            preCommitHeightObserver = nil
            CFRunLoopObserverInvalidate(observer)
        }
    }

    init(
        bucket: AlmaVirtualTimelineReuseBucket,
        env: AlmaVirtualCellEnvironmentSnapshot,
        turnAnchorRegistry: TimelineTurnAnchorRegistry,
        selectionPillHost: AlmaSelectionPillHost,
        footerPinState: AlmaActiveFooterPinState,
        flightCoordinator: AgentMessageFlightCoordinator?,
        scrollGate: AlmaScrollInteractionGate,
        rowStateStore: AlmaTimelineRowStateStore,
        collapseCoordinator: AlmaTimelineCollapseCoordinator? = nil
    ) {
        self.bucket = bucket
        self.turnAnchorRegistry = turnAnchorRegistry
        self.selectionPillHost = selectionPillHost
        self.footerPinState = footerPinState
        self.flightCoordinator = flightCoordinator
        self.scrollGate = scrollGate
        self.rowStateStore = rowStateStore
        self.collapseCoordinator = collapseCoordinator
        self.currentEnv = env
        let root = AlmaVirtualCellRootView(
            contentVersion: 0,
            rowKey: "",
            contentWidth: 600,
            env: env,
            viewBuilder: { AnyView(EmptyView()) },
            turnAnchorRegistry: turnAnchorRegistry,
            selectionPillHost: selectionPillHost,
            footerPinState: footerPinState,
            flightCoordinator: flightCoordinator,
            scrollGate: scrollGate,
            rowStateStore: rowStateStore,
            collapseCoordinator: collapseCoordinator,
            onIntrinsicHeightChanged: { _ in }
        )
        let controller = NSHostingController(rootView: root)
        if #available(macOS 13.0, *) {
            controller.sizingOptions = []
        }
        self.hostingController = controller
        super.init(frame: .zero)
        wantsLayer = false
        addSubview(controller.view)
    }

    required init?(coder: NSCoder) { nil }

    private func pushRootView() {
        needsSubtreeLayoutPass = true
        var tx = Transaction(animation: nil)
        tx.disablesAnimations = true
        withTransaction(tx) {
            hostingController.rootView = AlmaVirtualCellRootView(
                contentVersion: contentVersion,
                rowKey: boundRowKey,
                contentWidth: currentContentWidth,
                env: currentEnv,
                viewBuilder: currentViewBuilder,
                turnAnchorRegistry: turnAnchorRegistry,
                selectionPillHost: selectionPillHost,
                footerPinState: footerPinState,
                flightCoordinator: flightCoordinator,
                scrollGate: scrollGate,
                rowStateStore: rowStateStore,
                collapseCoordinator: collapseCoordinator,
                onIntrinsicHeightChanged: { [weak self] newHeight in
                    self?.reportIntrinsicHeight(newHeight)
                }
            )
        }
    }

    func configure(
        rowKey: String,
        turnID: UUID,
        scrollUUID: UUID?,
        contentWidth: CGFloat,
        env: AlmaVirtualCellEnvironmentSnapshot,
        viewBuilder: @escaping () -> AnyView
    ) {
        clearPendingHeightCommit()
        boundRowKey = rowKey
        boundTurnID = turnID
        boundScrollUUID = scrollUUID
        currentContentWidth = max(1, contentWidth)
        currentEnv = env
        currentViewBuilder = viewBuilder
        hasMaterializedContent = true
        contentVersion &+= 1
        // Assigning `rootView` synchronously marks SwiftUI's ViewGraph dirty so an immediate
        // `sizeThatFits(in:)` call measures the newly bound row rather than the previous pooled row.
        pushRootView()
    }

    /// Measures natural SwiftUI fitting height for the configured content width in a single synchronous pass.
    func measureNaturalHeight(forWidth width: CGFloat) -> CGFloat {
        let safeW = max(1, width)
        if abs(currentContentWidth - safeW) > 0.25 {
            currentContentWidth = safeW
            pushRootView()
        }
        if abs(hostingView.frame.width - safeW) > 0.25 {
            hostingView.setFrameSize(NSSize(width: safeW, height: max(1, hostingView.frame.height)))
        }
        let size = hostingController.sizeThatFits(in: CGSize(width: safeW, height: CGFloat.greatestFiniteMagnitude))
        if size.height.isFinite && size.height > 1 {
            return ceil(size.height * 2.0) / 2.0
        }
        let fallback = hostingView.fittingSize.height
        return max(1, ceil((fallback.isFinite ? fallback : 24) * 2.0) / 2.0)
    }

    func applyFrame(_ newFrame: NSRect, forceLayoutSubtree: Bool = true) {
        let sizeChanged = frame.size != newFrame.size
        skipNextLayoutDynamicCheck = true
        if frame != newFrame {
            frame = newFrame
        }
        let childBounds = NSRect(origin: .zero, size: newFrame.size)
        if hostingView.frame != childBounds {
            hostingView.frame = childBounds
        }
        if (sizeChanged || needsSubtreeLayoutPass) && forceLayoutSubtree {
            // Synchronize hostingView layout inside the same CATransaction so NSHostingView never
            // displays one frame blank or vertically centered (-ΔH/2) before catching up to the new content/height.
            hostingView.layoutSubtreeIfNeeded()
            needsSubtreeLayoutPass = false
        }
        lastReportedHeight = newFrame.height
    }

    override func layout() {
        super.layout()
        let target = bounds
        if hostingView.frame != target {
            hostingView.frame = target
        }
        if skipNextLayoutDynamicCheck {
            skipNextLayoutDynamicCheck = false
            return
        }
        guard !isHidden,
              !isSuppressingHeightCallbacks,
              !scrollGate.isScrollActive,
              window != nil,
              superview != nil,
              !boundRowKey.isEmpty,
              bounds.width > 1 else {
            return
        }
        scheduleDynamicHeightCheck()
    }

    private func clearPendingHeightCommit() {
        pendingHeightCommit = nil
        pendingHeightReportWork?.cancel()
        pendingHeightReportWork = nil
        if let observer = preCommitHeightObserver {
            preCommitHeightObserver = nil
            CFRunLoopObserverInvalidate(observer)
        }
    }

    private func flushPendingHeightCommit() {
        guard let commit = pendingHeightCommit else { return }
        clearPendingHeightCommit()
        guard !isHidden,
              !isSuppressingHeightCallbacks,
              window != nil,
              superview != nil,
              boundRowKey == commit.rowKey else {
            return
        }
        guard abs(commit.height - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = commit.height
        onMeasuredHeightChanged?(commit.rowKey, commit.height)
    }

    /// Receives live SwiftUI intrinsic height changes (e.g. `AlmaFlatActivityView` 950ms auto-collapse
    /// during streaming, tool output toggle, or long prompt expansion) even while `sizingOptions == []`
    /// or streaming auto-scroll is active, flushing before CoreAnimation commits the current RunLoop frame
    /// so `hostingView` never vertically centers stale bounds (`-ΔH/2` downward bounce) prior to scrolling up.
    private func reportIntrinsicHeight(_ rawHeight: CGFloat) {
        guard !isHidden,
              !isSuppressingHeightCallbacks,
              window != nil,
              superview != nil,
              !boundRowKey.isEmpty,
              rawHeight.isFinite,
              rawHeight > 1 else {
            return
        }
        let quantized = ceil(rawHeight * 2.0) / 2.0
        guard abs(quantized - lastReportedHeight) > 0.5 else { return }
        let expectedKey = boundRowKey
        if let onPendingIntrinsicHeight {
            onPendingIntrinsicHeight(expectedKey, quantized)
            return
        }
        pendingHeightCommit = (rowKey: expectedKey, height: quantized)

        if preCommitHeightObserver == nil {
            let observer = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault,
                CFRunLoopActivity.beforeWaiting.rawValue,
                false,
                1_999_500
            ) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.flushPendingHeightCommit()
                }
            }
            preCommitHeightObserver = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        // Fallback in case layout runs outside normal `.commonModes` waiting (e.g. offscreen tests).
        pendingHeightReportWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushPendingHeightCommit()
            }
        }
        pendingHeightReportWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func scheduleDynamicHeightCheck() {
        guard pendingHeightReportWork == nil, pendingHeightCommit == nil else { return }
        let expectedKey = boundRowKey
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingHeightReportWork = nil
                guard !self.isSuppressingHeightCallbacks,
                      self.window != nil,
                      self.superview != nil,
                      self.boundRowKey == expectedKey,
                      self.bounds.width > 1 else {
                    return
                }
                let measured = self.measureNaturalHeight(forWidth: self.bounds.width)
                if abs(measured - self.lastReportedHeight) > 0.5 {
                    self.lastReportedHeight = measured
                    self.onMeasuredHeightChanged?(expectedKey, measured)
                }
            }
        }
        pendingHeightReportWork = work
        DispatchQueue.main.async(execute: work)
    }

    func prepareForReusePool() {
        clearPendingHeightCommit()
        skipNextLayoutDynamicCheck = false
        onMeasuredHeightChanged = nil
        onPendingIntrinsicHeight = nil
        boundRowKey = ""
        boundScrollUUID = nil
        lastReportedHeight = 0
    }
}

// MARK: - Native Flipped Document & ScrollView

/// Flipped document container hosted inside `AlmaVirtualTimelineNSScrollView`.
/// While active vertical scrolling is underway, short-circuits AppKit's recursive hover / cursor-rect
/// `hitTest(_:)` traversal across all mounted `NSHostingView` subtrees so under-pointer probing
/// never competes with 120Hz scrolling; clicks, drags, and horizontal scrolling remain immediately interactive.
@MainActor
final class AlmaVirtualTimelineDocumentView: NSView {
    weak var scrollGate: AlmaScrollInteractionGate?
    var shouldAllowVerticalWheelSubtreeHitTest: (() -> Bool)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        guard let gate = scrollGate, gate.isScrollActive else {
            return super.hitTest(point)
        }
        guard let event = NSApp?.currentEvent else {
            // Synthetic AppKit tracking/cursor sweep during scroll — skip deep subview traversal.
            return nil
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return super.hitTest(point)
        case .scrollWheel:
            let dx = abs(event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX)
            let dy = abs(event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY)
            let isGestureStart = (event.phase == .mayBegin || event.phase == .began)
            if isGestureStart || dx > dy * 1.15 || (shouldAllowVerticalWheelSubtreeHitTest?() == true) {
                return super.hitTest(point)
            }
            // Active vertical scroll frame: resolve directly to self so AppKit forwards to the
            // enclosing `AlmaVirtualTimelineNSScrollView` with O(1) cost and zero SwiftUI hit-testing.
            return self
        default:
            // `.mouseMoved`, `.cursorUpdate`, `.mouseEntered`, `.mouseExited`, etc. — defer until scroll settles.
            return nil
        }
    }
}

/// Custom `NSScrollView` subclass ensuring transparent backdrop (preserving outer Liquid Glass island card)
/// and clean scroll-wheel forwarding without redundant layout hitches.
@MainActor
final class AlmaVirtualTimelineNSScrollView: NSScrollView {
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        backgroundColor = .clear
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        contentView.drawsBackground = false
        contentView.postsBoundsChangedNotifications = true
        let doc = AlmaVirtualTimelineDocumentView(frame: NSRect(x: 0, y: 0, width: max(1, frameRect.width), height: 1))
        doc.postsFrameChangedNotifications = true
        documentView = doc
    }

    required init?(coder: NSCoder) { nil }
}

// MARK: - Virtual Timeline Controller (Viewport Culling, Reuse Pool, Keep-Alive & Jump Engine)

/// Drives an `AlmaVirtualTimelineNSScrollView`: keeps only visible + overscan rows mounted as pooled
/// AppKit cells, pins active-selection/flight/citation rows so they are never recycled while live,
/// updates measured heights with zero-jump top compensation, and handles O(1) timeline jumps.
@MainActor
final class AlmaVirtualTimelineController {
    struct RowDescriptor {
        let layoutInput: AlmaVirtualRowLayoutInput
        let contentSignature: Int
        let prewarmMarkdown: String?
        let buildView: () -> AnyView

        init(
            layoutInput: AlmaVirtualRowLayoutInput,
            contentSignature: Int,
            prewarmMarkdown: String? = nil,
            buildView: @escaping () -> AnyView
        ) {
            self.layoutInput = layoutInput
            self.contentSignature = contentSignature
            self.prewarmMarkdown = prewarmMarkdown
            self.buildView = buildView
        }
    }

    struct ColumnGeometry: Equatable {
        let viewportWidth: CGFloat
        let leadingInset: CGFloat
        let trailingInset: CGFloat
        let columnOriginX: CGFloat
        let contentWidth: CGFloat
        let topPadding: CGFloat
        let bottomSpacerHeight: CGFloat

        var widthHalfPt: Int {
            Int((contentWidth * 2.0).rounded())
        }
    }

    let scrollView: AlmaVirtualTimelineNSScrollView
    private(set) var layoutModel = AlmaVirtualTimelineLayoutModel()

    private var rows: [RowDescriptor] = []
    private var mountedCellsByRowKey: [String: AlmaVirtualCellHostView] = [:]
    private var mountedSignaturesByRowKey: [String: Int] = [:]
    private var measuredSignaturesByRowKey: [String: Int] = [:]
    private var reusePoolByBucket: [AlmaVirtualTimelineReuseBucket: [AlmaVirtualCellHostView]] = [:]
    private let maxPoolPerBucket = 48

    private var activeThreadID: UUID?
    private var geometry = ColumnGeometry(
        viewportWidth: 0,
        leadingInset: 16,
        trailingInset: 16,
        columnOriginX: 16,
        contentWidth: 600,
        topPadding: 14,
        bottomSpacerHeight: 30
    )
    private var envSnapshot = AlmaVirtualCellEnvironmentSnapshot(
        colorScheme: .dark,
        markdownMaxWidth: 600,
        timelineViewportHeight: 700,
        useFlatConversation: true,
        useFlatSurface: true,
        coalescedProse: true,
        animationsPaused: false
    )

    weak var turnAnchorRegistry: TimelineTurnAnchorRegistry?
    weak var selectionPillHost: AlmaSelectionPillHost?
    weak var footerPinState: AlmaActiveFooterPinState?
    weak var flightCoordinator: AgentMessageFlightCoordinator?
    weak var scrollGate: AlmaScrollInteractionGate? {
        didSet {
            documentView?.scrollGate = scrollGate
        }
    }
    weak var rowStateStore: AlmaTimelineRowStateStore?
    weak var dampedScroller: TimelineDampedScroller? {
        didSet {
            documentView?.shouldAllowVerticalWheelSubtreeHitTest = { [weak self] in
                self?.dampedScroller?.isCurrentWheelYieldingToInnerScroll ?? false
            }
            dampedScroller?.onWillPerformJump = { [weak self] in
                _ = self?.applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: true)
            }
        }
    }

    var rowCount: Int { rows.count }
    var mountedCellCount: Int { mountedCellsByRowKey.count }
    var pooledCellCount: Int { reusePoolByBucket.values.reduce(0) { $0 + $1.count } }
    var materializedPoolCellCountForTesting: Int {
        reusePoolByBucket.values.reduce(0) { $0 + $1.filter(\.hasMaterializedContent).count }
    }
    var placeholderCountForTesting: Int { 0 }
    var visibleRangeForTesting: Range<Int> { lastSyncedVisibleRange }
    var prewarmedMarkdownRowCountForTesting: Int { prewarmedMarkdownRowKeys.count }

    /// Computes asymmetric directional overscan padding for resting, manual fast-scroll, and jump states.
    nonisolated static func resolveOverscanInsets(
        viewportHeight: CGFloat,
        isProgrammaticJump: Bool,
        isFastScrolling: Bool,
        scrollDirection: Int
    ) -> (top: CGFloat, bottom: CGFloat) {
        if isProgrammaticJump {
            let leading = max(240, viewportHeight * 0.32)
            let trailing: CGFloat = 96
            if scrollDirection < 0 {
                return (top: leading, bottom: trailing)
            } else if scrollDirection > 0 {
                return (top: trailing, bottom: leading)
            } else {
                let neutral = max(220, viewportHeight * 0.28)
                return (top: neutral, bottom: neutral)
            }
        } else if isFastScrolling {
            if scrollDirection < 0 {
                return (top: 420, bottom: 140)
            } else if scrollDirection > 0 {
                return (top: 140, bottom: 420)
            } else {
                return (top: 280, bottom: 280)
            }
        } else {
            return (top: 460, bottom: 460)
        }
    }

    /// Extra row keys/turn IDs temporarily pinned against recycling (e.g. citation flash target or active streaming tail).
    var pinnedTurnIDs: Set<UUID> = []
    var pinnedScrollUUIDs: Set<UUID> = []

    /// Callback fired when viewport dimensions change cleanly inside the native scroll view.
    var onViewportSizeChanged: ((CGSize) -> Void)?

    /// Non-observable bridge shared across all cells in this timeline for tool/activity collapse anchors.
    let collapseCoordinator = AlmaTimelineCollapseCoordinator()

    private var lastSyncedVisibleRange: Range<Int> = 0..<0
    private var lastSyncedUsedRestOverscan = false
    private var lastSyncHadDeferredCells = false
    private var lastReportedViewportSize: CGSize = .zero
    private var lastSyncOriginY: CGFloat = 0
    private var scrollDirection: Int = 0 // +1 down, -1 up, 0 neutral
    private var isSyncingCells = false
    private var isUpdatingDocumentSize = false
    private var prewarmGeneration: UInt64 = 0
    private var prewarmedMarkdownRowKeys: Set<String> = []
    private var prewarmedRowKeys: Set<String> = []
    private var premeasuredHeightByRowKey: [String: (signature: Int, height: CGFloat)] = [:]
    private var pendingIntrinsicHeightsByRowKey: [String: CGFloat] = [:]
    private var pendingCollapseAnchorsByRowKey: [String: AlmaTimelineCollapseCoordinator.PendingAnchor] = [:]
    private var pendingCollapseAnchorsByClusterID: [String: AlmaTimelineCollapseCoordinator.PendingAnchor] = [:]
    private var idlePrewarmQueue: [Int] = []
    private var idlePrewarmQueueCursor: Int = 0
    private var idlePrewarmSegmentCursor: Int = 0
    private var idlePrewarmAnchorRange: Range<Int> = 0..<0
    private var didPrewarmPoolsForActiveDataset = false
    nonisolated(unsafe) private var clipBoundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var clipFrameObserver: NSObjectProtocol?
    nonisolated(unsafe) private var preCommitHeightObserver: CFRunLoopObserver?
    nonisolated(unsafe) private var deferredOverscanSyncWork: DispatchWorkItem?
    nonisolated(unsafe) private var pendingIntrinsicFallbackWork: DispatchWorkItem?
    nonisolated(unsafe) private var idlePrewarmWork: DispatchWorkItem?
    nonisolated(unsafe) private var floorReleaseTimer: Timer?
    nonisolated(unsafe) private var floorReleaseDebounceWork: DispatchWorkItem?
    private var floorReleaseStartTime: CFTimeInterval = 0
    private var floorReleaseStartPadding: CGFloat = 0

    var documentView: AlmaVirtualTimelineDocumentView? {
        scrollView.documentView as? AlmaVirtualTimelineDocumentView
    }

    private var isStreamingFollowActive: Bool {
        guard let scroller = dampedScroller, !scroller.isUserDetachedFromBottom else { return false }
        return scroller.isAutoChaseBottomOnResizeEnabled
            || scroller.isContinuousBottomPinEnabled
            || scroller.isPostStreamGraceActive
    }

    init() {
        self.scrollView = AlmaVirtualTimelineNSScrollView(frame: .zero)
        collapseCoordinator.onCollapseIntent = { [weak self] anchor in
            self?.registerCollapseAnchor(anchor)
        }
        installClipObservers()
        installPreCommitHeightObserver()
    }

    private final class ObserverCleanupBox: @unchecked Sendable {
        let observers: [NSObjectProtocol]
        let runLoopObservers: [CFRunLoopObserver]
        let workItems: [DispatchWorkItem]
        let timers: [Timer]
        init(
            _ observers: [NSObjectProtocol],
            runLoopObservers: [CFRunLoopObserver],
            workItems: [DispatchWorkItem],
            timers: [Timer] = []
        ) {
            self.observers = observers
            self.runLoopObservers = runLoopObservers
            self.workItems = workItems
            self.timers = timers
        }
        func cleanup() {
            for t in timers {
                t.invalidate()
            }
            for item in workItems {
                item.cancel()
            }
            for rlObs in runLoopObservers {
                CFRunLoopObserverInvalidate(rlObs)
            }
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    deinit {
        let box = ObserverCleanupBox(
            [clipBoundsObserver, clipFrameObserver].compactMap { $0 },
            runLoopObservers: [preCommitHeightObserver].compactMap { $0 },
            workItems: [deferredOverscanSyncWork, pendingIntrinsicFallbackWork, idlePrewarmWork, floorReleaseDebounceWork].compactMap { $0 },
            timers: [floorReleaseTimer].compactMap { $0 }
        )
        if Thread.isMainThread {
            box.cleanup()
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
        }
    }

    private func installPreCommitHeightObserver() {
        guard preCommitHeightObserver == nil else { return }
        // Pre-registered once at init with order 1_999_500 (strictly after AppKit/SwiftUI layout passes
        // and strictly before CoreAnimation's 2_000_000 transaction commit). Dynamically adding an observer
        // inside `onGeometryChange` misses the current `.beforeWaiting` pass and causes a 1-frame
        // NSHostingView vertical-centering jump (`-ΔH/2` up, then `+ΔH/2` downward snap on the next frame).
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true,
            1_999_500
        ) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.flushPendingIntrinsicHeights()
            }
        }
        preCommitHeightObserver = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func registerCollapseAnchor(_ anchor: AlmaTimelineCollapseCoordinator.PendingAnchor) {
        if let rowKey = anchor.rowKey, !rowKey.isEmpty {
            pendingCollapseAnchorsByRowKey[rowKey] = anchor
        }
        if !anchor.clusterID.isEmpty {
            pendingCollapseAnchorsByClusterID[anchor.clusterID] = anchor
        }
    }

    private func activeCollapseAnchor(forRowKey rowKey: String) -> AlmaTimelineCollapseCoordinator.PendingAnchor? {
        let now = CACurrentMediaTime()
        if let direct = pendingCollapseAnchorsByRowKey[rowKey] {
            if now <= direct.expiresAt {
                return direct
            }
            pendingCollapseAnchorsByRowKey.removeValue(forKey: rowKey)
        }
        var expiredClusterKeys: [String] = []
        var matched: AlmaTimelineCollapseCoordinator.PendingAnchor?
        for (clusterID, anchor) in pendingCollapseAnchorsByClusterID {
            if now > anchor.expiresAt {
                expiredClusterKeys.append(clusterID)
                continue
            }
            if rowKey.hasSuffix("-\(clusterID)") || (clusterID.hasPrefix("fallback-think-") && rowKey.hasPrefix("fthink-")) {
                matched = anchor
                break
            }
        }
        for key in expiredClusterKeys {
            pendingCollapseAnchorsByClusterID.removeValue(forKey: key)
        }
        return matched
    }

    private func enqueueIntrinsicHeight(rowKey: String, height: CGFloat) {
        pendingIntrinsicHeightsByRowKey[rowKey] = height
        if pendingIntrinsicFallbackWork == nil {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.pendingIntrinsicFallbackWork = nil
                    self?.flushPendingIntrinsicHeights()
                }
            }
            pendingIntrinsicFallbackWork = work
            DispatchQueue.main.async(execute: work)
        }
    }

    private func installClipObservers() {
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleClipBoundsChanged()
            }
        }
        clipFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleClipFrameChanged()
            }
        }
    }

    private func handleClipBoundsChanged() {
        guard !isSyncingCells else { return }
        if lastSyncedUsedRestOverscan,
           !lastSyncHadDeferredCells,
           !rows.isEmpty,
           !(dampedScroller?.isProgrammaticJumpInFlight ?? false),
           !(scrollGate?.isScrollActive ?? false) {
            let clipBounds = scrollView.contentView.bounds
            let visibleMinY = max(0, clipBounds.origin.y)
            let visibleMaxY = visibleMinY + max(1, clipBounds.height)
            let quickRange = layoutModel.visibleIndexRange(
                visibleMinY: visibleMinY,
                visibleMaxY: visibleMaxY,
                overscanTop: 460,
                overscanBottom: 460
            )
            if quickRange == lastSyncedVisibleRange {
                return
            }
        }
        syncVisibleCells(forceReconfigure: false)
    }

    private func handleClipFrameChanged() {
        let size = scrollView.contentView.bounds.size
        let prevHeight = lastReportedViewportSize.height
        if size.width > 1, size.height > 1,
           (abs(size.width - lastReportedViewportSize.width) > 0.5 || abs(size.height - lastReportedViewportSize.height) > 0.5) {
            lastReportedViewportSize = size
            onViewportSizeChanged?(size)
            if prevHeight <= 1, dampedScroller?.initialPlacement != nil {
                dampedScroller?.reapplyInitialPlacementIfNeeded()
            }
        }
        if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
        }
    }

    /// Invoked immediately when scrolling starts so idle Tier-2 prewarming yields instantly to scroll frames.
    func handleScrollBegan() {
        cancelIdlePrewarm()
    }

    /// Invoked once scrolling settles so cursor rects, resting overscan, and idle prewarming resume cleanly.
    func handleScrollSettled() {
        cancelDeferredOverscanSync()
        reclaimExcessTransientBottomPaddingIfNeeded()
        if let window = scrollView.window {
            window.invalidateCursorRects(for: scrollView)
        }
        if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
        }
        scheduleIdlePrewarm(delayMs: 12)
    }

    /// Silently trims any `transientBottomPadding` that is no longer needed to hold the current viewport origin.
    func reclaimExcessTransientBottomPaddingIfNeeded() {
        guard layoutModel.transientBottomPadding > 0.25 else { return }
        guard !(dampedScroller?.isActivelyUserScrolling ?? false),
              !(dampedScroller?.isProgrammaticJumpInFlight ?? false) else { return }
        let clipBounds = scrollView.contentView.bounds
        let viewportHeight = max(1, clipBounds.height)
        guard viewportHeight > 1 else { return }
        let currentTopY = max(0, clipBounds.origin.y)
        let neededBottom = currentTopY + viewportHeight
        let maxNeededPadding = max(0, neededBottom - layoutModel.naturalDocumentHeight)
        guard layoutModel.transientBottomPadding > maxNeededPadding + 0.5 else { return }
        _ = layoutModel.setTransientBottomPadding(maxNeededPadding)
        if let scroller = dampedScroller {
            scroller.syncDocumentResizeWithAnchor(
                targetOriginY: nil,
                shiftDeltaY: 0,
                stopChaseIfNeeded: false,
                detachIfAwayFromBottom: false
            ) {
                self.syncDocumentFrameSize()
            }
        } else {
            syncDocumentFrameSize()
        }
    }

    /// Clears any temporary bottom floor (e.g. before explicit jump-to-bottom or snap-to-bottom).
    func clearTransientBottomPadding() {
        cancelSmoothFloorRelease()
        guard layoutModel.transientBottomPadding > 0.25 else { return }
        _ = layoutModel.setTransientBottomPadding(0)
        if let scroller = dampedScroller {
            scroller.syncDocumentResizeWithAnchor(
                targetOriginY: nil,
                shiftDeltaY: 0,
                stopChaseIfNeeded: false,
                detachIfAwayFromBottom: false
            ) {
                self.syncDocumentFrameSize()
            }
        } else {
            syncDocumentFrameSize()
        }
    }

    /// Smoothly releases residual `transientBottomPadding` over ~240ms using Alma's cubic-bezier curve
    /// once streaming and its post-stream grace window have completely settled.
    func beginSmoothFloorReleaseIfNeeded() {
        floorReleaseDebounceWork?.cancel()
        floorReleaseDebounceWork = nil
        guard layoutModel.transientBottomPadding > 0.5 else { return }
        guard !(dampedScroller?.isActivelyUserScrolling ?? false),
              !(dampedScroller?.isProgrammaticJumpInFlight ?? false) else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clearTransientBottomPadding()
            return
        }
        guard floorReleaseTimer == nil else { return }
        floorReleaseStartTime = CACurrentMediaTime()
        floorReleaseStartPadding = layoutModel.transientBottomPadding
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepSmoothFloorRelease()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        floorReleaseTimer = timer
    }

    /// Schedules a debounced smooth floor release when a non-user collapse or post-stream shrink leaves
    /// residual `transientBottomPadding` after `postStreamGrace` has already expired.
    private func scheduleSmoothFloorReleaseIfNotStreaming(delayMs: Int = 140) {
        floorReleaseDebounceWork?.cancel()
        floorReleaseDebounceWork = nil
        guard !isStreamingFollowActive,
              layoutModel.transientBottomPadding > 0.5,
              !(dampedScroller?.isActivelyUserScrolling ?? false),
              !(dampedScroller?.isProgrammaticJumpInFlight ?? false) else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.floorReleaseDebounceWork = nil
                guard !self.isStreamingFollowActive else { return }
                self.beginSmoothFloorReleaseIfNeeded()
            }
        }
        floorReleaseDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(16, delayMs)), execute: work)
    }

    func cancelSmoothFloorRelease() {
        floorReleaseDebounceWork?.cancel()
        floorReleaseDebounceWork = nil
        floorReleaseTimer?.invalidate()
        floorReleaseTimer = nil
        floorReleaseStartTime = 0
        floorReleaseStartPadding = 0
    }

    private func stepSmoothFloorRelease() {
        if isStreamingFollowActive || (dampedScroller?.isActivelyUserScrolling ?? false) {
            cancelSmoothFloorRelease()
            return
        }
        let elapsed = CACurrentMediaTime() - floorReleaseStartTime
        let duration: CFTimeInterval = 0.24
        let rawT = min(1.0, max(0.0, elapsed / duration))
        // Cubic ease-out matching Alma's `w5_floor.go` release curve (`~240ms`).
        let inv = 1.0 - rawT
        let easedOut = 1.0 - inv * inv * inv
        let nextPadding = rawT >= 1.0 ? 0 : floorReleaseStartPadding * CGFloat(1.0 - easedOut)
        _ = layoutModel.setTransientBottomPadding(nextPadding)
        if let scroller = dampedScroller {
            scroller.syncDocumentResizeWithAnchor(
                targetOriginY: nil,
                shiftDeltaY: 0,
                stopChaseIfNeeded: false,
                detachIfAwayFromBottom: false
            ) {
                self.syncDocumentFrameSize()
                if !scroller.isUserDetachedFromBottom {
                    scroller.clampToBoundsIfOvershot()
                }
            }
        } else {
            syncDocumentFrameSize()
        }
        if rawT >= 1.0 || layoutModel.transientBottomPadding <= 0.25 {
            _ = layoutModel.setTransientBottomPadding(0)
            syncDocumentFrameSize()
            cancelSmoothFloorRelease()
        }
    }

    /// Ensures the rows belonging to `turnID` (e.g. a newly sent turn at the tail) are mounted and measured
    /// synchronously so `distanceFromBottom` and message-flight target coordinates reflect real heights.
    func ensureTailRowsMounted(forTurnID turnID: UUID?) {
        guard !rows.isEmpty else { return }
        if let turnID {
            for idx in rows.indices.reversed() {
                if rows[idx].layoutInput.turnID == turnID {
                    _ = ensureRowMountedAndMeasured(at: idx, pinTemporarily: false)
                } else if idx < rows.count - 12 {
                    break
                }
            }
        } else {
            _ = ensureRowMountedAndMeasured(at: rows.count - 1, pinTemporarily: false)
        }
    }

    /// Clears temporary citation/jump scroll UUID pins once a jump highlight finishes.
    func clearTemporaryPinnedScrollUUIDs() {
        pinnedScrollUUIDs.removeAll(keepingCapacity: true)
    }

    /// Updates the row dataset, column geometry, and environment, then synchronizes visible cells.
    func applyUpdate(
        threadID: UUID,
        rows newRows: [RowDescriptor],
        geometry newGeometry: ColumnGeometry,
        env newEnv: AlmaVirtualCellEnvironmentSnapshot
    ) {
        let threadChanged = (activeThreadID != threadID)
        let widthChanged = (geometry.widthHalfPt != newGeometry.widthHalfPt)
        let envChanged = (envSnapshot != newEnv)
        let originChanged = abs(geometry.columnOriginX - newGeometry.columnOriginX) > 0.25

        if threadChanged {
            cancelSmoothFloorRelease()
            cancelDeferredOverscanSync()
            cancelIdlePrewarm()
            pendingIntrinsicHeightsByRowKey.removeAll(keepingCapacity: true)
            pendingIntrinsicFallbackWork?.cancel()
            pendingIntrinsicFallbackWork = nil
            pendingCollapseAnchorsByRowKey.removeAll(keepingCapacity: true)
            pendingCollapseAnchorsByClusterID.removeAll(keepingCapacity: true)
            recycleAllMountedCells(forceReleasePinned: true)
            layoutModel.clearMeasurements()
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            prewarmedMarkdownRowKeys.removeAll(keepingCapacity: true)
            prewarmedRowKeys.removeAll(keepingCapacity: true)
            premeasuredHeightByRowKey.removeAll(keepingCapacity: true)
            idlePrewarmAnchorRange = 0..<0
            didPrewarmPoolsForActiveDataset = false
            activeThreadID = threadID
            lastSyncedVisibleRange = 0..<0
            lastSyncOriginY = 0
            scrollDirection = 0
        } else if widthChanged || envSnapshot.colorScheme != newEnv.colorScheme || envSnapshot.repoRootPath != newEnv.repoRootPath {
            if widthChanged {
                pendingIntrinsicHeightsByRowKey.removeAll(keepingCapacity: true)
                layoutModel.invalidateMeasurementsForWidthChange(newWidthHalfPt: newGeometry.widthHalfPt)
                measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            }
            prewarmedMarkdownRowKeys.removeAll(keepingCapacity: true)
            prewarmedRowKeys.removeAll(keepingCapacity: true)
            premeasuredHeightByRowKey.removeAll(keepingCapacity: true)
            idlePrewarmAnchorRange = 0..<0
        }

        var prependAnchorKey: String? = nil
        var prependAnchorOldIdx: Int = 0
        var prependAnchorOldTopY: CGFloat = 0
        if !threadChanged && !widthChanged && !rows.isEmpty && !newRows.isEmpty {
            if let idx = rows.firstIndex(where: { $0.layoutInput.bucket != .earlierBanner }),
               let topY = layoutModel.topOffset(forRowIndex: idx) {
                prependAnchorKey = rows[idx].layoutInput.rowKey
                prependAnchorOldIdx = idx
                prependAnchorOldTopY = topY
            }
        }

        let trackIncrementalBaseline = !threadChanged && !widthChanged && !rows.isEmpty && !newRows.isEmpty
        var baselineNaturalHeight: CGFloat? = trackIncrementalBaseline ? layoutModel.naturalDocumentHeight : nil
        var baselineDocHeight: CGFloat? = trackIncrementalBaseline ? (documentView?.bounds.height ?? layoutModel.totalDocumentHeight) : nil
        var baselineSpacerDelta: CGFloat = trackIncrementalBaseline ? (newGeometry.bottomSpacerHeight - geometry.bottomSpacerHeight) : 0

        lastSyncedUsedRestOverscan = false
        geometry = newGeometry
        envSnapshot = newEnv
        rows = newRows

        let layoutInputs = newRows.map(\.layoutInput)
        layoutModel.update(
            items: layoutInputs,
            topPadding: newGeometry.topPadding,
            bottomSpacerHeight: newGeometry.bottomSpacerHeight,
            widthHalfPt: newGeometry.widthHalfPt
        )

        if let anchorKey = prependAnchorKey,
           let newAnchorIdx = layoutModel.rowIndex(forRowKey: anchorKey),
           newAnchorIdx > prependAnchorOldIdx,
           let newAnchorTopY = layoutModel.topOffset(forRowIndex: newAnchorIdx) {
            let prependDeltaY = newAnchorTopY - prependAnchorOldTopY
            let clipView = scrollView.contentView
            let hasPendingTopAnchor = dampedScroller?.hasPendingTopExpansionAnchor ?? false
            if abs(prependDeltaY) > 0.5 && (clipView.bounds.origin.y > 0.5 || hasPendingTopAnchor) {
                dampedScroller?.clearPendingTopExpansionAnchor()
                if let scroller = dampedScroller {
                    scroller.syncDocumentResizeWithAnchor(
                        targetOriginY: nil,
                        shiftDeltaY: prependDeltaY,
                        stopChaseIfNeeded: false,
                        detachIfAwayFromBottom: false
                    ) {
                        self.syncDocumentFrameSize()
                    }
                } else {
                    syncDocumentFrameSize()
                    let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
                    let clampedY = min(max(0, clipView.bounds.origin.y + prependDeltaY), maxOriginY)
                    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
                    scrollView.reflectScrolledClipView(clipView)
                }
                lastSyncOriginY = max(0, scrollView.contentView.bounds.origin.y)
                baselineNaturalHeight = layoutModel.naturalDocumentHeight
                baselineDocHeight = documentView?.bounds.height ?? layoutModel.totalDocumentHeight
                baselineSpacerDelta = 0
            }
        }

        if newRows.isEmpty {
            cancelIdlePrewarm()
            syncDocumentFrameSize()
        }
        syncVisibleCells(
            forceReconfigure: widthChanged || envChanged || originChanged,
            baselineNaturalHeight: baselineNaturalHeight,
            baselineDocHeight: baselineDocHeight,
            baselineSpacerDelta: baselineSpacerDelta
        )
        if !newRows.isEmpty {
            if let docView = documentView,
               abs(docView.bounds.height - layoutModel.totalDocumentHeight) > 0.5 {
                syncDocumentFrameSize()
            }
            if scrollGate?.isScrollActive != true && !(dampedScroller?.isProgrammaticJumpInFlight ?? false) {
                scheduleIdlePrewarm(delayMs: threadChanged ? 12 : 24)
            }
        }
    }

    /// Commits any pre-measured offscreen heights collected by idle prewarming into `layoutModel`
    /// in a single batch before computing jump coordinates, keeping the visible viewport anchored
    /// so target Y offsets never shift mid-flight.
    @discardableResult
    func applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: Bool = true) -> Int {
        guard !rows.isEmpty, !premeasuredHeightByRowKey.isEmpty else { return 0 }
        let clipView = scrollView.contentView
        let visibleMinY = max(0, clipView.bounds.origin.y)
        let isPinnedToBottom = !(dampedScroller?.isUserDetachedFromBottom ?? true)
            && ((dampedScroller?.isAtBottom ?? false) || (dampedScroller?.distanceFromBottom ?? .greatestFiniteMagnitude) <= 4.0)

        var updates: [(index: Int, height: CGFloat)] = []
        updates.reserveCapacity(min(rows.count, premeasuredHeightByRowKey.count))

        for idx in rows.indices {
            let desc = rows[idx]
            let key = desc.layoutInput.rowKey
            guard let pre = premeasuredHeightByRowKey[key],
                  pre.signature == desc.contentSignature else {
                continue
            }
            premeasuredHeightByRowKey.removeValue(forKey: key)
            measuredSignaturesByRowKey[key] = desc.contentSignature
            if layoutModel.isMeasured[idx],
               abs(layoutModel.contentHeights[idx] - pre.height) <= 0.5 {
                continue
            }
            updates.append((index: idx, height: pre.height))
        }

        let batchResult = layoutModel.commitMeasuredHeightsBatch(
            updates,
            viewportTopY: visibleMinY,
            isPinnedToBottom: isPinnedToBottom
        )
        let committedCount = batchResult.changedCount
        let aboveDelta = batchResult.aboveDelta

        if committedCount > 0 {
            lastSyncedUsedRestOverscan = false
            let shiftY = (compensateVisibleScroll && !isPinnedToBottom && visibleMinY > 0.5 && abs(aboveDelta) > 0.25)
                ? aboveDelta
                : 0
            if let scroller = dampedScroller {
                scroller.syncDocumentResizeWithAnchor(
                    targetOriginY: nil,
                    shiftDeltaY: shiftY,
                    stopChaseIfNeeded: false,
                    detachIfAwayFromBottom: false
                ) {
                    self.syncDocumentFrameSize()
                }
            } else {
                syncDocumentFrameSize()
                if abs(shiftY) > 0.25 {
                    let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
                    let clampedY = min(max(0, visibleMinY + shiftY), maxOriginY)
                    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
                    scrollView.reflectScrolledClipView(clipView)
                }
            }
        }
        return committedCount
    }

    /// Updates only the bottom spacer (e.g. composer height change) without rebuilding rows,
    /// atomically keeping bottom-pinned content aligned with the composer edge inside one transaction.
    /// When `preserveFloorOnShrink` is true (e.g. clearing a multiline draft right as Send initiates),
    /// any temporary bottom spacer contraction is absorbed into `transientBottomPadding` so AppKit
    /// `NSClipView` never clamps/yanks existing messages downward before the outgoing bubble scrolls.
    func updateBottomSpacerHeight(_ newBottomSpacer: CGFloat, preserveFloorOnShrink: Bool = false) {
        let wasPinnedAtBottom = !(dampedScroller?.isUserDetachedFromBottom ?? true)
            && ((dampedScroller?.isAtBottom ?? false) || (dampedScroller?.distanceFromBottom ?? .greatestFiniteMagnitude) <= 6.0)
        let isJumpActive = (dampedScroller?.isProgrammaticJumpInFlight ?? false) || preserveFloorOnShrink
        let delta = layoutModel.updateBottomSpacer(newBottomSpacer)
        if abs(delta) > 0.25 {
            if isJumpActive && delta < -0.25 {
                _ = layoutModel.setTransientBottomPadding(layoutModel.transientBottomPadding + (-delta))
            }
            geometry = ColumnGeometry(
                viewportWidth: geometry.viewportWidth,
                leadingInset: geometry.leadingInset,
                trailingInset: geometry.trailingInset,
                columnOriginX: geometry.columnOriginX,
                contentWidth: geometry.contentWidth,
                topPadding: geometry.topPadding,
                bottomSpacerHeight: max(0, newBottomSpacer)
            )
            if let scroller = dampedScroller {
                let shiftDeltaY: CGFloat = (!isJumpActive && wasPinnedAtBottom) ? delta : 0
                scroller.syncDocumentResizeWithAnchor(
                    targetOriginY: nil,
                    shiftDeltaY: shiftDeltaY,
                    stopChaseIfNeeded: false,
                    detachIfAwayFromBottom: false
                ) {
                    self.syncDocumentFrameSize()
                }
            } else {
                syncDocumentFrameSize()
            }
        }
    }

    /// O(1) lookup for a target turn/steer/citation row top offset, optionally pre-measuring the target
    /// row without forcing a full-tree layout pass.
    func resolveAndPrepareJumpOffset(
        forTargetUUID targetUUID: UUID,
        centerInViewport: Bool,
        measureTargetIfNeeded: Bool = true
    ) -> CGFloat? {
        _ = applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: true)
        guard let targetIdx = layoutModel.rowIndex(forScrollUUID: targetUUID) else { return nil }
        if measureTargetIfNeeded && !layoutModel.isMeasured[targetIdx] {
            _ = ensureRowMountedAndMeasured(at: targetIdx, pinTemporarily: true)
        }
        guard let rawTop = layoutModel.topOffset(forRowIndex: targetIdx) else { return nil }
        let clipHeight = max(1, scrollView.contentView.bounds.height)
        let maxOffset = max(0, layoutModel.totalDocumentHeight - clipHeight)
        let adjusted = centerInViewport
            ? max(0, rawTop - max(0, (clipHeight - 96) * 0.36))
            : max(0, rawTop)
        return min(adjusted, maxOffset)
    }

    /// Ensures the cell for `targetUUID` is mounted so citation snippet matching can inspect its `SelectableTextView`.
    @discardableResult
    func ensureTargetRowMounted(forTargetUUID targetUUID: UUID) -> AlmaVirtualCellHostView? {
        guard let idx = layoutModel.rowIndex(forScrollUUID: targetUUID) else { return nil }
        return ensureRowMountedAndMeasured(at: idx, pinTemporarily: true)
    }

    /// Returns the mounted cell hosting `targetUUID`, if currently mounted.
    func mountedCell(forTargetUUID targetUUID: UUID) -> AlmaVirtualCellHostView? {
        guard let idx = layoutModel.rowIndex(forScrollUUID: targetUUID),
              rows.indices.contains(idx) else { return nil }
        return mountedCellsByRowKey[rows[idx].layoutInput.rowKey]
    }

    /// Returns the mounted cell hosting `rowKey`, if currently mounted.
    func mountedCell(forRowKey rowKey: String) -> AlmaVirtualCellHostView? {
        mountedCellsByRowKey[rowKey]
    }

    /// Direct O(1) scrub jump to a target offset with immediate visible-cell sync and zero `layoutSubtreeIfNeeded`.
    func scrubToTopOffsetY(_ offsetY: CGFloat) {
        guard let docView = documentView else { return }
        scrollGate?.noteScrollImpulse()
        let clipView = scrollView.contentView
        let maxY = max(0, docView.bounds.height - clipView.bounds.height)
        let clampedY = min(max(0, offsetY), maxY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
        scrollView.reflectScrolledClipView(clipView)
        CATransaction.commit()
        syncVisibleCells(forceReconfigure: false)
    }

    func clearForReuseOrDismantle() {
        cancelSmoothFloorRelease()
        cancelDeferredOverscanSync()
        cancelIdlePrewarm()
        lastSyncHadDeferredCells = false
        lastSyncedUsedRestOverscan = false
        lastSyncedVisibleRange = 0..<0
        pendingIntrinsicHeightsByRowKey.removeAll(keepingCapacity: false)
        pendingIntrinsicFallbackWork?.cancel()
        pendingIntrinsicFallbackWork = nil
        pendingCollapseAnchorsByRowKey.removeAll(keepingCapacity: false)
        pendingCollapseAnchorsByClusterID.removeAll(keepingCapacity: false)
        recycleAllMountedCells(forceReleasePinned: true)
        for pool in reusePoolByBucket.values {
            for cell in pool {
                cell.removeFromSuperviewWithoutNeedingDisplay()
            }
        }
        reusePoolByBucket.removeAll(keepingCapacity: false)
        layoutModel.clearMeasurements()
        measuredSignaturesByRowKey.removeAll(keepingCapacity: false)
        prewarmedMarkdownRowKeys.removeAll(keepingCapacity: false)
        prewarmedRowKeys.removeAll(keepingCapacity: false)
        premeasuredHeightByRowKey.removeAll(keepingCapacity: false)
        idlePrewarmQueue.removeAll(keepingCapacity: false)
        idlePrewarmAnchorRange = 0..<0
        didPrewarmPoolsForActiveDataset = false
        rows.removeAll(keepingCapacity: false)
        activeThreadID = nil
    }

    // MARK: - Core Viewport Sync & Cell Recycling

    func syncVisibleCells(
        forceReconfigure: Bool,
        baselineNaturalHeight: CGFloat? = nil,
        baselineDocHeight: CGFloat? = nil,
        baselineSpacerDelta: CGFloat = 0
    ) {
        guard let docView = documentView, !isSyncingCells else { return }
        isSyncingCells = true
        defer { isSyncingCells = false }

        let syncStartTime = CACurrentMediaTime()
        let clipBounds = scrollView.contentView.bounds
        let viewportHeight = max(1, clipBounds.height)
        let visibleMinY = max(0, clipBounds.origin.y)
        let visibleMaxY = visibleMinY + viewportHeight
        let resolvedBaselineNaturalHeight = baselineNaturalHeight ?? layoutModel.naturalDocumentHeight
        let resolvedBaselineDocHeight = baselineDocHeight ?? docView.bounds.height

        let originDelta = visibleMinY - lastSyncOriginY
        if abs(originDelta) > 1.0 {
            scrollDirection = originDelta > 0 ? 1 : -1
        }
        lastSyncOriginY = visibleMinY

        // Dynamic directional overscan: prioritize the leading edge during manual fast scrolling
        // and programmatic jumps while keeping rest-state buffering symmetric.
        let isProgrammaticJump = dampedScroller?.isProgrammaticJumpInFlight ?? false
        let isFastScrolling = scrollGate?.isScrollActive ?? false
        if isFastScrolling || isProgrammaticJump {
            cancelIdlePrewarm()
        }
        let resolvedOverscan = Self.resolveOverscanInsets(
            viewportHeight: viewportHeight,
            isProgrammaticJump: isProgrammaticJump,
            isFastScrolling: isFastScrolling,
            scrollDirection: scrollDirection
        )
        let overscanTop = resolvedOverscan.top
        let overscanBottom = resolvedOverscan.bottom
        let usedRestOverscan = !isProgrammaticJump && !isFastScrolling

        let desiredRange = layoutModel.visibleIndexRange(
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY,
            overscanTop: overscanTop,
            overscanBottom: overscanBottom
        )
        let coreVisibleRange = layoutModel.visibleIndexRange(
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY,
            overscanTop: 40,
            overscanBottom: 40
        )
        lastSyncedVisibleRange = desiredRange
        lastSyncedUsedRestOverscan = usedRestOverscan

        let destinationRange: Range<Int> = {
            guard isProgrammaticJump, let destTopY = dampedScroller?.easedJumpTargetTopOffsetY else {
                return 0..<0
            }
            return layoutModel.visibleIndexRange(
                visibleMinY: destTopY,
                visibleMaxY: destTopY + viewportHeight,
                overscanTop: 320,
                overscanBottom: 320
            )
        }()

        var desiredKeys = Set<String>()
        desiredKeys.reserveCapacity(desiredRange.count + destinationRange.count + 4)
        for idx in desiredRange {
            desiredKeys.insert(rows[idx].layoutInput.rowKey)
        }
        for idx in destinationRange where mountedCellsByRowKey[rows[idx].layoutInput.rowKey] != nil {
            desiredKeys.insert(rows[idx].layoutInput.rowKey)
        }
        // Keep the trailing active streaming rows mounted so bottom auto-follow never stalls.
        if let last = rows.last {
            desiredKeys.insert(last.layoutInput.rowKey)
        }

        // 1. Recycle cells that left the desired window (unless pinned by active selection / flight / citation / destination).
        let activeSelectionHost = AlmaActiveSelectionRegistry.shared.activeSelectionHostView
        let activeFlightTurnID = flightCoordinator?.activeFlight?.targetTurnID

        var keysToRecycle: [String] = []
        for (key, cell) in mountedCellsByRowKey {
            if layoutModel.rowIndex(forRowKey: key) == nil {
                keysToRecycle.append(key)
                continue
            }
            if desiredKeys.contains(key) {
                continue
            }
            if isCellPinnedKeepAlive(
                cell,
                activeSelectionHost: activeSelectionHost,
                activeFlightTurnID: activeFlightTurnID
            ) {
                // Keep mounted at its real document frame (naturally clipped offscreen by NSClipView; NEVER set isHidden).
                continue
            }
            keysToRecycle.append(key)
        }

        for key in keysToRecycle {
            if let cell = mountedCellsByRowKey.removeValue(forKey: key) {
                mountedSignaturesByRowKey.removeValue(forKey: key)
                returnCellToPool(cell)
            }
        }

        // 2. Mount or update desired rows: every visible row in `coreVisibleRange` always mounts real
        // content with immediate subtree layout (zero blank screens, zero fake placeholders); only
        // offscreen overscan rows honor per-frame time budgets, plus progressive destination pre-mounting.
        let isFarJumpFlight = (dampedScroller?.isHighVelocityJumpFlight ?? false)
            || (isProgrammaticJump && abs(originDelta) > 48)
        let useOverscanFrameBudget = !forceReconfigure
        let orderedIndices: [Int]
        if (useOverscanFrameBudget || isFarJumpFlight) && desiredRange.count > coreVisibleRange.count {
            var list: [Int] = []
            list.reserveCapacity(desiredRange.count)
            for idx in coreVisibleRange where desiredRange.contains(idx) {
                list.append(idx)
            }
            let topOverscan = desiredRange.lowerBound..<min(desiredRange.upperBound, coreVisibleRange.lowerBound)
            let bottomOverscan = max(desiredRange.lowerBound, coreVisibleRange.upperBound)..<desiredRange.upperBound
            if scrollDirection < 0 {
                // Scrolling up: prioritize rows immediately above the viewport first.
                for idx in topOverscan.reversed() { list.append(idx) }
                for idx in bottomOverscan { list.append(idx) }
            } else {
                // Scrolling down or neutral: prioritize rows immediately below the viewport first.
                for idx in bottomOverscan { list.append(idx) }
                for idx in topOverscan.reversed() { list.append(idx) }
            }
            orderedIndices = list
        } else {
            orderedIndices = Array(desiredRange)
        }

        var accumulatedTopCompensation: CGFloat = 0
        var anyHeightChanged = false
        var collapseTarget: (rowIndex: Int, headerLocalMinY: CGFloat, isUserInitiated: Bool)? = nil
        var deferredAnyOverscanRow = false
        var coldMountedCount = 0
        let isPinnedToBottom = !(dampedScroller?.isUserDetachedFromBottom ?? true)
            && (dampedScroller?.isAtBottom ?? false)
        let overscanBudgetSeconds: CFTimeInterval = isFarJumpFlight ? 0.0018 : (isProgrammaticJump ? 0.0028 : 0.0045)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for idx in orderedIndices {
            let desc = rows[idx]
            let key = desc.layoutInput.rowKey
            let existingCell = mountedCellsByRowKey[key]
            let isCoreVisible = coreVisibleRange.contains(idx)

            if !isCoreVisible && existingCell == nil && !forceReconfigure {
                if useOverscanFrameBudget && (CACurrentMediaTime() - syncStartTime >= overscanBudgetSeconds) {
                    deferredAnyOverscanRow = true
                    continue
                }
                if isProgrammaticJump && coldMountedCount >= 1 && (CACurrentMediaTime() - syncStartTime >= overscanBudgetSeconds) {
                    deferredAnyOverscanRow = true
                    continue
                }
            }

            let cell: AlmaVirtualCellHostView
            let needsConfigure: Bool

            if let existingCell {
                cell = existingCell
                needsConfigure = forceReconfigure || (mountedSignaturesByRowKey[key] != desc.contentSignature)
            } else {
                cell = acquireCell(for: desc.layoutInput.bucket)
                mountedCellsByRowKey[key] = cell
                needsConfigure = true
                coldMountedCount += 1
            }

            if needsConfigure {
                cell.isSuppressingHeightCallbacks = true
                cell.configure(
                    rowKey: key,
                    turnID: desc.layoutInput.turnID,
                    scrollUUID: desc.layoutInput.scrollUUID,
                    contentWidth: geometry.contentWidth,
                    env: envSnapshot,
                    viewBuilder: desc.buildView
                )
                mountedSignaturesByRowKey[key] = desc.contentSignature
                cell.onMeasuredHeightChanged = { [weak self] changedKey, newHeight in
                    self?.handleDynamicCellHeightChange(rowKey: changedKey, newHeight: newHeight)
                }
                cell.onPendingIntrinsicHeight = { [weak self] changedKey, newHeight in
                    self?.enqueueIntrinsicHeight(rowKey: changedKey, height: newHeight)
                }
            }

            if cell.superview !== docView {
                docView.addSubview(cell)
            }
            if cell.isHidden {
                cell.isHidden = false
            }

            let needsMeasure = !layoutModel.isMeasured[idx]
                || (measuredSignaturesByRowKey[key] != desc.contentSignature)
                || forceReconfigure
            if needsMeasure {
                let measured: CGFloat
                if !forceReconfigure,
                   let pre = premeasuredHeightByRowKey[key],
                   pre.signature == desc.contentSignature {
                    measured = pre.height
                } else {
                    measured = cell.measureNaturalHeight(forWidth: geometry.contentWidth)
                    premeasuredHeightByRowKey[key] = (desc.contentSignature, measured)
                }
                measuredSignaturesByRowKey[key] = desc.contentSignature
                let updateRes = layoutModel.commitMeasuredHeight(measured, at: idx)
                if updateRes.changed {
                    anyHeightChanged = true
                    if !forceReconfigure,
                       updateRes.heightDelta < -0.5,
                       let pendingAnchor = activeCollapseAnchor(forRowKey: key) {
                        let strictlyAboveViewport = updateRes.previousRowBottomY <= visibleMinY + accumulatedTopCompensation + 2.0
                        let hasRowsBelow = idx < layoutModel.items.count - 1
                        if !pendingAnchor.isUserInitiated && strictlyAboveViewport && hasRowsBelow {
                            accumulatedTopCompensation += updateRes.heightDelta
                        } else {
                            collapseTarget = (
                                rowIndex: idx,
                                headerLocalMinY: pendingAnchor.headerLocalMinY,
                                isUserInitiated: pendingAnchor.isUserInitiated
                            )
                        }
                    } else {
                        accumulatedTopCompensation += AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                            previousRowBottomY: updateRes.previousRowBottomY,
                            heightDelta: updateRes.heightDelta,
                            currentViewportTopY: visibleMinY + accumulatedTopCompensation,
                            isUserPinnedToBottom: isPinnedToBottom
                        )
                    }
                }
            }

            if let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(
                    NSRect(
                        x: geometry.columnOriginX,
                        y: yRange.minY,
                        width: geometry.contentWidth,
                        height: yRange.height
                    ),
                    forceLayoutSubtree: isCoreVisible
                )
            }
            cell.isSuppressingHeightCallbacks = false
        }

        // Pre-mount 1-2 destination cells per frame after Frame-0 takeoff (never on Frame-0)
        // when within frame budget, keeping them mounted offscreen until landing.
        let flightProgress = dampedScroller?.easedScrollProgress ?? 1.0
        if isProgrammaticJump && !destinationRange.isEmpty,
           flightProgress >= 0.06,
           (CACurrentMediaTime() - syncStartTime) < 0.0065 {
            let destStartTime = CACurrentMediaTime()
            let destBudgetSeconds: CFTimeInterval = 0.0028
            let orderedDestIndices: [Int] = scrollDirection < 0
                ? Array(destinationRange.reversed())
                : Array(destinationRange)
            var mountedDestCount = 0
            var firstFallbackIndex: Int? = nil
            for idx in orderedDestIndices {
                if mountedDestCount >= 2 || (mountedDestCount >= 1 && (CACurrentMediaTime() - destStartTime) >= destBudgetSeconds) {
                    break
                }
                let desc = rows[idx]
                let key = desc.layoutInput.rowKey
                guard mountedCellsByRowKey[key] == nil else { continue }
                if let md = desc.prewarmMarkdown, !md.isEmpty, !MarkdownBlockCache.shared.isCached(md) {
                    if firstFallbackIndex == nil {
                        firstFallbackIndex = idx
                    }
                    continue
                }
                if premountWarmDestinationCell(at: idx, desc: desc, in: docView) {
                    anyHeightChanged = true
                }
                mountedDestCount += 1
            }

            if mountedDestCount == 0,
               flightProgress >= 0.45,
               let fallbackIdx = firstFallbackIndex {
                if premountWarmDestinationCell(at: fallbackIdx, desc: rows[fallbackIdx], in: docView) {
                    anyHeightChanged = true
                }
            }
        }

        // Re-align any mounted visible/overscan cells whose offsets shifted after an earlier row committed a new height.
        if anyHeightChanged || abs(accumulatedTopCompensation) > 0.25 || useOverscanFrameBudget {
            for idx in desiredRange {
                let key = rows[idx].layoutInput.rowKey
                if let cell = mountedCellsByRowKey[key],
                   let yRange = layoutModel.frameYRange(at: idx),
                   abs(cell.frame.minY - yRange.minY) > 0.25 || abs(cell.frame.height - yRange.height) > 0.25 {
                    cell.isSuppressingHeightCallbacks = true
                    cell.applyFrame(
                        NSRect(
                            x: geometry.columnOriginX,
                            y: yRange.minY,
                            width: geometry.contentWidth,
                            height: yRange.height
                        ),
                        forceLayoutSubtree: coreVisibleRange.contains(idx)
                    )
                    cell.isSuppressingHeightCallbacks = false
                }
            }
        }

        // 3. Re-position any pinned offscreen cells and synchronize total document height.
        for (key, cell) in mountedCellsByRowKey where !desiredKeys.contains(key) {
            if let idx = layoutModel.rowIndex(forRowKey: key),
               let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(
                    NSRect(
                        x: geometry.columnOriginX,
                        y: yRange.minY,
                        width: geometry.contentWidth,
                        height: yRange.height
                    ),
                    forceLayoutSubtree: false
                )
            }
        }

        // 4. Honor explicit tool/activity collapse anchors; otherwise consume temporary floor on growth,
        //    protect against transient streaming contraction, and apply zero-jump top compensation before
        //    exposing genuine below-fold growth to the scroller.
        if let collapseTarget {
            applyCollapseAnchorPlan(
                collapseTarget: collapseTarget,
                currentViewportTopY: max(0, visibleMinY + accumulatedTopCompensation),
                viewportHeight: viewportHeight,
                isPinnedToBottom: isPinnedToBottom
            )
        } else {
            var nonEmptyClampOriginY: CGFloat? = nil
            if !forceReconfigure {
                let totalNaturalDelta = layoutModel.naturalDocumentHeight - resolvedBaselineNaturalHeight
                let naturalContentDelta = totalNaturalDelta - baselineSpacerDelta
                let belowTopEdgeDelta = naturalContentDelta - accumulatedTopCompensation
                let targetTopY = max(0, visibleMinY + accumulatedTopCompensation)
                if naturalContentDelta < -0.25,
                   let clamp = resolvedNonEmptyViewportClamp(targetTopY: targetTopY, viewportHeight: viewportHeight) {
                    _ = layoutModel.setTransientBottomPadding(clamp.requiredPad)
                    nonEmptyClampOriginY = clamp.originY
                    if clamp.requiredPad > 0.5 && !isStreamingFollowActive {
                        scheduleSmoothFloorReleaseIfNotStreaming(delayMs: 240)
                    }
                } else if belowTopEdgeDelta > 0.25 && layoutModel.transientBottomPadding > 0.25 {
                    _ = layoutModel.consumeTransientBottomPadding(forGrowth: belowTopEdgeDelta)
                } else if belowTopEdgeDelta < -12.0 && isStreamingFollowActive {
                    let neededBottom = targetTopY + viewportHeight
                    if targetTopY > 0.5 && layoutModel.naturalDocumentHeight < neededBottom {
                        let floored = min(CGFloat(640), max(layoutModel.transientBottomPadding, neededBottom - layoutModel.naturalDocumentHeight))
                        _ = layoutModel.setTransientBottomPadding(floored)
                    } else if layoutModel.naturalDocumentHeight > viewportHeight + 1 {
                        let floored = min(CGFloat(640), layoutModel.transientBottomPadding + (-belowTopEdgeDelta))
                        _ = layoutModel.setTransientBottomPadding(floored)
                    }
                }
            }

            if let nonEmptyClampOriginY {
                if let scroller = dampedScroller {
                    scroller.syncDocumentResizeWithAnchor(
                        targetOriginY: nonEmptyClampOriginY,
                        shiftDeltaY: 0,
                        stopChaseIfNeeded: true,
                        detachIfAwayFromBottom: false
                    ) {
                        self.syncDocumentFrameSize()
                    }
                } else {
                    syncDocumentFrameSize()
                    let clipView = scrollView.contentView
                    let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
                    let clampedY = min(max(0, nonEmptyClampOriginY), maxOriginY)
                    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
                    scrollView.reflectScrolledClipView(clipView)
                }
            } else {
                commitDocumentHeightAndTopCompensation(
                    accumulatedTopCompensation: accumulatedTopCompensation,
                    previousDocHeight: resolvedBaselineDocHeight
                )
            }
        }
        CATransaction.commit()

        lastSyncHadDeferredCells = deferredAnyOverscanRow
        if lastSyncHadDeferredCells {
            scheduleDeferredOverscanSync(delayMs: 8)
        } else {
            cancelDeferredOverscanSync()
        }
    }

    private func premountWarmDestinationCell(
        at idx: Int,
        desc: RowDescriptor,
        in docView: NSView
    ) -> Bool {
        let key = desc.layoutInput.rowKey
        let cell = acquireCell(for: desc.layoutInput.bucket)
        mountedCellsByRowKey[key] = cell
        cell.isSuppressingHeightCallbacks = true
        cell.configure(
            rowKey: key,
            turnID: desc.layoutInput.turnID,
            scrollUUID: desc.layoutInput.scrollUUID,
            contentWidth: geometry.contentWidth,
            env: envSnapshot,
            viewBuilder: desc.buildView
        )
        mountedSignaturesByRowKey[key] = desc.contentSignature
        cell.onMeasuredHeightChanged = { [weak self] changedKey, newHeight in
            self?.handleDynamicCellHeightChange(rowKey: changedKey, newHeight: newHeight)
        }
        cell.onPendingIntrinsicHeight = { [weak self] changedKey, newHeight in
            self?.enqueueIntrinsicHeight(rowKey: changedKey, height: newHeight)
        }
        if cell.superview !== docView {
            docView.addSubview(cell)
        }
        if cell.isHidden {
            cell.isHidden = false
        }
        var heightChanged = false
        if !layoutModel.isMeasured[idx] || measuredSignaturesByRowKey[key] != desc.contentSignature {
            let measured: CGFloat
            if let pre = premeasuredHeightByRowKey[key], pre.signature == desc.contentSignature {
                measured = pre.height
            } else {
                measured = cell.measureNaturalHeight(forWidth: geometry.contentWidth)
                premeasuredHeightByRowKey[key] = (desc.contentSignature, measured)
            }
            measuredSignaturesByRowKey[key] = desc.contentSignature
            let res = layoutModel.commitMeasuredHeight(measured, at: idx)
            heightChanged = res.changed
        }
        if let yRange = layoutModel.frameYRange(at: idx) {
            cell.applyFrame(
                NSRect(
                    x: geometry.columnOriginX,
                    y: yRange.minY,
                    width: geometry.contentWidth,
                    height: yRange.height
                ),
                forceLayoutSubtree: true
            )
            Self.prewarmTextKitGlyphsIfCompact(in: cell, maxCharacters: 12_000)
        }
        cell.isSuppressingHeightCallbacks = false
        return heightChanged
    }

    private static func prewarmTextKitGlyphsIfCompact(in root: NSView, maxCharacters: Int) {
        if let tv = root as? AlmaSelectableMarkdownText.SelectableTextView {
            if let storage = tv.textStorage,
               storage.length > 0,
               storage.length <= maxCharacters,
               let textContainer = tv.textContainer {
                tv.markdownLayoutManager.ensureLayout(for: textContainer)
            }
            return
        }
        for subview in root.subviews {
            prewarmTextKitGlyphsIfCompact(in: subview, maxCharacters: maxCharacters)
        }
    }

    private func scheduleDeferredOverscanSync(delayMs: Int = 12) {
        guard deferredOverscanSyncWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.deferredOverscanSyncWork = nil
                guard !self.isSyncingCells, !self.rows.isEmpty else { return }
                self.syncVisibleCells(forceReconfigure: false)
            }
        }
        deferredOverscanSyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(1, delayMs)), execute: work)
    }

    private func applyCollapseAnchorPlan(
        collapseTarget: (rowIndex: Int, headerLocalMinY: CGFloat, isUserInitiated: Bool),
        currentViewportTopY: CGFloat,
        viewportHeight: CGFloat,
        isPinnedToBottom: Bool
    ) {
        let headerDocY = (layoutModel.topOffset(forRowIndex: collapseTarget.rowIndex) ?? 0)
            + collapseTarget.headerLocalMinY
        let plan = AlmaVirtualTimelineLayoutModel.resolveCollapseScrollAnchor(
            headerDocY: headerDocY,
            currentViewportTopY: currentViewportTopY,
            viewportHeight: viewportHeight,
            naturalNewDocumentHeight: layoutModel.naturalDocumentHeight,
            firstLineTopInset: geometry.topPadding,
            naturalContentBottomY: layoutModel.naturalContentBottomY
        )
        _ = layoutModel.setTransientBottomPadding(plan.requiredTransientBottomPadding)
        if let scroller = dampedScroller {
            let keepChaseRunning = !collapseTarget.isUserInitiated && isStreamingFollowActive && isPinnedToBottom
            let resolvedTargetOriginY: CGFloat? = (
                !keepChaseRunning
                || plan.alignedHeaderToFirstLine
                || plan.requiredTransientBottomPadding > 0.25
            ) ? plan.targetOriginY : nil
            scroller.syncDocumentResizeWithAnchor(
                targetOriginY: resolvedTargetOriginY,
                shiftDeltaY: 0,
                stopChaseIfNeeded: !keepChaseRunning,
                detachIfAwayFromBottom: collapseTarget.isUserInitiated
            ) {
                self.syncDocumentFrameSize()
            }
        } else {
            syncDocumentFrameSize()
            let clipView = scrollView.contentView
            let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
            let clampedY = min(max(0, plan.targetOriginY), maxOriginY)
            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
            scrollView.reflectScrolledClipView(clipView)
        }
        if !collapseTarget.isUserInitiated && layoutModel.transientBottomPadding > 0.5 && !isStreamingFollowActive {
            scheduleSmoothFloorReleaseIfNotStreaming(delayMs: 140)
        }
    }

    /// Resolves a safe scroll clamp when content shrinkage would leave the viewport stranded below real rows,
    /// without hijacking an active programmatic send jump or pushing a newly sent user bubble above screen line 1.
    private func resolvedNonEmptyViewportClamp(
        targetTopY: CGFloat,
        viewportHeight: CGFloat
    ) -> (originY: CGFloat, requiredPad: CGFloat)? {
        guard !layoutModel.items.isEmpty,
              !(dampedScroller?.isProgrammaticJumpInFlight ?? false),
              layoutModel.naturalContentBottomY < targetTopY + 32.0 - 0.5 else {
            return nil
        }
        let naturalMaxOriginY = max(0, layoutModel.naturalDocumentHeight - viewportHeight)
        if layoutModel.naturalDocumentHeight >= viewportHeight,
           layoutModel.naturalContentBottomY >= naturalMaxOriginY + 32.0 - 0.5 {
            return (originY: naturalMaxOriginY, requiredPad: 0)
        }
        let anchorTopY: CGFloat = {
            if let lastItem = layoutModel.items.last,
               lastItem.rowKey.hasPrefix("wait-") || lastItem.bucket == .assistantFooter,
               let turnRange = layoutModel.turnUnionYRange(forTurnID: lastItem.turnID),
               layoutModel.naturalContentBottomY - turnRange.minY <= max(120, viewportHeight - layoutModel.bottomSpacerHeight) {
                return turnRange.minY
            }
            return layoutModel.lastRowTopY
        }()
        let clampedOrigin = max(0, anchorTopY - geometry.topPadding)
        let neededBottom = clampedOrigin + viewportHeight
        let requiredPad: CGFloat = (clampedOrigin > 0.5 && layoutModel.naturalDocumentHeight < neededBottom)
            ? ceil((neededBottom - layoutModel.naturalDocumentHeight) * 2.0) / 2.0
            : 0
        return (originY: clampedOrigin, requiredPad: requiredPad)
    }

    private func cancelDeferredOverscanSync() {
        deferredOverscanSyncWork?.cancel()
        deferredOverscanSyncWork = nil
    }

    // MARK: - Idle Time-Sliced Tier-2 Prewarmer & Pool Warmup

    private func cancelIdlePrewarm() {
        prewarmGeneration &+= 1
        idlePrewarmWork?.cancel()
        idlePrewarmWork = nil
    }

    private func scheduleIdlePrewarm(delayMs: Int) {
        cancelIdlePrewarm()
        guard !rows.isEmpty else { return }
        rebuildIdlePrewarmQueue()
        guard !didPrewarmPoolsForActiveDataset || idlePrewarmQueueCursor < idlePrewarmQueue.count else { return }
        let expectedGen = prewarmGeneration
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.runIdlePrewarmSlice(expectedGeneration: expectedGen)
            }
        }
        idlePrewarmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(1, delayMs)), execute: work)
    }

    private func rebuildIdlePrewarmQueue() {
        idlePrewarmQueue.removeAll(keepingCapacity: true)
        idlePrewarmQueueCursor = 0
        idlePrewarmSegmentCursor = 0
        idlePrewarmAnchorRange = lastSyncedVisibleRange
        guard !rows.isEmpty else { return }

        let lower = max(0, min(rows.count, lastSyncedVisibleRange.lowerBound))
        let upper = max(lower, min(rows.count, lastSyncedVisibleRange.upperBound))
        let prioritizeUpward: Bool = {
            if scrollDirection < 0 { return true }
            if scrollDirection > 0 { return false }
            // Default in Agent conversations: user opens at the bottom and scrolls upward.
            return upper >= rows.count - 2 || lower > 0
        }()

        var upCursor = lower - 1
        var downCursor = upper
        var remaining = rows.count
        while remaining > 0 && (upCursor >= 0 || downCursor < rows.count) {
            if prioritizeUpward {
                var burst = 0
                while burst < 3 && upCursor >= 0 {
                    if !prewarmedRowKeys.contains(rows[upCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(upCursor)
                    }
                    upCursor -= 1
                    burst += 1
                    remaining -= 1
                }
                if downCursor < rows.count {
                    if !prewarmedRowKeys.contains(rows[downCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(downCursor)
                    }
                    downCursor += 1
                    remaining -= 1
                }
            } else {
                var burst = 0
                while burst < 3 && downCursor < rows.count {
                    if !prewarmedRowKeys.contains(rows[downCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(downCursor)
                    }
                    downCursor += 1
                    burst += 1
                    remaining -= 1
                }
                if upCursor >= 0 {
                    if !prewarmedRowKeys.contains(rows[upCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(upCursor)
                    }
                    upCursor -= 1
                    remaining -= 1
                }
            }
        }
    }

    private func runIdlePrewarmSlice(expectedGeneration: UInt64) {
        idlePrewarmWork = nil
        guard prewarmGeneration == expectedGeneration else { return }
        guard scrollGate?.isScrollActive != true,
              !(dampedScroller?.isProgrammaticJumpInFlight ?? false),
              scrollView.window != nil,
              !scrollView.isHiddenOrHasHiddenAncestor,
              !rows.isEmpty else {
            return
        }
        let hasMore = executeIdlePrewarmSlice(budgetSeconds: 0.0048)
        guard prewarmGeneration == expectedGeneration, hasMore else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.runIdlePrewarmSlice(expectedGeneration: expectedGeneration)
            }
        }
        idlePrewarmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(6), execute: work)
    }

    /// Runs a single bounded Tier-2 + pool + ViewGraph prewarm slice. Returns `true` if more work remains.
    @discardableResult
    func stepIdlePrewarmSliceForTesting(budgetSeconds: CFTimeInterval = 0.0048) -> Bool {
        if idlePrewarmAnchorRange != lastSyncedVisibleRange || (idlePrewarmQueue.isEmpty && !rows.isEmpty) {
            rebuildIdlePrewarmQueue()
        }
        return executeIdlePrewarmSlice(budgetSeconds: budgetSeconds)
    }

    @discardableResult
    private func executeIdlePrewarmSlice(budgetSeconds: CFTimeInterval) -> Bool {
        guard let docView = documentView, !rows.isEmpty else { return false }
        if idlePrewarmAnchorRange != lastSyncedVisibleRange {
            rebuildIdlePrewarmQueue()
        }
        let sliceStart = CACurrentMediaTime()

        // Phase A: Pre-warm baseline AppKit text/table & hidden cell pools (1 item per step within budget).
        if !didPrewarmPoolsForActiveDataset {
            if AlmaSelectableMarkdownText.Pool.prewarmOneInlineIfNeeded(targetCount: 28) {
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }
            if AlmaSelectableMarkdownText.Pool.prewarmOnePrestyledIfNeeded(targetCount: 10) {
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }
            let hasPotentialTable = rows.contains { $0.prewarmMarkdown?.contains("|") == true }
            if hasPotentialTable, MarkdownNativeTableRepresentable.Pool.prewarmOneIfNeeded(targetCount: 4) {
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }
            let poolTargets: [(AlmaVirtualTimelineReuseBucket, Int)] = [
                (.markdown, 18),
                (.markdownCode, 8),
                (.markdownRich, 6),
                (.turnHeader, 12),
                (.activity, 10),
                (.assistantFooter, 8),
            ]
            var warmedAnyCell = false
            for (bucket, target) in poolTargets {
                guard rows.contains(where: { $0.layoutInput.bucket == bucket }) else { continue }
                let existingCount = reusePoolByBucket[bucket]?.count ?? 0
                if existingCount < target {
                    let cell = AlmaVirtualCellHostView(
                        bucket: bucket,
                        env: envSnapshot,
                        turnAnchorRegistry: turnAnchorRegistry ?? TimelineTurnAnchorRegistry(),
                        selectionPillHost: selectionPillHost ?? AlmaSelectionPillHost(),
                        footerPinState: footerPinState ?? AlmaActiveFooterPinState(),
                        flightCoordinator: flightCoordinator,
                        scrollGate: scrollGate ?? AlmaScrollInteractionGate(),
                        rowStateStore: rowStateStore ?? AlmaTimelineRowStateStore(),
                        collapseCoordinator: collapseCoordinator
                    )
                    cell.isHidden = true
                    docView.addSubview(cell)
                    var pool = reusePoolByBucket[bucket] ?? []
                    pool.append(cell)
                    reusePoolByBucket[bucket] = pool
                    warmedAnyCell = true
                    if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
                }
            }
            if !warmedAnyCell {
                didPrewarmPoolsForActiveDataset = true
            } else {
                return true
            }
        }

        // Phase B: Outward-spiral Tier-2 Markdown prewarm + hidden ViewGraph warmup & exact height pre-measurement
        // (stored in `premeasuredHeightByRowKey` without mutating `docView.frame.height` while parked at bottom).
        let typography = MarkdownTypographyStyle.current()
        let fontSize = typography.baseFontSize
        let availableWidth = max(120, envSnapshot.markdownMaxWidth ?? geometry.contentWidth)
        let colorScheme = envSnapshot.colorScheme
        let repoRoot = envSnapshot.repoRootPath
        let canWarmHiddenCellViewGraph = (AlmaActiveSelectionRegistry.shared.activeSelectionHostView == nil)
            && (flightCoordinator?.activeFlight == nil)
        var didMeasureAnyRow = false

        while idlePrewarmQueueCursor < idlePrewarmQueue.count {
            let rowIdx = idlePrewarmQueue[idlePrewarmQueueCursor]
            guard rows.indices.contains(rowIdx) else {
                idlePrewarmQueueCursor += 1
                idlePrewarmSegmentCursor = 0
                continue
            }
            let desc = rows[rowIdx]
            let rowKey = desc.layoutInput.rowKey
            let bucketNeedsMaterialization = reusePoolByBucket[desc.layoutInput.bucket]?
                .contains(where: { !$0.hasMaterializedContent }) ?? false
            if prewarmedRowKeys.contains(rowKey) && !bucketNeedsMaterialization {
                idlePrewarmQueueCursor += 1
                idlePrewarmSegmentCursor = 0
                continue
            }

            if let md = desc.prewarmMarkdown,
               !md.isEmpty,
               !prewarmedMarkdownRowKeys.contains(rowKey) {
                let parsedBlocks = MarkdownBlockCache.shared.blocks(for: md)
                let segments = MarkdownCoalescedSegment.cachedBuild(for: md, blocks: parsedBlocks)
                while idlePrewarmSegmentCursor < segments.count {
                    switch segments[idlePrewarmSegmentCursor] {
                    case let .prose(blocks, _):
                        _ = MarkdownCoalescedProseCache.shared.prewarmSegment(
                            blocks: blocks,
                            repoRootPath: repoRoot,
                            fontSize: fontSize,
                            typography: typography,
                            colorScheme: colorScheme,
                            maxWidth: availableWidth
                        )
                    case let .standalone(block, _):
                        MarkdownCodeNSAttributedCache.prewarmStandaloneBlock(
                            block,
                            repoRootPath: repoRoot,
                            fontSize: fontSize,
                            typography: typography,
                            colorScheme: colorScheme,
                            availableWidth: availableWidth
                        )
                    }
                    idlePrewarmSegmentCursor += 1
                    if CACurrentMediaTime() - sliceStart >= budgetSeconds {
                        if didMeasureAnyRow,
                           scrollGate?.isScrollActive != true,
                           !(dampedScroller?.isProgrammaticJumpInFlight ?? false),
                           !isStreamingFollowActive {
                            _ = applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: true)
                        }
                        return true
                    }
                }
                prewarmedMarkdownRowKeys.insert(rowKey)
                idlePrewarmSegmentCursor = 0
            }

            let needsMeasure = !layoutModel.isMeasured[rowIdx]
                && mountedCellsByRowKey[rowKey] == nil
                && premeasuredHeightByRowKey[rowKey]?.signature != desc.contentSignature
            if canWarmHiddenCellViewGraph && (needsMeasure || bucketNeedsMaterialization) {
                let cell = acquireCellForWarmup(for: desc.layoutInput.bucket)
                cell.isHidden = true
                cell.isSuppressingHeightCallbacks = true
                cell.onMeasuredHeightChanged = nil
                cell.onPendingIntrinsicHeight = nil
                if cell.superview !== docView {
                    docView.addSubview(cell)
                }
                cell.configure(
                    rowKey: rowKey,
                    turnID: desc.layoutInput.turnID,
                    scrollUUID: desc.layoutInput.scrollUUID,
                    contentWidth: geometry.contentWidth,
                    env: envSnapshot,
                    viewBuilder: desc.buildView
                )
                let measured: CGFloat
                if let cachedHeight = premeasuredHeightByRowKey[rowKey], cachedHeight.signature == desc.contentSignature {
                    measured = cachedHeight.height
                } else if layoutModel.isMeasured[rowIdx] && measuredSignaturesByRowKey[rowKey] == desc.contentSignature {
                    measured = layoutModel.contentHeights[rowIdx]
                } else {
                    measured = cell.measureNaturalHeight(forWidth: geometry.contentWidth)
                    premeasuredHeightByRowKey[rowKey] = (desc.contentSignature, measured)
                    didMeasureAnyRow = true
                }
                cell.applyFrame(
                    NSRect(
                        x: geometry.columnOriginX,
                        y: 0,
                        width: geometry.contentWidth,
                        height: measured
                    ),
                    forceLayoutSubtree: true
                )
                Self.prewarmTextKitGlyphsIfCompact(in: cell, maxCharacters: 16_000)
                returnCellToPool(cell)
            }

            prewarmedRowKeys.insert(rowKey)
            idlePrewarmQueueCursor += 1
            idlePrewarmSegmentCursor = 0
            if CACurrentMediaTime() - sliceStart >= budgetSeconds {
                if didMeasureAnyRow,
                   scrollGate?.isScrollActive != true,
                   !(dampedScroller?.isProgrammaticJumpInFlight ?? false),
                   !isStreamingFollowActive {
                    _ = applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: true)
                }
                return idlePrewarmQueueCursor < idlePrewarmQueue.count
            }
        }

        if !premeasuredHeightByRowKey.isEmpty,
           scrollGate?.isScrollActive != true,
           !(dampedScroller?.isProgrammaticJumpInFlight ?? false),
           !isStreamingFollowActive {
            _ = applyPremeasuredHeightsBatchIfNeeded(compensateVisibleScroll: true)
        }
        return false
    }

    @discardableResult
    private func ensureRowMountedAndMeasured(at index: Int, pinTemporarily: Bool) -> AlmaVirtualCellHostView? {
        guard let docView = documentView, rows.indices.contains(index) else { return nil }
        let desc = rows[index]
        let key = desc.layoutInput.rowKey
        if pinTemporarily, let uuid = desc.layoutInput.scrollUUID {
            pinnedScrollUUIDs.insert(uuid)
        }
        let cell: AlmaVirtualCellHostView
        let isFresh: Bool
        if let existing = mountedCellsByRowKey[key] {
            cell = existing
            isFresh = (mountedSignaturesByRowKey[key] != desc.contentSignature)
        } else {
            cell = acquireCell(for: desc.layoutInput.bucket)
            mountedCellsByRowKey[key] = cell
            isFresh = true
        }
        if isFresh {
            cell.isSuppressingHeightCallbacks = true
            cell.configure(
                rowKey: key,
                turnID: desc.layoutInput.turnID,
                scrollUUID: desc.layoutInput.scrollUUID,
                contentWidth: geometry.contentWidth,
                env: envSnapshot,
                viewBuilder: desc.buildView
            )
            mountedSignaturesByRowKey[key] = desc.contentSignature
            cell.onMeasuredHeightChanged = { [weak self] changedKey, newHeight in
                self?.handleDynamicCellHeightChange(rowKey: changedKey, newHeight: newHeight)
            }
            cell.onPendingIntrinsicHeight = { [weak self] changedKey, newHeight in
                self?.enqueueIntrinsicHeight(rowKey: changedKey, height: newHeight)
            }
        }
        if cell.superview !== docView {
            docView.addSubview(cell)
        }
        if cell.isHidden {
            cell.isHidden = false
        }
        if isFresh || !layoutModel.isMeasured[index] || measuredSignaturesByRowKey[key] != desc.contentSignature {
            let measured = cell.measureNaturalHeight(forWidth: geometry.contentWidth)
            measuredSignaturesByRowKey[key] = desc.contentSignature
            _ = layoutModel.commitMeasuredHeight(measured, at: index)
        }
        if let yRange = layoutModel.frameYRange(at: index) {
            cell.applyFrame(
                NSRect(
                    x: geometry.columnOriginX,
                    y: yRange.minY,
                    width: geometry.contentWidth,
                    height: yRange.height
                ),
                forceLayoutSubtree: true
            )
        }
        cell.isSuppressingHeightCallbacks = false
        syncDocumentFrameSize()
        return cell
    }

    private func flushPendingIntrinsicHeights() {
        pendingIntrinsicFallbackWork?.cancel()
        pendingIntrinsicFallbackWork = nil
        guard !pendingIntrinsicHeightsByRowKey.isEmpty else { return }
        let batch = pendingIntrinsicHeightsByRowKey
        pendingIntrinsicHeightsByRowKey.removeAll(keepingCapacity: true)
        guard !isSyncingCells else {
            // Re-queue if flushed mid-sync so heights are never lost.
            for (key, height) in batch {
                pendingIntrinsicHeightsByRowKey[key] = height
            }
            return
        }
        applyDynamicHeightChanges(batch)
    }

    private func handleDynamicCellHeightChange(rowKey: String, newHeight: CGFloat) {
        guard !isSyncingCells else { return }
        applyDynamicHeightChanges([rowKey: newHeight])
    }

    private func applyDynamicHeightChanges(_ changesByRowKey: [String: CGFloat]) {
        guard !changesByRowKey.isEmpty else { return }
        var resolvedChanges: [(index: Int, rowKey: String, newHeight: CGFloat)] = []
        resolvedChanges.reserveCapacity(changesByRowKey.count)
        for (rowKey, newHeight) in changesByRowKey {
            guard newHeight.isFinite, newHeight > 1,
                  let idx = layoutModel.rowIndex(forRowKey: rowKey),
                  let cell = mountedCellsByRowKey[rowKey],
                  !cell.isHidden,
                  !cell.isSuppressingHeightCallbacks,
                  cell.boundRowKey == rowKey else {
                continue
            }
            resolvedChanges.append((index: idx, rowKey: rowKey, newHeight: newHeight))
        }
        guard !resolvedChanges.isEmpty else { return }
        resolvedChanges.sort { $0.index < $1.index }

        let clipView = scrollView.contentView
        let currentTopY = max(0, clipView.bounds.origin.y)
        let viewportHeight = max(1, clipView.bounds.height)
        let previousNaturalHeight = layoutModel.naturalDocumentHeight
        let previousDocHeight = documentView?.bounds.height ?? layoutModel.totalDocumentHeight
        let isPinnedToBottom = !(dampedScroller?.isUserDetachedFromBottom ?? true)
            && (dampedScroller?.isAtBottom ?? false)

        var anyChanged = false
        var minChangedIndex = Int.max
        var changedHeightKeys = Set<String>()
        var accumulatedTopCompensation: CGFloat = 0
        var collapseTarget: (rowIndex: Int, headerLocalMinY: CGFloat, isUserInitiated: Bool)? = nil

        for item in resolvedChanges {
            let res = layoutModel.commitMeasuredHeight(item.newHeight, at: item.index)
            if let cell = mountedCellsByRowKey[item.rowKey] {
                cell.lastReportedHeight = item.newHeight
            }
            premeasuredHeightByRowKey.removeValue(forKey: item.rowKey)
            guard res.changed else { continue }
            anyChanged = true
            minChangedIndex = min(minChangedIndex, item.index)
            changedHeightKeys.insert(item.rowKey)

            let pendingAnchor = activeCollapseAnchor(forRowKey: item.rowKey)
            let isCollapseShrink = (res.heightDelta < -0.5) && (pendingAnchor != nil)

            if isCollapseShrink, let pendingAnchor {
                let strictlyAboveViewport = res.previousRowBottomY <= currentTopY + accumulatedTopCompensation + 2.0
                let hasRowsBelow = item.index < layoutModel.items.count - 1
                if !pendingAnchor.isUserInitiated && strictlyAboveViewport && hasRowsBelow {
                    // An auto-collapsing block completely above the current viewport shouldn't yank the user back up;
                    // silently compensate the top origin so currently visible content stays pixel-locked.
                    accumulatedTopCompensation += res.heightDelta
                } else {
                    collapseTarget = (
                        rowIndex: item.index,
                        headerLocalMinY: pendingAnchor.headerLocalMinY,
                        isUserInitiated: pendingAnchor.isUserInitiated
                    )
                }
            } else {
                accumulatedTopCompensation += AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                    previousRowBottomY: res.previousRowBottomY,
                    heightDelta: res.heightDelta,
                    currentViewportTopY: currentTopY + accumulatedTopCompensation,
                    isUserPinnedToBottom: isPinnedToBottom
                )
            }
        }

        guard anyChanged else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (mountedKey, cell) in mountedCellsByRowKey {
            if let mIdx = layoutModel.rowIndex(forRowKey: mountedKey),
               mIdx >= minChangedIndex,
               let yRange = layoutModel.frameYRange(at: mIdx) {
                cell.isSuppressingHeightCallbacks = true
                cell.applyFrame(
                    NSRect(
                        x: geometry.columnOriginX,
                        y: yRange.minY,
                        width: geometry.contentWidth,
                        height: yRange.height
                    ),
                    forceLayoutSubtree: changedHeightKeys.contains(mountedKey)
                )
                cell.isSuppressingHeightCallbacks = false
            }
        }

        if let collapseTarget {
            applyCollapseAnchorPlan(
                collapseTarget: collapseTarget,
                currentViewportTopY: max(0, currentTopY + accumulatedTopCompensation),
                viewportHeight: viewportHeight,
                isPinnedToBottom: isPinnedToBottom
            )
        } else {
            let totalNaturalDelta = layoutModel.naturalDocumentHeight - previousNaturalHeight
            let belowTopEdgeDelta = totalNaturalDelta - accumulatedTopCompensation
            let targetTopY = max(0, currentTopY + accumulatedTopCompensation)
            if totalNaturalDelta < -0.25,
               let clamp = resolvedNonEmptyViewportClamp(targetTopY: targetTopY, viewportHeight: viewportHeight) {
                _ = layoutModel.setTransientBottomPadding(clamp.requiredPad)
                if let scroller = dampedScroller {
                    scroller.syncDocumentResizeWithAnchor(
                        targetOriginY: clamp.originY,
                        shiftDeltaY: 0,
                        stopChaseIfNeeded: true,
                        detachIfAwayFromBottom: false
                    ) {
                        self.syncDocumentFrameSize()
                    }
                } else {
                    syncDocumentFrameSize()
                    let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
                    let clampedY = min(max(0, clamp.originY), maxOriginY)
                    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
                    scrollView.reflectScrolledClipView(clipView)
                }
                if clamp.requiredPad > 0.5 && !isStreamingFollowActive {
                    scheduleSmoothFloorReleaseIfNotStreaming(delayMs: 240)
                }
            } else {
                if belowTopEdgeDelta > 0.25 && layoutModel.transientBottomPadding > 0.25 {
                    _ = layoutModel.consumeTransientBottomPadding(forGrowth: belowTopEdgeDelta)
                } else if belowTopEdgeDelta < -12.0 && isStreamingFollowActive {
                    let neededBottom = targetTopY + viewportHeight
                    if targetTopY > 0.5 && layoutModel.naturalDocumentHeight < neededBottom {
                        let floored = min(CGFloat(640), max(layoutModel.transientBottomPadding, neededBottom - layoutModel.naturalDocumentHeight))
                        _ = layoutModel.setTransientBottomPadding(floored)
                    } else if layoutModel.naturalDocumentHeight > viewportHeight + 1 {
                        let floored = min(CGFloat(640), layoutModel.transientBottomPadding + (-belowTopEdgeDelta))
                        _ = layoutModel.setTransientBottomPadding(floored)
                    }
                }
                commitDocumentHeightAndTopCompensation(
                    accumulatedTopCompensation: accumulatedTopCompensation,
                    previousDocHeight: previousDocHeight
                )
            }
        }
        CATransaction.commit()

        // Shrinking a tall cell (e.g. activity collapse) may pull previously offscreen rows
        // into the viewport; sync visible cells immediately so no blank region ever appears.
        lastSyncedUsedRestOverscan = false
        syncVisibleCells(forceReconfigure: false)
    }

    /// Applies any offscreen top-anchor compensation silently (so visible older content never jumps
    /// downward or triggers spurious chases), then commits remaining below-viewport height changes to
    /// `documentView` so `TimelineDampedScroller` smoothly glides genuine bottom growth upward.
    private func commitDocumentHeightAndTopCompensation(
        accumulatedTopCompensation: CGFloat,
        previousDocHeight: CGFloat
    ) {
        let shouldCompensateTop = abs(accumulatedTopCompensation) > 0.25
            && !(dampedScroller?.isProgrammaticJumpInFlight ?? false)
        if shouldCompensateTop {
            let shiftedDocHeight = max(1, previousDocHeight + accumulatedTopCompensation)
            if let scroller = dampedScroller {
                scroller.syncDocumentResizeWithAnchor(
                    targetOriginY: nil,
                    shiftDeltaY: accumulatedTopCompensation,
                    stopChaseIfNeeded: false,
                    detachIfAwayFromBottom: false
                ) {
                    self.setDocumentFrameHeight(shiftedDocHeight)
                }
            } else {
                setDocumentFrameHeight(shiftedDocHeight)
                let clipView = scrollView.contentView
                let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
                let compensatedY = min(max(0, clipView.bounds.origin.y + accumulatedTopCompensation), maxOriginY)
                if abs(compensatedY - clipView.bounds.origin.y) > 0.25 {
                    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: compensatedY))
                    scrollView.reflectScrolledClipView(clipView)
                }
            }
        }
        if let docView = documentView, abs(docView.bounds.height - layoutModel.totalDocumentHeight) > 0.5 {
            syncDocumentFrameSize()
        }
    }

    private func setDocumentFrameHeight(_ rawHeight: CGFloat) {
        guard let docView = documentView, !isUpdatingDocumentSize else { return }
        let targetW = max(1, scrollView.contentView.bounds.width > 1 ? scrollView.contentView.bounds.width : geometry.viewportWidth)
        let targetH = max(1, rawHeight)
        if abs(docView.frame.width - targetW) > 0.5 || abs(docView.frame.height - targetH) > 0.5 {
            isUpdatingDocumentSize = true
            docView.setFrameSize(NSSize(width: targetW, height: targetH))
            isUpdatingDocumentSize = false
        }
    }

    private func syncDocumentFrameSize() {
        setDocumentFrameHeight(layoutModel.totalDocumentHeight)
    }

    private func isCellPinnedKeepAlive(
        _ cell: AlmaVirtualCellHostView,
        activeSelectionHost: NSView?,
        activeFlightTurnID: UUID?
    ) -> Bool {
        if let activeSelectionHost, activeSelectionHost.isDescendant(of: cell) {
            return true
        }
        if let activeFlightTurnID, cell.boundTurnID == activeFlightTurnID {
            return true
        }
        if pinnedTurnIDs.contains(cell.boundTurnID) {
            return true
        }
        if let scrollUUID = cell.boundScrollUUID, pinnedScrollUUIDs.contains(scrollUUID) {
            return true
        }
        return false
    }

    private func acquireCell(for bucket: AlmaVirtualTimelineReuseBucket) -> AlmaVirtualCellHostView {
        if var pool = reusePoolByBucket[bucket], !pool.isEmpty {
            if let warmIdx = pool.lastIndex(where: \.hasMaterializedContent) {
                let reused = pool.remove(at: warmIdx)
                reusePoolByBucket[bucket] = pool
                return reused
            }
            let reused = pool.removeLast()
            reusePoolByBucket[bucket] = pool
            return reused
        }
        return AlmaVirtualCellHostView(
            bucket: bucket,
            env: envSnapshot,
            turnAnchorRegistry: turnAnchorRegistry ?? TimelineTurnAnchorRegistry(),
            selectionPillHost: selectionPillHost ?? AlmaSelectionPillHost(),
            footerPinState: footerPinState ?? AlmaActiveFooterPinState(),
            flightCoordinator: flightCoordinator,
            scrollGate: scrollGate ?? AlmaScrollInteractionGate(),
            rowStateStore: rowStateStore ?? AlmaTimelineRowStateStore(),
            collapseCoordinator: collapseCoordinator
        )
    }

    private func acquireCellForWarmup(for bucket: AlmaVirtualTimelineReuseBucket) -> AlmaVirtualCellHostView {
        if var pool = reusePoolByBucket[bucket], !pool.isEmpty {
            if let coldIdx = pool.firstIndex(where: { !$0.hasMaterializedContent }) {
                let cell = pool.remove(at: coldIdx)
                reusePoolByBucket[bucket] = pool
                return cell
            }
            let oldest = pool.removeFirst()
            reusePoolByBucket[bucket] = pool
            return oldest
        }
        return AlmaVirtualCellHostView(
            bucket: bucket,
            env: envSnapshot,
            turnAnchorRegistry: turnAnchorRegistry ?? TimelineTurnAnchorRegistry(),
            selectionPillHost: selectionPillHost ?? AlmaSelectionPillHost(),
            footerPinState: footerPinState ?? AlmaActiveFooterPinState(),
            flightCoordinator: flightCoordinator,
            scrollGate: scrollGate ?? AlmaScrollInteractionGate(),
            rowStateStore: rowStateStore ?? AlmaTimelineRowStateStore(),
            collapseCoordinator: collapseCoordinator
        )
    }

    private func returnCellToPool(_ cell: AlmaVirtualCellHostView) {
        cell.prepareForReusePool()
        var pool = reusePoolByBucket[cell.bucket] ?? []
        if pool.count < maxPoolPerBucket {
            // Keep idle pooled cells attached in `docView` with `isHidden = true` so reusing them
            // never triggers `NSHostingView.viewDidMoveToWindow()` ViewGraph teardown/rebuild stalls.
            if !cell.isHidden {
                cell.isHidden = true
            }
            pool.append(cell)
            reusePoolByBucket[cell.bucket] = pool
        } else {
            cell.removeFromSuperviewWithoutNeedingDisplay()
        }
    }

    private func recycleAllMountedCells(forceReleasePinned: Bool) {
        let activeSelectionHost = forceReleasePinned ? nil : AlmaActiveSelectionRegistry.shared.activeSelectionHostView
        let activeFlightTurnID = forceReleasePinned ? nil : flightCoordinator?.activeFlight?.targetTurnID
        var remaining: [String: AlmaVirtualCellHostView] = [:]
        for (key, cell) in mountedCellsByRowKey {
            if !forceReleasePinned && isCellPinnedKeepAlive(cell, activeSelectionHost: activeSelectionHost, activeFlightTurnID: activeFlightTurnID) {
                remaining[key] = cell
            } else {
                mountedSignaturesByRowKey.removeValue(forKey: key)
                returnCellToPool(cell)
            }
        }
        mountedCellsByRowKey = remaining
    }
}

// MARK: - SwiftUI Representable Host for the Native Virtualized Timeline

struct AlmaVirtualTimelineRepresentable: NSViewRepresentable {
    let controller: AlmaVirtualTimelineController
    let threadID: UUID
    let rows: [AlmaVirtualTimelineController.RowDescriptor]
    let geometry: AlmaVirtualTimelineController.ColumnGeometry
    let env: AlmaVirtualCellEnvironmentSnapshot
    let scroller: TimelineDampedScroller
    let initialPlacement: TimelineInitialScrollPlacement
    let isScrollMemoryEligible: Bool
    let scrollerBottomInset: CGFloat
    let isVisible: Bool
    let turnAnchorRegistry: TimelineTurnAnchorRegistry
    let selectionPillHost: AlmaSelectionPillHost
    let footerPinState: AlmaActiveFooterPinState
    let flightCoordinator: AgentMessageFlightCoordinator?
    let scrollGate: AlmaScrollInteractionGate
    let rowStateStore: AlmaTimelineRowStateStore
    var pinnedTurnIDs: Set<UUID> = []
    let onViewportSizeChanged: (CGSize) -> Void
    let onCaptureOnDismantle: (UUID, NSScrollView) -> Void

    @MainActor
    final class Coordinator {
        var lastThreadID: UUID?
        var lastIsVisible: Bool?
        var lastScrollerBottomInset: CGFloat?
        var isScrollMemoryEligible: Bool = false
        var onCaptureOnDismantle: ((UUID, NSScrollView) -> Void)?
        weak var lastScroller: TimelineDampedScroller?
        weak var lastScrollView: NSScrollView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AlmaVirtualTimelineNSScrollView {
        wireDependencies(context: context)
        let sv = controller.scrollView
        scroller.scrollGate = scrollGate
        scroller.setPaused(!isVisible)
        scroller.scrollerBottomInset = scrollerBottomInset
        if scroller.initialPlacementThreadID != threadID,
           !scroller.isUserDetachedFromBottom,
           !scroller.hasRecentUserScrollInput {
            scroller.armInitialPlacement(initialPlacement, for: threadID)
        }
        scroller.attachIfNeeded(to: sv)
        controller.applyUpdate(
            threadID: threadID,
            rows: rows,
            geometry: geometry,
            env: env
        )
        let c = context.coordinator
        c.lastThreadID = threadID
        c.lastIsVisible = isVisible
        c.lastScrollerBottomInset = scrollerBottomInset
        c.isScrollMemoryEligible = isScrollMemoryEligible
        c.onCaptureOnDismantle = onCaptureOnDismantle
        c.lastScroller = scroller
        c.lastScrollView = sv
        return sv
    }

    func updateNSView(_ nsView: AlmaVirtualTimelineNSScrollView, context: Context) {
        wireDependencies(context: context)
        let c = context.coordinator
        let threadChanged = (c.lastThreadID != threadID)
        c.lastThreadID = threadID
        c.isScrollMemoryEligible = isScrollMemoryEligible
        c.onCaptureOnDismantle = onCaptureOnDismantle
        c.lastScroller = scroller
        c.lastScrollView = nsView

        scroller.scrollGate = scrollGate
        if c.lastIsVisible != isVisible {
            scroller.setPaused(!isVisible)
            if !isVisible {
                scrollGate.resetImmediately()
            }
            c.lastIsVisible = isVisible
        }
        if threadChanged {
            scrollGate.resetImmediately()
            if scroller.initialPlacementThreadID != threadID {
                scroller.armInitialPlacement(initialPlacement, for: threadID)
            }
        }
        if c.lastScrollerBottomInset.map({ abs($0 - scrollerBottomInset) > 0.25 }) ?? true {
            scroller.scrollerBottomInset = scrollerBottomInset
            c.lastScrollerBottomInset = scrollerBottomInset
        }
        scroller.attachIfNeeded(to: nsView)

        controller.applyUpdate(
            threadID: threadID,
            rows: rows,
            geometry: geometry,
            env: env
        )
    }

    static func dismantleNSView(_ nsView: AlmaVirtualTimelineNSScrollView, coordinator: Coordinator) {
        if let threadID = coordinator.lastThreadID,
           coordinator.isScrollMemoryEligible {
            coordinator.onCaptureOnDismantle?(threadID, nsView)
        }
        coordinator.lastScroller?.detach(ifOwnedBy: nsView)
        coordinator.lastScrollView = nil
    }

    private func wireDependencies(context: Context) {
        controller.turnAnchorRegistry = turnAnchorRegistry
        controller.selectionPillHost = selectionPillHost
        controller.footerPinState = footerPinState
        controller.flightCoordinator = flightCoordinator
        controller.scrollGate = scrollGate
        controller.rowStateStore = rowStateStore
        controller.dampedScroller = scroller
        controller.pinnedTurnIDs = pinnedTurnIDs
        controller.onViewportSizeChanged = onViewportSizeChanged
        scroller.onPostStreamGraceExpired = { [weak controller] in
            controller?.beginSmoothFloorReleaseIfNeeded()
        }
    }
}
