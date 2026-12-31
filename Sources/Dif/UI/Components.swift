import AppKit
import CoreImage
import SwiftUI

// MARK: - AppKit bridges

struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .followsWindowActiveState

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = state
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
        view.state = state
    }
}

/// Main window subclass that prevents rapid clicks on interactive title-bar controls
/// (including gaps between buttons and buttons that just became disabled) from triggering
/// AppKit's title-bar drag or double-click zoom/fill/minimize gestures, while keeping
/// blank title-bar regions fully draggable and double-click zoomable.
final class TitlebarWindow: NSWindow {
    /// When true, keeps macOS 26 Liquid Glass materials and specular bevels in their active state even while unfocused.
    var keepActiveGlassAppearance = false {
        didSet { updateTrafficLightAppearance() }
    }
    private var trafficLightsHovered = false
    private weak var trafficLightTrackingHost: NSView?
    private var trafficLightTrackingArea: NSTrackingArea?
    private let interactionGuards = NSHashTable<NSView>.weakObjects()
    /// Whether the current press (`leftMouseDown` .. `leftMouseUp`) started inside a guard.
    private var mouseDownInGuard = false
    /// Whether the active multi-click sequence (`clickCount == 1, 2, ...`) started inside a guard,
    /// so slight cursor drift on click 2 cannot turn rapid button tapping into a title-bar zoom.
    private var clickSequenceStartedInGuard = false
    /// True while `super.sendEvent` is dispatching an event guarded against title-bar actions.
    private var isDispatchingGuardedEvent = false

    func registerInteractionGuard(_ view: NSView) {
        interactionGuards.add(view)
    }

    func unregisterInteractionGuard(_ view: NSView) {
        interactionGuards.remove(view)
    }

    func isPointInInteractionGuard(_ windowPoint: NSPoint) -> Bool {
        for view in interactionGuards.allObjects {
            guard view.window === self,
                  !view.isHiddenOrHasHiddenAncestor,
                  !view.bounds.isEmpty else { continue }
            let local = view.convert(windowPoint, from: nil)
            // On macOS 14+, `clipsToBounds` defaults to `false`, so `visibleRect` can exceed `bounds`;
            // require containment in both to match the view's actual visible footprint.
            if view.bounds.contains(local) && view.visibleRect.contains(local) {
                return true
            }
        }
        return false
    }

    func shouldBlockTitlebarAction(at windowPoint: NSPoint, clickCount: Int) -> Bool {
        if isDispatchingGuardedEvent || isPointInInteractionGuard(windowPoint) { return true }
        return clickCount >= 2 && clickSequenceStartedInGuard
    }

    override func performDrag(with event: NSEvent) {
        if shouldBlockTitlebarAction(at: event.locationInWindow, clickCount: event.clickCount) { return }
        super.performDrag(with: event)
    }

    override func performZoom(_ sender: Any?) {
        if isDispatchingGuardedEvent { return }
        super.performZoom(sender)
    }

    override func zoom(_ sender: Any?) {
        if isDispatchingGuardedEvent { return }
        super.zoom(sender)
    }

    override func performMiniaturize(_ sender: Any?) {
        if isDispatchingGuardedEvent { return }
        super.performMiniaturize(sender)
    }

    @objc func hasKeyAppearance() -> Bool {
        keepActiveGlassAppearance ? true : isKeyWindow
    }

    @objc func _hasActiveAppearance() -> Bool {
        keepActiveGlassAppearance ? true : (isKeyWindow || isMainWindow)
    }

    override func becomeKey() {
        super.becomeKey()
        updateTrafficLightAppearance()
    }

    override func resignKey() {
        super.resignKey()
        updateTrafficLightAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === trafficLightTrackingArea {
            trafficLightsHovered = true
            updateTrafficLightAppearance()
            return
        }
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === trafficLightTrackingArea {
            trafficLightsHovered = false
            updateTrafficLightAppearance()
            return
        }
        super.mouseExited(with: event)
    }

    /// Keeps the three traffic-light buttons dimmed to standard macOS inactive gray while unfocused
    /// (and colored on hover or when focused), even when `keepActiveGlassAppearance` keeps Liquid Glass active.
    func updateTrafficLightAppearance() {
        if keepActiveGlassAppearance {
            installTrafficLightHoverTrackingIfNeeded()
        } else {
            removeTrafficLightHoverTrackingIfNeeded()
            trafficLightsHovered = false
        }
        let shouldDim = keepActiveGlassAppearance && !isKeyWindow && !trafficLightsHovered
        let filter: CIFilter?
        if shouldDim {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let f = CIFilter(name: "CIColorMatrix")
            let w: CGFloat = isDark ? 0.04 : 0.05
            let bias: CGFloat = isDark ? 0.25 : 0.74
            f?.setValue(CIVector(x: w, y: w, z: w, w: 0), forKey: "inputRVector")
            f?.setValue(CIVector(x: w, y: w, z: w, w: 0), forKey: "inputGVector")
            f?.setValue(CIVector(x: w, y: w, z: w, w: 0), forKey: "inputBVector")
            f?.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            f?.setValue(CIVector(x: bias, y: bias + 0.005, z: bias + 0.015, w: 0), forKey: "inputBiasVector")
            filter = f
        } else {
            filter = nil
        }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = standardWindowButton(type) else { continue }
            if let filter {
                button.wantsLayer = true
                button.contentFilters = [filter]
            } else if !button.contentFilters.isEmpty {
                button.contentFilters = []
            }
        }
    }

    private func removeTrafficLightHoverTrackingIfNeeded() {
        if let oldHost = trafficLightTrackingHost, let oldArea = trafficLightTrackingArea {
            oldHost.removeTrackingArea(oldArea)
        }
        trafficLightTrackingHost = nil
        trafficLightTrackingArea = nil
    }

    private func installTrafficLightHoverTrackingIfNeeded() {
        guard let close = standardWindowButton(.closeButton),
              let host = close.superview else { return }
        let buttons = [close, standardWindowButton(.miniaturizeButton), standardWindowButton(.zoomButton)].compactMap { $0 }
        let unionRect = buttons.reduce(close.frame) { $0.union($1.frame) }.insetBy(dx: -4, dy: -4)
        if trafficLightTrackingHost === host,
           let existing = trafficLightTrackingArea,
           existing.rect == unionRect {
            return
        }
        if let oldHost = trafficLightTrackingHost, let oldArea = trafficLightTrackingArea {
            oldHost.removeTrackingArea(oldArea)
        }
        let area = NSTrackingArea(rect: unionRect, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        host.addTrackingArea(area)
        trafficLightTrackingHost = host
        trafficLightTrackingArea = area
    }

    override func sendEvent(_ event: NSEvent) {
        let isLeftMouse = event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .leftMouseDragged
        guard isLeftMouse else {
            super.sendEvent(event)
            return
        }

        let inGuard = isPointInInteractionGuard(event.locationInWindow)
        if event.type == .leftMouseDown {
            if event.clickCount <= 1 {
                clickSequenceStartedInGuard = inGuard
            } else if inGuard {
                clickSequenceStartedInGuard = true
            }
            mouseDownInGuard = inGuard || (event.clickCount >= 2 && clickSequenceStartedInGuard)
        }

        let guarded = mouseDownInGuard || inGuard || (event.clickCount >= 2 && clickSequenceStartedInGuard)
        defer {
            if event.type == .leftMouseUp {
                mouseDownInGuard = false
            }
        }

        guard guarded else {
            super.sendEvent(event)
            return
        }

        let wasDispatching = isDispatchingGuardedEvent
        isDispatchingGuardedEvent = true
        var disabledRecognizers: [NSGestureRecognizer] = []
        if let frameView = contentView?.superview {
            disableTitlebarRecognizers(in: frameView, collecting: &disabledRecognizers)
        }
        defer {
            for recognizer in disabledRecognizers {
                recognizer.isEnabled = true
            }
            isDispatchingGuardedEvent = wasDispatching
        }
        super.sendEvent(event)
    }

    /// Temporarily disables enabled gesture recognizers on the window frame and titlebar chrome
    /// (excluding `contentView` and its descendants) so AppKit's titlebar double-click and drag
    /// recognizers never fire for events targeting guarded toolbar controls.
    private func disableTitlebarRecognizers(in view: NSView, collecting disabled: inout [NSGestureRecognizer]) {
        for recognizer in view.gestureRecognizers where recognizer.isEnabled {
            recognizer.isEnabled = false
            disabled.append(recognizer)
        }
        for subview in view.subviews where subview !== contentView {
            disableTitlebarRecognizers(in: subview, collecting: &disabled)
        }
    }
}

/// Marks a region inside a custom title bar (such as a toolbar button group) as interactive so rapid
/// clicks, clicks on gaps between buttons, or clicks on freshly disabled buttons never bubble up to
/// AppKit's title-bar drag or double-click-to-zoom gestures.
struct TitlebarClickGuard: NSViewRepresentable {
    final class GuardView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            (window as? TitlebarWindow)?.unregisterInteractionGuard(self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? TitlebarWindow)?.registerInteractionGuard(self)
        }

        override func mouseDown(with event: NSEvent) {
            // Absorb stray clicks inside the guarded toolbar strip instead of bubbling up to
            // NSThemeFrame or an underlying WindowDragArea.
        }
    }

    func makeNSView(context: Context) -> GuardView { GuardView() }
    func updateNSView(_ view: GuardView, context: Context) {}
}

extension View {
    /// Protects interactive controls inside a title-bar / `WindowDragArea` from accidental
    /// window drags or double-click zoom.
    func titlebarClickGuard(horizontalOutset: CGFloat = 0) -> some View {
        background {
            TitlebarClickGuard()
                .padding(.horizontal, -horizontalOutset)
        }
    }
}

/// Lets a custom header act like a title bar: drag to move, double-click to zoom.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if let window = window as? TitlebarWindow,
               window.shouldBlockTitlebarAction(at: event.locationInWindow, clickCount: event.clickCount) {
                return
            }
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

/// `NSTextView` base class with a private `UndoManager` so text undo history never leaks into
/// `NSWindow.undoManager` (where deallocated text storages leave dangling `_undoRedoTextOperation:` targets).
class UndoIsolatedTextView: NSTextView {
    private let privateUndoManager = UndoManager()

    override var undoManager: UndoManager? {
        allowsUndo ? privateUndoManager : nil
    }

    func clearUndoHistory() {
        privateUndoManager.removeAllActions()
    }

    /// Replaces `string` programmatically and clears stale character-range undo entries.
    func setProgrammaticString(_ newValue: String) {
        guard string != newValue else { return }
        privateUndoManager.removeAllActions()
        string = newValue
    }
}

private struct ScopedWindowUndoCleaner: NSViewRepresentable {
    final class Coordinator {
        weak var hostWindow: NSWindow?
    }

    final class ProbeView: NSView {
        weak var coordinator: Coordinator?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                coordinator?.hostWindow = window
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.coordinator = context.coordinator
        if let window = nsView.window {
            context.coordinator.hostWindow = window
        }
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        let targetWindow = nsView.window ?? coordinator.hostWindow
        targetWindow?.undoManager?.removeAllActions()
        coordinator.hostWindow = nil
        nsView.coordinator = nil
    }
}

extension View {
    /// Clears only the owning window's shared AppKit `UndoManager` when SwiftUI tears down a `TextEditor`,
    /// preventing deallocated `NSTextStorage` instances from leaving dangling undo targets without wiping unrelated windows.
    func clearSharedWindowUndoOnDisappear() -> some View {
        background(ScopedWindowUndoCleaner())
    }
}

/// Leak-free local key-down monitor controller scoped to a single hosting `NSWindow`.
/// Holds only a `weak` window reference, captures `[weak self]` inside the AppKit event monitor,
/// and guarantees monitor removal in `dismantleNSView`, `viewDidMoveToWindow(nil)`, and `deinit`.
@MainActor
final class ModalOverlayKeyController {
    weak var hostWindow: NSWindow?
    var onKeyDown: ((NSEvent) -> Bool)?
    private nonisolated(unsafe) var monitor: Any?

    var isMonitorInstalled: Bool { monitor != nil }

    init() {}

    deinit {
        if let token = monitor {
            monitor = nil
            if Thread.isMainThread {
                NSEvent.removeMonitor(token)
            } else {
                nonisolated(unsafe) let detachedToken = token
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(detachedToken)
                }
            }
        }
    }

    func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated {
                self.handle(event)
            }
            return consumed ? nil : event
        }
    }

    func removeMonitor() {
        if let token = monitor {
            NSEvent.removeMonitor(token)
            monitor = nil
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        let expectedWindow = hostWindow ?? NSApp?.keyWindow
        guard let expectedWindow, event.window === expectedWindow else {
            return false
        }
        return onKeyDown?(event) ?? false
    }
}

/// Passive bridge attaching a `ModalOverlayKeyController` to its hosting `NSWindow` without mutating SwiftUI `@State` during `updateNSView`.
struct ModalOverlayKeyBridge: NSViewRepresentable {
    let controller: ModalOverlayKeyController
    var resignTextViewFirstResponderOnAttach: Bool = false
    var onKeyDown: @MainActor (NSEvent) -> Bool

    final class ProbeView: NSView {
        weak var controller: ModalOverlayKeyController?
        var resignTextViewFirstResponderOnAttach: Bool = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let controller else { return }
            controller.hostWindow = window
            if let window {
                if resignTextViewFirstResponderOnAttach, window.firstResponder is NSTextView {
                    window.makeFirstResponder(nil)
                }
                controller.installMonitorIfNeeded()
            } else {
                controller.removeMonitor()
            }
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.controller = controller
        view.resignTextViewFirstResponderOnAttach = resignTextViewFirstResponderOnAttach
        controller.onKeyDown = onKeyDown
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.controller = controller
        nsView.resignTextViewFirstResponderOnAttach = resignTextViewFirstResponderOnAttach
        controller.onKeyDown = onKeyDown
        controller.hostWindow = nsView.window
        if nsView.window != nil {
            controller.installMonitorIfNeeded()
        }
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: ()) {
        nsView.controller?.removeMonitor()
        nsView.controller?.onKeyDown = nil
        nsView.controller?.hostWindow = nil
        nsView.controller = nil
    }
}

