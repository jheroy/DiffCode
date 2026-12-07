import AppKit
import Foundation
import SwiftTerm

/// Keyboard navigation actions shared by Markdown preview and Agent timeline scroll views.
enum AlmaScrollKeyAction: Equatable, Sendable {
    case pageDown
    case pageUp
    case halfPageDown
    case halfPageUp
    case jumpToTop
    case jumpToBottom
}

/// Result of parsing a key-down event for Markdown preview navigation.
enum AlmaMarkdownKeyParseResult: Equatable, Sendable {
    case action(AlmaScrollKeyAction)
    case pendingGPrefix
    case none
}

/// Tracks multi-key `gg` prefix state with a short timeout.
struct AlmaGGKeySequenceState: Sendable {
    var pendingGAt: CFTimeInterval?
    var timeout: CFTimeInterval = 1.0

    mutating func reset() {
        pendingGAt = nil
    }

    mutating func handleKey(
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        now: CFTimeInterval,
        allowSpacePaging: Bool = true
    ) -> AlmaMarkdownKeyParseResult {
        if let ctrlAction = AlmaScrollKeyboardSupport.parseCtrlPageAction(
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            modifierFlags: modifierFlags
        ) {
            pendingGAt = nil
            return .action(ctrlAction)
        }

        let mods = AlmaScrollKeyboardSupport.relevantModifiers(from: modifierFlags)
        let rawChars = charactersIgnoringModifiers ?? ""
        let lowerChars = rawChars.lowercased()

        // Space / Shift-Space
        if allowSpacePaging, keyCode == 49 || rawChars == " " {
            pendingGAt = nil
            if mods.isEmpty {
                return .action(.pageDown)
            }
            if mods == .shift {
                return .action(.pageUp)
            }
            return .none
        }

        // G (Shift + g) -> jump to bottom
        if mods == .shift, lowerChars == "g" {
            pendingGAt = nil
            return .action(.jumpToBottom)
        }

        // gg -> jump to top
        if mods.isEmpty, lowerChars == "g" {
            if let prev = pendingGAt, now - prev <= timeout {
                pendingGAt = nil
                return .action(.jumpToTop)
            }
            pendingGAt = now
            return .pendingGPrefix
        }

        pendingGAt = nil
        return .none
    }
}

/// Shared key parsing, page-delta calculation, and focus/pane disambiguation helpers.
enum AlmaScrollKeyboardSupport {
    static func relevantModifiers(from flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection([.control, .option, .command, .shift])
    }

    static func parseCtrlPageAction(
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> AlmaScrollKeyAction? {
        guard relevantModifiers(from: modifierFlags) == .control else { return nil }
        switch charactersIgnoringModifiers?.lowercased() {
        case "f":
            return .pageDown
        case "b":
            return .pageUp
        case "d":
            return .halfPageDown
        case "u":
            return .halfPageUp
        default:
            return nil
        }
    }

    static func pageDelta(for action: AlmaScrollKeyAction, viewportHeight: CGFloat) -> CGFloat {
        let clampedViewport = max(44, viewportHeight)
        let fullPage = max(44, clampedViewport - 40)
        let halfPage = max(24, (clampedViewport * 0.5).rounded())
        switch action {
        case .pageDown:
            return fullPage
        case .pageUp:
            return -fullPage
        case .halfPageDown:
            return halfPage
        case .halfPageUp:
            return -halfPage
        case .jumpToTop, .jumpToBottom:
            return 0
        }
    }

    @MainActor
    static func canHandleScrollShortcut(
        for scrollView: NSScrollView,
        in window: NSWindow,
        event: NSEvent,
        allowWhenNeutral: Bool
    ) -> Bool {
        guard !scrollView.isHiddenOrHasHiddenAncestor,
              scrollView.window === window,
              event.window === window,
              window.isKeyWindow || NSApp.keyWindow === window,
              window.attachedSheet == nil else {
            return false
        }

        let responder = window.firstResponder
        if (responder as? NSTextInputClient)?.hasMarkedText() == true {
            return false
        }
        if let textView = responder as? NSTextView, textView.isEditable {
            return false
        }
        if responder is CodeCanvasView || responder is TerminalView {
            return false
        }

        if let responderView = responder as? NSView {
            if responderView.isDescendant(of: scrollView) {
                return true
            }
            // Yield if focus is explicitly inside another scrollable pane (e.g. side-by-side chat vs markdown).
            if let otherScrollView = enclosingVisibleScrollView(for: responderView),
               otherScrollView !== scrollView {
                return false
            }
        }

        // Neutral firstResponder (window, SwiftUI hosting view, or toolbar control):
        // prefer the pane under the mouse pointer if it is inside a scrollable pane.
        let mouseInWindow = window.mouseLocationOutsideOfEventStream
        let pointInScroll = scrollView.convert(mouseInWindow, from: nil)
        if scrollView.bounds.contains(pointInScroll) {
            return true
        }
        if let hitView = window.contentView?.hitTest(mouseInWindow),
           let hitScrollView = enclosingVisibleScrollView(for: hitView),
           hitScrollView !== scrollView {
            return false
        }
        return allowWhenNeutral
    }

    @MainActor
    private static func enclosingVisibleScrollView(for view: NSView) -> NSScrollView? {
        var current: NSView? = view
        while let node = current {
            if let sv = node as? NSScrollView, !sv.isHiddenOrHasHiddenAncestor {
                return sv
            }
            current = node.superview
        }
        return nil
    }
}
