import AppKit
import SwiftUI

// MARK: - Native Virtualized Markdown Document Preview Engine

/// Row model fed into `AlmaVirtualMarkdownPreviewController` (built from chunked coalesced segments + optional note banner).
struct AlmaVirtualMarkdownRowDescriptor {
    enum Kind {
        case noteBanner(String)
        case prose(blocks: [MarkdownBlock], segmentIndex: Int)
        case standalone(block: MarkdownBlock, segmentIndex: Int)
    }

    let layoutInput: AlmaVirtualRowLayoutInput
    let contentSignature: Int
    let segmentIndex: Int?
    let kind: Kind
}

/// Environment snapshot explicitly bridged into each pooled Markdown preview cell's `NSHostingController`.
struct AlmaVirtualMarkdownCellEnvSnapshot: Equatable {
    var colorScheme: ColorScheme
    var typography: MarkdownTypographyStyle
    var maxWidth: CGFloat
    var viewportHeight: CGFloat?
    var repoRootPath: String?
    var liquidGlassEnabled: Bool = false
}

private struct AlmaVirtualMarkdownCellRootView: View {
    let contentVersion: UInt64
    let contentWidth: CGFloat
    let documentRowIndex: Int?
    let env: AlmaVirtualMarkdownCellEnvSnapshot
    let viewBuilder: () -> AnyView
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator
    let externalAnchorBox: AlmaMarkdownAnchorBox
    let scrollGate: AlmaScrollInteractionGate
    let rowStateStore: AlmaTimelineRowStateStore
    let onOpenURL: (URL) -> OpenURLAction.Result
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
            .modifier(OptionalOpenURLModifier(onOpenURL: onOpenURL, repoRootPath: env.repoRootPath))
            .environment(\.colorScheme, env.colorScheme)
            .environment(\.almaMarkdownTypography, env.typography)
            .environment(\.almaMarkdownMaxWidth, env.maxWidth)
            .environment(\.almaTimelineViewportHeight, env.viewportHeight)
            .environment(\.almaLiquidGlassEnabled, env.liquidGlassEnabled)
            .environment(\.almaCoalescedProse, true)
            .environment(\.almaMarkdownSelectionCoordinator, selectionCoordinator)
            .environment(\.almaMarkdownRowIndex, documentRowIndex)
            .environment(\.almaMarkdownExternalAnchorBox, externalAnchorBox)
            .environment(\.almaScrollInteractionGate, scrollGate)
            .environment(\.almaTimelineRowStateStore, rowStateStore)
    }
}

/// Pooled native AppKit cell wrapping an `NSHostingController` for a single virtualized Markdown preview segment.
@MainActor
final class AlmaVirtualMarkdownCellHostView: NSView {
    let bucket: AlmaVirtualTimelineReuseBucket
    private let hostingController: NSHostingController<AlmaVirtualMarkdownCellRootView>
    private var hostingView: NSView { hostingController.view }
    private let selectionCoordinator: AlmaMarkdownSelectionCoordinator
    private let externalAnchorBox: AlmaMarkdownAnchorBox
    private let scrollGate: AlmaScrollInteractionGate
    private let rowStateStore: AlmaTimelineRowStateStore
    private var onOpenURL: (URL) -> OpenURLAction.Result

    private var contentVersion: UInt64 = 0
    private var currentContentWidth: CGFloat = 680
    private var currentDocumentRowIndex: Int?
    private var currentEnv: AlmaVirtualMarkdownCellEnvSnapshot
    private var currentViewBuilder: () -> AnyView = { AnyView(EmptyView()) }

    var boundRowKey: String = ""
    var boundSegmentIndex: Int? = nil
    var lastReportedHeight: CGFloat = 0
    var isSuppressingHeightCallbacks: Bool = false
    var onMeasuredHeightChanged: ((String, CGFloat) -> Void)?

    private var pendingHeightReportWork: DispatchWorkItem?
    private var skipNextLayoutDynamicCheck: Bool = false

    override var isFlipped: Bool { true }

    init(
        bucket: AlmaVirtualTimelineReuseBucket,
        env: AlmaVirtualMarkdownCellEnvSnapshot,
        selectionCoordinator: AlmaMarkdownSelectionCoordinator,
        externalAnchorBox: AlmaMarkdownAnchorBox,
        scrollGate: AlmaScrollInteractionGate,
        rowStateStore: AlmaTimelineRowStateStore,
        onOpenURL: @escaping (URL) -> OpenURLAction.Result
    ) {
        self.bucket = bucket
        self.currentEnv = env
        self.selectionCoordinator = selectionCoordinator
        self.externalAnchorBox = externalAnchorBox
        self.scrollGate = scrollGate
        self.rowStateStore = rowStateStore
        self.onOpenURL = onOpenURL
        let root = AlmaVirtualMarkdownCellRootView(
            contentVersion: 0,
            contentWidth: env.maxWidth,
            documentRowIndex: nil,
            env: env,
            viewBuilder: { AnyView(EmptyView()) },
            selectionCoordinator: selectionCoordinator,
            externalAnchorBox: externalAnchorBox,
            scrollGate: scrollGate,
            rowStateStore: rowStateStore,
            onOpenURL: onOpenURL,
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
        hostingController.rootView = AlmaVirtualMarkdownCellRootView(
            contentVersion: contentVersion,
            contentWidth: currentContentWidth,
            documentRowIndex: currentDocumentRowIndex,
            env: currentEnv,
            viewBuilder: currentViewBuilder,
            selectionCoordinator: selectionCoordinator,
            externalAnchorBox: externalAnchorBox,
            scrollGate: scrollGate,
            rowStateStore: rowStateStore,
            onOpenURL: onOpenURL,
            onIntrinsicHeightChanged: { [weak self] newHeight in
                self?.reportIntrinsicHeight(newHeight)
            }
        )
    }

    func configure(
        rowKey: String,
        segmentIndex: Int?,
        contentWidth: CGFloat,
        env: AlmaVirtualMarkdownCellEnvSnapshot,
        onOpenURL: @escaping (URL) -> OpenURLAction.Result,
        viewBuilder: @escaping () -> AnyView
    ) {
        pendingHeightReportWork?.cancel()
        pendingHeightReportWork = nil
        boundRowKey = rowKey
        boundSegmentIndex = segmentIndex
        currentDocumentRowIndex = segmentIndex
        currentContentWidth = max(1, contentWidth)
        currentEnv = env
        self.onOpenURL = onOpenURL
        currentViewBuilder = viewBuilder
        contentVersion &+= 1
        pushRootView()
    }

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
        if frame != newFrame {
            skipNextLayoutDynamicCheck = true
            frame = newFrame
        }
        let childBounds = NSRect(origin: .zero, size: newFrame.size)
        if hostingView.frame != childBounds {
            hostingView.frame = childBounds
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
        pendingHeightReportWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingHeightReportWork = nil
                guard !self.isHidden,
                      !self.isSuppressingHeightCallbacks,
                      self.window != nil,
                      self.superview != nil,
                      self.boundRowKey == expectedKey else {
                    return
                }
                guard abs(quantized - self.lastReportedHeight) > 0.5 else { return }
                self.lastReportedHeight = quantized
                self.onMeasuredHeightChanged?(expectedKey, quantized)
            }
        }
        pendingHeightReportWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func scheduleDynamicHeightCheck() {
        guard pendingHeightReportWork == nil else { return }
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
        pendingHeightReportWork?.cancel()
        pendingHeightReportWork = nil
        skipNextLayoutDynamicCheck = false
        onMeasuredHeightChanged = nil
        boundRowKey = ""
        boundSegmentIndex = nil
        lastReportedHeight = 0
    }
}