/// Unified AppKit measurement and drawing helper for inline composer pill `NSTextAttachmentCell`s
/// (citations, side-chat context links, session references, and image references).
enum InlineComposerPillRenderer {
    struct Style {
        let text: String
        let suffix: String
        let maxTextWidth: CGFloat?
        let font: NSFont
        let symbolName: String
        let symbolPointSize: CGFloat
        let iconSize: CGFloat
        let horizontalPadding: CGFloat
        let gap: CGFloat
        let cornerRadius: CGFloat
        let fillColor: NSColor
        let strokeColor: NSColor
        let foregroundColor: NSColor
    }

    nonisolated static func isDarkAppearance(in controlView: NSView?) -> Bool {
        guard let controlView else { return false }
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                controlView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
        }
        return false
    }

    nonisolated static func truncatedTextAndWidth(
        text: String,
        suffix: String = "",
        maxTextWidth: CGFloat?,
        font: NSFont
    ) -> (title: String, textWidth: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let full = text + suffix
        let fullWidth = (full as NSString).size(withAttributes: attrs).width
        guard let maxTextWidth, fullWidth > maxTextWidth else {
            return (full, ceil(fullWidth))
        }
        var end = max(1, text.count)
        while end > 1 {
            let candidate = String(text.prefix(end)) + "…" + suffix
            let w = (candidate as NSString).size(withAttributes: attrs).width
            if w <= maxTextWidth {
                return (candidate, ceil(w))
            }
            end -= 1
        }
        let fallback = "…" + suffix
        return (fallback, ceil((fallback as NSString).size(withAttributes: attrs).width))
    }

    nonisolated static func size(
        text: String,
        suffix: String = "",
        maxTextWidth: CGFloat?,
        font: NSFont,
        iconSize: CGFloat,
        horizontalPadding: CGFloat,
        gap: CGFloat
    ) -> NSSize {
        let (_, textWidth) = truncatedTextAndWidth(
            text: text,
            suffix: suffix,
            maxTextWidth: maxTextWidth,
            font: font
        )
        let width = horizontalPadding * 2 + iconSize + gap + textWidth
        let height = ceil(font.ascender - font.descender) + 4
        return NSSize(width: width, height: height)
    }

    nonisolated static func baselineOffset(font: NSFont) -> CGFloat {
        font.descender - 1.5
    }

    nonisolated static func draw(in rect: NSRect, style: Style) {
        let pillRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: style.cornerRadius, yRadius: style.cornerRadius)
        style.fillColor.setFill()
        path.fill()
        style.strokeColor.setStroke()
        path.lineWidth = 0.75
        path.stroke()

        if let symbol = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: style.symbolPointSize, weight: .semibold)
            let configured = symbol.withSymbolConfiguration(config) ?? symbol
            configured.isTemplate = true
            let iconRect = NSRect(
                x: pillRect.minX + style.horizontalPadding,
                y: pillRect.midY - style.iconSize * 0.5,
                width: style.iconSize,
                height: style.iconSize
            )
            style.foregroundColor.set()
            configured.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        let (title, _) = truncatedTextAndWidth(
            text: style.text,
            suffix: style.suffix,
            maxTextWidth: style.maxTextWidth,
            font: style.font
        )
        let attrs: [NSAttributedString.Key: Any] = [
            .font: style.font,
            .foregroundColor: style.foregroundColor,
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let textRect = NSRect(
            x: pillRect.minX + style.horizontalPadding + style.iconSize + style.gap,
            y: pillRect.midY - textSize.height * 0.5,
            width: textSize.width,
            height: textSize.height
        )
        (title as NSString).draw(in: textRect, withAttributes: attrs)
    }
}

/// Field editor for `SearchField` that notifies immediately when IME composition
/// marks, unmarks, or inserts text — including `unmarkText()` commits that do not
/// trigger `controlTextDidChange`.
final class SearchFieldEditor: UndoIsolatedTextView {
    var onMarkedTextChanged: (() -> Void)?

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChanged?()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onMarkedTextChanged?()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChanged?()
    }
}

/// `NSTextField` subclass that owns the dedicated `SearchFieldEditor` so `SearchFieldCell`
/// holds zero stored properties (protecting against `NSCell.copy(with:)` / `NSCopyObject` ARC corruption).
private final class SearchTextField: NSTextField {
    let customEditor: SearchFieldEditor = {
        let view = SearchFieldEditor()
        view.isFieldEditor = true
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        return view
    }()
}

/// Custom cell supplying the owning `SearchTextField`'s dedicated `SearchFieldEditor`.
/// IMPORTANT: Keep ZERO stored properties on `NSCell` subclasses — AppKit's `NSCopyObject`
/// bitwise-copies ivars without retaining Swift references.
private final class SearchFieldCell: NSTextFieldCell {
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        (controlView as? SearchTextField)?.customEditor
    }
}

