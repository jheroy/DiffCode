import AppKit
import Foundation
import SwiftTerm
import WebKit

/// Keyboard navigation actions shared by Markdown preview and Agent timeline scroll views.
enum AlmaScrollKeyAction: Equatable, Sendable {
    case lineDown
    case lineUp
    case scrollLeft
    case scrollRight
    case pageDown
    case pageUp
    case halfPageDown
    case halfPageUp
    case jumpToTop
    case jumpToBottom
    case nextTimelineNode
    case previousTimelineNode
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
        now: CFTimeInterval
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
        if keyCode == 49 || rawChars == " " {
            pendingGAt = nil
            if mods.isEmpty {
                return .action(.pageDown)
            }
            if mods == .shift {
                return .action(.pageUp)
            }
            return .none
        }

        // hjkl -> line/horizontal scroll
        if mods.isEmpty {
            switch lowerChars {
            case "j":
                pendingGAt = nil
                return .action(.lineDown)
            case "k":
                pendingGAt = nil
                return .action(.lineUp)
            case "h":
                pendingGAt = nil
                return .action(.scrollLeft)
            case "l":
                pendingGAt = nil
                return .action(.scrollRight)
            default:
                break
            }
        }

        // G (Shift + g) -> jump to bottom; J / K (Shift + j/k) -> adjacent timeline node
        if mods == .shift {
            switch lowerChars {
            case "g":
                pendingGAt = nil
                return .action(.jumpToBottom)
            case "j":
                pendingGAt = nil
                return .action(.nextTimelineNode)
            case "k":
                pendingGAt = nil
                return .action(.previousTimelineNode)
            default:
                break
            }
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
    static let lineStep: CGFloat = 68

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
        case .lineDown:
            return lineStep
        case .lineUp:
            return -lineStep
        case .pageDown:
            return fullPage
        case .pageUp:
            return -fullPage
        case .halfPageDown:
            return halfPage
        case .halfPageUp:
            return -halfPage
        case .scrollLeft, .scrollRight, .jumpToTop, .jumpToBottom, .nextTimelineNode, .previousTimelineNode:
            return 0
        }
    }

    static func horizontalDelta(for action: AlmaScrollKeyAction) -> CGFloat {
        switch action {
        case .scrollLeft:
            return -lineStep
        case .scrollRight:
            return lineStep
        case .lineDown, .lineUp, .pageDown, .pageUp, .halfPageDown, .halfPageUp, .jumpToTop, .jumpToBottom, .nextTimelineNode, .previousTimelineNode:
            return 0
        }
    }

    @MainActor
    static func isForeignInteractiveResponder(_ responder: NSResponder?) -> Bool {
        if let textView = responder as? NSTextView, textView.isEditable {
            return true
        }
        return responder is CodeCanvasView || responder is TerminalView
    }

    @MainActor
    static func canHandleScrollShortcut(
        for scrollView: NSScrollView,
        in window: NSWindow,
        event: NSEvent,
        allowWhenNeutral: Bool
    ) -> Bool {
        canHandleScrollShortcut(
            forTargetView: scrollView,
            in: window,
            event: event,
            allowWhenNeutral: allowWhenNeutral
        )
    }

    @MainActor
    static func canHandleScrollShortcut(
        forTargetView targetView: NSView,
        in window: NSWindow,
        event: NSEvent,
        allowWhenNeutral: Bool
    ) -> Bool {
        guard !targetView.isHiddenOrHasHiddenAncestor,
              targetView.window === window,
              event.window === window,
              window.isKeyWindow || NSApp.keyWindow === window,
              window.attachedSheet == nil else {
            return false
        }

        let responder = window.firstResponder
        if (responder as? NSTextInputClient)?.hasMarkedText() == true {
            return false
        }
        if isForeignInteractiveResponder(responder) {
            return false
        }

        if let responderView = responder as? NSView {
            if responderView.isDescendant(of: targetView) {
                return true
            }
            // Yield if focus is explicitly inside another scrollable pane (e.g. side-by-side chat vs markdown).
            if let otherPane = enclosingVisibleScrollPane(for: responderView),
               otherPane !== targetView {
                return false
            }
        }

        // Neutral firstResponder (window, SwiftUI hosting view, or toolbar control):
        // prefer the pane under the mouse pointer if it is inside a scrollable pane.
        let mouseInWindow = window.mouseLocationOutsideOfEventStream
        let pointInTarget = targetView.convert(mouseInWindow, from: nil)
        if targetView.bounds.contains(pointInTarget) {
            return true
        }
        if let hitView = window.contentView?.hitTest(mouseInWindow),
           let hitPane = enclosingVisibleScrollPane(for: hitView),
           hitPane !== targetView {
            return false
        }
        return allowWhenNeutral
    }

    @MainActor
    private static func enclosingVisibleScrollPane(for view: NSView) -> NSView? {
        var current: NSView? = view
        while let node = current {
            if (node is NSScrollView || node is WKWebView), !node.isHiddenOrHasHiddenAncestor {
                return node
            }
            current = node.superview
        }
        return nil
    }
}