/// Flipped document host for virtualized Markdown preview.
/// - Short-circuits AppKit's recursive hover / cursor-rect / vertical-wheel `hitTest` tree walk during scrolling.
/// - Routes whitespace click-and-drag directly into `AlmaMarkdownSelectionCoordinator` for cross-block selection.
/// - Exposes document context menu items on whitespace right-click.
@MainActor
final class AlmaVirtualMarkdownDocumentView: NSView {
    weak var scrollGate: AlmaScrollInteractionGate?
    weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    var shouldAllowVerticalWheelSubtreeHitTest: (() -> Bool)?
    var makeDocumentContextMenuItems: (() -> [NSMenuItem])?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            selectionCoordinator?.documentHostView = self
        } else if selectionCoordinator?.documentHostView === self {
            selectionCoordinator?.documentHostView = nil
            if let coordinator = selectionCoordinator, coordinator.hasActiveSelectionOrAnchor {
                DispatchQueue.main.async { [weak coordinator] in
                    guard let coordinator,
                          coordinator.hasActiveSelectionOrAnchor,
                          coordinator.documentHostView?.window == nil,
                          coordinator.activeExternalCustomAnchorView?.window == nil else {
                        return
                    }
                    coordinator.clearSelection()
                }
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        guard let gate = scrollGate, gate.isScrollActive else {
            return super.hitTest(point)
        }
        guard let event = NSApp?.currentEvent else {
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
            return self
        default:
            return nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        if let coordinator = selectionCoordinator,
           coordinator.supportsMultiBlockSelection,
           event.clickCount == 1 {
            coordinator.trackDragSelection(startingIn: nil, initialEvent: event)
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let items = makeDocumentContextMenuItems?(), !items.isEmpty else {
            return super.menu(for: event)
        }
        let menu = NSMenu(title: "")
        for item in items {
            menu.addItem(item)
        }
        return menu
    }
}

/// Transparent native overlay-scroller `NSScrollView` backing a virtualized Markdown file preview.
@MainActor
final class AlmaVirtualMarkdownNSScrollView: NSScrollView {
    var onVisibilityChanged: ((Bool) -> Void)?
    var onWindowChanged: ((NSWindow?) -> Void)?

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
    }

    override func viewDidHide() {
        super.viewDidHide()
        onVisibilityChanged?(false)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onVisibilityChanged?(true)
    }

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
        let doc = AlmaVirtualMarkdownDocumentView(frame: NSRect(x: 0, y: 0, width: max(1, frameRect.width), height: 1))
        doc.postsFrameChangedNotifications = true
        documentView = doc
    }

    required init?(coder: NSCoder) { nil }
}

/// Drives a virtualized Markdown preview document:
/// - Chunks prose blocks via `MarkdownCoalescedSegment.buildChunked` so even huge pure-prose docs & lists virtualize cleanly.
/// - Reuses pooled `NSHostingController` cells per bucket with O(log N) layout culling & width-scoped height cache.
/// - Suppresses all hover/cursor/hitTest work during active scrolling via `AlmaScrollInteractionGate`, restoring cleanly on settle.
/// - Provides O(log N) scroll state capture and instant zero-flash restoration compatible with `ViewerModel.MarkdownPreviewScrollState`.
@MainActor
final class AlmaVirtualMarkdownPreviewController {
    struct DocumentMetrics: Equatable {
        let viewportWidth: CGFloat
        let horizontalPadding: CGFloat
        let columnOriginX: CGFloat
        let contentWidth: CGFloat
        let topPadding: CGFloat
        let bottomPadding: CGFloat

        var widthHalfPt: Int {
            Int((contentWidth * 2.0).rounded())
        }
    }

    let scrollView: AlmaVirtualMarkdownNSScrollView
    let scrollGate = AlmaScrollInteractionGate()
    let rowStateStore = AlmaTimelineRowStateStore()
    let selectionCoordinator = AlmaMarkdownSelectionCoordinator()
    private(set) var layoutModel = AlmaVirtualTimelineLayoutModel()

    private var rows: [AlmaVirtualMarkdownRowDescriptor] = []
    private var coalescedSegments: [MarkdownCoalescedSegment] = []
    private var mountedCellsByRowKey: [String: AlmaVirtualMarkdownCellHostView] = [:]
    private var mountedSignaturesByRowKey: [String: Int] = [:]
    private var measuredSignaturesByRowKey: [String: Int] = [:]
    private var reusePoolByBucket: [AlmaVirtualTimelineReuseBucket: [AlmaVirtualMarkdownCellHostView]] = [:]
    private let maxPoolPerBucket = 10

    private var activeDocumentKey: String = ""
    private var activeMarkdownIdentityHash: Int = 0
    private var activeMarkdownByteCount: Int = -1
    private var activeNote: String? = nil
    private var activeMetrics = DocumentMetrics(
        viewportWidth: 0,
        horizontalPadding: 28,
        columnOriginX: 28,
        contentWidth: 680,
        topPadding: 22,
        bottomPadding: 22
    )
    private var activeEnv = AlmaVirtualMarkdownCellEnvSnapshot(
        colorScheme: .dark,
        typography: .current(),
        maxWidth: 680,
        viewportHeight: nil,
        repoRootPath: nil
    )

    weak var viewer: ViewerModel?
    weak var scrollProviderBox: MarkdownPreviewScrollProviderBox?
    weak var externalAnchorBox: AlmaMarkdownAnchorBox?
    var onOpenURL: (URL) -> OpenURLAction.Result = { _ in .systemAction }
    var makeDocumentContextMenuItems: (() -> [NSMenuItem])? {
        didSet {
            documentView?.makeDocumentContextMenuItems = makeDocumentContextMenuItems
            selectionCoordinator.makeDocumentContextMenuItems = makeDocumentContextMenuItems
        }
    }

    private var isSyncingCells = false
    private var isUpdatingDocumentSize = false
    private var isRestoringScroll = false
    private var hasUserScrolledSinceAttach = false
    private var pendingRestoreTarget: ViewerModel.MarkdownPreviewScrollState?
    private var lastSyncedVisibleRange: Range<Int> = 0..<0
    private var lastViewportHeight: CGFloat = 0

    private var isDraggingScrollerKnob = false
    private var cachedWheelYieldsToInnerScroll = false
    private var lastWheelHitTestLocation: NSPoint = .zero
    private var lastWheelHitTestAt: CFTimeInterval = 0