/// A single-line text field that reports arrow keys, Return and Escape, so a result list
/// can be driven from the keyboard while the field keeps focus.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var font: NSFont = .systemFont(ofSize: 15)
    var focusToken: Int
    var onMove: (Int) -> Void = { _ in }
    var onSubmit: () -> Void = {}
    var onCancel: () -> Void = {}
    var onTab: ((Bool) -> Void)?

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField
        var lastToken = Int.min
        /// Last text value synced between the AppKit field and the SwiftUI binding.
        /// Used to distinguish genuine programmatic changes from stale SwiftUI re-renders.
        var lastSyncedText: String?
        private weak var observedField: NSTextField?
        private weak var observedEditor: NSTextView?

        init(_ parent: SearchField) { self.parent = parent }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        private func observeEditor(_ editor: NSTextView?, for field: NSTextField) {
            observedField = field
            guard editor !== observedEditor else { return }
            if let previous = observedEditor {
                NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: previous)
            }
            observedEditor = editor
            if let editor {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(editorSelectionDidChange(_:)),
                    name: NSTextView.didChangeSelectionNotification,
                    object: editor
                )
            }
        }

        private func stopObservingEditor() {
            if let previous = observedEditor {
                NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: previous)
            }
            observedEditor = nil
            observedField = nil
        }

        /// Pushes the field's live text into `parent.text` when no IME composition is active.
        @discardableResult
        func syncFromField(_ field: NSTextField) -> Bool {
            // Letters an input method is still composing (pinyin before a candidate is picked) are not the text yet.
            if SearchField.isComposing(field) { return false }
            let value = SearchField.liveText(field)
            lastSyncedText = value
            if parent.text != value {
                parent.text = value
                return true
            }
            return false
        }

        @objc private func editorSelectionDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView,
                  editor === observedEditor,
                  let field = observedField,
                  field.currentEditor() === editor else { return }
            syncFromField(field)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let editor = (notification.userInfo?["NSFieldEditor"] as? NSTextView) ?? (field.currentEditor() as? NSTextView)
            observeEditor(editor, for: field)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView {
                observeEditor(editor, for: field)
            }
            syncFromField(field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                syncFromField(field)
            }
            stopObservingEditor()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let syncBeforeAction = {
                if let field = control as? NSTextField { self.syncFromField(field) }
            }
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                syncBeforeAction()
                parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)):
                syncBeforeAction()
                parent.onMove(1)
            case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
                syncBeforeAction()
                parent.onMove(-10)
            case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
                syncBeforeAction()
                parent.onMove(10)
            case #selector(NSResponder.insertNewline(_:)):
                syncBeforeAction()
                parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
            case #selector(NSResponder.insertTab(_:)):
                guard let onTab = parent.onTab else { return false }
                syncBeforeAction()
                onTab(false)
            case #selector(NSResponder.insertBacktab(_:)):
                guard let onTab = parent.onTab else { return false }
                syncBeforeAction()
                onTab(true)
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func makeConfiguredTextField(placeholder: String, font: NSFont, coordinator: Coordinator) -> NSTextField {
        let field = SearchTextField()
        let defaultTextColor = field.textColor
        let cell = SearchFieldCell()
        cell.usesSingleLineMode = true
        cell.wraps = false
        cell.isScrollable = true
        cell.lineBreakMode = .byTruncatingTail
        field.customEditor.onMarkedTextChanged = { [weak coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.syncFromField(field)
        }
        field.cell = cell
        field.textColor = defaultTextColor
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.placeholderString = placeholder
        field.delegate = coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func makeNSView(context: Context) -> NSTextField {
        Self.makeConfiguredTextField(placeholder: placeholder, font: font, coordinator: context.coordinator)
    }

    /// Whether an input method is composing in the field: its value then holds letters that are not the text yet.
    static func isComposing(_ field: NSTextField) -> Bool {
        (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
    }

    /// The live text shown in the field, reading directly from the active field editor when focused.
    static func liveText(_ field: NSTextField) -> String {
        (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
    }

    /// Applies `text` from SwiftUI into `field` without clobbering active IME composition or
    /// in-flight user edits, while still honoring genuine programmatic resets.
    static func applyBindingText(_ text: String, to field: NSTextField, coordinator: Coordinator) {
        // Never while composing: setting the value then ended the composition and left its letters in the field
        // (typing 你 started a search, and its results redrew the field halfway through the next word's pinyin).
        guard !isComposing(field) else { return }
        let isEditing = field.currentEditor() != nil
        let programmaticChange = coordinator.lastSyncedText != text
        if (!isEditing || programmaticChange) && liveText(field) != text {
            (field as? SearchTextField)?.customEditor.clearUndoHistory()
            field.stringValue = text
            coordinator.lastSyncedText = text
        } else if coordinator.lastSyncedText == nil {
            coordinator.lastSyncedText = text
        }
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if let searchField = field as? SearchTextField {
            searchField.customEditor.onMarkedTextChanged = { [weak coordinator = context.coordinator, weak field] in
                guard let coordinator, let field else { return }
                coordinator.syncFromField(field)
            }
        }
        Self.applyBindingText(text, to: field, coordinator: context.coordinator)
        if !Self.isComposing(field) {
            if field.placeholderString != placeholder { field.placeholderString = placeholder }
            if field.font != font { field.font = font }
        }
        if context.coordinator.lastToken != focusToken {
            context.coordinator.lastToken = focusToken
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }
}

/// Field editor for `VimCommandField`: supports IME composition, sanitized paste, and `<C-[>`/`<C-c>`/`<C-u>`.
final class VimCommandFieldEditor: UndoIsolatedTextView {
    var pasteboard: NSPasteboard = .general
    var onMarkedTextChanged: (() -> Void)?
    var onVimCancel: (() -> Void)?

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChanged?()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onMarkedTextChanged?()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChanged?()
    }

    override func paste(_ sender: Any?) {
        pasteSanitizedText()
    }

    override func pasteAsPlainText(_ sender: Any?) {
        pasteSanitizedText()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(paste(_:)) || menuItem.action == #selector(pasteAsPlainText(_:)) {
            return isEditable && pasteboard.availableType(from: [.string]) != nil
        }
        return super.validateMenuItem(menuItem)
    }

    private func pasteSanitizedText() {
        guard isEditable, let raw = pasteboard.string(forType: .string) else { return }
        let sanitized = VimEngine.sanitizeCommandLinePaste(raw)
        guard !sanitized.isEmpty else { return }
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        insertText(sanitized, replacementRange: selectedRange())
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if !hasMarkedText(), flags == .control,
           let raw = event.charactersIgnoringModifiers?.lowercased(), !raw.isEmpty {
            if raw == "[" || raw == "c" {
                onVimCancel?()
                return
            }
            if raw == "u" {
                let caret = min(selectedRange().location, (string as NSString).length)
                let replaceRange = NSRange(location: 0, length: caret)
                if shouldChangeText(in: replaceRange, replacementString: "") {
                    replaceCharacters(in: replaceRange, with: "")
                    didChangeText()
                    onMarkedTextChanged?()
                }
                return
            }
        }
        super.keyDown(with: event)
    }
}

/// `NSTextField` subclass that owns the dedicated `VimCommandFieldEditor` so `VimCommandFieldCell`
/// holds zero stored properties (protecting against `NSCell.copy(with:)` / `NSCopyObject` ARC corruption).
final class VimCommandTextField: NSTextField {
    let customEditor: VimCommandFieldEditor = {
        let view = VimCommandFieldEditor()
        view.isFieldEditor = true
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        return view
    }()
}

/// Custom cell supplying `VimCommandTextField`'s dedicated `VimCommandFieldEditor`.
/// IMPORTANT: Keep ZERO stored properties on `NSCell` subclasses.
private final class VimCommandFieldCell: NSTextFieldCell {
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        (controlView as? VimCommandTextField)?.customEditor
    }
}

/// Single-line AppKit command-line input for Vim `:` mode with full IME composition and paste support.
struct VimCommandField: NSViewRepresentable {
    @Binding var text: String
    var font: NSFont
    var focusToken: Int
    var onSubmit: (String) -> Void
    var onCancel: () -> Void
    var onEndEditingExternally: () -> Void

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: VimCommandField
        var lastToken = Int.min
        var lastSyncedText: String?
        var didFinish = false
        private weak var observedField: NSTextField?
        private weak var observedEditor: NSTextView?

        init(_ parent: VimCommandField) { self.parent = parent }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        private func observeEditor(_ editor: NSTextView?, for field: NSTextField) {
            observedField = field
            guard editor !== observedEditor else { return }
            if let previous = observedEditor {
                NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: previous)
            }
            observedEditor = editor
            if let editor {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(editorSelectionDidChange(_:)),
                    name: NSTextView.didChangeSelectionNotification,
                    object: editor
                )
            }
        }

        private func stopObservingEditor() {
            if let previous = observedEditor {
                NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: previous)
            }
            observedEditor = nil
            observedField = nil
        }

        @discardableResult
        func syncFromField(_ field: NSTextField) -> Bool {
            if VimCommandField.isComposing(field) { return false }
            let value = VimCommandField.liveText(field)
            lastSyncedText = value
            if parent.text != value {
                parent.text = value
                return true
            }
            return false
        }

        @objc private func editorSelectionDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView,
                  editor === observedEditor,
                  let field = observedField,
                  field.currentEditor() === editor else { return }
            syncFromField(field)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let editor = (notification.userInfo?["NSFieldEditor"] as? NSTextView) ?? (field.currentEditor() as? NSTextView)
            observeEditor(editor, for: field)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView {
                observeEditor(editor, for: field)
            }
            syncFromField(field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                syncFromField(field)
            }
            stopObservingEditor()
            if !didFinish {
                parent.onEndEditingExternally()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                guard !textView.hasMarkedText() else { return false }
                let submitted = textView.string
                didFinish = true
                parent.onSubmit(submitted)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                guard !textView.hasMarkedText() else { return false }
                didFinish = true
                parent.onCancel()
                return true
            case #selector(NSResponder.deleteBackward(_:)),
                 #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)):
                guard !textView.hasMarkedText(), textView.string.isEmpty else { return false }
                didFinish = true
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func makeConfiguredTextField(font: NSFont, coordinator: Coordinator) -> VimCommandTextField {
        let field = VimCommandTextField()
        let defaultTextColor = field.textColor
        let cell = VimCommandFieldCell()
        cell.usesSingleLineMode = true
        cell.wraps = false
        cell.isScrollable = true
        cell.lineBreakMode = .byTruncatingHead
        field.customEditor.onMarkedTextChanged = { [weak coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.syncFromField(field)
        }
        field.customEditor.onVimCancel = { [weak coordinator] in
            guard let coordinator else { return }
            coordinator.didFinish = true
            coordinator.parent.onCancel()
        }
        field.cell = cell
        field.textColor = defaultTextColor
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.delegate = coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func makeNSView(context: Context) -> VimCommandTextField {
        Self.makeConfiguredTextField(font: font, coordinator: context.coordinator)
    }

    static func isComposing(_ field: NSTextField) -> Bool {
        (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
    }

    static func liveText(_ field: NSTextField) -> String {
        (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
    }

    static func applyBindingText(_ text: String, to field: NSTextField, coordinator: Coordinator) {
        guard !isComposing(field) else { return }
        let isEditing = field.currentEditor() != nil
        let programmaticChange = coordinator.lastSyncedText != text
        if (!isEditing || programmaticChange) && liveText(field) != text {
            if let editor = field.currentEditor() as? UndoIsolatedTextView {
                editor.setProgrammaticString(text)
                let end = (text as NSString).length
                editor.setSelectedRange(NSRange(location: end, length: 0))
            } else {
                (field as? VimCommandTextField)?.customEditor.clearUndoHistory()
                if let editor = field.currentEditor() as? NSTextView {
                    editor.string = text
                    let end = (text as NSString).length
                    editor.setSelectedRange(NSRange(location: end, length: 0))
                } else {
                    field.stringValue = text
                }
            }
            coordinator.lastSyncedText = text
        } else if coordinator.lastSyncedText == nil {
            coordinator.lastSyncedText = text
        }
    }

    func updateNSView(_ field: VimCommandTextField, context: Context) {
        context.coordinator.parent = self
        field.customEditor.onMarkedTextChanged = { [weak coordinator = context.coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.syncFromField(field)
        }
        field.customEditor.onVimCancel = { [weak coordinator = context.coordinator] in
            guard let coordinator else { return }
            coordinator.didFinish = true
            coordinator.parent.onCancel()
        }
        Self.applyBindingText(text, to: field, coordinator: context.coordinator)
        if !Self.isComposing(field) && field.font != font {
            field.font = font
        }
        if context.coordinator.lastToken != focusToken {
            context.coordinator.lastToken = focusToken
            context.coordinator.didFinish = false
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                if let editor = field.currentEditor() {
                    let end = (editor.string as NSString).length
                    editor.selectedRange = NSRange(location: end, length: 0)
                }
            }
        }
    }
}

/// Holds the AppKit view that owns keyboard focus for a custom list.
@MainActor
final class ListFocus {
    weak var view: NSView?
    func take() {
        guard let view, let window = view.window else { return }
        if window.firstResponder !== view { window.makeFirstResponder(view) }
    }
}

/// An invisible first responder that turns key presses into a closure call.
/// AppKit focus is used instead of SwiftUI's so the lists and the canvas share one focus model.
struct KeyCatcher: NSViewRepresentable {
    var focus: ListFocus
    var focusToken: Int
    /// Tells the lists apart when asking which of them has the keyboard.
    var name = KeyboardListName.list
    var onKey: (NSEvent) -> Bool
    var onFocusChange: (Bool) -> Void
    /// ⌘A, for lists that can select several rows. Nil leaves Select All disabled.
    var onSelectAll: (() -> Void)?

    /// The newest focus request. A list that is only now being created (its tab was just shown)
    /// has no earlier token to compare with, so it checks here whether the request was meant for it.
    static var pending: (token: Int, time: CFTimeInterval) = (Int.min, 0)

    final class CatcherView: NSView {
        var onKey: ((NSEvent) -> Bool)?
        var onFocusChange: ((Bool) -> Void)?
        var onSelectAll: (() -> Void)? { didSet { handlesSelectAll = onSelectAll != nil } }
        /// For `responds(to:)`, which is not tied to the main thread.
        nonisolated(unsafe) private var handlesSelectAll = false
        var lastToken = Int.min

        override var acceptsFirstResponder: Bool { true }
        override func selectAll(_ sender: Any?) { onSelectAll?() }
        override func responds(to selector: Selector!) -> Bool {
            if selector == #selector(selectAll(_:)) { return handlesSelectAll }
            return super.responds(to: selector)
        }
        override func keyDown(with event: NSEvent) {
            if onKey?(event) != true { super.keyDown(with: event) }
        }
        override func becomeFirstResponder() -> Bool { onFocusChange?(true); return true }
        override func resignFirstResponder() -> Bool { onFocusChange?(false); return true }
    }

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.identifier = NSUserInterfaceItemIdentifier(name)
        focus.view = view
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        focus.view = view
        view.onKey = onKey
        view.onFocusChange = onFocusChange
        view.onSelectAll = onSelectAll
        if view.lastToken != focusToken {
            let first = view.lastToken == Int.min
            view.lastToken = focusToken
            let requested = Self.pending.token == focusToken && CACurrentMediaTime() - Self.pending.time < 1
            if !first || requested {
                DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
            }
        }
    }
}

// MARK: - Keyboard-driven list

enum KeyboardListName {
    static let list = "list"
    static let tree = "tree"
}

/// Which rows a click or an arrow key leaves selected in a list that allows several.
enum ListSelection {
    /// The rows from `anchor` to `target`, whichever comes first. Just `target` when the anchor is gone.
    static func range(in ids: [String], from anchor: String?, to target: String) -> Set<String> {
        guard let end = ids.firstIndex(of: target) else { return [] }
        guard let anchor, let start = ids.firstIndex(of: anchor) else { return [target] }
        return Set(ids[min(start, end)...max(start, end)])
    }

    /// ⌘-click: adds the row, or takes it out again. Returns the selection and the row that becomes the main one.
    static func toggle(_ id: String, in selected: Set<String>, ids: [String]) -> (selected: Set<String>, primary: String?) {
        var selected = selected
        if selected.contains(id) {
            selected.remove(id)
            return (selected, ids.last { selected.contains($0) })
        }
        selected.insert(id)
        return (selected, id)
    }
}

/// A lazily rendered, selectable list with arrow-key navigation.
struct KeyboardList<Row: Identifiable, Content: View>: View where Row.ID == String {
    let rows: [Row]
    @Binding var selection: String?
    /// Every selected row, for lists that act on several at once (⌘-click, ⇧-click, ⇧↑↓, ⌘A).
    /// `selection` stays the main row: the one shown elsewhere and moved by the arrow keys.
    var multiSelection: Binding<Set<String>>?
    var focusToken: Int
    var name = KeyboardListName.list
    var rowHeight: CGFloat = 24
    /// Extra keys (←/→/↩/Esc …). Return true when handled.
    var onKey: (NSEvent, Row?) -> Bool = { _, _ in false }
    /// A single click, after the row has been selected.
    var onClick: (Row) -> Void = { _ in }
    var onDoubleClick: (Row) -> Void = { _ in }
    var onLastRowAppear: (() -> Void)?
    /// Bump to centre the selected row, however far away it is.
    var revealToken = 0
    /// Scroll to `selection` when the list first appears (for restored/switched tabs).
    var revealOnAppear = false
    /// Reports how far the list is scrolled, in points.
    var onScroll: ((CGFloat) -> Void)?
    /// Rows that can be clicked but never selected (section headers); the arrow keys step over them.
    var canSelect: ((Row) -> Bool)?
    /// A row's right-click menu, built on the click. One AppKit view over the whole list hands it out: a SwiftUI
    /// `.contextMenu` keeps some 20 KB alive for every row ever shown, which adds up in a long list.
    var menu: ((Row) -> NSMenu?)?
    /// Files a row stands for, to drag out of the window (into Finder, a mail, a chat, another app's terminal).
    /// The same AppKit view starts the drag, so the rows carry no drag gesture of their own.
    var dragURLs: ((Row) -> [URL])?
    @ViewBuilder var content: (Row, _ selected: Bool, _ focused: Bool) -> Content

    @State private var isFocused = false
    @State private var focus = ListFocus()
    /// Where a ⇧-extended selection started.
    @State private var anchor: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let selected = row.id == selection || (multiSelection?.wrappedValue.contains(row.id) ?? false)
                        content(row, selected, isFocused)
                            .frame(height: UI.s(rowHeight))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selected ? (isFocused ? Color.difSelection : Color.difHover) : Color.clear)
                                    .padding(.horizontal, 6)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                let flags = NSApp.currentEvent?.modifierFlags ?? []
                                focus.take()
                                if let canSelect, !canSelect(row) {
                                    onClick(row)
                                    return
                                }
                                if let multi = multiSelection, flags.contains(.command) {
                                    var current = multi.wrappedValue
                                    if let selection { current.insert(selection) }
                                    let result = ListSelection.toggle(row.id, in: current, ids: rows.map(\.id))
                                    multi.wrappedValue = result.selected
                                    anchor = row.id
                                    selection = result.primary
                                    return
                                }
                                if let multi = multiSelection, flags.contains(.shift) {
                                    multi.wrappedValue = ListSelection.range(in: rows.map(\.id), from: anchor ?? selection, to: row.id)
                                    selection = row.id
                                    return
                                }
                                pick(row.id)
                                if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { onDoubleClick(row) } else { onClick(row) }
                            }
                            .id(row.id)
                            .onAppear {
                                if row.id == rows.last?.id { onLastRowAppear?() }
                            }
                    }
                }
                .overlay {
                    if menu != nil || dragURLs != nil {
                        RowMenuCatcher(rowHeight: UI.s(rowHeight),
                                       menu: menu.map { menu in { index in rows.indices.contains(index) ? menu(rows[index]) : nil } },
                                       drag: dragURLs.map { urls in { index in rows.indices.contains(index) ? urls(rows[index]) : [] } })
                    }
                }
                .padding(.vertical, 4)
                .background(alignment: .topLeading) {
                    let scaledRowHeight = UI.s(rowHeight)
                    let selectedIndex = selection.flatMap { id in rows.firstIndex { $0.id == id } }
                    ScrollProbe(
                        rowCount: rows.count,
                        rowHeight: scaledRowHeight,
                        expectedContentHeight: KeyboardListScrollBounds.expectedContentHeight(
                            rowCount: rows.count,
                            rowHeight: scaledRowHeight
                        ),
                        revealRowIndex: selectedIndex,
                        revealRowID: selection,
                        revealToken: revealToken,
                        revealOnAppear: revealOnAppear,
                        onScroll: onScroll,
                        onClampedToTop: {
                            if let firstID = rows.first?.id {
                                DispatchQueue.main.async {
                                    proxy.scrollTo(firstID, anchor: .top)
                                }
                            }
                        },
                        onRevealFallback: { id in
                            if selection == id {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    )
                    .frame(width: 1, height: 1)
                }
            }
            .defaultScrollAnchor(.top)
            .background(KeyCatcher(focus: focus, focusToken: focusToken, name: name, onKey: { handle($0, proxy) },
                                   onFocusChange: { isFocused = $0 },
                                   onSelectAll: multiSelection.map { multi in { multi.wrappedValue = Set(rows.map(\.id)) } }))
            .onChange(of: selection) { _, id in
                if let id { proxy.scrollTo(id) }
                // The main row was moved from outside (another file opened, a refresh): the rest of the selection goes.
                if let multi = multiSelection, !(id.map(multi.wrappedValue.contains) ?? multi.wrappedValue.isEmpty) {
                    multi.wrappedValue = id.map { [$0] } ?? []
                    anchor = id
                }
            }
            .onChange(of: revealToken) { _, _ in
                // After this update's layout, so rows that were just revealed can be scrolled to.
                DispatchQueue.main.async {
                    if let id = selection { withAnimation(.snappy(duration: 0.22)) { proxy.scrollTo(id, anchor: .center) } }
                }
            }
        }
    }

    /// A plain click or arrow key: this row and nothing else.
    private func pick(_ id: String) {
        multiSelection?.wrappedValue = [id]
        anchor = id
        selection = id
    }

    private func handle(_ event: NSEvent, _ proxy: ScrollViewProxy) -> Bool {
        let index = rows.firstIndex { $0.id == selection }
        func select(_ target: Int) {
            guard !rows.isEmpty else { return }
            var position = min(rows.count - 1, max(0, target))
            if let canSelect {
                // Step past rows that cannot be selected, in the direction of travel; stay put at either end.
                var step = position >= (index ?? -1) ? 1 : -1
                // Home and End look for the first and last selectable row.
                if target <= 0 { step = 1 } else if target >= rows.count - 1 { step = -1 }
                while rows.indices.contains(position), !canSelect(rows[position]) { position += step }
                guard rows.indices.contains(position) else { return }
            }
            let id = rows[position].id
            if let multi = multiSelection, event.modifierFlags.contains(.shift) {
                multi.wrappedValue = ListSelection.range(in: rows.map(\.id), from: anchor ?? selection, to: id)
                selection = id
            } else {
                pick(id)
            }
        }
        switch event.keyCode {
        case 125: select((index ?? -1) + 1)
        case 126: select((index ?? rows.count) - 1)
        case 121: select((index ?? -1) + 12)
        case 116: select((index ?? rows.count) - 12)
        case 115: select(0)
        case 119: select(rows.count - 1)
        default: return onKey(event, index.map { rows[$0] })
        }
        return true
    }
}

