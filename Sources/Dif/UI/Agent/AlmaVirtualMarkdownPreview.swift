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
    var panelLiquidGlassEnabled: Bool = true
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
            .environment(\.panelLiquidGlassEnabled, env.panelLiquidGlassEnabled)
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
    private(set) var hasMaterializedContent: Bool = false

    private var pendingHeightReportWork: DispatchWorkItem?
    private var deferredIntrinsicHeight: CGFloat?
    private var skipNextLayoutDynamicCheck: Bool = false
    private var needsSubtreeLayoutPass: Bool = false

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
        deferredIntrinsicHeight = nil
        boundRowKey = rowKey
        boundSegmentIndex = segmentIndex
        currentDocumentRowIndex = segmentIndex
        currentContentWidth = max(1, contentWidth)
        currentEnv = env
        self.onOpenURL = onOpenURL
        currentViewBuilder = viewBuilder
        hasMaterializedContent = true
        contentVersion &+= 1
        needsSubtreeLayoutPass = true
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

    func applyFrame(_ newFrame: NSRect, forceLayoutSubtree: Bool = false) {
        skipNextLayoutDynamicCheck = true
        let frameChanged = frame != newFrame
        if frameChanged {
            frame = newFrame
        }
        let childBounds = NSRect(origin: .zero, size: newFrame.size)
        let hostingFrameChanged = hostingView.frame != childBounds
        if hostingFrameChanged {
            hostingView.frame = childBounds
        }
        if forceLayoutSubtree && (needsSubtreeLayoutPass || frameChanged || hostingFrameChanged) {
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
        if scrollGate.isScrollActive {
            deferredIntrinsicHeight = quantized
            return
        }
        deferredIntrinsicHeight = nil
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
                if self.scrollGate.isScrollActive {
                    self.deferredIntrinsicHeight = quantized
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

    func flushDeferredIntrinsicHeightIfNeeded() {
        guard let deferred = deferredIntrinsicHeight else { return }
        deferredIntrinsicHeight = nil
        guard !isHidden,
              !isSuppressingHeightCallbacks,
              !scrollGate.isScrollActive,
              window != nil,
              superview != nil,
              !boundRowKey.isEmpty,
              abs(deferred - lastReportedHeight) > 0.5 else {
            return
        }
        lastReportedHeight = deferred
        onMeasuredHeightChanged?(boundRowKey, deferred)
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
        deferredIntrinsicHeight = nil
        skipNextLayoutDynamicCheck = false
        needsSubtreeLayoutPass = false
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
    override var acceptsFirstResponder: Bool { true }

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
        window?.makeFirstResponder(self)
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
    private let maxPoolPerBucket = 48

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
    private var lastSyncOriginY: CGFloat = 0
    private var scrollDirection: Int = 0 // +1 down, -1 up, 0 neutral

    private var prewarmGeneration: UInt64 = 0
    private var prewarmedRowKeys: Set<String> = []
    private var premeasuredHeightByRowKey: [String: (signature: Int, height: CGFloat)] = [:]
    private var idlePrewarmQueue: [Int] = []
    private var idlePrewarmQueueCursor: Int = 0
    private var idlePrewarmAnchorRange: Range<Int> = 0..<0
    private var didPrewarmPoolsForActiveDoc = false

    private var isDraggingScrollerKnob = false
    private var cachedWheelYieldsToInnerScroll = false
    private var lastWheelHitTestLocation: NSPoint = .zero
    private var lastWheelHitTestAt: CFTimeInterval = 0
    private var ggKeyState = AlmaGGKeySequenceState()
    private var keyboardScrollTargetY: CGFloat?
    private var keyboardScrollStartY: CGFloat = 0
    private var keyboardScrollStartTime: CFTimeInterval = 0
    private var keyboardScrollDuration: CFTimeInterval = 0.18
    private var keyboardScrollStickyToBottom = false
    nonisolated(unsafe) private var keyboardScrollTimer: Timer?

    private var resolvedKeyboardTargetY: CGFloat? {
        guard keyboardScrollTimer != nil,
              let targetY = keyboardScrollTargetY,
              let docView = documentView else {
            return nil
        }
        let viewportHeight = max(1, scrollView.contentView.bounds.height)
        let maxY = max(0, docView.bounds.height - viewportHeight)
        return keyboardScrollStickyToBottom ? maxY : min(max(0, targetY), maxY)
    }

    private var keyboardJumpFlightProgress: Double {
        guard keyboardScrollTimer != nil, keyboardScrollDuration > 0 else { return 1.0 }
        return min(1.0, max(0.0, (CACurrentMediaTime() - keyboardScrollStartTime) / keyboardScrollDuration))
    }

    private var isKeyboardJumpFlightFarFromTarget: Bool {
        guard let resolvedTargetY = resolvedKeyboardTargetY else {
            return false
        }
        let clipView = scrollView.contentView
        let viewportHeight = max(1, clipView.bounds.height)
        return abs(resolvedTargetY - clipView.bounds.origin.y) > max(CGFloat(260), viewportHeight * 0.40)
    }

    nonisolated(unsafe) private var clipBoundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var clipFrameObserver: NSObjectProtocol?
    nonisolated(unsafe) private var liveScrollStartObserver: NSObjectProtocol?
    nonisolated(unsafe) private var liveScrollEndObserver: NSObjectProtocol?
    nonisolated(unsafe) private var localEventMonitor: Any?
    nonisolated(unsafe) private var recordDebounceTimer: Timer?
    nonisolated(unsafe) private var pendingRestoreAsyncWork: DispatchWorkItem?
    nonisolated(unsafe) private var pendingRestoreSafetyWork: DispatchWorkItem?
    nonisolated(unsafe) private var deferredOverscanSyncWork: DispatchWorkItem?
    nonisolated(unsafe) private var idlePrewarmWork: DispatchWorkItem?

    var documentView: AlmaVirtualMarkdownDocumentView? {
        scrollView.documentView as? AlmaVirtualMarkdownDocumentView
    }

    var rowCount: Int { rows.count }
    var mountedCellCount: Int { mountedCellsByRowKey.count }
    var pooledCellCount: Int { reusePoolByBucket.values.reduce(0) { $0 + $1.count } }
    var materializedPoolCellCountForTesting: Int {
        reusePoolByBucket.values.reduce(0) { $0 + $1.filter(\.hasMaterializedContent).count }
    }
    var visibleRangeForTesting: Range<Int> { lastSyncedVisibleRange }
    var prewarmedRowCountForTesting: Int { prewarmedRowKeys.count }

    private final class CleanupBox: @unchecked Sendable {
        let observers: [NSObjectProtocol]
        let monitor: Any?
        let timer: Timer?
        let keyboardTimer: Timer?
        let workItems: [DispatchWorkItem]
        init(observers: [NSObjectProtocol], monitor: Any?, timer: Timer?, keyboardTimer: Timer?, workItems: [DispatchWorkItem]) {
            self.observers = observers
            self.monitor = monitor
            self.timer = timer
            self.keyboardTimer = keyboardTimer
            self.workItems = workItems
        }
        func cleanup() {
            timer?.invalidate()
            keyboardTimer?.invalidate()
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
        scrollGate.onScrollBegan = { [weak self] in
            self?.handleScrollBegan()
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
            keyboardTimer: keyboardScrollTimer,
            workItems: [pendingRestoreAsyncWork, pendingRestoreSafetyWork, deferredOverscanSyncWork, idlePrewarmWork].compactMap { $0 }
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
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .leftMouseUp, .keyDown]) { [weak self] event in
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
        ggKeyState.reset()
        cancelKeyboardScrollAnimation()
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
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
        if event.type == .keyDown {
            guard AlmaScrollKeyboardSupport.canHandleScrollShortcut(
                for: scrollView,
                in: window,
                event: event,
                allowWhenNeutral: true
            ) else {
                ggKeyState.reset()
                return event
            }
            let parsed = ggKeyState.handleKey(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                now: CACurrentMediaTime()
            )
            switch parsed {
            case .action(let action):
                performKeyboardScrollAction(action)
                return nil
            case .pendingGPrefix:
                return nil
            case .none:
                return event
            }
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
                cancelKeyboardScrollAnimation()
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
            ggKeyState.reset()
            if let vScroller = scrollView.verticalScroller, vScroller.frame.width > 0 {
                let pt = vScroller.convert(event.locationInWindow, from: nil)
                if vScroller.bounds.contains(pt) {
                    cancelKeyboardScrollAnimation()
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

    private func handleScrollBegan() {
        cancelIdlePrewarm()
    }

    private func handleScrollSettled() {
        cancelDeferredOverscanSync()
        if let window = scrollView.window {
            window.invalidateCursorRects(for: scrollView)
        }
        for cell in Array(mountedCellsByRowKey.values) {
            cell.flushDeferredIntrinsicHeightIfNeeded()
        }
        if !isSyncingCells {
            syncVisibleCells(forceReconfigure: false)
        }
        scheduleIdlePrewarm(delayMs: 12)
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
                    cancelIdlePrewarm()
                    layoutModel.invalidateMeasurementsForWidthChange(newWidthHalfPt: newMetrics.widthHalfPt)
                    measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
                    prewarmedRowKeys.removeAll(keepingCapacity: true)
                    premeasuredHeightByRowKey.removeAll(keepingCapacity: true)
                    idlePrewarmAnchorRange = 0..<0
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
                if widthChanged && !scrollGate.isScrollActive && !isRestoringScroll {
                    scheduleIdlePrewarm(delayMs: 40)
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
        panelLiquidGlassEnabled: Bool = true,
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
            liquidGlassEnabled: liquidGlassEnabled,
            panelLiquidGlassEnabled: panelLiquidGlassEnabled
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
            cancelDeferredOverscanSync()
            cancelIdlePrewarm()
            selectionCoordinator.clearSelection()
            recycleAllMountedCells(forceReleasePinned: true)
            layoutModel.clearMeasurements()
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            prewarmedRowKeys.removeAll(keepingCapacity: true)
            premeasuredHeightByRowKey.removeAll(keepingCapacity: true)
            idlePrewarmAnchorRange = 0..<0
            didPrewarmPoolsForActiveDoc = false
            rowStateStore.clearAll()
            scrollGate.resetImmediately()
            activeDocumentKey = documentKey
            hasUserScrolledSinceAttach = false
            lastSyncedVisibleRange = 0..<0
            lastSyncOriginY = 0
            scrollDirection = 0
        } else if contentChanged {
            cancelIdlePrewarm()
            if selectionCoordinator.hasActiveSelectionOrAnchor {
                selectionCoordinator.clearSelection()
            }
            layoutModel.clearMeasurements()
            measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            prewarmedRowKeys.removeAll(keepingCapacity: true)
            premeasuredHeightByRowKey.removeAll(keepingCapacity: true)
            idlePrewarmAnchorRange = 0..<0
        } else if widthChanged || activeEnv.colorScheme != newEnv.colorScheme {
            cancelIdlePrewarm()
            if widthChanged {
                layoutModel.invalidateMeasurementsForWidthChange(newWidthHalfPt: newMetrics.widthHalfPt)
                measuredSignaturesByRowKey.removeAll(keepingCapacity: true)
            }
            prewarmedRowKeys.removeAll(keepingCapacity: true)
            premeasuredHeightByRowKey.removeAll(keepingCapacity: true)
            idlePrewarmAnchorRange = 0..<0
        }

        activeMetrics = newMetrics
        activeEnv = newEnv

        if contentChanged {
            activeMarkdownByteCount = mdBytes
            activeMarkdownIdentityHash = mdHash
            activeNote = note
            let parsedBlocks = markdown.isEmpty ? [] : MarkdownBlockCache.shared.blocks(for: markdown)
            let segments = MarkdownCoalescedSegment.cachedBuildChunked(for: markdown, blocks: parsedBlocks)
            coalescedSegments = segments
            rows = Self.buildRowDescriptors(
                note: note,
                segments: segments,
                blockSpacing: typography.blockSpacing,
                repoRootPath: repoRootPath,
                typography: typography,
                contentWidth: newMetrics.contentWidth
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
            if contentChanged, !rows.isEmpty {
                let clipBounds = scrollView.contentView.bounds
                let visMinY = max(0, clipBounds.origin.y)
                let visMaxY = visMinY + max(1, clipBounds.height)
                let postMeasureRange = layoutModel.visibleIndexRange(
                    visibleMinY: visMinY,
                    visibleMaxY: visMaxY,
                    overscanTop: 520,
                    overscanBottom: 520
                )
                if postMeasureRange != lastSyncedVisibleRange {
                    syncVisibleCells(forceReconfigure: false)
                }
            }
            if !rows.isEmpty && !scrollGate.isScrollActive {
                scheduleIdlePrewarm(delayMs: docKeyChanged ? 4 : 12)
            }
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
        typography: MarkdownTypographyStyle,
        contentWidth: CGFloat = 680
    ) -> [AlmaVirtualMarkdownRowDescriptor] {
        var result: [AlmaVirtualMarkdownRowDescriptor] = []
        let hasNote = note.map { !$0.isEmpty } ?? false
        result.reserveCapacity(segments.count + (hasNote ? 1 : 0))
        let docID = UUID()
        let safeContentWidth = max(240, contentWidth)
        let baseFontPt = typography.scaledPointSize(typography.baseFontSize)
        let codeLineStep = max(16, ceil(typography.scaledPointSize(typography.baseFontSize * 0.92) * 1.24 + typography.codeLineSpacing))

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
                estHeight = Self.estimateProseHeight(
                    blocks: blocks,
                    contentWidth: safeContentWidth,
                    baseFontSize: baseFontPt,
                    lineSpacing: typography.lineSpacing,
                    blockSpacing: typography.blockSpacing
                )
                kind = .prose(blocks: blocks, segmentIndex: segIdx)

            case let .standalone(block, blockIdx):
                h.combine(2)
                h.combine(blockIdx)
                h.combine(block)
                switch block {
                case let .codeBlock(lang, code):
                    let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                    if normalizedLang == "mermaid" {
                        bucket = .mermaid
                        estHeight = 320
                    } else {
                        bucket = .activity
                        let lines = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
                        estHeight = min(12_000, 48 + CGFloat(lines) * codeLineStep)
                    }
                case let .diffBlock(code):
                    bucket = .error
                    let lines = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
                    estHeight = min(12_000, 48 + CGFloat(lines) * codeLineStep)
                case let .table(headers, _, tableRows):
                    bucket = .subagent
                    estHeight = Self.estimateTableHeight(
                        headers: headers,
                        rows: tableRows,
                        contentWidth: safeContentWidth,
                        baseFontSize: baseFontPt
                    )
                default:
                    bucket = .runtimeRequest
                    estHeight = Self.estimateNestedStandaloneHeight(
                        block: block,
                        contentWidth: safeContentWidth,
                        baseFontSize: baseFontPt,
                        lineSpacing: typography.lineSpacing,
                        blockSpacing: typography.blockSpacing,
                        codeLineStep: codeLineStep
                    )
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

    private static func visualColumnCount(of text: String) -> CGFloat {
        var units: CGFloat = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isWide = (v >= 0x2E80 && v <= 0x9FFF)
                || (v >= 0xF900 && v <= 0xFAFF)
                || (v >= 0xFF00 && v <= 0xFFEF)
                || (v >= 0x3000 && v <= 0x303F)
            units += isWide ? 1.85 : 1.0
        }
        return units
    }

    private static func estimateProseHeight(
        blocks: [MarkdownBlock],
        contentWidth: CGFloat = 680,
        baseFontSize: CGFloat = 13.5,
        lineSpacing: CGFloat = 3.5,
        blockSpacing: CGFloat = 10
    ) -> CGFloat {
        let safeW = max(160, contentWidth)
        let bodyLineH = ceil(baseFontSize * 1.24 + lineSpacing)
        let bodyColsPerLine = max(18, safeW / max(5.0, baseFontSize * 0.49))
        var total: CGFloat = 0
        for (idx, block) in blocks.enumerated() {
            if idx > 0 { total += blockSpacing }
            switch block {
            case let .heading(level, text):
                let headingSize = baseFontSize + (level == 1 ? 6 : level == 2 ? 4 : level == 3 ? 2.5 : level == 4 ? 1 : 0)
                let headingCols = max(12, safeW / max(5.5, headingSize * 0.54))
                let lines = max(1, Int(ceil(visualColumnCount(of: text) / headingCols)))
                total += CGFloat(lines) * ceil(headingSize * 1.24 + lineSpacing) + (level <= 2 ? 8 : 3)
            case let .paragraph(text):
                let explicitLines = text.split(separator: "\n", omittingEmptySubsequences: false)
                var wrappedLines = 0
                for rawLine in explicitLines {
                    let cols = visualColumnCount(of: String(rawLine))
                    wrappedLines += max(1, Int(ceil(cols / bodyColsPerLine)))
                }
                total += CGFloat(max(1, wrappedLines)) * bodyLineH
            case .thematicBreak:
                total += 14
            case let .blockquote(inner):
                total += max(24, estimateProseHeight(
                    blocks: inner,
                    contentWidth: max(140, safeW - 16),
                    baseFontSize: baseFontSize * 0.96,
                    lineSpacing: lineSpacing,
                    blockSpacing: max(5, blockSpacing * 0.72)
                ))
            case let .list(_, _, items):
                let itemCols = max(14, (safeW - 24) / max(5.0, baseFontSize * 0.49))
                for item in items {
                    let cols = visualColumnCount(of: item.text)
                    let lines = max(1, Int(ceil(cols / itemCols)))
                    total += CGFloat(lines) * bodyLineH + 4
                    if !item.children.isEmpty {
                        total += estimateProseHeight(
                            blocks: item.children,
                            contentWidth: max(120, safeW - 24),
                            baseFontSize: baseFontSize,
                            lineSpacing: lineSpacing,
                            blockSpacing: blockSpacing
                        )
                    }
                }
            default:
                total += 60
            }
        }
        return max(24, total)
    }

    private static func estimateTableHeight(
        headers: [String],
        rows: [[String]],
        contentWidth: CGFloat,
        baseFontSize: CGFloat
    ) -> CGFloat {
        let colCount = max(1, max(headers.count, rows.map(\.count).max() ?? 0))
        let avgColW = max(76, (contentWidth / CGFloat(colCount)) - 20)
        let colsPerCellLine = max(8, avgColW / max(4.8, baseFontSize * 0.49))
        let cellLineH = ceil(baseFontSize * 0.90 * 1.24 + 1.5)
        var total: CGFloat = 34 // card header chrome + borders
        var headerLines = 1
        for h in headers {
            headerLines = max(headerLines, Int(ceil(visualColumnCount(of: h) / colsPerCellLine)))
        }
        total += CGFloat(min(4, headerLines)) * cellLineH + 14
        for row in rows {
            var maxLines = 1
            for cell in row {
                maxLines = max(maxLines, Int(ceil(visualColumnCount(of: cell) / colsPerCellLine)))
            }
            total += CGFloat(min(8, maxLines)) * cellLineH + 12
        }
        return min(12_000, max(72, total))
    }

    private static func estimateNestedStandaloneHeight(
        block: MarkdownBlock,
        contentWidth: CGFloat,
        baseFontSize: CGFloat,
        lineSpacing: CGFloat,
        blockSpacing: CGFloat,
        codeLineStep: CGFloat
    ) -> CGFloat {
        switch block {
        case let .codeBlock(lang, code):
            let normalizedLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if normalizedLang == "mermaid" { return 320 }
            let lines = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
            return min(12_000, 48 + CGFloat(lines) * codeLineStep)
        case let .diffBlock(code):
            let lines = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
            return min(12_000, 48 + CGFloat(lines) * codeLineStep)
        case let .table(headers, _, rows):
            return estimateTableHeight(headers: headers, rows: rows, contentWidth: contentWidth, baseFontSize: baseFontSize)
        case let .blockquote(inner):
            return inner.reduce(CGFloat(12)) { acc, child in
                acc + estimateNestedStandaloneHeight(
                    block: child,
                    contentWidth: max(140, contentWidth - 16),
                    baseFontSize: baseFontSize * 0.96,
                    lineSpacing: lineSpacing,
                    blockSpacing: blockSpacing,
                    codeLineStep: codeLineStep
                ) + blockSpacing
            }
        case let .list(_, _, items):
            var total: CGFloat = 0
            for item in items {
                total += estimateProseHeight(
                    blocks: [.paragraph(text: item.text)],
                    contentWidth: max(140, contentWidth - 24),
                    baseFontSize: baseFontSize,
                    lineSpacing: lineSpacing,
                    blockSpacing: blockSpacing
                ) + 6
                for child in item.children {
                    total += estimateNestedStandaloneHeight(
                        block: child,
                        contentWidth: max(140, contentWidth - 24),
                        baseFontSize: baseFontSize,
                        lineSpacing: lineSpacing,
                        blockSpacing: blockSpacing,
                        codeLineStep: codeLineStep
                    ) + 6
                }
            }
            return max(48, total)
        default:
            return estimateProseHeight(
                blocks: [block],
                contentWidth: contentWidth,
                baseFontSize: baseFontSize,
                lineSpacing: lineSpacing,
                blockSpacing: blockSpacing
            )
        }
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
        cancelDeferredOverscanSync()
        cancelIdlePrewarm()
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
        cancelKeyboardScrollAnimation()
        scrollClipToTopY(offsetY)
        syncVisibleCells(forceReconfigure: false)
    }

    func performKeyboardScrollAction(_ action: AlmaScrollKeyAction) {
        guard let docView = documentView else { return }
        hasUserScrolledSinceAttach = true
        if isRestoringScroll {
            finishRestoration()
        }
        let clipView = scrollView.contentView
        let viewportHeight = clipView.bounds.height
        let maxY = max(0, docView.bounds.height - viewportHeight)
        let currentY = clipView.bounds.origin.y
        let baseY = keyboardScrollTargetY ?? currentY

        switch action {
        case .lineDown, .lineUp, .pageDown, .pageUp, .halfPageDown, .halfPageUp:
            let delta = AlmaScrollKeyboardSupport.pageDelta(for: action, viewportHeight: viewportHeight)
            let targetY = min(max(0, baseY + delta), maxY)
            animateKeyboardScroll(to: targetY, stickyToBottom: false)
        case .scrollLeft, .scrollRight:
            let deltaX = AlmaScrollKeyboardSupport.horizontalDelta(for: action)
            let curX = clipView.bounds.origin.x
            let maxX = max(0, docView.bounds.width - clipView.bounds.width)
            let targetX = min(max(0, curX + deltaX), maxX)
            if abs(targetX - curX) > 0.5 {
                var origin = clipView.bounds.origin
                origin.x = targetX
                clipView.setBoundsOrigin(origin)
                scrollView.reflectScrolledClipView(clipView)
            }
        case .jumpToTop:
            animateKeyboardScroll(to: 0, stickyToBottom: false)
        case .jumpToBottom:
            animateKeyboardScroll(to: maxY, stickyToBottom: true)
        case .nextTimelineNode, .previousTimelineNode:
            break
        }
    }

    private func animateKeyboardScroll(to targetY: CGFloat, stickyToBottom: Bool) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            cancelKeyboardScrollAnimation()
            scrollClipToTopY(targetY)
            syncVisibleCells(forceReconfigure: false)
            if stickyToBottom, let docView = documentView {
                let updatedMaxY = max(0, docView.bounds.height - scrollView.contentView.bounds.height)
                scrollClipToTopY(updatedMaxY)
            }
            flushScrollRecordNow()
            return
        }

        let clipView = scrollView.contentView
        var startY = clipView.bounds.origin.y
        if !stickyToBottom, abs(targetY - startY) <= 0.5 {
            cancelKeyboardScrollAnimation()
            scrollClipToTopY(targetY)
            flushScrollRecordNow()
            return
        }

        cancelIdlePrewarm()
        let viewportHeight = max(1, clipView.bounds.height)
        let leadSpan = min(CGFloat(1350), max(CGFloat(720), viewportHeight * 1.45))
        let resolvedDestinationY: CGFloat = {
            if stickyToBottom, let docView = documentView {
                return max(0, docView.bounds.height - viewportHeight)
            }
            return targetY
        }()
        let rawDistance = abs(resolvedDestinationY - startY)
        if rawDistance > leadSpan {
            let prepY = resolvedDestinationY < startY
                ? min(startY, resolvedDestinationY + leadSpan)
                : max(startY, resolvedDestinationY - leadSpan)
            if abs(prepY - startY) > 24 {
                scrollClipToTopY(prepY)
                syncVisibleCells(forceReconfigure: false)
                startY = scrollView.contentView.bounds.origin.y
            }
        }

        keyboardScrollStartY = startY
        keyboardScrollTargetY = targetY
        keyboardScrollStickyToBottom = stickyToBottom
        let distance = abs(resolvedDestinationY - startY)
        keyboardScrollDuration = (stickyToBottom || distance > 800) ? 0.30 : 0.18
        keyboardScrollStartTime = CACurrentMediaTime() - (1.0 / 120.0)
        scrollGate.noteScrollImpulse()

        if keyboardScrollTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepKeyboardScrollAnimation()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            keyboardScrollTimer = timer
        }
        stepKeyboardScrollAnimation()
    }

    private func stepKeyboardScrollAnimation() {
        guard let targetY = keyboardScrollTargetY, let docView = documentView else {
            cancelKeyboardScrollAnimation()
            return
        }
        let clipView = scrollView.contentView
        let liveMaxY = max(0, docView.bounds.height - clipView.bounds.height)
        let resolvedTargetY = keyboardScrollStickyToBottom ? liveMaxY : min(max(0, targetY), liveMaxY)
        keyboardScrollTargetY = resolvedTargetY

        let elapsed = CACurrentMediaTime() - keyboardScrollStartTime
        let t = min(1.0, max(0.0, elapsed / keyboardScrollDuration))
        let eased = 1.0 - pow(1.0 - t, 3.0)
        let nextY = keyboardScrollStartY + (resolvedTargetY - keyboardScrollStartY) * eased
        scrollClipToTopY(nextY)
        scrollGate.noteScrollImpulse()

        if t >= 1.0 {
            let wasStickyBottom = keyboardScrollStickyToBottom
            cancelKeyboardScrollAnimation()
            syncVisibleCells(forceReconfigure: false)
            if wasStickyBottom {
                let finalMaxY = max(0, docView.bounds.height - clipView.bounds.height)
                scrollClipToTopY(finalMaxY)
            }
            flushScrollRecordNow()
        }
    }

    private func cancelKeyboardScrollAnimation() {
        keyboardScrollTimer?.invalidate()
        keyboardScrollTimer = nil
        keyboardScrollTargetY = nil
        keyboardScrollStickyToBottom = false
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
        prewarmedRowKeys.removeAll(keepingCapacity: false)
        premeasuredHeightByRowKey.removeAll(keepingCapacity: false)
        idlePrewarmQueue.removeAll(keepingCapacity: false)
        idlePrewarmAnchorRange = 0..<0
        if let viewer, viewer.loadedMarkdownDocumentKey == activeDocumentKey {
            viewer.activeMarkdownScrollProvider = nil
        }
    }

    // MARK: - Core Viewport Sync & Cell Recycling

    func syncVisibleCells(forceReconfigure: Bool) {
        guard let docView = documentView, !isSyncingCells else { return }
        isSyncingCells = true
        defer { isSyncingCells = false }

        let syncStartTime = CACurrentMediaTime()
        let clipBounds = scrollView.contentView.bounds
        let viewportHeight = max(1, clipBounds.height)
        let visibleMinY = max(0, clipBounds.origin.y)
        let visibleMaxY = visibleMinY + viewportHeight

        let originDelta = visibleMinY - lastSyncOriginY
        if abs(originDelta) > 1.0 {
            scrollDirection = originDelta > 0 ? 1 : -1
        }
        lastSyncOriginY = visibleMinY

        let isScrolling = scrollGate.isScrollActive
        if isScrolling {
            cancelIdlePrewarm()
        }

        let isFarJumpFlight = isKeyboardJumpFlightFarFromTarget && !forceReconfigure && !isRestoringScroll

        let overscanTop: CGFloat
        let overscanBottom: CGFloat
        if isFarJumpFlight {
            overscanTop = 120
            overscanBottom = 120
        } else if isScrolling {
            if scrollDirection < 0 {
                overscanTop = 500
                overscanBottom = 180
            } else if scrollDirection > 0 {
                overscanTop = 180
                overscanBottom = 500
            } else {
                overscanTop = 360
                overscanBottom = 360
            }
        } else {
            overscanTop = 520
            overscanBottom = 520
        }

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

        let destinationRange: Range<Int> = {
            guard keyboardScrollTimer != nil, let destTopY = resolvedKeyboardTargetY else {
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
        desiredKeys.reserveCapacity(desiredRange.count + destinationRange.count)
        for idx in desiredRange {
            desiredKeys.insert(rows[idx].layoutInput.rowKey)
        }
        for idx in destinationRange where mountedCellsByRowKey[rows[idx].layoutInput.rowKey] != nil {
            desiredKeys.insert(rows[idx].layoutInput.rowKey)
        }

        // 1. Recycle offscreen cells (unless pinned by active selection / drag anchor).
        var keysToRecycle: [String] = []
        for (key, cell) in mountedCellsByRowKey {
            if layoutModel.rowIndex(forRowKey: key) == nil {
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

        // 2. Mount or update rows: strictly visible rows always mount & measure immediately;
        // offscreen overscan rows honor a 4.5ms per-frame budget during active manual fast scrolling.
        let useOverscanFrameBudget = isScrolling && !forceReconfigure && !isRestoringScroll
        let orderedIndices: [Int]
        if useOverscanFrameBudget && desiredRange.count > coreVisibleRange.count {
            var list: [Int] = []
            list.reserveCapacity(desiredRange.count)
            for idx in coreVisibleRange where desiredRange.contains(idx) {
                list.append(idx)
            }
            let topOverscan = desiredRange.lowerBound..<min(desiredRange.upperBound, coreVisibleRange.lowerBound)
            let bottomOverscan = max(desiredRange.lowerBound, coreVisibleRange.upperBound)..<desiredRange.upperBound
            if scrollDirection < 0 {
                for idx in topOverscan.reversed() { list.append(idx) }
                for idx in bottomOverscan { list.append(idx) }
            } else {
                for idx in bottomOverscan { list.append(idx) }
                for idx in topOverscan.reversed() { list.append(idx) }
            }
            orderedIndices = list
        } else {
            orderedIndices = Array(desiredRange)
        }

        var accumulatedTopCompensation: CGFloat = 0
        var deferredAnyOverscanRow = false
        var didChangeDocumentHeights = false
        let overscanBudgetSeconds: CFTimeInterval = isFarJumpFlight ? 0.0018 : 0.0045

        for idx in orderedIndices {
            let desc = rows[idx]
            let key = desc.layoutInput.rowKey
            let existingCell = mountedCellsByRowKey[key]
            let isCoreVisible = coreVisibleRange.contains(idx)

            if !isCoreVisible && existingCell == nil && !forceReconfigure {
                if (useOverscanFrameBudget || isFarJumpFlight) && (CACurrentMediaTime() - syncStartTime >= overscanBudgetSeconds) {
                    deferredAnyOverscanRow = true
                    continue
                }
            }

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
                let measured: CGFloat
                if !forceReconfigure,
                   let pre = premeasuredHeightByRowKey[key],
                   pre.signature == desc.contentSignature {
                    measured = pre.height
                } else {
                    measured = cell.measureNaturalHeight(forWidth: activeMetrics.contentWidth)
                    premeasuredHeightByRowKey[key] = (desc.contentSignature, measured)
                }
                measuredSignaturesByRowKey[key] = desc.contentSignature
                let updateRes = layoutModel.commitMeasuredHeight(measured, at: idx)
                if updateRes.changed {
                    didChangeDocumentHeights = true
                    accumulatedTopCompensation += AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                        previousRowBottomY: updateRes.previousRowBottomY,
                        heightDelta: updateRes.heightDelta,
                        currentViewportTopY: visibleMinY,
                        isUserPinnedToBottom: false
                    )
                }
            }

            if let yRange = layoutModel.frameYRange(at: idx) {
                cell.applyFrame(
                    NSRect(
                        x: activeMetrics.columnOriginX,
                        y: yRange.minY,
                        width: activeMetrics.contentWidth,
                        height: yRange.height
                    ),
                    forceLayoutSubtree: isCoreVisible
                )
            }
            cell.isSuppressingHeightCallbacks = false
        }

        // Progressively pre-mount destination cells during animated keyboard jumps when frame budget permits.
        let flightProgress = keyboardJumpFlightProgress
        if keyboardScrollTimer != nil,
           !destinationRange.isEmpty,
           flightProgress >= 0.06,
           !isRestoringScroll,
           (CACurrentMediaTime() - syncStartTime) < 0.0065 {
            let destStartTime = CACurrentMediaTime()
            let destBudgetSeconds: CFTimeInterval = 0.0032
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
                if !prewarmedRowKeys.contains(key) {
                    if firstFallbackIndex == nil {
                        firstFallbackIndex = idx
                    }
                    continue
                }
                if premountWarmDestinationCell(at: idx, desc: desc, in: docView, visibleMinY: visibleMinY) {
                    didChangeDocumentHeights = true
                }
                mountedDestCount += 1
            }

            if mountedDestCount == 0,
               flightProgress >= 0.45,
               let fallbackIdx = firstFallbackIndex {
                if premountWarmDestinationCell(at: fallbackIdx, desc: rows[fallbackIdx], in: docView, visibleMinY: visibleMinY) {
                    didChangeDocumentHeights = true
                }
            }
        }

        // Re-align any already-mounted rows whose Y offsets shifted when an earlier row committed a new height.
        if didChangeDocumentHeights || abs(accumulatedTopCompensation) > 0.25 || useOverscanFrameBudget {
            for idx in desiredRange {
                let key = rows[idx].layoutInput.rowKey
                if let cell = mountedCellsByRowKey[key],
                   let yRange = layoutModel.frameYRange(at: idx),
                   abs(cell.frame.minY - yRange.minY) > 0.25 || abs(cell.frame.height - yRange.height) > 0.25 {
                    cell.isSuppressingHeightCallbacks = true
                    cell.applyFrame(
                        NSRect(
                            x: activeMetrics.columnOriginX,
                            y: yRange.minY,
                            width: activeMetrics.contentWidth,
                            height: yRange.height
                        ),
                        forceLayoutSubtree: coreVisibleRange.contains(idx)
                    )
                    cell.isSuppressingHeightCallbacks = false
                }
            }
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

        if didChangeDocumentHeights || forceReconfigure || abs(docView.bounds.height - layoutModel.totalDocumentHeight) > 0.5 {
            syncDocumentFrameSize()
        }

        // 4. Zero-jump scroll compensation when a newly measured row above the viewport shifts offsets.
        if abs(accumulatedTopCompensation) > 0.5, !isRestoringScroll {
            scrollClipToTopY(clipBounds.origin.y + accumulatedTopCompensation)
        }

        if deferredAnyOverscanRow {
            scheduleDeferredOverscanSync(delayMs: 8)
        } else {
            cancelDeferredOverscanSync()
        }
    }

    private func premountWarmDestinationCell(
        at idx: Int,
        desc: AlmaVirtualMarkdownRowDescriptor,
        in docView: NSView,
        visibleMinY: CGFloat
    ) -> Bool {
        let key = desc.layoutInput.rowKey
        let cell = acquireCell(for: desc.layoutInput.bucket)
        mountedCellsByRowKey[key] = cell
        cell.isSuppressingHeightCallbacks = true
        cell.configure(
            rowKey: key,
            segmentIndex: desc.segmentIndex,
            contentWidth: activeMetrics.contentWidth,
            env: activeEnv,
            onOpenURL: onOpenURL,
            viewBuilder: makeRowViewBuilder(for: desc)
        )
        mountedSignaturesByRowKey[key] = desc.contentSignature
        cell.onMeasuredHeightChanged = { [weak self] changedKey, newHeight in
            self?.handleDynamicCellHeightChange(rowKey: changedKey, newHeight: newHeight)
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
                measured = cell.measureNaturalHeight(forWidth: activeMetrics.contentWidth)
                premeasuredHeightByRowKey[key] = (desc.contentSignature, measured)
            }
            measuredSignaturesByRowKey[key] = desc.contentSignature
            let res = layoutModel.commitMeasuredHeight(measured, at: idx)
            heightChanged = res.changed
        }
        if let yRange = layoutModel.frameYRange(at: idx) {
            cell.applyFrame(
                NSRect(
                    x: activeMetrics.columnOriginX,
                    y: yRange.minY,
                    width: activeMetrics.contentWidth,
                    height: yRange.height
                ),
                forceLayoutSubtree: true
            )
            Self.prewarmTextKitGlyphsIfCompact(in: cell, maxCharacters: 12_000)
        }
        cell.isSuppressingHeightCallbacks = false
        _ = visibleMinY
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

    private func scheduleDeferredOverscanSync(delayMs: Int = 8) {
        guard deferredOverscanSyncWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.deferredOverscanSyncWork = nil
                guard !self.isSyncingCells, !self.isRestoringScroll, !self.rows.isEmpty else { return }
                self.syncVisibleCells(forceReconfigure: false)
            }
        }
        deferredOverscanSyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(1, delayMs)), execute: work)
    }

    private func cancelDeferredOverscanSync() {
        deferredOverscanSyncWork?.cancel()
        deferredOverscanSyncWork = nil
    }

    // MARK: - Idle Time-Sliced Tier-2 Prewarmer, Pool Warmup & Offscreen Height Commit

    private func cancelIdlePrewarm() {
        prewarmGeneration &+= 1
        idlePrewarmWork?.cancel()
        idlePrewarmWork = nil
    }

    private func scheduleIdlePrewarm(delayMs: Int) {
        cancelIdlePrewarm()
        guard !rows.isEmpty, !isRestoringScroll else { return }
        rebuildIdlePrewarmQueue()
        guard !didPrewarmPoolsForActiveDoc || idlePrewarmQueueCursor < idlePrewarmQueue.count else { return }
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
        idlePrewarmAnchorRange = lastSyncedVisibleRange
        guard !rows.isEmpty else { return }

        let lower = max(0, min(rows.count, lastSyncedVisibleRange.lowerBound))
        let upper = max(lower, min(rows.count, lastSyncedVisibleRange.upperBound))
        let prioritizeUpward = (scrollDirection < 0 && lower > 0)

        var downCursor = upper
        var upCursor = lower - 1
        while downCursor < rows.count || upCursor >= 0 {
            if prioritizeUpward {
                var burst = 0
                while burst < 3 && upCursor >= 0 {
                    if !prewarmedRowKeys.contains(rows[upCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(upCursor)
                    }
                    upCursor -= 1
                    burst += 1
                }
                if downCursor < rows.count {
                    if !prewarmedRowKeys.contains(rows[downCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(downCursor)
                    }
                    downCursor += 1
                }
            } else {
                var burst = 0
                while burst < 3 && downCursor < rows.count {
                    if !prewarmedRowKeys.contains(rows[downCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(downCursor)
                    }
                    downCursor += 1
                    burst += 1
                }
                if upCursor >= 0 {
                    if !prewarmedRowKeys.contains(rows[upCursor].layoutInput.rowKey) {
                        idlePrewarmQueue.append(upCursor)
                    }
                    upCursor -= 1
                }
            }
        }
    }

    private func runIdlePrewarmSlice(expectedGeneration: UInt64) {
        idlePrewarmWork = nil
        guard prewarmGeneration == expectedGeneration else { return }
        guard !scrollGate.isScrollActive,
              !isRestoringScroll,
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

        // Phase A: Pre-warm baseline AppKit text/table/mermaid & hidden cell pools (1 allocation at a time within budget).
        if !didPrewarmPoolsForActiveDoc {
            if AlmaSelectableMarkdownText.Pool.prewarmOneInlineIfNeeded(targetCount: 28) {
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }
            let hasCodeOrDiff = rows.contains { $0.layoutInput.bucket == .activity || $0.layoutInput.bucket == .error }
            if hasCodeOrDiff, AlmaSelectableMarkdownText.Pool.prewarmOnePrestyledIfNeeded(targetCount: 10) {
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }
            let hasTable = rows.contains { $0.layoutInput.bucket == .subagent }
            if hasTable, MarkdownNativeTableRepresentable.Pool.prewarmOneIfNeeded(targetCount: 4) {
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }
            let hasMermaid = rows.contains { $0.layoutInput.bucket == .mermaid }
            if hasMermaid, MermaidTextSelectionNSView.Pool.count < 2 {
                MermaidTextSelectionNSView.Pool.prewarm(count: 2)
                if CACurrentMediaTime() - sliceStart >= budgetSeconds { return true }
            }

            let poolTargets: [(AlmaVirtualTimelineReuseBucket, Int)] = [
                (.markdown, 18),
                (.activity, 8),
                (.subagent, 6),
                (.mermaid, 2),
                (.error, 4),
            ]
            var warmedAnyCell = false
            for (bucket, target) in poolTargets {
                guard rows.contains(where: { $0.layoutInput.bucket == bucket }) else { continue }
                let existingCount = reusePoolByBucket[bucket]?.count ?? 0
                if existingCount < target {
                    let cell = AlmaVirtualMarkdownCellHostView(
                        bucket: bucket,
                        env: activeEnv,
                        selectionCoordinator: selectionCoordinator,
                        externalAnchorBox: externalAnchorBox ?? AlmaMarkdownAnchorBox(),
                        scrollGate: scrollGate,
                        rowStateStore: rowStateStore,
                        onOpenURL: onOpenURL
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
                didPrewarmPoolsForActiveDoc = true
            } else {
                return true
            }
        }

        // Phase B: Outward-spiral Tier-2 prewarm + hidden ViewGraph warmup + exact height pre-measurement.
        let typography = activeEnv.typography
        let fontSize = typography.baseFontSize
        let contentWidth = activeMetrics.contentWidth
        let colorScheme = activeEnv.colorScheme
        let repoRoot = activeEnv.repoRootPath
        let canWarmHiddenCellViewGraph = !selectionCoordinator.hasActiveSelectionOrAnchor
        var didUpdateBelowViewportHeights = false
        var pendingAboveHeightsToCommit: [(index: Int, height: CGFloat)] = []

        func recordPremeasuredHeight(_ measuredHeight: CGFloat, for desc: AlmaVirtualMarkdownRowDescriptor, at rowIdx: Int) {
            let key = desc.layoutInput.rowKey
            premeasuredHeightByRowKey[key] = (desc.contentSignature, measuredHeight)
            if !layoutModel.isMeasured[rowIdx], mountedCellsByRowKey[key] == nil {
                if rowIdx >= lastSyncedVisibleRange.upperBound {
                    measuredSignaturesByRowKey[key] = desc.contentSignature
                    let res = layoutModel.commitMeasuredHeight(measuredHeight, at: rowIdx)
                    if res.changed {
                        didUpdateBelowViewportHeights = true
                    }
                } else if rowIdx < lastSyncedVisibleRange.lowerBound {
                    measuredSignaturesByRowKey[key] = desc.contentSignature
                    pendingAboveHeightsToCommit.append((index: rowIdx, height: measuredHeight))
                }
            }
        }

        func commitPendingAboveViewportHeights() {
            guard !pendingAboveHeightsToCommit.isEmpty,
                  !scrollGate.isScrollActive,
                  keyboardScrollTimer == nil,
                  !isRestoringScroll else {
                return
            }
            let sorted = pendingAboveHeightsToCommit.sorted { $0.index < $1.index }
            pendingAboveHeightsToCommit.removeAll(keepingCapacity: true)
            let visibleMinY = max(0, scrollView.contentView.bounds.origin.y)
            let batch = layoutModel.commitMeasuredHeightsBatch(
                sorted,
                viewportTopY: visibleMinY,
                isPinnedToBottom: false
            )
            if batch.changedCount > 0 || didUpdateBelowViewportHeights {
                syncDocumentFrameSize()
                if visibleMinY > 0.5 && abs(batch.aboveDelta) > 0.25 {
                    let targetY = visibleMinY + batch.aboveDelta
                    scrollClipToTopY(targetY)
                    lastSyncOriginY = max(0, scrollView.contentView.bounds.origin.y)
                }
                didUpdateBelowViewportHeights = false
            }
        }

        func warmHiddenCellViewGraph(
            for desc: AlmaVirtualMarkdownRowDescriptor,
            knownHeight: CGFloat?
        ) -> CGFloat {
            let key = desc.layoutInput.rowKey
            let cell = acquireCellForWarmup(for: desc.layoutInput.bucket)
            cell.isHidden = true
            cell.isSuppressingHeightCallbacks = true
            cell.onMeasuredHeightChanged = nil
            if cell.superview !== docView {
                docView.addSubview(cell)
            }
            cell.configure(
                rowKey: key,
                segmentIndex: desc.segmentIndex,
                contentWidth: contentWidth,
                env: activeEnv,
                onOpenURL: onOpenURL,
                viewBuilder: makeRowViewBuilder(for: desc)
            )
            let resolvedHeight: CGFloat
            if let knownHeight {
                resolvedHeight = knownHeight
            } else if let pre = premeasuredHeightByRowKey[key], pre.signature == desc.contentSignature {
                resolvedHeight = pre.height
            } else {
                resolvedHeight = cell.measureNaturalHeight(forWidth: contentWidth)
            }
            cell.applyFrame(
                NSRect(
                    x: activeMetrics.columnOriginX,
                    y: 0,
                    width: contentWidth,
                    height: resolvedHeight
                ),
                forceLayoutSubtree: true
            )
            Self.prewarmTextKitGlyphsIfCompact(in: cell, maxCharacters: 16_000)
            returnCellToPool(cell)
            return resolvedHeight
        }

        while idlePrewarmQueueCursor < idlePrewarmQueue.count {
            let rowIdx = idlePrewarmQueue[idlePrewarmQueueCursor]
            guard rows.indices.contains(rowIdx) else {
                idlePrewarmQueueCursor += 1
                continue
            }
            let desc = rows[rowIdx]
            let key = desc.layoutInput.rowKey
            let bucketNeedsMaterialization = reusePoolByBucket[desc.layoutInput.bucket]?
                .contains(where: { !$0.hasMaterializedContent }) ?? false
            if prewarmedRowKeys.contains(key) && !bucketNeedsMaterialization {
                idlePrewarmQueueCursor += 1
                continue
            }

            switch desc.kind {
            case .noteBanner:
                prewarmedRowKeys.insert(key)
            case let .prose(blocks, _):
                let measuredHeight = MarkdownCoalescedProseCache.shared.prewarmSegment(
                    blocks: blocks,
                    repoRootPath: repoRoot,
                    fontSize: fontSize,
                    typography: typography,
                    colorScheme: colorScheme,
                    maxWidth: contentWidth
                )
                if canWarmHiddenCellViewGraph && (!prewarmedRowKeys.contains(key) || bucketNeedsMaterialization) {
                    let warmHeight = warmHiddenCellViewGraph(for: desc, knownHeight: measuredHeight)
                    recordPremeasuredHeight(measuredHeight ?? warmHeight, for: desc, at: rowIdx)
                } else if let measuredHeight {
                    recordPremeasuredHeight(measuredHeight, for: desc, at: rowIdx)
                }
                prewarmedRowKeys.insert(key)
            case let .standalone(block, _):
                MarkdownCodeNSAttributedCache.prewarmStandaloneBlock(
                    block,
                    repoRootPath: repoRoot,
                    fontSize: fontSize,
                    typography: typography,
                    colorScheme: colorScheme,
                    availableWidth: contentWidth
                )
                let needsMeasure = !layoutModel.isMeasured[rowIdx]
                    && mountedCellsByRowKey[key] == nil
                    && premeasuredHeightByRowKey[key]?.signature != desc.contentSignature
                if canWarmHiddenCellViewGraph && (needsMeasure || bucketNeedsMaterialization) {
                    let measuredHeight = warmHiddenCellViewGraph(for: desc, knownHeight: nil)
                    recordPremeasuredHeight(measuredHeight, for: desc, at: rowIdx)
                }
                prewarmedRowKeys.insert(key)
            }

            idlePrewarmQueueCursor += 1
            if CACurrentMediaTime() - sliceStart >= budgetSeconds {
                commitPendingAboveViewportHeights()
                if didUpdateBelowViewportHeights {
                    syncDocumentFrameSize()
                }
                return idlePrewarmQueueCursor < idlePrewarmQueue.count
            }
        }

        commitPendingAboveViewportHeights()
        if didUpdateBelowViewportHeights {
            syncDocumentFrameSize()
        }
        return false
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

    private func acquireCellForWarmup(for bucket: AlmaVirtualTimelineReuseBucket) -> AlmaVirtualMarkdownCellHostView {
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
    var panelLiquidGlassEnabled: Bool = true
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
            panelLiquidGlassEnabled: panelLiquidGlassEnabled,
            viewportSize: viewportSize,
            onOpenURL: onOpenURL,
            onExternalSelectionChanged: onExternalSelectionChanged,
            onViewerAskSelection: onViewerAskSelection,
            onViewerQuoteSelection: onViewerQuoteSelection,
            makeDocumentContextMenuItems: makeDocumentContextMenuItems
        )
    }
}
