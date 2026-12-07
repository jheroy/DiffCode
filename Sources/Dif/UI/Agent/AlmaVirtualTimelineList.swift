import AppKit
import SwiftUI

// MARK: - Pure Layout Model (O(log N) Virtualized Row Offsets & Height Cache)

/// Row reuse bucket for pooling `NSHostingView` cells inside `AlmaVirtualTimelineNSView`.
enum AlmaVirtualTimelineReuseBucket: String, Hashable, CaseIterable, Sendable {
    case earlierBanner
    case turnHeader
    case activity
    case markdown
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
    private(set) var layoutWidthHalfPt: Int = 0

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
        measuredHeightByRowKey.removeAll(keepingCapacity: true)
        for idx in isMeasured.indices {
            isMeasured[idx] = false
        }
    }

    mutating func clearMeasurements() {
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

        totalDocumentHeight = max(1, cursorY + self.bottomSpacerHeight)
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

    /// Computes anchored top-scroll compensation when a row above the current viewport changes height.
    nonisolated static func anchoredScrollCompensationDelta(
        previousRowBottomY: CGFloat,
        heightDelta: CGFloat,
        currentViewportTopY: CGFloat,
        isUserPinnedToBottom: Bool
    ) -> CGFloat {
        guard !isUserPinnedToBottom, abs(heightDelta) > 0.25 else { return 0 }
        // Only compensate when the resized row sits strictly above the current reading edge.
        guard previousRowBottomY <= currentViewportTopY + 2.0 else { return 0 }
        return heightDelta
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
    var liquidGlassEnabled: Bool = false
    var coalescedProse: Bool
    var animationsPaused: Bool
}

private struct AlmaVirtualCellRootView: View {
    let contentVersion: UInt64
    let contentWidth: CGFloat
    let env: AlmaVirtualCellEnvironmentSnapshot
    let viewBuilder: () -> AnyView
    let turnAnchorRegistry: TimelineTurnAnchorRegistry
    let selectionPillHost: AlmaSelectionPillHost
    let footerPinState: AlmaActiveFooterPinState
    let flightCoordinator: AgentMessageFlightCoordinator?
    let scrollGate: AlmaScrollInteractionGate
    let rowStateStore: AlmaTimelineRowStateStore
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
            .environment(\.almaCoalescedProse, env.coalescedProse)
            .environment(\.almaAnimationsPaused, env.animationsPaused)
            .environment(\.timelineTurnAnchorRegistry, turnAnchorRegistry)
            .environment(\.almaSelectionPillHost, selectionPillHost)
            .environment(\.almaActiveFooterPinState, footerPinState)
            .environment(\.agentMessageFlightCoordinator, flightCoordinator)
            .environment(\.almaScrollInteractionGate, scrollGate)
            .environment(\.almaTimelineRowStateStore, rowStateStore)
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

    private var contentVersion: UInt64 = 0
    private var currentContentWidth: CGFloat = 600
    private var currentEnv: AlmaVirtualCellEnvironmentSnapshot
    private var currentViewBuilder: () -> AnyView = { AnyView(EmptyView()) }

    var boundRowKey: String = ""
    var boundTurnID: UUID = UUID()
    var boundScrollUUID: UUID? = nil
    var lastReportedHeight: CGFloat = 0
    var isSuppressingHeightCallbacks: Bool = false
    var onMeasuredHeightChanged: ((String, CGFloat) -> Void)?

    private var pendingHeightReportWork: DispatchWorkItem?
    nonisolated(unsafe) private var preCommitHeightObserver: CFRunLoopObserver?
    private var pendingHeightCommit: (rowKey: String, height: CGFloat)?
    private var skipNextLayoutDynamicCheck: Bool = false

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
        rowStateStore: AlmaTimelineRowStateStore
    ) {
        self.bucket = bucket
        self.turnAnchorRegistry = turnAnchorRegistry
        self.selectionPillHost = selectionPillHost
        self.footerPinState = footerPinState
        self.flightCoordinator = flightCoordinator
        self.scrollGate = scrollGate
        self.rowStateStore = rowStateStore
        self.currentEnv = env
        let root = AlmaVirtualCellRootView(
            contentVersion: 0,
            contentWidth: 600,
            env: env,
            viewBuilder: { AnyView(EmptyView()) },
            turnAnchorRegistry: turnAnchorRegistry,
            selectionPillHost: selectionPillHost,
            footerPinState: footerPinState,
            flightCoordinator: flightCoordinator,
            scrollGate: scrollGate,
            rowStateStore: rowStateStore,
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
        hostingController.rootView = AlmaVirtualCellRootView(
            contentVersion: contentVersion,
            contentWidth: currentContentWidth,
            env: currentEnv,
            viewBuilder: currentViewBuilder,
            turnAnchorRegistry: turnAnchorRegistry,
            selectionPillHost: selectionPillHost,
            footerPinState: footerPinState,
            flightCoordinator: flightCoordinator,
            scrollGate: scrollGate,
            rowStateStore: rowStateStore,
            onIntrinsicHeightChanged: { [weak self] newHeight in
                self?.reportIntrinsicHeight(newHeight)
            }
        )
    }

    func configure(
        rowKey: String,
        turnID: UUID,
        scrollUUID: UUID?,
        contentWidth: CGFloat,
        env: AlmaVirtualCellEnvironmentSnapshot,
        viewBuilder: @escaping () -> AnyView
    ) {
        pendingHeightReportWork?.cancel()
        pendingHeightReportWork = nil
        boundRowKey = rowKey
        boundTurnID = turnID
        boundScrollUUID = scrollUUID
        currentContentWidth = max(1, contentWidth)
        currentEnv = env
        currentViewBuilder = viewBuilder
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

    func applyFrame(_ newFrame: NSRect) {
        let sizeChanged = frame.size != newFrame.size
        if frame != newFrame {
            skipNextLayoutDynamicCheck = true
            frame = newFrame
        }
        let childBounds = NSRect(origin: .zero, size: newFrame.size)
        if hostingView.frame != childBounds {
            hostingView.frame = childBounds
        }
        if sizeChanged {
            // Synchronize hostingView layout inside the same CATransaction so NSHostingView never
            // displays one frame vertically centered (-ΔH/2) before catching up to the new height.
            hostingView.layoutSubtreeIfNeeded()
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
        pendingHeightCommit = (rowKey: expectedKey, height: quantized)

        if preCommitHeightObserver == nil {
            let observer = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault,
                CFRunLoopActivity.beforeWaiting.rawValue,
                false,
                0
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
        let buildView: () -> AnyView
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
    private let maxPoolPerBucket = 10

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
        }
    }

    var rowCount: Int { rows.count }
    var mountedCellCount: Int { mountedCellsByRowKey.count }
    var pooledCellCount: Int { reusePoolByBucket.values.reduce(0) { $0 + $1.count } }
    var visibleRangeForTesting: Range<Int> { lastSyncedVisibleRange }

    /// Extra row keys/turn IDs temporarily pinned against recycling (e.g. citation flash target or active streaming tail).
    var pinnedTurnIDs: Set<UUID> = []
    var pinnedScrollUUIDs: Set<UUID> = []

    /// Callback fired when viewport dimensions change cleanly inside the native scroll view.
    var onViewportSizeChanged: ((CGSize) -> Void)?

    private var lastSyncedVisibleRange: Range<Int> = 0..<0
    private var lastReportedViewportSize: CGSize = .zero
    private var isSyncingCells = false
    private var isUpdatingDocumentSize = false
    nonisolated(unsafe) private var clipBoundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var clipFrameObserver: NSObjectProtocol?

    var documentView: AlmaVirtualTimelineDocumentView? {
        scrollView.documentView as? AlmaVirtualTimelineDocumentView
    }

    init() {
        self.scrollView = AlmaVirtualTimelineNSScrollView(frame: .zero)
        installClipObservers()
    }

    private final class ObserverCleanupBox: @unchecked Sendable {
        let observers: [NSObjectProtocol]
        init(_ observers: [NSObjectProtocol]) { self.observers = observers }
        func cleanup() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    deinit {
        let box = ObserverCleanupBox([clipBoundsObserver, clipFrameObserver].compactMap { $0 })
        if Thread.isMainThread {
            box.cleanup()
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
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

    /// Invoked once scrolling settles so cursor rects and resting overscan restore cleanly at the final pointer position.
    func handleScrollSettled() {
        if let window = scrollView.window {
            window.invalidateCursorRects(for: scrollView)
        }
        if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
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
            recycleAllMountedCells(forceReleasePinned: true)
            layoutModel.clearMeasurements()
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            activeThreadID = threadID
            lastSyncedVisibleRange = 0..<0
        } else if widthChanged {
            layoutModel.invalidateMeasurementsForWidthChange(newWidthHalfPt: newGeometry.widthHalfPt)
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
        }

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

        if newRows.isEmpty {
            syncDocumentFrameSize()
        }
        syncVisibleCells(forceReconfigure: widthChanged || envChanged || originChanged)
        if !newRows.isEmpty {
            syncDocumentFrameSize()
        }
    }

    /// Updates only the bottom spacer (e.g. composer height change) without rebuilding rows.
    func updateBottomSpacerHeight(_ newBottomSpacer: CGFloat) {
        let delta = layoutModel.updateBottomSpacer(newBottomSpacer)
        if abs(delta) > 0.25 {
            geometry = ColumnGeometry(
                viewportWidth: geometry.viewportWidth,
                leadingInset: geometry.leadingInset,
                trailingInset: geometry.trailingInset,
                columnOriginX: geometry.columnOriginX,
                contentWidth: geometry.contentWidth,
                topPadding: geometry.topPadding,
                bottomSpacerHeight: max(0, newBottomSpacer)
            )
            syncDocumentFrameSize()
        }
    }

    /// O(1) lookup for a target turn/steer/citation row top offset, optionally pre-measuring the target
    /// and its immediate neighbors without forcing a full-tree layout pass.
    func resolveAndPrepareJumpOffset(
        forTargetUUID targetUUID: UUID,
        centerInViewport: Bool
    ) -> CGFloat? {
        guard let targetIdx = layoutModel.rowIndex(forScrollUUID: targetUUID) else { return nil }
        // Measure only the target row (+1 neighbor) if unmeasured so landing offset is exact without layoutSubtreeIfNeeded.
        let lower = max(0, targetIdx - 1)
        let upper = min(rows.count, targetIdx + 2)
        for idx in lower..<upper where !layoutModel.isMeasured[idx] {
            _ = ensureRowMountedAndMeasured(at: idx, pinTemporarily: idx == targetIdx)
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
        recycleAllMountedCells(forceReleasePinned: true)
        for pool in reusePoolByBucket.values {
            for cell in pool {
                cell.removeFromSuperviewWithoutNeedingDisplay()
            }
        }
        reusePoolByBucket.removeAll(keepingCapacity: false)
        layoutModel.clearMeasurements()
        measuredSignaturesByRowKey.removeAll(keepingCapacity: false)
        rows.removeAll(keepingCapacity: false)
        activeThreadID = nil
    }

    // MARK: - Core Viewport Sync & Cell Recycling

    func syncVisibleCells(forceReconfigure: Bool) {
        guard let docView = documentView, !isSyncingCells else { return }
        isSyncingCells = true
        defer { isSyncingCells = false }

        let clipBounds = scrollView.contentView.bounds
        let viewportHeight = max(1, clipBounds.height)
        let visibleMinY = max(0, clipBounds.origin.y)
        let visibleMaxY = visibleMinY + viewportHeight

        // Dynamic overscan: tighter during manual fast-scrolling, generous at rest,
        // and wide enough during programmatic jump runways so pre-mounted tail rows stay live.
        let isProgrammaticJump = dampedScroller?.isProgrammaticJumpInFlight ?? false
        let isFastScrolling = scrollGate?.isScrollActive ?? false
        let overscan: CGFloat = isProgrammaticJump
            ? max(580, viewportHeight * 0.68)
            : (isFastScrolling ? 320 : 460)
        let desiredRange = layoutModel.visibleIndexRange(
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY,
            overscanTop: overscan,
            overscanBottom: overscan
        )
        lastSyncedVisibleRange = desiredRange

        var desiredKeys = Set<String>()
        desiredKeys.reserveCapacity(desiredRange.count + 4)
        for idx in desiredRange {
            desiredKeys.insert(rows[idx].layoutInput.rowKey)
        }
        // Keep the trailing active streaming rows mounted so bottom auto-follow never stalls.
        if let last = rows.last {
            desiredKeys.insert(last.layoutInput.rowKey)
        }

        // 1. Recycle cells that left the desired window (unless pinned by active selection / flight / citation).
        let activeSelectionHost = AlmaActiveSelectionRegistry.shared.activeSelectionHostView
        let activeFlightTurnID = flightCoordinator?.activeFlight?.targetTurnID
        let validKeysInModel = Set(rows.map(\.layoutInput.rowKey))

        var keysToRecycle: [String] = []
        for (key, cell) in mountedCellsByRowKey {
            if !validKeysInModel.contains(key) {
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

        // 2. Mount or update all desired rows & measure any newly mounted / invalidated rows.
        var accumulatedTopCompensation: CGFloat = 0
        let isPinnedToBottom = !(dampedScroller?.isUserDetachedFromBottom ?? true)
            && (dampedScroller?.isAtBottom ?? false)

        for idx in desiredRange {
            let desc = rows[idx]
            let key = desc.layoutInput.rowKey
            let existingCell = mountedCellsByRowKey[key]
            let cell: AlmaVirtualCellHostView
            let needsConfigure: Bool

            if let existingCell {
                cell = existingCell
                needsConfigure = forceReconfigure || (mountedSignaturesByRowKey[key] != desc.contentSignature)
            } else {
                cell = acquireCell(for: desc.layoutInput.bucket)
                mountedCellsByRowKey[key] = cell
                needsConfigure = true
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
                let measured = cell.measureNaturalHeight(forWidth: geometry.contentWidth)
                measuredSignaturesByRowKey[key] = desc.contentSignature
                let updateRes = layoutModel.commitMeasuredHeight(measured, at: idx)
                if updateRes.changed {
                    accumulatedTopCompensation += AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                        previousRowBottomY: updateRes.previousRowBottomY,
                        heightDelta: updateRes.heightDelta,
                        currentViewportTopY: visibleMinY,
                        isUserPinnedToBottom: isPinnedToBottom
                    )
                }
            }

            if let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(NSRect(
                    x: geometry.columnOriginX,
                    y: yRange.minY,
                    width: geometry.contentWidth,
                    height: yRange.height
                ))
            }
            cell.isSuppressingHeightCallbacks = false
        }

        // 3. Re-position any pinned offscreen cells and synchronize total document height.
        for (key, cell) in mountedCellsByRowKey where !desiredKeys.contains(key) {
            if let idx = layoutModel.rowIndex(forRowKey: key),
               let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(NSRect(
                    x: geometry.columnOriginX,
                    y: yRange.minY,
                    width: geometry.contentWidth,
                    height: yRange.height
                ))
            }
        }

        syncDocumentFrameSize()

        // 4. Zero-jump scroll compensation when rows above the viewport refine from estimate -> measured height.
        if abs(accumulatedTopCompensation) > 0.5,
           !(dampedScroller?.isProgrammaticJumpInFlight ?? false) {
            let clipView = scrollView.contentView
            let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
            let compensatedY = min(max(0, clipView.bounds.origin.y + accumulatedTopCompensation), maxOriginY)
            if abs(compensatedY - clipView.bounds.origin.y) > 0.25 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: compensatedY))
                scrollView.reflectScrolledClipView(clipView)
                CATransaction.commit()
            }
        }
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
            cell.applyFrame(NSRect(
                x: geometry.columnOriginX,
                y: yRange.minY,
                width: geometry.contentWidth,
                height: yRange.height
            ))
        }
        cell.isSuppressingHeightCallbacks = false
        syncDocumentFrameSize()
        return cell
    }

    private func handleDynamicCellHeightChange(rowKey: String, newHeight: CGFloat) {
        guard !isSyncingCells, let idx = layoutModel.rowIndex(forRowKey: rowKey) else { return }
        let clipView = scrollView.contentView
        let currentTopY = max(0, clipView.bounds.origin.y)
        let isPinnedToBottom = !(dampedScroller?.isUserDetachedFromBottom ?? true)
            && (dampedScroller?.isAtBottom ?? false)

        let res = layoutModel.commitMeasuredHeight(newHeight, at: idx)
        guard res.changed else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (mountedKey, cell) in mountedCellsByRowKey {
            if let mIdx = layoutModel.rowIndex(forRowKey: mountedKey),
               let yRange = layoutModel.frameYRange(at: mIdx) {
                cell.isSuppressingHeightCallbacks = true
                cell.applyFrame(NSRect(
                    x: geometry.columnOriginX,
                    y: yRange.minY,
                    width: geometry.contentWidth,
                    height: yRange.height
                ))
                cell.isSuppressingHeightCallbacks = false
            }
        }
        syncDocumentFrameSize()

        let compensation = AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
            previousRowBottomY: res.previousRowBottomY,
            heightDelta: res.heightDelta,
            currentViewportTopY: currentTopY,
            isUserPinnedToBottom: isPinnedToBottom
        )
        if abs(compensation) > 0.5, !(dampedScroller?.isProgrammaticJumpInFlight ?? false) {
            let maxOriginY = max(0, (documentView?.bounds.height ?? 0) - clipView.bounds.height)
            let compensatedY = min(max(0, clipView.bounds.origin.y + compensation), maxOriginY)
            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: compensatedY))
            scrollView.reflectScrolledClipView(clipView)
        }
        CATransaction.commit()

        // Shrinking a tall cell (e.g. activity auto-collapse) may pull previously offscreen rows
        // into the viewport; sync visible cells immediately so no blank region ever appears.
        syncVisibleCells(forceReconfigure: false)
    }

    private func syncDocumentFrameSize() {
        guard let docView = documentView, !isUpdatingDocumentSize else { return }
        let targetW = max(1, scrollView.contentView.bounds.width > 1 ? scrollView.contentView.bounds.width : geometry.viewportWidth)
        let targetH = max(1, layoutModel.totalDocumentHeight)
        if abs(docView.frame.width - targetW) > 0.5 || abs(docView.frame.height - targetH) > 0.5 {
            isUpdatingDocumentSize = true
            docView.setFrameSize(NSSize(width: targetW, height: targetH))
            isUpdatingDocumentSize = false
        }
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
        if var pool = reusePoolByBucket[bucket], let reused = pool.popLast() {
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
            rowStateStore: rowStateStore ?? AlmaTimelineRowStateStore()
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
    }
}