/// Lies over a list of rows of one height and gives them their right-click menu, and drags their files out of the
/// window. Only a right-click (or ⌃-click) stops here; every other click, and the scroll wheel, goes through to the
/// rows. A drag is noticed on its way to them (a local event monitor, there only while the list is on screen).
private struct RowMenuCatcher: NSViewRepresentable {
    var rowHeight: CGFloat
    var menu: ((Int) -> NSMenu?)?
    var drag: ((Int) -> [URL])?

    func makeNSView(context: Context) -> CatcherView { CatcherView() }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.rowHeight = rowHeight
        view.menuForRow = menu
        view.urlsForRow = drag
    }

    final class CatcherView: NSView, NSDraggingSource {
        var rowHeight: CGFloat = 24
        var menuForRow: ((Int) -> NSMenu?)?
        var urlsForRow: ((Int) -> [URL])? {
            didSet { if (urlsForRow == nil) != (oldValue == nil) { updateMonitor() } }
        }
        /// Removed when the view leaves its window; `deinit` only covers a view freed while still in one.
        nonisolated(unsafe) private var monitor: Any?
        /// Where a press that could become a drag started, in window coordinates, and on which row.
        private var press: (point: NSPoint, row: Int)?

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let wantsMenu = event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return wantsMenu ? super.hitTest(point) : nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            guard rowHeight > 0, point.y >= 0 else { return nil }
            return menuForRow?(Int(point.y / rowHeight))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateMonitor()
        }

        private func updateMonitor() {
            let wanted = window != nil && urlsForRow != nil
            if wanted, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                    self?.handle(event) ?? event
                }
            } else if !wanted, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
                press = nil
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard event.window === window, rowHeight > 0 else { return event }
            switch event.type {
            case .leftMouseDown:
                press = nil
                let point = convert(event.locationInWindow, from: nil)
                // Only a press on this list's rows, not on something lying over it (a dropdown, a dialog).
                // `hitTest` takes a point in the coordinates of the view's superview.
                guard visibleRect.contains(point), !event.modifierFlags.contains(.control),
                      let scroll = enclosingScrollView, let content = window?.contentView, let frame = content.superview,
                      let hit = content.hitTest(frame.convert(event.locationInWindow, from: nil)), hit.isDescendant(of: scroll) else { return event }
                press = (event.locationInWindow, Int(point.y / rowHeight))
                return event
            case .leftMouseDragged:
                guard let start = press else { return event }
                let location = event.locationInWindow
                guard hypot(location.x - start.point.x, location.y - start.point.y) >= 5 else { return event }
                press = nil
                let urls = urlsForRow?(start.row) ?? []
                guard !urls.isEmpty else { return event }
                beginDrag(urls, event: event, from: convert(start.point, from: nil))
                return nil
            default:
                press = nil
                return event
            }
        }

        private func beginDrag(_ urls: [URL], event: NSEvent, from point: NSPoint) {
            let items = urls.enumerated().map { index, url -> NSDraggingItem in
                let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                let size = NSSize(width: 32, height: 32)
                icon.size = size
                // Fanned out a little, so several files look like several.
                let offset = CGFloat(min(index, 4)) * 4
                item.setDraggingFrame(NSRect(x: point.x - 16 + offset, y: point.y - 16 + offset, width: size.width, height: size.height),
                                      contents: icon)
                return item
            }
            let session = beginDraggingSession(with: items, event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = true
            session.draggingFormation = .pile
            #if DEBUG || DIF_HOOKS
            FileHandle.standardError.write(Data("drag: began \(urls.map(\.lastPathComponent))\n".utf8))
            #endif
        }

        /// A copy outside the app (Finder never moves a file out of the repository); nothing inside it.
        nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .generic] : []
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

enum KeyboardListScrollBounds {
    static func expectedContentHeight(rowCount: Int, rowHeight: CGFloat, verticalPadding: CGFloat = 4) -> CGFloat {
        guard rowCount > 0 else { return 0 }
        return CGFloat(rowCount) * rowHeight + verticalPadding * 2
    }

    /// Returns a clamped clip origin Y when `currentOriginY` extends past document bounds (for example when
    /// a stash, rollback, or filter shrinks a scrolled `LazyVStack` list while leaving the viewport stranded
    /// in blank space below the shrunk content), or `nil` when already inside bounds.
    static func clampedOriginYIfOvershot(
        currentOriginY: CGFloat,
        documentBounds: CGRect,
        expectedContentHeight: CGFloat? = nil,
        viewportHeight: CGFloat,
        isFlipped: Bool,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        tolerance: CGFloat = 0.5
    ) -> CGFloat? {
        guard viewportHeight > 1 else { return nil }
        let effectiveMaxY: CGFloat
        if isFlipped, let expectedContentHeight {
            effectiveMaxY = min(documentBounds.maxY, documentBounds.minY + expectedContentHeight)
        } else {
            effectiveMaxY = documentBounds.maxY
        }
        let minValidY = isFlipped ? (documentBounds.minY - topInset) : (documentBounds.minY - bottomInset)
        let maxValidY = max(
            minValidY,
            isFlipped
                ? (effectiveMaxY + bottomInset - viewportHeight)
                : (effectiveMaxY + topInset - viewportHeight)
        )
        if currentOriginY > maxValidY + tolerance {
            return maxValidY
        }
        if currentOriginY < minValidY - tolerance {
            return minValidY
        }
        return nil
    }

    private static func rowCenterGeometry(
        forRowAt rowIndex: Int,
        rowCount: Int,
        rowHeight: CGFloat,
        verticalPadding: CGFloat,
        documentBounds: CGRect,
        viewportHeight: CGFloat,
        isFlipped: Bool,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> (desiredY: CGFloat, clampedY: CGFloat, visibleHeight: CGFloat)? {
        guard rowIndex >= 0, rowIndex < rowCount, rowHeight > 0, viewportHeight > 1 else { return nil }
        let expectedHeight = expectedContentHeight(rowCount: rowCount, rowHeight: rowHeight, verticalPadding: verticalPadding)
        guard documentBounds.height + 1 >= expectedHeight else { return nil }

        let visibleHeight = max(0, viewportHeight - topInset - bottomInset)
        let rowOffsetFromTop = verticalPadding + (CGFloat(rowIndex) + 0.5) * rowHeight
        if isFlipped {
            let minValidY = documentBounds.minY - topInset
            let maxValidY = max(minValidY, documentBounds.maxY + bottomInset - viewportHeight)
            let desiredY = (documentBounds.minY + rowOffsetFromTop) - visibleHeight * 0.5 - topInset
            return (desiredY, min(maxValidY, max(minValidY, desiredY)), visibleHeight)
        } else {
            let topAlignedY = documentBounds.maxY + topInset - viewportHeight
            let bottomAlignedY = documentBounds.minY - bottomInset
            let desiredY = (documentBounds.maxY - rowOffsetFromTop) - visibleHeight * 0.5 - bottomInset
            let clampedY = topAlignedY <= bottomAlignedY
                ? topAlignedY
                : min(topAlignedY, max(bottomAlignedY, desiredY))
            return (desiredY, clampedY, visibleHeight)
        }
    }

    /// Returns the clip origin Y that centers the row at `rowIndex` in the viewport, clamped to valid
    /// document scroll bounds, or `nil` when layout is not ready yet (empty viewport or document height
    /// has not grown to the full expected content height).
    static func centeredOriginY(
        forRowAt rowIndex: Int,
        rowCount: Int,
        rowHeight: CGFloat,
        verticalPadding: CGFloat = 4,
        documentBounds: CGRect,
        viewportHeight: CGFloat,
        isFlipped: Bool,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0
    ) -> CGFloat? {
        rowCenterGeometry(
            forRowAt: rowIndex,
            rowCount: rowCount,
            rowHeight: rowHeight,
            verticalPadding: verticalPadding,
            documentBounds: documentBounds,
            viewportHeight: viewportHeight,
            isFlipped: isFlipped,
            topInset: topInset,
            bottomInset: bottomInset
        )?.clampedY
    }

    /// Returns `true` when the full row at `rowIndex` is already inside the visible clip rect.
    static func isRowVisible(
        at rowIndex: Int,
        rowCount: Int,
        rowHeight: CGFloat,
        verticalPadding: CGFloat = 4,
        currentOriginY: CGFloat,
        documentBounds: CGRect,
        viewportHeight: CGFloat,
        isFlipped: Bool,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        tolerance: CGFloat = 1
    ) -> Bool {
        guard let geometry = rowCenterGeometry(
            forRowAt: rowIndex,
            rowCount: rowCount,
            rowHeight: rowHeight,
            verticalPadding: verticalPadding,
            documentBounds: documentBounds,
            viewportHeight: viewportHeight,
            isFlipped: isFlipped,
            topInset: topInset,
            bottomInset: bottomInset
        ), geometry.visibleHeight + tolerance * 2 >= rowHeight else { return false }
        return abs(currentOriginY - geometry.desiredY) <= (geometry.visibleHeight - rowHeight) * 0.5 + tolerance
    }
}

/// Reports how far the scroll view around it is scrolled, synchronously clamps overshot clip origins when a
/// `LazyVStack` shrinks below the current scroll offset, and ensures revealed rows scroll into view even
/// when a list just mounted or expanded before AppKit finished laying out the new document height.
private struct ScrollProbe: NSViewRepresentable {
    var rowCount: Int
    var rowHeight: CGFloat
    var expectedContentHeight: CGFloat
    var revealRowIndex: Int?
    var revealRowID: String?
    var revealToken: Int
    var revealOnAppear: Bool
    var onScroll: ((CGFloat) -> Void)?
    var onClampedToTop: (() -> Void)?
    var onRevealFallback: ((String) -> Void)?

    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ view: ProbeView, context: Context) {
        let shrank = rowCount < view.rowCount || expectedContentHeight + 0.5 < view.expectedContentHeight
        let isFirst = view.lastRevealToken == nil
        let tokenChanged = view.lastRevealToken != nil && view.lastRevealToken != revealToken
        view.lastRevealToken = revealToken
        view.rowCount = rowCount
        view.rowHeight = rowHeight
        view.expectedContentHeight = expectedContentHeight
        view.revealRowIndex = revealRowIndex
        view.revealRowID = revealRowID
        view.onScroll = onScroll
        view.onClampedToTop = onClampedToTop
        view.onRevealFallback = onRevealFallback

        if isFirst, revealOnAppear, let revealRowID {
            view.armPendingReveal(rowID: revealRowID, immediate: true)
        } else if tokenChanged, let revealRowID {
            view.armPendingReveal(rowID: revealRowID, immediate: false)
        } else if view.hasPendingReveal(otherThan: revealRowID) {
            view.cancelPendingReveal()
        }

        view.attach()
        view.fulfillPendingRevealIfNeeded()
        if shrank {
            view.clampToBoundsIfOvershot()
            view.scheduleAsyncClamp()
        }
    }

    final class ProbeView: NSView {
        private struct PendingReveal {
            let rowID: String
            let immediate: Bool
            var verificationReady: Bool
            let deadline: CFTimeInterval
        }

        var rowCount: Int = 0
        var rowHeight: CGFloat = 24
        var expectedContentHeight: CGFloat = 0
        var revealRowIndex: Int?
        var revealRowID: String?
        var lastRevealToken: Int?
        var onScroll: ((CGFloat) -> Void)?
        var onClampedToTop: (() -> Void)?
        var onRevealFallback: ((String) -> Void)?

        private var pendingReveal: PendingReveal?
        private var revealGeneration: UInt64 = 0

        private weak var observedScrollView: NSScrollView?
        private weak var observedClipView: NSClipView?
        private weak var observedDocumentView: NSView?
        private var isUserLiveScrolling = false
        private var asyncClampGeneration: UInt64 = 0
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        func hasPendingReveal(otherThan rowID: String?) -> Bool {
            guard let pendingReveal else { return false }
            return pendingReveal.rowID != rowID
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attach()
        }

