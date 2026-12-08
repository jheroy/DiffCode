import AppKit
import XCTest
@testable import DifKit

final class AlmaScrollKeyboardSupportTests: XCTestCase {
    func testCtrlPageActionParsing() {
        XCTAssertEqual(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "f", modifierFlags: .control),
            .pageDown
        )
        XCTAssertEqual(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "b", modifierFlags: .control),
            .pageUp
        )
        XCTAssertEqual(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "d", modifierFlags: .control),
            .halfPageDown
        )
        XCTAssertEqual(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "u", modifierFlags: .control),
            .halfPageUp
        )
        XCTAssertEqual(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "F", modifierFlags: [.control, .capsLock]),
            .pageDown
        )
        XCTAssertNil(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "f", modifierFlags: [.control, .command])
        )
        XCTAssertNil(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "f", modifierFlags: [])
        )
        XCTAssertNil(
            AlmaScrollKeyboardSupport.parseCtrlPageAction(charactersIgnoringModifiers: "a", modifierFlags: .control)
        )
    }

    func testMarkdownGGAndSpaceAndGSequence() {
        var state = AlmaGGKeySequenceState()

        // Space / Shift-Space
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: " ", keyCode: 49, modifierFlags: [], now: 10),
            .action(.pageDown)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: " ", keyCode: 49, modifierFlags: .shift, now: 10.1),
            .action(.pageUp)
        )

        // G -> jumpToBottom
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "G", keyCode: 5, modifierFlags: .shift, now: 11),
            .action(.jumpToBottom)
        )

        // gg within timeout -> jumpToTop
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "g", keyCode: 5, modifierFlags: [], now: 12.0),
            .pendingGPrefix
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "g", keyCode: 5, modifierFlags: [], now: 12.3),
            .action(.jumpToTop)
        )

        // gg expired -> second g starts new prefix
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "g", keyCode: 5, modifierFlags: [], now: 13.0),
            .pendingGPrefix
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "g", keyCode: 5, modifierFlags: [], now: 14.5),
            .pendingGPrefix
        )

        // Intervening key resets prefix
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "x", keyCode: 7, modifierFlags: [], now: 14.7),
            .none
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "g", keyCode: 5, modifierFlags: [], now: 14.8),
            .pendingGPrefix
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "d", keyCode: 2, modifierFlags: .control, now: 14.9),
            .action(.halfPageDown)
        )
        XCTAssertNil(state.pendingGAt)

        // hjkl -> directional scroll; J / K -> timeline node jump
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "h", keyCode: 4, modifierFlags: [], now: 15.0),
            .action(.scrollLeft)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "j", keyCode: 38, modifierFlags: [], now: 15.1),
            .action(.lineDown)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "k", keyCode: 40, modifierFlags: [], now: 15.2),
            .action(.lineUp)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "l", keyCode: 37, modifierFlags: [], now: 15.3),
            .action(.scrollRight)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "J", keyCode: 38, modifierFlags: .shift, now: 15.4),
            .action(.nextTimelineNode)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "K", keyCode: 40, modifierFlags: .shift, now: 15.5),
            .action(.previousTimelineNode)
        )
        XCTAssertEqual(
            state.handleKey(charactersIgnoringModifiers: "j", keyCode: 38, modifierFlags: .command, now: 15.6),
            .none
        )
    }

    func testPageDeltaCalculation() {
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .lineDown, viewportHeight: 600), AlmaScrollKeyboardSupport.lineStep)
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .lineUp, viewportHeight: 600), -AlmaScrollKeyboardSupport.lineStep)
        XCTAssertEqual(AlmaScrollKeyboardSupport.horizontalDelta(for: .scrollLeft), -AlmaScrollKeyboardSupport.lineStep)
        XCTAssertEqual(AlmaScrollKeyboardSupport.horizontalDelta(for: .scrollRight), AlmaScrollKeyboardSupport.lineStep)
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .pageDown, viewportHeight: 600), 560)
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .pageUp, viewportHeight: 600), -560)
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .halfPageDown, viewportHeight: 600), 300)
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .halfPageUp, viewportHeight: 600), -300)
        XCTAssertEqual(AlmaScrollKeyboardSupport.pageDelta(for: .pageDown, viewportHeight: 20), 44)
    }

    @MainActor
    func testFocusAndResponderFiltering() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = root

        let scrollA = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        let docA = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 1200))
        let readOnlyText = NSTextView(frame: NSRect(x: 10, y: 10, width: 200, height: 100))
        readOnlyText.isEditable = false
        docA.addSubview(readOnlyText)
        scrollA.documentView = docA
        root.addSubview(scrollA)

        let editableText = NSTextView(frame: NSRect(x: 320, y: 10, width: 200, height: 100))
        editableText.isEditable = true
        root.addSubview(editableText)

        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .control,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "f",
                charactersIgnoringModifiers: "f",
                isARepeat: false,
                keyCode: 3
            )
        )

        window.makeKeyAndOrderFront(nil)
        if !window.isKeyWindow {
            // Headless test runners may not activate keyWindow status; skip window-key assertion if unavailable.
            return
        }

        window.makeFirstResponder(readOnlyText)
        XCTAssertTrue(
            AlmaScrollKeyboardSupport.canHandleScrollShortcut(
                for: scrollA,
                in: window,
                event: event,
                allowWhenNeutral: true
            )
        )

        window.makeFirstResponder(editableText)
        XCTAssertFalse(
            AlmaScrollKeyboardSupport.canHandleScrollShortcut(
                for: scrollA,
                in: window,
                event: event,
                allowWhenNeutral: true
            )
        )
    }
}