    nonisolated(unsafe) private var clipBoundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var clipFrameObserver: NSObjectProtocol?
    nonisolated(unsafe) private var liveScrollStartObserver: NSObjectProtocol?
    nonisolated(unsafe) private var liveScrollEndObserver: NSObjectProtocol?
    nonisolated(unsafe) private var localEventMonitor: Any?
    nonisolated(unsafe) private var recordDebounceTimer: Timer?
    nonisolated(unsafe) private var pendingRestoreAsyncWork: DispatchWorkItem?
    nonisolated(unsafe) private var pendingRestoreSafetyWork: DispatchWorkItem?

    var documentView: AlmaVirtualMarkdownDocumentView? {
        scrollView.documentView as? AlmaVirtualMarkdownDocumentView
    }

    var rowCount: Int { rows.count }
    var mountedCellCount: Int { mountedCellsByRowKey.count }
    var pooledCellCount: Int { reusePoolByBucket.values.reduce(0) { $0 + $1.count } }
    var visibleRangeForTesting: Range<Int> { lastSyncedVisibleRange }

    private final class CleanupBox: @unchecked Sendable {
        let observers: [NSObjectProtocol]
        let monitor: Any?
        let timer: Timer?
        let workItems: [DispatchWorkItem]
        init(observers: [NSObjectProtocol], monitor: Any?, timer: Timer?, workItems: [DispatchWorkItem]) {
            self.observers = observers
            self.monitor = monitor
            self.timer = timer
            self.workItems = workItems
        }
        func cleanup() {
            timer?.invalidate()
            for item in workItems {
                item.cancel()
            }
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    init() {
        self.scrollView = AlmaVirtualMarkdownNSScrollView(frame: .zero)
        if let doc = documentView {
            doc.scrollGate = scrollGate
            doc.selectionCoordinator = selectionCoordinator
            doc.shouldAllowVerticalWheelSubtreeHitTest = { [weak self] in
                self?.cachedWheelYieldsToInnerScroll ?? false
            }
        }
        scrollGate.onScrollSettled = { [weak self] in
            self?.handleScrollSettled()
        }
        scrollView.onVisibilityChanged = { [weak self] visible in
            if visible {
                self?.prepareForShow()
            } else {
                self?.prepareForHide()
            }
        }
        scrollView.onWindowChanged = { [weak self] window in
            self?.handleWindowChanged(window)
        }
        installScrollObservers()
    }

    deinit {
        let box = CleanupBox(
            observers: [clipBoundsObserver, clipFrameObserver, liveScrollStartObserver, liveScrollEndObserver].compactMap { $0 },
            monitor: localEventMonitor,
            timer: recordDebounceTimer,
            workItems: [pendingRestoreAsyncWork, pendingRestoreSafetyWork].compactMap { $0 }
        )
        if Thread.isMainThread {
            box.cleanup()
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
        }
    }

    // MARK: - Observers & Local Wheel / Knob Scroll Gating

    private func installScrollObservers() {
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
        liveScrollStartObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleLiveScrollStart()
            }
        }
        liveScrollEndObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleLiveScrollEnd()
            }
        }
    }

    func installEventMonitorIfNeeded() {
        guard localEventMonitor == nil, !scrollView.isHiddenOrHasHiddenAncestor else { return }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalEvent(event)
        }
    }

    func removeEventMonitor() {
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        isDraggingScrollerKnob = false
        cachedWheelYieldsToInnerScroll = false
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent {
        if event.type == .leftMouseUp, isDraggingScrollerKnob {
            isDraggingScrollerKnob = false
            scrollGate.endContinuousScroll(token: "mdKnobDrag")
            flushScrollRecordNow()
            return event
        }
        guard !scrollView.isHiddenOrHasHiddenAncestor,
              let window = scrollView.window,
              event.window === window else {
            return event
        }
        if event.type == .scrollWheel {
            let pt = scrollView.convert(event.locationInWindow, from: nil)
            guard scrollView.bounds.contains(pt) else { return event }
            let rawDeltaY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
            let rawDeltaX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
            let isGestureStart = (event.phase == .mayBegin || event.phase == .began)
            guard isGestureStart || abs(rawDeltaY) > 0.005 else { return event }

            let now = CACurrentMediaTime()
            let loc = event.locationInWindow
            let movedFar = hypot(loc.x - lastWheelHitTestLocation.x, loc.y - lastWheelHitTestLocation.y) > 6.0
            if isGestureStart || (now - lastWheelHitTestAt) > 0.14 || movedFar {
                let hit = window.contentView?.hitTest(loc)
                cachedWheelYieldsToInnerScroll = shouldYieldWheelEventToHitView(
                    hit,
                    rawDeltaY: rawDeltaY,
                    scrollingDeltaX: rawDeltaX
                )
                lastWheelHitTestLocation = loc
                lastWheelHitTestAt = now
            }
            let isComplete = (event.momentumPhase == .ended || event.momentumPhase == .cancelled)
                || ((event.phase == .ended || event.phase == .cancelled) && event.momentumPhase == [])
            if cachedWheelYieldsToInnerScroll {
                if isComplete { cachedWheelYieldsToInnerScroll = false }
                return event
            }
            if !isGestureStart && abs(rawDeltaX) > abs(rawDeltaY) * 1.15 {
                return event
            }
            if abs(rawDeltaY) > 0.005 || event.phase == .began {
                hasUserScrolledSinceAttach = true
                if isRestoringScroll {
                    finishRestoration()
                }
                scrollGate.noteScrollImpulse()
            }
            if isComplete {
                cachedWheelYieldsToInnerScroll = false
            }
        } else if event.type == .leftMouseDown {
            if let vScroller = scrollView.verticalScroller, vScroller.frame.width > 0 {
                let pt = vScroller.convert(event.locationInWindow, from: nil)
                if vScroller.bounds.contains(pt) {
                    isDraggingScrollerKnob = true
                    hasUserScrolledSinceAttach = true
                    if isRestoringScroll {
                        finishRestoration()
                    }
                    scrollGate.beginContinuousScroll(token: "mdKnobDrag")
                }
            }
        }
        return event
    }

    private func shouldYieldWheelEventToHitView(_ hit: NSView?, rawDeltaY: CGFloat, scrollingDeltaX: CGFloat) -> Bool {
        if let hit, !hit.isDescendant(of: scrollView) {
            return hit.enclosingScrollView != nil
        }
        if abs(scrollingDeltaX) > abs(rawDeltaY) * 1.15 {
            return false
        }
        var cursor = hit?.enclosingScrollView
        while let inner = cursor, inner !== scrollView, inner.isDescendant(of: scrollView) {
            let isHorizontalOnly = inner.hasHorizontalScroller && !inner.hasVerticalScroller
            let innerDocH = inner.documentView?.bounds.height ?? 0
            let innerClipH = inner.contentView.bounds.height
            if !isHorizontalOnly, innerDocH > innerClipH + 4.0 {
                return true
            }
            cursor = inner.superview?.enclosingScrollView
        }
        return false
    }

    private func handleLiveScrollStart() {
        hasUserScrolledSinceAttach = true
        if isRestoringScroll {
            finishRestoration()
        }
        scrollGate.beginContinuousScroll(token: "mdLiveScroll")
    }

    private func handleLiveScrollEnd() {
        scrollGate.endContinuousScroll(token: "mdLiveScroll")
        cachedWheelYieldsToInnerScroll = false
        flushScrollRecordNow()
    }

    private func handleScrollSettled() {
        if let window = scrollView.window {
            window.invalidateCursorRects(for: scrollView)
        }
        if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
        }
    }

    private func handleClipBoundsChanged() {
        if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
        }
        scheduleDebouncedScrollRecord()
    }

    private func handleClipFrameChanged() {
        let clipBounds = scrollView.contentView.bounds
        let prevH = lastViewportHeight
        if clipBounds.height > 10 {
            lastViewportHeight = clipBounds.height
        }
        if clipBounds.width > 10 {
            let newMetrics = Self.computeMetrics(forViewportWidth: clipBounds.width)
            if newMetrics.widthHalfPt != activeMetrics.widthHalfPt
                || abs(newMetrics.columnOriginX - activeMetrics.columnOriginX) > 0.5
                || abs(prevH - clipBounds.height) > 0.5 {
                let anchorBeforeResize: (rowIndex: Int, deltaY: CGFloat)? = {
                    guard !isRestoringScroll, prevH > 10, !layoutModel.isEmpty else { return nil }
                    let currentTopY = max(0, clipBounds.origin.y)
                    guard currentTopY > 2,
                          let rowIdx = layoutModel.rowIndex(atDocumentY: currentTopY),
                          let rowTop = layoutModel.topOffset(forRowIndex: rowIdx) else {
                        return nil
                    }
                    return (rowIdx, rowTop - currentTopY)
                }()
                let widthChanged = (newMetrics.widthHalfPt != activeMetrics.widthHalfPt)
                activeMetrics = newMetrics
                activeEnv.maxWidth = newMetrics.contentWidth
                activeEnv.viewportHeight = clipBounds.height > 1 ? floor(clipBounds.height) : nil
                if widthChanged {
                    layoutModel.invalidateMeasurementsForWidthChange(newWidthHalfPt: newMetrics.widthHalfPt)
                    measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
                    let inputs = rows.map(\.layoutInput)
                    layoutModel.update(
                        items: inputs,
                        topPadding: newMetrics.topPadding,
                        bottomSpacerHeight: newMetrics.bottomPadding,
                        widthHalfPt: newMetrics.widthHalfPt
                    )
                    syncDocumentFrameSize()
                    if let anchor = anchorBeforeResize,
                       let newRowTop = layoutModel.topOffset(forRowIndex: anchor.rowIndex) {
                        let desiredY = max(0, newRowTop - anchor.deltaY)
                        scrollClipToTopY(desiredY)
                    }
                }
                if !isSyncingCells {
                    syncVisibleCells(forceReconfigure: widthChanged)
                }
            }
        }
        if isRestoringScroll, let target = pendingRestoreTarget, isScrollViewLaidOut {
            applyRestoreTargetAndFinish(target)
        } else if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
        }
    }

    // MARK: - Document Update & Chunked Segment Construction

    static func computeMetrics(forViewportWidth viewportWidth: CGFloat) -> DocumentMetrics {
        let safeW = max(240, viewportWidth)
        let horizontalPadding: CGFloat = safeW < 560 ? 18 : 28
        let contentWidth = min(920, max(240, safeW - horizontalPadding * 2))
        let quantizedContentWidth = (contentWidth * 2).rounded() / 2
        let centeredOriginX = max(horizontalPadding, ((safeW - quantizedContentWidth) * 0.5).rounded())
        return DocumentMetrics(
            viewportWidth: safeW,
            horizontalPadding: horizontalPadding,
            columnOriginX: centeredOriginX,
            contentWidth: quantizedContentWidth,
            topPadding: 22,
            bottomPadding: 28
        )
    }

    func applyDocument(
        documentKey: String,
        markdown: String,
        repoRootPath: String?,
        note: String?,
        colorScheme: ColorScheme,
        typography: MarkdownTypographyStyle,
        liquidGlassEnabled: Bool = false,
        viewportSize: CGSize,
        onOpenURL: @escaping (URL) -> OpenURLAction.Result,
        onExternalSelectionChanged: @escaping ((text: String, anchorRect: CGRect)?) -> Void,
        onViewerAskSelection: @escaping (String, CGRect) -> Void,
        onViewerQuoteSelection: @escaping (String, CGRect) -> Void,
        makeDocumentContextMenuItems: (() -> [NSMenuItem])?
    ) {
        self.onOpenURL = onOpenURL
        self.makeDocumentContextMenuItems = makeDocumentContextMenuItems

        let effectiveViewportW = scrollView.contentView.bounds.width > 10
            ? scrollView.contentView.bounds.width
            : max(240, viewportSize.width)
        let effectiveViewportH = scrollView.contentView.bounds.height > 10
            ? scrollView.contentView.bounds.height
            : (viewportSize.height > 1 ? viewportSize.height : nil)
        let newMetrics = Self.computeMetrics(forViewportWidth: effectiveViewportW)
        let newEnv = AlmaVirtualMarkdownCellEnvSnapshot(
            colorScheme: colorScheme,
            typography: typography,
            maxWidth: newMetrics.contentWidth,
            viewportHeight: effectiveViewportH.map { floor($0) },
            repoRootPath: repoRootPath,
            liquidGlassEnabled: liquidGlassEnabled
        )

        var contentHasher = Hasher()
        contentHasher.combine(markdown)
        let mdHash = contentHasher.finalize()
        let mdBytes = markdown.utf8.count
        let docKeyChanged = (activeDocumentKey != documentKey)
        let contentChanged = docKeyChanged
            || activeMarkdownByteCount != mdBytes
            || activeMarkdownIdentityHash != mdHash
            || activeNote != note
            || activeEnv.repoRootPath != repoRootPath
            || activeEnv.typography != typography
        let widthChanged = (activeMetrics.widthHalfPt != newMetrics.widthHalfPt)
        let envChanged = (activeEnv != newEnv)
        let originChanged = abs(activeMetrics.columnOriginX - newMetrics.columnOriginX) > 0.5

        if docKeyChanged, !activeDocumentKey.isEmpty, !isRestoringScroll, let state = captureCurrentScrollState() {
            viewer?.recordMarkdownPreviewScroll(state, forKey: activeDocumentKey)
        }

        if docKeyChanged {
            selectionCoordinator.clearSelection()
            recycleAllMountedCells(forceReleasePinned: true)
            layoutModel.clearMeasurements()
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            rowStateStore.clearAll()
            scrollGate.resetImmediately()
            activeDocumentKey = documentKey
            hasUserScrolledSinceAttach = false
            lastSyncedVisibleRange = 0..<0
        } else if contentChanged {
            if selectionCoordinator.hasActiveSelectionOrAnchor {
                selectionCoordinator.clearSelection()
            }
            layoutModel.clearMeasurements()
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
        } else if widthChanged {
            layoutModel.invalidateMeasurementsForWidthChange(newWidthHalfPt: newMetrics.widthHalfPt)
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
        }

        activeMetrics = newMetrics
        activeEnv = newEnv

        if contentChanged {
            activeMarkdownByteCount = mdBytes
            activeMarkdownIdentityHash = mdHash
            activeNote = note
            let parsedBlocks = markdown.isEmpty ? [] : MarkdownBlockCache.shared.blocks(for: markdown)
            let segments = MarkdownCoalescedSegment.buildChunked(from: parsedBlocks)
            coalescedSegments = segments
            rows = Self.buildRowDescriptors(
                note: note,
                segments: segments,
                blockSpacing: typography.blockSpacing,
                repoRootPath: repoRootPath,
                typography: typography
            )
            layoutModel.update(
                items: rows.map(\.layoutInput),
                topPadding: newMetrics.topPadding,
                bottomSpacerHeight: newMetrics.bottomPadding,
                widthHalfPt: newMetrics.widthHalfPt
            )
        } else if widthChanged {
            layoutModel.update(
                items: rows.map(\.layoutInput),
                topPadding: newMetrics.topPadding,
                bottomSpacerHeight: newMetrics.bottomPadding,
                widthHalfPt: newMetrics.widthHalfPt
            )
        }

        syncSelectionCoordinatorCallbacks(
            repoRootPath: repoRootPath,
            onExternalSelectionChanged: onExternalSelectionChanged,
            onViewerAskSelection: onViewerAskSelection,
            onViewerQuoteSelection: onViewerQuoteSelection
        )
        registerScrollProvider()
        installEventMonitorIfNeeded()

        syncDocumentFrameSize()

        if docKeyChanged {
            beginRestoreFromViewerIfNeeded(forKey: documentKey)
        } else if isRestoringScroll {
            flushPendingRestoreOrSyncIfReady()
        }

        if !isRestoringScroll {
            syncVisibleCells(forceReconfigure: contentChanged || widthChanged || envChanged || originChanged)
        }
    }

    private func syncSelectionCoordinatorCallbacks(
        repoRootPath: String?,
        onExternalSelectionChanged: @escaping ((text: String, anchorRect: CGRect)?) -> Void,
        onViewerAskSelection: @escaping (String, CGRect) -> Void,
        onViewerQuoteSelection: @escaping (String, CGRect) -> Void
    ) {
        selectionCoordinator.supportsMultiBlockSelection = true
        selectionCoordinator.externalAnchorBox = externalAnchorBox
        selectionCoordinator.onExternalSelectionChanged = { update in
            if let update {
                onExternalSelectionChanged((text: update.0, anchorRect: update.1))
            } else {
                onExternalSelectionChanged(nil)
            }
        }
        selectionCoordinator.onViewerAskSelection = onViewerAskSelection
        selectionCoordinator.onViewerQuoteSelection = onViewerQuoteSelection
        selectionCoordinator.makeDocumentContextMenuItems = makeDocumentContextMenuItems
        let segmentsSnapshot = coalescedSegments
        selectionCoordinator.documentRowCount = segmentsSnapshot.count
        selectionCoordinator.documentPlainTextResolver = { segIdx in
            guard segIdx >= 0, segIdx < segmentsSnapshot.count else { return nil }
            switch segmentsSnapshot[segIdx] {
            case let .prose(blocks, _):
                return MarkdownCoalescedProseBuilder.plainText(for: blocks, repoRootPath: repoRootPath)
            case let .standalone(block, _):
                return AlmaMarkdownView.plainText(for: block, repoRootPath: repoRootPath)
            }
        }
        if let docView = documentView, docView.window != nil {
            selectionCoordinator.documentHostView = docView
        }
    }

    static func buildRowDescriptors(
        note: String?,
        segments: [MarkdownCoalescedSegment],
        blockSpacing: CGFloat,
        repoRootPath: String?,
        typography: MarkdownTypographyStyle
    ) -> [AlmaVirtualMarkdownRowDescriptor] {
        var result: [AlmaVirtualMarkdownRowDescriptor] = []
        let hasNote = note.map { !$0.isEmpty } ?? false
        result.reserveCapacity(segments.count + (hasNote ? 1 : 0))
        let docID = UUID()

        if let note, !note.isEmpty {
            var h = Hasher()
            h.combine("note")
            h.combine(note)
            result.append(AlmaVirtualMarkdownRowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "md-note",
                    turnID: docID,
                    scrollUUID: nil,
                    bucket: .statusNote,
                    topSpacing: 0,
                    estimatedHeight: 30
                ),
                contentSignature: h.finalize(),
                segmentIndex: nil,
                kind: .noteBanner(note)
            ))
        }

        for (segIdx, segment) in segments.enumerated() {
            let topSpacing: CGFloat = (segIdx == 0) ? (hasNote ? 14 : 0) : blockSpacing
            var h = Hasher()
            h.combine(segIdx)
            h.combine(repoRootPath)
            h.combine(typography)
            let bucket: AlmaVirtualTimelineReuseBucket
            let estHeight: CGFloat
            let kind: AlmaVirtualMarkdownRowDescriptor.Kind

            switch segment {
            case let .prose(blocks, firstIdx):
                bucket = .markdown
                h.combine(1)
                h.combine(firstIdx)
                h.combine(blocks)
                estHeight = Self.estimateProseHeight(blocks: blocks)
                kind = .prose(blocks: blocks, segmentIndex: segIdx)

            case let .standalone(block, blockIdx):
                h.combine(2)
                h.combine(blockIdx)
                h.combine(block)
                switch block {
                case .codeBlock(_, let code):
                    bucket = .activity
                    let lines = max(2, code.split(separator: "\n", omittingEmptySubsequences: false).count)
                    estHeight = min(560, 46 + CGFloat(lines) * 19)
                case .diffBlock(let code):
                    bucket = .error
                    let lines = max(2, code.split(separator: "\n", omittingEmptySubsequences: false).count)
                    estHeight = min(560, 46 + CGFloat(lines) * 19)
                case .table(_, _, let rows):
                    bucket = .subagent
                    estHeight = min(520, 44 + CGFloat(max(1, rows.count)) * 30)
                default:
                    bucket = .runtimeRequest
                    estHeight = 96
                }
                kind = .standalone(block: block, segmentIndex: segIdx)
            }

            result.append(AlmaVirtualMarkdownRowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "md-seg-\(segIdx)",
                    turnID: docID,
                    scrollUUID: nil,
                    bucket: bucket,
                    topSpacing: topSpacing,
                    estimatedHeight: estHeight
                ),
                contentSignature: h.finalize(),
                segmentIndex: segIdx,
                kind: kind
            ))
        }

        return result
    }

    private static func estimateProseHeight(blocks: [MarkdownBlock]) -> CGFloat {
        var total: CGFloat = 0
        for (idx, block) in blocks.enumerated() {
            if idx > 0 { total += 10 }
            switch block {
            case let .heading(level, text):
                let lines = max(1, (text.count + 44) / 45)
                total += CGFloat(lines) * (level <= 2 ? 30 : 24) + 6
            case let .paragraph(text):
                let lines = max(1, (text.count + 74) / 75)
                total += CGFloat(lines) * 21
            case .thematicBreak:
                total += 22
            case let .blockquote(inner):
                total += max(28, estimateProseHeight(blocks: inner))
            case let .list(_, _, items):
                for item in items {
                    let lines = max(1, (item.text.count + 68) / 69)
                    total += CGFloat(lines) * 21 + 5
                    if !item.children.isEmpty {
                        total += estimateProseHeight(blocks: item.children)
                    }
                }
            default:
                total += 60
            }
        }
        return max(24, total)
    }

    // MARK: - Scroll Capture & O(1) Flicker-Free Restore

    private var isScrollViewLaidOut: Bool {
        guard scrollView.window != nil,
              !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.contentView.bounds.height > 10,
              scrollView.contentView.bounds.width > 10,
              let docView = documentView,
              docView.bounds.height > 10 else {
            return false
        }
        return true
    }

    func captureCurrentScrollState() -> ViewerModel.MarkdownPreviewScrollState? {
        guard !isRestoringScroll, isScrollViewLaidOut, !layoutModel.isEmpty else {
            return nil
        }
        let clipBounds = scrollView.contentView.bounds
        let docH = documentView?.bounds.height ?? layoutModel.totalDocumentHeight
        let maxY = max(0, docH - clipBounds.height)
        let offsetY = min(maxY, max(0, clipBounds.origin.y))
        if let rowIdx = layoutModel.rowIndex(atDocumentY: offsetY),
           rows.indices.contains(rowIdx),
           let rowTop = layoutModel.topOffset(forRowIndex: rowIdx) {
            return ViewerModel.MarkdownPreviewScrollState(
                offsetY: offsetY,
                anchorRowIndex: rows[rowIdx].segmentIndex ?? rowIdx,
                anchorRowDeltaY: rowTop - offsetY
            )
        }
        return ViewerModel.MarkdownPreviewScrollState(
            offsetY: offsetY,
            anchorRowIndex: nil,
            anchorRowDeltaY: 0
        )
    }

    private func registerScrollProvider() {
        let provider: () -> (documentKey: String, state: ViewerModel.MarkdownPreviewScrollState)? = { [weak self] in
            guard let self, !self.activeDocumentKey.isEmpty, let state = self.captureCurrentScrollState() else {
                return nil
            }
            return (self.activeDocumentKey, state)
        }
        scrollProviderBox?.capture = provider
        scrollProviderBox?.restore = { [weak self] target in
            self?.restoreScrollState(target)
        }
        scrollProviderBox?.prepareForHide = { [weak self] in
            self?.prepareForHide()
        }
        scrollProviderBox?.prepareForShow = { [weak self] in
            self?.prepareForShow()
        }
        viewer?.activeMarkdownScrollProvider = provider
    }

    private func handleWindowChanged(_ window: NSWindow?) {
        guard window != nil else {
            removeEventMonitor()
            return
        }
        installEventMonitorIfNeeded()
        if let docView = documentView {
            selectionCoordinator.documentHostView = docView
        }
        syncDocumentFrameSize()
        flushPendingRestoreOrSyncIfReady()
    }

    private func flushPendingRestoreOrSyncIfReady() {
        if isRestoringScroll, let target = pendingRestoreTarget {
            if isScrollViewLaidOut {
                applyRestoreTargetAndFinish(target)
                return
            }
            return
        }
        if !isRestoringScroll && !isSyncingCells && !rows.isEmpty {
            if let docView = documentView, docView.alphaValue < 0.99 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                docView.alphaValue = 1
                CATransaction.commit()
            }
            syncVisibleCells(forceReconfigure: false)
        }
    }

    func prepareForShow() {
        installEventMonitorIfNeeded()
        if let docView = documentView, docView.window != nil {
            selectionCoordinator.documentHostView = docView
        }
        syncDocumentFrameSize()
        flushPendingRestoreOrSyncIfReady()
    }

    func prepareForHide() {
        recordDebounceTimer?.invalidate()
        recordDebounceTimer = nil
        cancelPendingRestoreWorkItems()
        scrollGate.resetImmediately()
        removeEventMonitor()
        if isRestoringScroll {
            finishRestoration()
        }
    }

    private func cancelPendingRestoreWorkItems() {
        pendingRestoreAsyncWork?.cancel()
        pendingRestoreAsyncWork = nil
        pendingRestoreSafetyWork?.cancel()
        pendingRestoreSafetyWork = nil
    }

    private func beginRestoreFromViewerIfNeeded(forKey key: String) {
        guard !key.isEmpty, let viewer else { return }
        guard let target = viewer.consumeMarkdownPreviewRestoreTarget(forKey: key),
              target.offsetY > 1 || (target.anchorRowIndex ?? 0) > 0 else {
            finishRestoration()
            return
        }
        restoreScrollState(target)
    }

    func restoreScrollState(_ target: ViewerModel.MarkdownPreviewScrollState) {
        guard target.offsetY > 1 || (target.anchorRowIndex ?? 0) > 0 else { return }
        recordDebounceTimer?.invalidate()
        recordDebounceTimer = nil
        cancelPendingRestoreWorkItems()
        hasUserScrolledSinceAttach = false
        pendingRestoreTarget = target
        isRestoringScroll = true

        if isScrollViewLaidOut {
            applyRestoreTargetAndFinish(target)
        } else {
            // Hide document alpha briefly until window attach + non-zero clip frame arrives so top-of-doc never flashes.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            documentView?.alphaValue = 0
            CATransaction.commit()

            // Re-check on the very next main-queue turn (covers `makeNSView` before `addSubview` into window
            // when `clipView.frame` was already sized and won't emit another `frameDidChangeNotification`).
            let nextTurnWork = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingRestoreAsyncWork = nil
                    self.syncDocumentFrameSize()
                    if self.isRestoringScroll, let pending = self.pendingRestoreTarget, self.isScrollViewLaidOut {
                        self.applyRestoreTargetAndFinish(pending)
                    }
                }
            }
            pendingRestoreAsyncWork = nextTurnWork
            DispatchQueue.main.async(execute: nextTurnWork)

            // Hard safety deadline: never allow the document view to remain invisible under any AppKit attach sequence.
            let safetyWork = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingRestoreSafetyWork = nil
                    guard self.isRestoringScroll else { return }
                    self.syncDocumentFrameSize()
                    if let pending = self.pendingRestoreTarget, self.documentView != nil {
                        self.applyRestoreTargetAndFinish(pending)
                    } else {
                        self.finishRestoration()
                        self.syncVisibleCells(forceReconfigure: false)
                    }
                }
            }
            pendingRestoreSafetyWork = safetyWork
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: safetyWork)
        }
    }

    private func applyRestoreTargetAndFinish(_ target: ViewerModel.MarkdownPreviewScrollState) {
        cancelPendingRestoreWorkItems()
        guard !hasUserScrolledSinceAttach else {
            finishRestoration()
            syncVisibleCells(forceReconfigure: false)
            return
        }
        syncDocumentFrameSize()
        let targetY: CGFloat
        if let segIndex = target.anchorRowIndex,
           let rowIdx = rows.firstIndex(where: { $0.segmentIndex == segIndex }) ?? (rows.indices.contains(segIndex) ? segIndex : nil) {
            _ = ensureRowMountedAndMeasured(at: rowIdx)
            if rowIdx > 0 { _ = ensureRowMountedAndMeasured(at: rowIdx - 1) }
            let rowTop = layoutModel.topOffset(forRowIndex: rowIdx) ?? target.offsetY
            targetY = max(0, rowTop - target.anchorRowDeltaY)
        } else {
            targetY = max(0, target.offsetY)
        }
        scrollClipToTopY(targetY)
        finishRestoration()
        syncVisibleCells(forceReconfigure: false)
    }

    private func finishRestoration() {
        cancelPendingRestoreWorkItems()
        isRestoringScroll = false
        pendingRestoreTarget = nil
        if let docView = documentView, docView.alphaValue < 0.99 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            docView.alphaValue = 1
            CATransaction.commit()
        }
    }

    private func scheduleDebouncedScrollRecord() {
        guard !isRestoringScroll, isScrollViewLaidOut, !activeDocumentKey.isEmpty else {
            recordDebounceTimer?.invalidate()
            recordDebounceTimer = nil
            return
        }
        let deadline = Date(timeIntervalSinceNow: 0.14)
        if let existing = recordDebounceTimer, existing.isValid {
            existing.fireDate = deadline
            return
        }
        recordDebounceTimer?.invalidate()
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushScrollRecordNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordDebounceTimer = timer
    }

    private func flushScrollRecordNow() {
        recordDebounceTimer?.invalidate()
        recordDebounceTimer = nil
        guard !isRestoringScroll, !activeDocumentKey.isEmpty, let state = captureCurrentScrollState() else { return }
        viewer?.recordMarkdownPreviewScroll(state, forKey: activeDocumentKey)
    }

    /// Direct O(1) programmatic jump (also used by tests and restore).
    func scrubToTopOffsetY(_ offsetY: CGFloat) {
        scrollClipToTopY(offsetY)
        syncVisibleCells(forceReconfigure: false)
    }

    private func scrollClipToTopY(_ offsetY: CGFloat) {
        guard let docView = documentView else { return }
        let clipView = scrollView.contentView
        let maxY = max(0, docView.bounds.height - clipView.bounds.height)
        let clampedY = min(max(0, offsetY), maxY)
        if abs(clipView.bounds.origin.y - clampedY) > 0.25 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
            scrollView.reflectScrolledClipView(clipView)
            CATransaction.commit()
        }
    }

    func dismantle() {
        if !isRestoringScroll, !activeDocumentKey.isEmpty, let state = captureCurrentScrollState() {
            viewer?.recordMarkdownPreviewScroll(state, forKey: activeDocumentKey)
        }
        prepareForHide()
        selectionCoordinator.clearSelection()
        recycleAllMountedCells(forceReleasePinned: true)
        for pool in reusePoolByBucket.values {
            for cell in pool {
                cell.removeFromSuperviewWithoutNeedingDisplay()
            }
        }
        reusePoolByBucket.removeAll(keepingCapacity: false)
        if let viewer, viewer.loadedMarkdownDocumentKey == activeDocumentKey {
            viewer.activeMarkdownScrollProvider = nil
        }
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

        let overscan: CGFloat = scrollGate.isScrollActive ? 340 : 480
        let desiredRange = layoutModel.visibleIndexRange(
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMaxY,
            overscanTop: overscan,
            overscanBottom: overscan
        )
        lastSyncedVisibleRange = desiredRange

        var desiredKeys = Set<String>()
        desiredKeys.reserveCapacity(desiredRange.count)
        for idx in desiredRange {
            desiredKeys.insert(rows[idx].layoutInput.rowKey)
        }

        // 1. Recycle offscreen cells (unless pinned by active selection / drag anchor).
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
            if selectionCoordinator.isCellPinnedForSelection(cell, documentRowIndex: cell.boundSegmentIndex) {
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

        // 2. Mount or update visible rows & measure unmeasured/changed rows once.
        var accumulatedTopCompensation: CGFloat = 0
        for idx in desiredRange {
            let desc = rows[idx]
            let key = desc.layoutInput.rowKey
            let existingCell = mountedCellsByRowKey[key]
            let cell: AlmaVirtualMarkdownCellHostView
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
                let builder = makeRowViewBuilder(for: desc)
                cell.configure(
                    rowKey: key,
                    segmentIndex: desc.segmentIndex,
                    contentWidth: activeMetrics.contentWidth,
                    env: activeEnv,
                    onOpenURL: onOpenURL,
                    viewBuilder: builder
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
                let measured = cell.measureNaturalHeight(forWidth: activeMetrics.contentWidth)
                measuredSignaturesByRowKey[key] = desc.contentSignature
                let updateRes = layoutModel.commitMeasuredHeight(measured, at: idx)
                if updateRes.changed {
                    accumulatedTopCompensation += AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                        previousRowBottomY: updateRes.previousRowBottomY,
                        heightDelta: updateRes.heightDelta,
                        currentViewportTopY: visibleMinY,
                        isUserPinnedToBottom: false
                    )
                }
            }

            if let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(NSRect(
                    x: activeMetrics.columnOriginX,
                    y: yRange.minY,
                    width: activeMetrics.contentWidth,
                    height: yRange.height
                ))
            }
            cell.isSuppressingHeightCallbacks = false
        }

        // 3. Keep any pinned offscreen selection cells aligned with updated prefix offsets.
        for (key, cell) in mountedCellsByRowKey where !desiredKeys.contains(key) {
            if let idx = layoutModel.rowIndex(forRowKey: key),
               let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(NSRect(
                    x: activeMetrics.columnOriginX,
                    y: yRange.minY,
                    width: activeMetrics.contentWidth,
                    height: yRange.height
                ))
            }
        }

        syncDocumentFrameSize()

        // 4. Zero-jump scroll compensation when a newly measured row above the viewport shifts offsets.
        if abs(accumulatedTopCompensation) > 0.5, !isRestoringScroll {
            scrollClipToTopY(clipBounds.origin.y + accumulatedTopCompensation)
        }
    }

    @discardableResult
    private func ensureRowMountedAndMeasured(at index: Int) -> AlmaVirtualMarkdownCellHostView? {
        guard let docView = documentView, rows.indices.contains(index) else { return nil }
        let desc = rows[index]
        let key = desc.layoutInput.rowKey
        let cell: AlmaVirtualMarkdownCellHostView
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
            let builder = makeRowViewBuilder(for: desc)
            cell.configure(
                rowKey: key,
                segmentIndex: desc.segmentIndex,
                contentWidth: activeMetrics.contentWidth,
                env: activeEnv,
                onOpenURL: onOpenURL,
                viewBuilder: builder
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
            let measured = cell.measureNaturalHeight(forWidth: activeMetrics.contentWidth)
            measuredSignaturesByRowKey[key] = desc.contentSignature
            _ = layoutModel.commitMeasuredHeight(measured, at: index)
        }
        if let yRange = layoutModel.frameYRange(at: index) {
            cell.applyFrame(NSRect(
                x: activeMetrics.columnOriginX,
                y: yRange.minY,
                width: activeMetrics.contentWidth,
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
        let res = layoutModel.commitMeasuredHeight(newHeight, at: idx)
        guard res.changed else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (mountedKey, cell) in mountedCellsByRowKey {
            if let mIdx = layoutModel.rowIndex(forRowKey: mountedKey),
               let yRange = layoutModel.frameYRange(at: mIdx) {
                cell.isSuppressingHeightCallbacks = true
                cell.applyFrame(NSRect(
                    x: activeMetrics.columnOriginX,
                    y: yRange.minY,
                    width: activeMetrics.contentWidth,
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
            isUserPinnedToBottom: false
        )
        if abs(compensation) > 0.5, !isRestoringScroll {
            scrollClipToTopY(clipView.bounds.origin.y + compensation)
        }
        CATransaction.commit()

        syncVisibleCells(forceReconfigure: false)
    }

    private func syncDocumentFrameSize() {
        guard let docView = documentView, !isUpdatingDocumentSize else { return }
        let clipSize = scrollView.contentView.bounds.size
        let targetW = max(1, clipSize.width > 1 ? clipSize.width : activeMetrics.viewportWidth)
        let targetH = max(max(1, clipSize.height), layoutModel.totalDocumentHeight)
        if abs(docView.frame.width - targetW) > 0.5 || abs(docView.frame.height - targetH) > 0.5 {
            isUpdatingDocumentSize = true
            docView.setFrameSize(NSSize(width: targetW, height: targetH))
            isUpdatingDocumentSize = false
        }
    }

    private func makeRowViewBuilder(for descriptor: AlmaVirtualMarkdownRowDescriptor) -> () -> AnyView {
        let env = activeEnv
        let coordinator = selectionCoordinator
        switch descriptor.kind {
        case let .noteBanner(note):
            return {
                AnyView(
                    Text(note)
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.difElevated))
                        .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
                )
            }
        case let .prose(blocks, _):
            return {
                AnyView(
                    AlmaCoalescedProseTextView(
                        blocks: blocks,
                        repoRootPath: env.repoRootPath,
                        fontSize: env.typography.baseFontSize,
                        typography: env.typography,
                        isStreaming: false,
                        selectionCoordinator: coordinator
                    )
                    .equatable()
                )
            }
        case let .standalone(block, _):
            return {
                AnyView(
                    MarkdownBlockView(
                        block: block,
                        repoRootPath: env.repoRootPath,
                        fontSize: env.typography.baseFontSize,
                        typography: env.typography
                    )
                    .equatable()
                )
            }
        }
    }

    private func acquireCell(for bucket: AlmaVirtualTimelineReuseBucket) -> AlmaVirtualMarkdownCellHostView {
        if var pool = reusePoolByBucket[bucket], let reused = pool.popLast() {
            reusePoolByBucket[bucket] = pool
            return reused
        }
        return AlmaVirtualMarkdownCellHostView(
            bucket: bucket,
            env: activeEnv,
            selectionCoordinator: selectionCoordinator,
            externalAnchorBox: externalAnchorBox ?? AlmaMarkdownAnchorBox(),
            scrollGate: scrollGate,
            rowStateStore: rowStateStore,
            onOpenURL: onOpenURL
        )
    }

    private func returnCellToPool(_ cell: AlmaVirtualMarkdownCellHostView) {
        cell.prepareForReusePool()
        var pool = reusePoolByBucket[cell.bucket] ?? []
        if pool.count < maxPoolPerBucket {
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
        var remaining: [String: AlmaVirtualMarkdownCellHostView] = [:]
        for (key, cell) in mountedCellsByRowKey {
            if !forceReleasePinned && selectionCoordinator.isCellPinnedForSelection(cell, documentRowIndex: cell.boundSegmentIndex) {
                remaining[key] = cell
            } else {
                mountedSignaturesByRowKey.removeValue(forKey: key)
                returnCellToPool(cell)
            }
        }
        mountedCellsByRowKey = remaining
    }
}

// MARK: - SwiftUI Representable Host for Virtualized Markdown Document Preview

struct AlmaVirtualMarkdownPreviewRepresentable: NSViewRepresentable {
    let controller: AlmaVirtualMarkdownPreviewController
    let viewer: ViewerModel
    let documentKey: String
    let markdown: String
    let repoRootPath: String?
    let note: String?
    let colorScheme: ColorScheme
    let typography: MarkdownTypographyStyle
    var liquidGlassEnabled: Bool = false
    let viewportSize: CGSize
    let externalSelectionClearToken: Int
    let externalAnchorBox: AlmaMarkdownAnchorBox
    let scrollProviderBox: MarkdownPreviewScrollProviderBox?
    let onOpenURL: (URL) -> OpenURLAction.Result
    let onExternalSelectionChanged: ((text: String, anchorRect: CGRect)?) -> Void
    let onViewerAskSelection: (String, CGRect) -> Void
    let onViewerQuoteSelection: (String, CGRect) -> Void
    let makeDocumentContextMenuItems: (() -> [NSMenuItem])?

    @MainActor
    final class Coordinator {
        weak var controller: AlmaVirtualMarkdownPreviewController?
        var lastClearToken: Int = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AlmaVirtualMarkdownNSScrollView {
        context.coordinator.controller = controller
        context.coordinator.lastClearToken = externalSelectionClearToken
        wireAndUpdate()
        return controller.scrollView
    }

    func updateNSView(_ nsView: AlmaVirtualMarkdownNSScrollView, context: Context) {
        context.coordinator.controller = controller
        if context.coordinator.lastClearToken != externalSelectionClearToken {
            context.coordinator.lastClearToken = externalSelectionClearToken
            if controller.selectionCoordinator.hasActiveSelectionOrAnchor {
                controller.selectionCoordinator.clearSelection()
            }
        }
        wireAndUpdate()
    }

    static func dismantleNSView(_ nsView: AlmaVirtualMarkdownNSScrollView, coordinator: Coordinator) {
        coordinator.controller?.dismantle()
    }

    private func wireAndUpdate() {
        controller.viewer = viewer
        controller.scrollProviderBox = scrollProviderBox
        controller.externalAnchorBox = externalAnchorBox
        controller.applyDocument(
            documentKey: documentKey,
            markdown: markdown,
            repoRootPath: repoRootPath,
            note: note,
            colorScheme: colorScheme,
            typography: typography,
            liquidGlassEnabled: liquidGlassEnabled,
            viewportSize: viewportSize,
            onOpenURL: onOpenURL,
            onExternalSelectionChanged: onExternalSelectionChanged,
            onViewerAskSelection: onViewerAskSelection,
            onViewerQuoteSelection: onViewerQuoteSelection,
            makeDocumentContextMenuItems: makeDocumentContextMenuItems
        )
    }
}