        func attach() {
            let scrollView = window == nil ? nil : enclosingScrollView
            let clipView = scrollView?.contentView
            let docView = scrollView?.documentView
            guard scrollView !== observedScrollView || clipView !== observedClipView || docView !== observedDocumentView else {
                return
            }
            removeObservers()
            observedScrollView = scrollView
            observedClipView = clipView
            observedDocumentView = docView
            isUserLiveScrolling = false

            let nc = NotificationCenter.default
            if let clipView {
                clipView.postsBoundsChangedNotifications = true
                clipView.postsFrameChangedNotifications = true
                observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.boundsChanged() }
                })
                observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: clipView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.fulfillPendingRevealIfNeeded() }
                })
            }
            if let docView {
                docView.postsFrameChangedNotifications = true
                observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: docView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.clampToBoundsIfOvershot()
                        self?.fulfillPendingRevealIfNeeded()
                    }
                })
            }
            if let scrollView {
                observers.append(nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isUserLiveScrolling = true
                        self?.cancelPendingReveal()
                    }
                })
                observers.append(nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isUserLiveScrolling = false
                        self?.clampToBoundsIfOvershot()
                    }
                })
            }
            boundsChanged()
            clampToBoundsIfOvershot()
            fulfillPendingRevealIfNeeded()
        }

        func armPendingReveal(rowID: String, immediate: Bool) {
            pendingReveal = PendingReveal(
                rowID: rowID,
                immediate: immediate,
                verificationReady: immediate,
                deadline: CACurrentMediaTime() + 1.5
            )
            revealGeneration &+= 1
            let generation = revealGeneration
            if immediate {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.revealGeneration == generation else { return }
                    self.fulfillPendingRevealIfNeeded()
                }
            } else {
                // Allow SwiftUI's animated `proxy.scrollTo` (.snappy 0.22s) to finish first;
                // only intervene if the target row still isn't visible afterward.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                    guard let self, self.revealGeneration == generation else { return }
                    self.pendingReveal?.verificationReady = true
                    self.fulfillPendingRevealIfNeeded()
                }
            }
        }

        func cancelPendingReveal() {
            pendingReveal = nil
            revealGeneration &+= 1
        }

        func fulfillPendingRevealIfNeeded() {
            guard !isUserLiveScrolling, let pending = pendingReveal, pending.verificationReady else { return }
            if CACurrentMediaTime() > pending.deadline {
                cancelPendingReveal()
                return
            }
            guard revealRowID == pending.rowID, let rowIndex = revealRowIndex else { return }
            guard let scrollView = observedScrollView,
                  let clipView = observedClipView,
                  let docView = scrollView.documentView else { return }
            guard let targetY = KeyboardListScrollBounds.centeredOriginY(
                forRowAt: rowIndex,
                rowCount: rowCount,
                rowHeight: rowHeight,
                documentBounds: docView.bounds,
                viewportHeight: clipView.bounds.height,
                isFlipped: docView.isFlipped,
                topInset: clipView.contentInsets.top,
                bottomInset: clipView.contentInsets.bottom
            ) else { return }

            if !pending.immediate, KeyboardListScrollBounds.isRowVisible(
                at: rowIndex,
                rowCount: rowCount,
                rowHeight: rowHeight,
                currentOriginY: clipView.bounds.origin.y,
                documentBounds: docView.bounds,
                viewportHeight: clipView.bounds.height,
                isFlipped: docView.isFlipped,
                topInset: clipView.contentInsets.top,
                bottomInset: clipView.contentInsets.bottom
            ) {
                pendingReveal = nil
                return
            }

            let currentOrigin = clipView.bounds.origin
            if abs(currentOrigin.y - targetY) > 0.5 {
                clipView.scroll(to: NSPoint(x: currentOrigin.x, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
                docView.needsLayout = true
                onScroll?(max(0, clipView.bounds.origin.y))
                if let onRevealFallback {
                    let expectedID = pending.rowID
                    let generation = revealGeneration
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              !self.isUserLiveScrolling,
                              self.revealGeneration == generation,
                              self.revealRowID == expectedID else { return }
                        onRevealFallback(expectedID)
                    }
                }
            }
            pendingReveal = nil
        }

        func scheduleAsyncClamp() {
            asyncClampGeneration &+= 1
            let generation = asyncClampGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.asyncClampGeneration == generation else { return }
                self.clampToBoundsIfOvershot()
            }
        }

        func clampToBoundsIfOvershot() {
            guard !isUserLiveScrolling,
                  let scrollView = observedScrollView,
                  let clipView = observedClipView,
                  let docView = scrollView.documentView else { return }
            let currentY = clipView.bounds.origin.y
            guard let clampedY = KeyboardListScrollBounds.clampedOriginYIfOvershot(
                currentOriginY: currentY,
                documentBounds: docView.bounds,
                expectedContentHeight: expectedContentHeight,
                viewportHeight: clipView.bounds.height,
                isFlipped: docView.isFlipped,
                topInset: clipView.contentInsets.top,
                bottomInset: clipView.contentInsets.bottom
            ) else { return }
            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
            scrollView.reflectScrolledClipView(clipView)
            docView.needsLayout = true
            onScroll?(max(0, clipView.bounds.origin.y))
            let minValidY = docView.isFlipped
                ? (docView.bounds.minY - clipView.contentInsets.top)
                : (docView.bounds.minY - clipView.contentInsets.bottom)
            if pendingReveal == nil, currentY > clampedY + 0.5, clampedY <= minValidY + 0.5 {
                onClampedToTop?()
            }
        }

        private func boundsChanged() {
            guard let clipView = observedClipView else { return }
            onScroll?(max(0, clipView.bounds.origin.y))
        }

        private func removeObservers() {
            let nc = NotificationCenter.default
            for observer in observers {
                nc.removeObserver(observer)
            }
            observers.removeAll()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            let nc = NotificationCenter.default
            for observer in observers {
                nc.removeObserver(observer)
            }
        }
    }
}

// MARK: - Small controls

struct IconButton: View {
    var symbol: String
    var help: String
    var isActive = false
    var size: CGFloat = 13
    var hoverTooltipDelay: Duration? = nil
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.ui(size: size, weight: .medium))
                .foregroundStyle(isActive ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : (hovering ? Color.difText : Color.difText2))
                .frame(width: UI.s(26), height: UI.s(24))
                .liquidGlassControl(.accent, in: Capsule(), isVisible: isActive)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .modifier(OptionalDelayedHoverTooltipModifier(text: help, delay: hoverTooltipDelay))
    }
}

/// Compact pill or icon button used to trigger an AI Code Review run (or jump to the running review's conversation).
/// When multiple review prompt presets are configured (and `isReviewing == false`), clicking opens a menu to choose a preset.
struct AIReviewPillButton: View {
    var isReviewing: Bool
    var isDisabled: Bool = false
    var compactIconOnly: Bool = false
    var help: String
    var promptPresets: [AIReviewPromptPreset] = []
    var defaultPromptPresetID: UUID? = nil
    var onSelectPreset: ((AIReviewPromptPreset) -> Void)? = nil
    var onManagePrompts: (() -> Void)? = nil
    var action: () -> Void
    @State private var hovering = false

    private var showsPresetMenu: Bool {
        !isReviewing && !isDisabled && promptPresets.count > 1 && onSelectPreset != nil
    }

    var body: some View {
        Group {
            if showsPresetMenu, let onSelectPreset {
                Menu {
                    Section(L("Choose Review Prompt", "选择审查提示词")) {
                        ForEach(promptPresets) { preset in
                            Button {
                                onSelectPreset(preset)
                            } label: {
                                if preset.id == defaultPromptPresetID {
                                    Label(
                                        L("\(preset.displayName) (Default)", "\(preset.displayName)（默认）"),
                                        systemImage: "star.fill"
                                    )
                                } else {
                                    Label(preset.displayName, systemImage: "doc.text.magnifyingglass")
                                }
                            }
                        }
                    }
                    if let onManagePrompts {
                        Divider()
                        Button {
                            onManagePrompts()
                        } label: {
                            Label(L("Manage Review Prompts…", "管理审查提示词…"), systemImage: "slider.horizontal.3")
                        }
                    }
                } label: {
                    buttonLabel(showChevron: !compactIconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            } else {
                Button(action: action) {
                    buttonLabel(showChevron: false)
                }
                .buttonStyle(.plain)
            }
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1)
        .onHover { hovering = $0 }
        .help(help)
    }

    @ViewBuilder
    private func buttonLabel(showChevron: Bool) -> some View {
        if compactIconOnly {
            ZStack {
                if isReviewing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.48)
                        .frame(width: UI.s(11), height: UI.s(11))
                } else {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(isDisabled ? Color.difText3.opacity(0.45) : Color.difAccent)
                }
            }
            .frame(width: UI.s(22), height: UI.s(20))
            .liquidGlassControl(
                isReviewing || (hovering && !isDisabled) ? .accent : .neutral,
                in: Capsule(),
                interactive: !isDisabled
            )
        } else {
            HStack(spacing: 3.5) {
                if isReviewing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.48)
                        .frame(width: UI.s(10), height: UI.s(10))
                    Text(L("Reviewing…", "审查中…"))
                        .font(.ui(size: 10.5, weight: .medium))
                } else {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.ui(size: 10, weight: .semibold))
                    Text(L("Review", "审查"))
                        .font(.ui(size: 10.5, weight: .medium))
                    if showChevron {
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 7.5, weight: .bold))
                            .opacity(0.75)
                    }
                }
            }
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isDisabled ? Color.difText3.opacity(0.45) : Color.difAccent)
            .padding(.horizontal, 8)
            .frame(height: UI.s(20))
            .liquidGlassControl(
                isDisabled ? .neutral : .accent,
                in: Capsule(),
                interactive: !isDisabled
            )
        }
    }
}

/// Context-menu items for triggering AI Code Review (single button when 1 preset exists, submenu when multiple exist).
struct AIReviewContextMenuItems: View {
    var title: String
    var reviewingTitle: String = L("Open Review Conversation", "打开审查会话")
    var isReviewing: Bool
    var isDisabled: Bool = false
    var promptPresets: [AIReviewPromptPreset]
    var defaultPromptPresetID: UUID?
    var onReview: (AIReviewPromptPreset?) -> Void
    var onManagePrompts: (() -> Void)? = nil

    var body: some View {
        if isReviewing || promptPresets.count <= 1 {
            Button {
                onReview(nil)
            } label: {
                Label(isReviewing ? reviewingTitle : title, systemImage: "doc.text.magnifyingglass")
            }
            .disabled(!isReviewing && isDisabled)
        } else {
            Menu {
                ForEach(promptPresets) { preset in
                    Button {
                        onReview(preset)
                    } label: {
                        if preset.id == defaultPromptPresetID {
                            Label(
                                L("\(preset.displayName) (Default)", "\(preset.displayName)（默认）"),
                                systemImage: "star.fill"
                            )
                        } else {
                            Label(preset.displayName, systemImage: "doc.text.magnifyingglass")
                        }
                    }
                }
                if let onManagePrompts {
                    Divider()
                    Button {
                        onManagePrompts()
                    } label: {
                        Label(L("Manage Review Prompts…", "管理审查提示词…"), systemImage: "slider.horizontal.3")
                    }
                }
            } label: {
                Label(title, systemImage: "doc.text.magnifyingglass")
            }
            .disabled(isDisabled)
        }
    }
}

/// Compact pill or icon button placed next to Review / Grouping buttons to open the live Agent Conversation stream.
struct AgentStreamPillButton: View {
    var isRunning: Bool = false
    var hasError: Bool = false
    var compactIconOnly: Bool = false
    var help: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            let tint: Color = hasError ? .difRemoved : .difAccent
            let role: GlassControlRole = hasError ? .tinted(.difRemoved) : (hovering || isRunning ? .accent : .neutral)
            Group {
                if compactIconOnly {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.ui(size: 10, weight: .medium))
                            .foregroundStyle(tint)
                        if isRunning || hasError {
                            Circle()
                                .fill(hasError ? Color.difRemoved : Color.difAccent)
                                .frame(width: 5, height: 5)
                                .offset(x: 2, y: -2)
                        }
                    }
                    .frame(width: UI.s(22), height: UI.s(20))
                    .liquidGlassControl(role, in: Capsule())
                } else {
                    HStack(spacing: 3.5) {
                        if isRunning {
                            Circle()
                                .fill(Color.difAccent)
                                .frame(width: 5.5, height: 5.5)
                        } else if hasError {
                            Circle()
                                .fill(Color.difRemoved)
                                .frame(width: 5.5, height: 5.5)
                        }
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.ui(size: 10, weight: .semibold))
                        Text(L("Stream", "对话"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7.5)
                    .frame(height: UI.s(20))
                    .liquidGlassControl(role, in: Capsule())
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A keyboard shortcut rendered as key caps.
struct KeyCaps: View {
    var shortcut: String
    var size: CGFloat = 11

    var body: some View {
        if !shortcut.isEmpty {
            Text(shortcut)
                .font(.ui(size: size, weight: .medium, design: .rounded))
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.difText.opacity(0.07)))
                .overlay(Capsule().strokeBorder(Color.difText.opacity(0.12), lineWidth: 0.5))
        }
    }
}

struct StatBadge: View {
    var additions: Int?
    var deletions: Int?
    var size: CGFloat = 11

    var body: some View {
        HStack(spacing: 5) {
            if let additions, additions > 0 {
                Text("+\(additions)").foregroundStyle(Color.difAdded)
            }
            if let deletions, deletions > 0 {
                Text("−\(deletions)").foregroundStyle(Color.difRemoved)
            }
        }
        .font(.ui(size: size, weight: .medium, design: .monospaced))
        .lineLimit(1)
        .fixedSize()
    }
}

/// Tiny corner badge overlaid on folder and file icons for symbolic links (or broken links).
private struct SymlinkBadge: View {
    var iconSize: CGFloat
    var isBroken: Bool
    var scale: CGFloat = 0.6

    var body: some View {
        let badgeSize = max(7, iconSize * scale)
        Image(systemName: isBroken ? "exclamationmark" : "arrow.up.right")
            .font(.system(size: max(5.5, iconSize * (scale - 0.13)), weight: .heavy))
            .foregroundStyle(isBroken ? Color.status(.untracked) : Color.difText)
            .frame(width: badgeSize, height: badgeSize)
            .background(Circle().fill(Color.difPanel))
            .overlay(Circle().stroke(Color.difText3.opacity(0.45), lineWidth: 0.5))
            .offset(x: 2.5, y: 1.5)
    }
}

/// A folder glyph, optionally badged to indicate a symbolic link (or broken link).
struct FolderIcon: View {
    var size: CGFloat = 11
    var isSymlink: Bool = false
    var isBroken: Bool = false

    var body: some View {
        let baseColor = isBroken ? Color.status(.untracked) : Color(NSColor(hex: 0x7C9CCB))
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: "folder.fill")
                .font(.ui(size: size))
                .foregroundStyle(baseColor)
            if isSymlink {
                SymlinkBadge(iconSize: size, isBroken: isBroken, scale: 0.62)
            }
        }
        .frame(width: UI.s(size + 3), height: UI.s(size + 2))
    }
}

/// A file-type glyph, tinted by language family, optionally badged as a symbolic link.
struct FileIcon: View {
    var path: String
    var size: CGFloat = 12
    var isSymlink: Bool = false
    var isBroken: Bool = false

    private static let table: [String: (String, UInt32)] = [
        "kt": ("k.square.fill", 0x8B6CF6), "kts": ("k.square.fill", 0x8B6CF6),
        "java": ("j.square.fill", 0xE8833A), "swift": ("swift", 0xF05138),
        "xml": ("chevron.left.forwardslash.chevron.right", 0xE0914A),
        "html": ("chevron.left.forwardslash.chevron.right", 0xE0714A),
        "json": ("curlybraces", 0xD9A520), "yaml": ("list.bullet.indent", 0xC9566B), "yml": ("list.bullet.indent", 0xC9566B),
        "gradle": ("gearshape.fill", 0x3BA99C), "properties": ("gearshape.fill", 0x8C93A1), "toml": ("gearshape.fill", 0x8C93A1),
        "md": ("text.alignleft", 0x4C9FE8), "txt": ("text.alignleft", 0x8C93A1),
        "js": ("j.square.fill", 0xE2C12E), "ts": ("t.square.fill", 0x3D8FD9), "tsx": ("t.square.fill", 0x3D8FD9), "jsx": ("j.square.fill", 0xE2C12E),
        "py": ("p.square.fill", 0x4B8BBE), "go": ("g.square.fill", 0x2AB3CF), "rs": ("r.square.fill", 0xD9773A),
        "c": ("c.square.fill", 0x5A8FD6), "h": ("h.square.fill", 0x8D6FD1), "cpp": ("c.square.fill", 0x5A8FD6), "cc": ("c.square.fill", 0x5A8FD6),
        "m": ("m.square.fill", 0x5A8FD6), "mm": ("m.square.fill", 0x5A8FD6), "dart": ("d.square.fill", 0x2CB7F6),
        "sh": ("terminal.fill", 0x6FBF73), "css": ("number", 0x4C9FE8), "scss": ("number", 0xCF649A), "sql": ("cylinder.split.1x2.fill", 0xD9A520),
        "png": ("photo.fill", 0xB46BD6), "jpg": ("photo.fill", 0xB46BD6), "jpeg": ("photo.fill", 0xB46BD6), "webp": ("photo.fill", 0xB46BD6),
        "gif": ("photo.fill", 0xB46BD6), "svg": ("photo.fill", 0xE0914A), "pdf": ("doc.richtext.fill", 0xE5534B),
        "lock": ("lock.fill", 0x8C93A1), "proto": ("p.square.fill", 0x3BA99C), "rb": ("r.square.fill", 0xCC342D), "php": ("p.square.fill", 0x7377AD),
    ]

    var body: some View {
        let ext = (path as NSString).pathExtension.lowercased()
        let entry = Self.table[ext] ?? ("doc.fill", 0x8C93A1)
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: entry.0)
                .font(.ui(size: size))
                .foregroundStyle(isBroken ? Color.status(.untracked) : Color(NSColor(hex: entry.1)))
            if isSymlink {
                SymlinkBadge(iconSize: size, isBroken: isBroken, scale: 0.58)
            }
        }
        .frame(width: UI.s(size + 5), height: UI.s(size + 4))
    }
}

// MARK: - Islands & Dividers

enum IslandStyle {
    static let cornerRadius: CGFloat = 14
    static let gap: CGFloat = 7
    static let outerPadding: CGFloat = 7
}

private struct KeepGlassWhenInactiveKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct PanelLiquidGlassEnabledKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

private struct ProjectTabNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var keepGlassWhenInactive: Bool {
        get { self[KeepGlassWhenInactiveKey.self] }
        set { self[KeepGlassWhenInactiveKey.self] = newValue }
    }

    var panelLiquidGlassEnabled: Bool {
        get { self[PanelLiquidGlassEnabledKey.self] }
        set { self[PanelLiquidGlassEnabledKey.self] = newValue }
    }

    var projectTabNamespace: Namespace.ID? {
        get { self[ProjectTabNamespaceKey.self] }
        set { self[ProjectTabNamespaceKey.self] = newValue }
    }
}

/// Frames a workspace region as a rounded 3D Liquid Glass pane (or classic solid card) inside the window shell.
struct IslandCard: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    var background: Color = .difWindow
    var cornerRadius: CGFloat = IslandStyle.cornerRadius

    private var glassTint: Color {
        if colorScheme == .dark {
            if background == .difSidebar { return Color(NSColor(hex: 0x16181D, alpha: 0.42)) }
            if background == .difPanel { return Color(NSColor(hex: 0x181A20, alpha: 0.46)) }
            return Color(NSColor(hex: 0x181A20, alpha: 0.54))
        } else {
            if background == .difSidebar { return Color.white.opacity(0.45) }
            if background == .difPanel { return Color.white.opacity(0.55) }
            return Color.white.opacity(0.66)
        }
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if !panelLiquidGlass {
            content
                .background(background)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difIslandBorder, lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            content
                .clipShape(shape)
                .glassEffect(.regular.tint(glassTint), in: shape)
        } else {
            content
                .background(glassTint)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difIslandBorder, lineWidth: 1))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.08), radius: 4, y: 2)
        }
    }
}

extension View {
    /// Frames a workspace region as a floating rounded island card.
    func islandCard(background: Color = .difWindow, cornerRadius: CGFloat = IslandStyle.cornerRadius) -> some View {
        modifier(IslandCard(background: background, cornerRadius: cornerRadius))
    }
}

/// What a divider resizes: columns sit side by side and are dragged left and right, rows are dragged up and down.
enum ResizeAxis {
    case columns, rows

    var cursor: NSCursor {
        if #available(macOS 15.0, *) { return self == .columns ? .columnResize : .rowResize }
        return self == .columns ? .resizeLeftRight : .resizeUpDown
    }
}

extension View {
    /// Asks SwiftUI for the system's resize pointer over this view (macOS 15 and later).
    @ViewBuilder
    func resizePointer(_ axis: ResizeAxis) -> some View {
        if #available(macOS 15.0, *) {
            pointerStyle(axis == .columns ? .columnResize : .rowResize)
        } else {
            self
        }
    }
}

/// The part of a divider that takes the mouse. It is an AppKit view on purpose: a cursor rect is the
/// pointer mechanism that holds inside a hosting view (the terminal's and the diff's I-beam rely on it too),
/// whereas SwiftUI puts the arrow back over a cursor pushed from `onHover`.
private struct GripArea: NSViewRepresentable {
    var axis: ResizeAxis
    var onHover: (Bool) -> Void
    var onDrag: (CGFloat?) -> Void
    var onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> GripView { GripView() }

    func updateNSView(_ view: GripView, context: Context) {
        if view.axis != axis {
            view.axis = axis
            view.window?.invalidateCursorRects(for: view)
        }
        view.onHover = onHover
        view.onDrag = onDrag
        view.onDoubleClick = onDoubleClick
    }

    final class GripView: NSView {
        var axis = ResizeAxis.columns
        var onHover: ((Bool) -> Void)?
        var onDrag: ((CGFloat?) -> Void)?
        var onDoubleClick: (() -> Void)?
        private var origin: NSPoint?

        override var mouseDownCanMoveWindow: Bool { false }
        /// A divider can be dragged straight away in a window that is not active yet.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: axis.cursor)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect],
                                           owner: self))
        }

        override func cursorUpdate(with event: NSEvent) { axis.cursor.set() }
        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { if origin == nil { onHover?(false) } }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
                return
            }
            origin = event.locationInWindow
            axis.cursor.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            // The pointer can outrun a divider that has reached its limit; keep its shape until the button is up.
            axis.cursor.set()
            let now = event.locationInWindow
            // Measured the way layout runs: rightwards and downwards (window coordinates grow upwards).
            onDrag?(axis == .columns ? now.x - origin.x : origin.y - now.y)
        }

        override func mouseUp(with event: NSEvent) {
            guard origin != nil else { return }
            origin = nil
            onDrag?(nil)
            onHover?(bounds.contains(convert(event.locationInWindow, from: nil)))
            window?.invalidateCursorRects(for: self)
        }
    }
}

/// The divider between two panels: either a 1px hairline or an invisible island gap with a hover/drag pill.
struct DividerGrip: View {
    var axis: ResizeAxis
    var color = Color.difBorder
    var islandGap = false
    /// The drag's translation along the axis since it began, or nil once it has ended.
    var onDrag: (CGFloat?) -> Void
    /// A double-click on the divider, where it puts something back (nil: a double-click is two clicks).
    var onDoubleClick: (() -> Void)? = nil
    @State private var hovering = false
    @State private var dragging = false

    static let grabWidth: CGFloat = 9

    var body: some View {
        let lit = hovering || dragging
        let thickness = islandGap ? IslandStyle.gap : 1
        let grabSpan = max(Self.grabWidth, thickness)
        Group {
            if islandGap {
                Color.clear
                    .frame(width: axis == .columns ? thickness : nil, height: axis == .rows ? thickness : nil)
                    .overlay {
                        Capsule()
                            .fill(dragging ? Color.difAccent.opacity(0.85) : Color.difText3.opacity(0.55))
                            .frame(width: axis == .columns ? 3 : 36, height: axis == .rows ? 3 : 36)
                            .opacity(lit ? 1 : 0)
                            .animation(.easeOut(duration: 0.12), value: lit)
                            .allowsHitTesting(false)
                    }
            } else {
                Rectangle()
                    .fill(color)
                    .frame(width: axis == .columns ? 1 : nil, height: axis == .rows ? 1 : nil)
                    .overlay(
                        Rectangle()
                            .fill(lit ? Color.difAccent.opacity(0.6) : Color.clear)
                            .frame(width: axis == .columns ? 3 : nil, height: axis == .rows ? 3 : nil)
                            .allowsHitTesting(false)
                    )
            }
        }
        .overlay(
            GripArea(axis: axis, onHover: { hovering = $0 }, onDrag: { translation in
                dragging = translation != nil
                onDrag(translation)
            }, onDoubleClick: onDoubleClick)
            .frame(width: axis == .columns ? grabSpan : nil, height: axis == .rows ? grabSpan : nil)
            .resizePointer(axis)
        )
        .zIndex(1)
    }
}

/// A draggable divider that sets the width of the panel on its left (or right when `invertDirection` is true).
struct ResizeHandle: View {
    @Binding var width: Double
    var range: ClosedRange<Double>
    var islandGap = false
    var invertDirection = false
    var onEnd: () -> Void = {}
    @State private var startWidth: Double?

    var body: some View {
        DividerGrip(axis: .columns, islandGap: islandGap) { translation in
            guard let translation else {
                startWidth = nil
                onEnd()
                return
            }
            let base = startWidth ?? width
            if startWidth == nil { startWidth = width }
            let delta = invertDirection ? -translation : translation
            width = min(range.upperBound, max(range.lowerBound, base + delta))
        }
    }
}

/// A draggable divider that sets the height of the panel below it.
struct HorizontalResizeHandle: View {
    @Binding var height: Double
    var range: ClosedRange<Double>
    var islandGap = false
    var onEnd: () -> Void = {}
    @State private var startHeight: Double?

    var body: some View {
        DividerGrip(axis: .rows, color: .difHairline, islandGap: islandGap) { translation in
            guard let translation else {
                startHeight = nil
                onEnd()
                return
            }
            let base = startHeight ?? height
            if startHeight == nil { startHeight = height }
            height = min(range.upperBound, max(range.lowerBound, base - translation))
        }
    }
}

/// Section caption used above lists.
struct SectionLabel: View {
    var text: String
    var body: some View {
        Text(text.uppercased())
            .font(.ui(size: 10.5, weight: .semibold))
            .kerning(0.6)
            .foregroundStyle(Color.difText3)
    }
}

private struct PopupPanel: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    var cornerRadius: CGFloat = 14

    private var glassTint: Color {
        colorScheme == .dark
            ? Color(NSColor(hex: 0x16181D, alpha: 0.66))
            : Color.white.opacity(0.76)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if !panelLiquidGlass {
            content
                .background(Color.difElevated)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difHairline, lineWidth: 1))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.18), radius: 24, y: 10)
        } else if #available(macOS 26.0, *) {
            content
                .clipShape(shape)
                .glassEffect(.regular.tint(glassTint), in: shape)
                .glassExteriorShadow(
                    in: shape,
                    color: .black.opacity(colorScheme == .dark ? 0.50 : 0.18),
                    radius: 28,
                    y: 12
                )
        } else {
            content
                .background(VisualEffect(material: .popover, blending: .withinWindow))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difHairline, lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 30, y: 14)
        }
    }
}

/// Edge where a popover bubble's pointing beak attaches.
enum AlmaPopoverArrowEdge: Sendable, Equatable {
    case top
    case bottom
}

/// Native-style macOS popover bubble contour with a rounded-tip pointing arrow seamlessly fused to the top or bottom edge.
struct AlmaPopoverBubbleShape: InsettableShape, Sendable {
    var cornerRadius: CGFloat = 13
    var arrowWidth: CGFloat = 20
    var arrowHeight: CGFloat = 8
    var arrowEdge: AlmaPopoverArrowEdge = .bottom
    /// Horizontal offset of the arrow tip from the shape's leading edge. Defaults to horizontal center when `nil`.
    var arrowCenterX: CGFloat? = nil
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> AlmaPopoverBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard r.width > 4, r.height > 4 else { return Path() }

        let cr = min(max(2, cornerRadius - insetAmount), min(r.width, r.height) * 0.45)
        let ah = min(max(0, arrowHeight), max(0, r.height - cr * 2 - 2))
        let bodyRect = CGRect(
            x: r.minX,
            y: r.minY + (arrowEdge == .top ? ah : 0),
            width: r.width,
            height: max(cr * 2, r.height - ah)
        )

        let hw = min(arrowWidth * 0.5, max(0, (bodyRect.width - cr * 2 - 4) * 0.5))
        let minAx = bodyRect.minX + cr + hw + 2
        let maxAx = bodyRect.maxX - cr - hw - 2
        let rawAx = arrowCenterX.map { rect.minX + $0 } ?? bodyRect.midX
        let ax = minAx <= maxAx ? min(maxAx, max(minAx, rawAx)) : bodyRect.midX
        let drawArrow = ah > 0.5 && hw > 3 && minAx <= maxAx

        var path = Path()
        path.move(to: CGPoint(x: bodyRect.minX + cr, y: bodyRect.minY))

        if arrowEdge == .top, drawArrow {
            let baseY = bodyRect.minY
            let tipY = r.minY
            path.addLine(to: CGPoint(x: ax - hw, y: baseY))
            path.addCurve(
                to: CGPoint(x: ax - 2.6, y: tipY + 1.6),
                control1: CGPoint(x: ax - hw * 0.52, y: baseY),
                control2: CGPoint(x: ax - 4.8, y: tipY + 3.8)
            )
            path.addQuadCurve(
                to: CGPoint(x: ax + 2.6, y: tipY + 1.6),
                control: CGPoint(x: ax, y: tipY - 0.8)
            )
            path.addCurve(
                to: CGPoint(x: ax + hw, y: baseY),
                control1: CGPoint(x: ax + 4.8, y: tipY + 3.8),
                control2: CGPoint(x: ax + hw * 0.52, y: baseY)
            )
        }

        path.addLine(to: CGPoint(x: bodyRect.maxX - cr, y: bodyRect.minY))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - cr, y: bodyRect.minY + cr),
            radius: cr,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY - cr))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - cr, y: bodyRect.maxY - cr),
            radius: cr,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )

        if arrowEdge == .bottom, drawArrow {
            let baseY = bodyRect.maxY
            let tipY = r.maxY
            path.addLine(to: CGPoint(x: ax + hw, y: baseY))
            path.addCurve(
                to: CGPoint(x: ax + 2.6, y: tipY - 1.6),
                control1: CGPoint(x: ax + hw * 0.52, y: baseY),
                control2: CGPoint(x: ax + 4.8, y: tipY - 3.8)
            )
            path.addQuadCurve(
                to: CGPoint(x: ax - 2.6, y: tipY - 1.6),
                control: CGPoint(x: ax, y: tipY + 0.8)
            )
            path.addCurve(
                to: CGPoint(x: ax - hw, y: baseY),
                control1: CGPoint(x: ax - 4.8, y: tipY - 3.8),
                control2: CGPoint(x: ax - hw * 0.52, y: baseY)
            )
        }

        path.addLine(to: CGPoint(x: bodyRect.minX + cr, y: bodyRect.maxY))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + cr, y: bodyRect.maxY - cr),
            radius: cr,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.minX, y: bodyRect.minY + cr))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + cr, y: bodyRect.minY + cr),
            radius: cr,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

private struct PopoverBubblePanel: ViewModifier {
    var cornerRadius: CGFloat = 13
    var arrowWidth: CGFloat = 20
    var arrowHeight: CGFloat = 8
    var arrowEdge: AlmaPopoverArrowEdge = .bottom
    var arrowCenterX: CGFloat? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass

    private var glassTint: Color {
        colorScheme == .dark
            ? Color(NSColor(hex: 0x16181D, alpha: 0.70))
            : Color.white.opacity(0.80)
    }

    func body(content: Content) -> some View {
        let shape = AlmaPopoverBubbleShape(
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth,
            arrowHeight: arrowHeight,
            arrowEdge: arrowEdge,
            arrowCenterX: arrowCenterX
        )
        let borderColor = colorScheme == .dark
            ? Color.white.opacity(0.16)
            : Color.black.opacity(0.11)
        if !panelLiquidGlass {
            content
                .background(shape.fill(Color.difElevated))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difHairline, lineWidth: 1))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.38 : 0.16), radius: 18, y: 8)
        } else if #available(macOS 26.0, *) {
            content
                .clipShape(shape)
                .glassEffect(.regular.tint(glassTint), in: shape)
                .overlay(shape.strokeBorder(borderColor, lineWidth: 0.8))
                .glassExteriorShadow(
                    in: shape,
                    color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18),
                    radius: 22,
                    y: 10
                )
        } else {
            content
                .background(VisualEffect(material: .popover, blending: .withinWindow))
                .clipShape(shape)
                .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
                .shadow(color: .black.opacity(0.32), radius: 22, y: 10)
        }
    }
}

private struct GlassCapsule: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass

    private var glassTint: Color {
        colorScheme == .dark
            ? Color(NSColor(hex: 0x181A20, alpha: 0.68))
            : Color.white.opacity(0.78)
    }

    func body(content: Content) -> some View {
        if !panelLiquidGlass {
            content
                .background(Capsule().fill(Color.difElevated).shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.16), radius: 12, y: 4))
                .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            content
                .clipShape(Capsule())
                .glassEffect(.regular.tint(glassTint), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.difIslandBorder, lineWidth: 0.75))
        } else {
            content
                .background(Capsule().fill(Color.difElevated).shadow(color: .black.opacity(0.3), radius: 12, y: 4))
                .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 1))
        }
    }
}

enum GlassControlRole {
    case neutral
    case accent
    case prominent
    case destructive
    case hover
    case tinted(Color)
}

private struct LiquidGlassControl<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var liquidGlassEnabled
    var role: GlassControlRole
    var shape: S
    var isVisible: Bool = true
    var interactive: Bool = true

    private var fallbackFill: Color {
        let dark = colorScheme == .dark
        switch role {
        case .accent, .prominent:
            return dark ? Color.difAccent.opacity(0.24) : Color.difAccent.opacity(0.14)
        case .destructive:
            return Color.difRemoved.opacity(dark ? 0.22 : 0.12)
        case .tinted(let tint):
            return tint.opacity(dark ? 0.22 : 0.14)
        case .neutral, .hover:
            return dark ? Color.white.opacity(0.10) : Color.white.opacity(0.92)
        }
    }

    private var fallbackBorder: Color {
        let dark = colorScheme == .dark
        switch role {
        case .accent, .prominent:
            return Color.difAccent.opacity(dark ? 0.42 : 0.32)
        case .destructive:
            return Color.difRemoved.opacity(dark ? 0.42 : 0.30)
        case .tinted(let tint):
            return tint.opacity(dark ? 0.40 : 0.30)
        case .neutral, .hover:
            return dark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), liquidGlassEnabled {
            if isVisible {
                // Pure untinted Liquid Glass for visible buttons and interactive controls.
                let glass = interactive ? Glass.regular.interactive() : Glass.regular
                content
                    .contentShape(shape)
                    .glassEffect(glass, in: shape)
            } else {
                // Avoid attaching a dormant `.glassEffect(.identity)` layer while hidden or unhovered.
                content
                    .contentShape(shape)
            }
        } else {
            content
                .background(shape.fill(isVisible ? fallbackFill : Color.clear))
                .overlay(shape.strokeBorder(isVisible ? fallbackBorder : Color.clear, lineWidth: 0.75))
                .contentShape(shape)
        }
    }
}

private struct GlassRecessedTrack<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    var shape: S

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark
        if !panelLiquidGlass {
            content
                .background(shape.fill(dark ? Color.black.opacity(0.24) : Color.difHover))
                .overlay(shape.strokeBorder(Color.difHairline, lineWidth: 0.75))
        } else {
            content
                .background(shape.fill(dark ? Color.black.opacity(0.22) : Color.black.opacity(0.045)))
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: dark
                                ? [Color.white.opacity(0.07), Color.white.opacity(0.12)]
                                : [Color.black.opacity(0.08), Color.white.opacity(0.55)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )
        }
    }
}

/// Batches adjacent Liquid Glass controls on macOS 26+ so they share passes and morph cleanly.
struct GlassGroup<Content: View>: View {
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    var spacing: CGFloat = 6
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *), panelLiquidGlass {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Pure Liquid Glass segmented switcher with a single sliding capsule thumb and no hover-spawned buttons.
struct GlassSegmentedControl<Value: Hashable, OptionLabel: View>: View {
    struct Option: Identifiable {
        let value: Value
        let help: String?
        let label: (Bool, Bool) -> OptionLabel
        var id: Value { value }

        init(_ value: Value, help: String? = nil, @ViewBuilder label: @escaping (_ isSelected: Bool, _ isHovering: Bool) -> OptionLabel) {
            self.value = value
            self.help = help
            self.label = label
        }
    }

    let options: [Option]
    let selection: Value
    var equalWidth: Bool = true
    var trackPadding: CGFloat = 2.5
    var spacing: CGFloat = 2
    var externalNamespace: Namespace.ID? = nil
    var hoverTooltipDelay: Duration? = nil
    let onSelect: (Value) -> Void

    @Namespace private var localNamespace
    @State private var hoveredValue: Value?

    private var activeNamespace: Namespace.ID { externalNamespace ?? localNamespace }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(options) { option in
                let isSelected = option.value == selection
                let isHovering = hoveredValue == option.value
                Button {
                    guard !isSelected else { return }
                    withAnimation(.spring(duration: 0.28, bounce: 0.14)) {
                        onSelect(option.value)
                    }
                } label: {
                    option.label(isSelected, isHovering)
                        .frame(maxWidth: equalWidth ? .infinity : nil)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        hoveredValue = option.value
                    } else if hoveredValue == option.value {
                        hoveredValue = nil
                    }
                }
                .modifier(OptionalDelayedHoverTooltipModifier(text: option.help, delay: hoverTooltipDelay, useDifHelpFallback: true))
                .matchedGeometryEffect(id: option.value, in: activeNamespace, isSource: true)
            }
        }
        .background {
            if options.contains(where: { $0.value == selection }) {
                Capsule()
                    .fill(Color.clear)
                    .liquidGlassControl(.neutral, in: Capsule())
                    .matchedGeometryEffect(id: selection, in: activeNamespace, properties: .frame, isSource: false)
            }
        }
        .padding(trackPadding)
        .glassRecessed(in: Capsule())
        .animation(.spring(duration: 0.28, bounce: 0.14), value: selection)
    }
}

/// Convenience text-only segmented picker matching the pure Liquid Glass switcher style.
struct GlassTextSegmentedPicker<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var equalWidth: Bool = true
    var fontSize: CGFloat = 12
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 4.5
    var helps: [Value: String] = [:]

    var body: some View {
        GlassSegmentedControl(
            options: options.map { item in
                .init(item.value, help: helps[item.value]) { isSelected, isHovering in
                    Text(item.title)
                        .font(.ui(size: fontSize, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.difText : (isHovering ? Color.difText : Color.difText2))
                        .lineLimit(1)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, verticalPadding)
                }
            },
            selection: selection,
            equalWidth: equalWidth,
            onSelect: { selection = $0 }
        )
    }
}

/// Draws a shape-matched drop shadow strictly outside `shape` so translucent `.glassEffect` surfaces
/// never acquire a rectangular `CALayer` shadow from unmasked `SDFLayer`/`CABackdropLayer` bounds
/// and never darken inside the glass interior.
private struct GlassExteriorShadowModifier<S: Shape & Sendable>: ViewModifier {
    let shape: S
    let color: Color
    let radius: CGFloat
    var x: CGFloat = 0
    var y: CGFloat = 0
    var isVisible: Bool = true

    func body(content: Content) -> some View {
        let pad = radius * 3 + max(abs(x), abs(y))
        content.background {
            if isVisible && radius > 0 {
                shape
                    .fill(Color.black)
                    .shadow(color: color, radius: radius, x: x, y: y)
                    .padding(pad)
                    .mask {
                        Canvas { ctx, size in
                            let outer = CGRect(origin: .zero, size: size)
                            let inner = outer.insetBy(dx: pad, dy: pad)
                            guard inner.width > 0, inner.height > 0 else { return }
                            var path = Path(outer)
                            path.addPath(shape.path(in: inner))
                            ctx.fill(path, with: .color(.white), style: FillStyle(eoFill: true))
                        }
                    }
                    .padding(-pad)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    /// Renders a rounded/contoured drop shadow strictly outside `shape`, safe for `.glassEffect` layers.
    func glassExteriorShadow<S: Shape & Sendable>(
        in shape: S,
        color: Color,
        radius: CGFloat,
        x: CGFloat = 0,
        y: CGFloat = 0,
        isVisible: Bool = true
    ) -> some View {
        modifier(GlassExteriorShadowModifier(
            shape: shape,
            color: color,
            radius: radius,
            x: x,
            y: y,
            isVisible: isVisible
        ))
    }

    /// The floating-panel look shared by every popup.
    func popupPanel(cornerRadius: CGFloat = 14) -> some View {
        modifier(PopupPanel(cornerRadius: cornerRadius))
    }

    /// Liquid Glass popover bubble with a rounded-tip pointing arrow matching native macOS popovers.
    func popoverBubblePanel(
        cornerRadius: CGFloat = 13,
        arrowWidth: CGFloat = 20,
        arrowHeight: CGFloat = 8,
        arrowEdge: AlmaPopoverArrowEdge = .bottom,
        arrowCenterX: CGFloat? = nil
    ) -> some View {
        modifier(PopoverBubblePanel(
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth,
            arrowHeight: arrowHeight,
            arrowEdge: arrowEdge,
            arrowCenterX: arrowCenterX
        ))
    }

    /// Floating glass pill used for transient toasts.
    func glassCapsule() -> some View {
        modifier(GlassCapsule())
    }
}

/// Shared auto-dismissing toast capsule with a bottom progress bar that smoothly shrinks to 0
/// over `duration` seconds. Callers should attach `.id(toastID)` on this view so consecutive
/// toasts always recreate fresh state and restart the countdown bar from full width.
struct AutoDismissToastCapsule: View {
    let message: String
    let action: ToastAction?
    let duration: TimeInterval
    var fontSize: CGFloat = 12.5
    var verticalPadding: CGFloat = 8
    let onDismiss: () -> Void

    @State private var remainingFraction: CGFloat = 1.0
    @State private var isHovering: Bool = false

    @ViewBuilder
    private var pillBody: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.ui(size: fontSize, weight: .medium))
                .foregroundStyle(Color.difText)
                .lineLimit(2)
            if let action {
                if action.triggersOnBodyTap {
                    Text(action.title)
                        .font(.ui(size: fontSize, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                } else {
                    Button {
                        onDismiss()
                        action.handler()
                    } label: {
                        Text(action.title)
                            .font(.ui(size: fontSize, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .difHelp(action.title)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, verticalPadding)
        .padding(.bottom, verticalPadding + 2)
        .overlay(alignment: .bottomLeading) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.difHairline.opacity(0.32))
                    Rectangle()
                        .fill(Color.difAccent.opacity(0.8))
                        .frame(width: geo.size.width)
                        .scaleEffect(x: max(0, min(1, remainingFraction)), y: 1, anchor: .leading)
                }
            }
            .frame(height: 2.5)
            .allowsHitTesting(false)
        }
        .clipShape(Capsule())
        .glassCapsule()
        .contentShape(Capsule())
        .onAppear {
            withAnimation(.linear(duration: max(0.1, duration))) {
                remainingFraction = 0.0
            }
        }
    }

    var body: some View {
        if let action, action.triggersOnBodyTap {
            Button {
                onDismiss()
                action.handler()
            } label: {
                pillBody
            }
            .buttonStyle(.plain)
            .difHelp(action.title)
            .onHover { hovering in
                guard hovering != isHovering else { return }
                isHovering = hovering
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onDisappear {
                if isHovering {
                    isHovering = false
                    NSCursor.pop()
                }
            }
            .allowsHitTesting(true)
        } else {
            pillBody
                // Only a toast with an interactive action takes clicks; a plain one never gets in the way.
                .allowsHitTesting(action != nil)
        }
    }
}

extension View {

    /// Interactive pure Liquid Glass surface for buttons, tabs, toggles, and chips (no background tint).
    func liquidGlassControl<S: InsettableShape>(
        _ role: GlassControlRole = .neutral,
        in shape: S = Capsule(),
        isVisible: Bool = true,
        interactive: Bool = true
    ) -> some View {
        modifier(LiquidGlassControl(role: role, shape: shape, isVisible: isVisible, interactive: interactive))
    }

    /// Convenience rounded-rectangle variant of `liquidGlassControl`.
    func liquidGlassControl(
        cornerRadius: CGFloat,
        role: GlassControlRole = .neutral,
        isVisible: Bool = true,
        interactive: Bool = true
    ) -> some View {
        modifier(LiquidGlassControl(
            role: role,
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            isVisible: isVisible,
            interactive: interactive
        ))
    }

    /// Subtle recessed glass trough used behind segmented tabs, filter pills, and input fields.
    func glassRecessed<S: InsettableShape>(in shape: S = Capsule()) -> some View {
        modifier(GlassRecessedTrack(shape: shape))
    }

    /// Convenience rounded-rectangle variant of `glassRecessed`.
    func glassRecessed(cornerRadius: CGFloat) -> some View {
        modifier(GlassRecessedTrack(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
    }

    /// Attaches a macOS 26+ Liquid Glass morphing identity when `active` is true.
    @ViewBuilder
    func glassMorphID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID, active: Bool = true) -> some View {
        if #available(macOS 26.0, *), active {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    /// Pure Liquid Glass capsule for selected tab items only (no hover-spawned button).
    func glassTabBackground<ID: Hashable & Sendable>(
        isSelected: Bool,
        hovering: Bool = false,
        role: GlassControlRole = .neutral,
        id: ID,
        in namespace: Namespace.ID?
    ) -> some View {
        let _ = hovering
        return self.liquidGlassControl(role, in: Capsule(), isVisible: isSelected)
    }

    /// Isolates SwiftUI `.popover` contents from nested Liquid Glass controls: native macOS popovers
    /// already render on a Liquid Glass surface, so nested `.glassEffect(.regular.interactive())` is
    /// disabled inside popovers to prevent `FlexCoreInteractionModifier` layout/presentation lockups.
    @ViewBuilder
    func nativePopoverContent(clearBackground: Bool = false) -> some View {
        if clearBackground, #available(macOS 15.0, *) {
            self
                .environment(\.panelLiquidGlassEnabled, false)
                .presentationBackground(.clear)
        } else {
            self
                .environment(\.panelLiquidGlassEnabled, false)
        }
    }

    /// Attaches a floating Liquid Glass hover tooltip across SwiftUI buttons, `Menu` controls,
    /// chips, and Liquid Glass surfaces where native SwiftUI `.help` is suppressed.
    @ViewBuilder
    func difHelp(_ text: String?, delay: Duration = .milliseconds(650)) -> some View {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            self
        } else {
            self.delayedHoverTooltip(trimmed, delay: delay)
        }
    }

    /// Shows a non-activating floating description pill after hovering continuously for `delay`.
    @ViewBuilder
    func delayedHoverTooltip(_ text: String?, delay: Duration = .seconds(2)) -> some View {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            self
        } else {
            self.modifier(DelayedHoverTooltipModifier(text: trimmed, delay: delay))
        }
    }
}

private struct OptionalDelayedHoverTooltipModifier: ViewModifier {
    let text: String?
    let delay: Duration?
    var useDifHelpFallback: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        let _ = useDifHelpFallback
        if let delay {
            content.delayedHoverTooltip(text, delay: delay)
        } else {
            content.difHelp(text)
        }
    }
}

private struct DelayedHoverTooltipModifier: ViewModifier {
    let text: String
    let delay: Duration

    @Environment(\.almaScrollInteractionGate) private var scrollGate
    @State private var ownerID = UUID()
    @State private var anchorBox = AnchorBox()
    @State private var hoverTask: Task<Void, Never>?

    private final class AnchorBox {
        weak var view: NSView?
    }

    func body(content: Content) -> some View {
        content
            .background(DelayedHoverTooltipAnchorView(box: anchorBox))
            .onHover { hovering in
                if hovering {
                    if scrollGate?.isScrollActive == true || AlmaScrollInteractionGate.isAnyTimelineScrolling {
                        if let task = hoverTask {
                            task.cancel()
                            hoverTask = nil
                        }
                        return
                    }
                    hoverTask?.cancel()
                    let currentOwner = ownerID
                    let currentText = text
                    let currentDelay = delay
                    let box = anchorBox
                    let gate = scrollGate
                    hoverTask = Task { @MainActor in
                        try? await Task.sleep(for: currentDelay)
                        guard !Task.isCancelled else { return }
                        guard NSApp.isActive,
                              NSEvent.pressedMouseButtons == 0,
                              RunLoop.main.currentMode != .eventTracking,
                              gate?.isScrollActive != true,
                              !AlmaScrollInteractionGate.isAnyTimelineScrolling,
                              let view = box.view,
                              let window = view.window,
                              window.isVisible,
                              !DelayedHoverTooltipPresenter.shared.hasActiveTransientPopup(for: window),
                              !view.isHiddenOrHasHiddenAncestor,
                              !view.visibleRect.isEmpty else { return }
                        let rectInWindow = view.convert(view.bounds, to: nil)
                        let screenRect = window.convertToScreen(rectInWindow)
                        DelayedHoverTooltipPresenter.shared.show(
                            text: currentText,
                            anchorScreenRect: screenRect,
                            ownerID: currentOwner,
                            parentWindow: window
                        )
                    }
                } else {
                    let hadHoverTask = hoverTask != nil
                    if hadHoverTask {
                        hoverTask?.cancel()
                        hoverTask = nil
                    }
                    if hadHoverTask || DelayedHoverTooltipPresenter.shared.isShowing(ownerID: ownerID) {
                        DelayedHoverTooltipPresenter.shared.hide(ownerID: ownerID)
                    }
                }
            }
            .onChange(of: text) { _, _ in
                if let task = hoverTask {
                    task.cancel()
                    hoverTask = nil
                }
                if DelayedHoverTooltipPresenter.shared.isShowing(ownerID: ownerID) {
                    DelayedHoverTooltipPresenter.shared.hide(ownerID: ownerID)
                }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    if let task = hoverTask {
                        task.cancel()
                        hoverTask = nil
                    }
                    if DelayedHoverTooltipPresenter.shared.isShowing(ownerID: ownerID) {
                        DelayedHoverTooltipPresenter.shared.hide(ownerID: ownerID)
                    }
                }
            )
            .onDisappear {
                if let task = hoverTask {
                    task.cancel()
                    hoverTask = nil
                }
                if DelayedHoverTooltipPresenter.shared.isShowing(ownerID: ownerID) {
                    DelayedHoverTooltipPresenter.shared.hide(ownerID: ownerID)
                }
            }
    }

    private struct DelayedHoverTooltipAnchorView: NSViewRepresentable {
        let box: AnchorBox

        func makeNSView(context: Context) -> AnchorNSView {
            let view = AnchorNSView()
            box.view = view
            return view
        }

        func updateNSView(_ nsView: AnchorNSView, context: Context) {
            box.view = nsView
        }

        final class AnchorNSView: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}

private struct DelayedHoverTooltipPillView: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String

    var body: some View {
        let dark = colorScheme == .dark
        Text(text)
            .font(.ui(size: 11, weight: .medium))
            .foregroundStyle(Color.difText)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 280)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(dark ? Color(NSColor(hex: 0x242730, alpha: 0.94)) : Color(NSColor(hex: 0xFFFFFF, alpha: 0.96)))
            )
            .overlay(
                Capsule()
                    .strokeBorder(dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10), lineWidth: 0.75)
            )
            .padding(2)
    }
}

@MainActor
final class DelayedHoverTooltipPresenter {
    static let shared = DelayedHoverTooltipPresenter()

    private var panel: NSPanel?
    private var currentOwnerID: UUID?
    private var notificationObservers: [NSObjectProtocol] = []
    private var interactionMonitor: Any?

    /// Filters out transparent, zero-sized, or click-through helper windows so only genuine
    /// interactive popovers/menus suppress floating hover tooltips.
    static func isBlockingTransientWindow(_ window: NSWindow, ignoring tooltipPanel: NSPanel?) -> Bool {
        guard window !== tooltipPanel,
              window.isVisible,
              window.alphaValue > 0.01,
              !window.frame.isEmpty,
              !window.ignoresMouseEvents else {
            return false
        }
        return true
    }

    /// Returns `true` when `parentWindow` currently owns a visible sheet, popover, or menu popup window,
    /// preventing floating hover tooltips from ordering front over active transient UI.
    func hasActiveTransientPopup(for parentWindow: NSWindow) -> Bool {
        if parentWindow.attachedSheet != nil {
            return true
        }
        if let children = parentWindow.childWindows,
           children.contains(where: { Self.isBlockingTransientWindow($0, ignoring: panel) }) {
            return true
        }
        return NSApp.windows.contains { win in
            win !== parentWindow
                && win.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                && Self.isBlockingTransientWindow(win, ignoring: panel)
        }
    }

    func show(text: String, anchorScreenRect: NSRect, ownerID: UUID, parentWindow: NSWindow) {
        guard !hasActiveTransientPopup(for: parentWindow) else {
            hide(ownerID: ownerID)
            return
        }
        currentOwnerID = ownerID
        installDismissObservers(for: parentWindow)

        let hosting = NSHostingView(rootView: DelayedHoverTooltipPillView(text: text))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        let fitting = hosting.fittingSize
        let size = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))

        let targetPanel: NSPanel
        if let existing = panel {
            targetPanel = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isFloatingPanel = true
            created.level = .statusBar
            created.backgroundColor = .clear
            created.isOpaque = false
            created.hasShadow = true
            created.ignoresMouseEvents = true
            created.hidesOnDeactivate = true
            created.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            panel = created
            targetPanel = created
        }

        targetPanel.level = NSWindow.Level(rawValue: max(NSWindow.Level.statusBar.rawValue, parentWindow.level.rawValue + 1))
        targetPanel.contentView = hosting
        targetPanel.setContentSize(size)

        let screenFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let preferredX = anchorScreenRect.midX - size.width / 2
        let clampedX = min(max(preferredX, screenFrame.minX + 6), screenFrame.maxX - size.width - 6)
        let preferredY = anchorScreenRect.minY - size.height - 2
        let finalY: CGFloat = preferredY >= screenFrame.minY + 6
            ? preferredY
            : anchorScreenRect.maxY + 2

        targetPanel.setFrameOrigin(NSPoint(x: round(clampedX), y: round(finalY)))
        targetPanel.invalidateShadow()
        targetPanel.alphaValue = 0
        targetPanel.orderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            targetPanel.animator().alphaValue = 1
        }
    }

    func isShowing(ownerID: UUID) -> Bool {
        currentOwnerID == ownerID
    }

    func hide(ownerID: UUID? = nil) {
        if let ownerID, currentOwnerID != ownerID { return }
        currentOwnerID = nil
        removeDismissObservers()
        panel?.orderOut(nil)
    }

    func hideAll() {
        guard currentOwnerID != nil
                || !notificationObservers.isEmpty
                || interactionMonitor != nil
                || panel?.isVisible == true else {
            return
        }
        currentOwnerID = nil
        removeDismissObservers()
        panel?.orderOut(nil)
    }

    private func installDismissObservers(for parentWindow: NSWindow) {
        removeDismissObservers()
        let nc = NotificationCenter.default
        let dismiss: @Sendable (Notification) -> Void = { _ in
            Task { @MainActor in
                DelayedHoverTooltipPresenter.shared.hide()
            }
        }
        notificationObservers = [
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: dismiss),
            nc.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main, using: dismiss),
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: parentWindow, queue: .main, using: dismiss),
            nc.addObserver(forName: NSWindow.willCloseNotification, object: parentWindow, queue: .main, using: dismiss),
            nc.addObserver(forName: NSWindow.willMiniaturizeNotification, object: parentWindow, queue: .main, using: dismiss),
            nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: nil, queue: .main, using: dismiss),
        ]
        interactionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { event in
            MainActor.assumeIsolated {
                DelayedHoverTooltipPresenter.shared.hide()
            }
            return event
        }
    }

    private func removeDismissObservers() {
        if !notificationObservers.isEmpty {
            let nc = NotificationCenter.default
            for observer in notificationObservers {
                nc.removeObserver(observer)
            }
            notificationObservers.removeAll()
        }
        if let monitor = interactionMonitor {
            NSEvent.removeMonitor(monitor)
            interactionMonitor = nil
        }
    }
}
