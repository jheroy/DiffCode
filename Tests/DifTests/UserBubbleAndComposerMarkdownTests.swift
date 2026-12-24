import AppKit
import XCTest
@testable import DifKit

final class UserBubbleAndComposerMarkdownTests: XCTestCase {
    // MARK: - User Bubble Markdown Rendering

    func testUserBubbleMarkdownRendersCommonSyntax() {
        let md = """
        # Title

        **bold** and *italic* and ~~strike~~ and `code`

        - item A
        - [x] done task
        - [ ] todo task

        > quoted note

        ```swift
        let x = 1
        ```
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage
        )
        XCTAssertTrue(html.contains("dif-md tl-user-md"))
        XCTAssertTrue(html.contains("<h1"))
        XCTAssertTrue(html.contains("<strong>bold</strong>"))
        XCTAssertTrue(html.contains("<em>italic</em>"))
        XCTAssertTrue(html.contains("<s>strike</s>"))
        XCTAssertTrue(html.contains("<code class=\"md-inline-code\">code</code>"))
        XCTAssertTrue(html.contains("md-task-box checked"))
        XCTAssertTrue(html.contains("<blockquote>"))
        XCTAssertTrue(html.contains("md-code-card"))
        XCTAssertTrue(html.contains("swift"))
    }

    func testUserBubbleSingleTildeStaysLiteralWhileDoubleTildeStrikes() {
        let md = "about ~10~20 items and ~~removed~~ text"
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage
        )
        XCTAssertTrue(html.contains("~10~20"))
        XCTAssertFalse(html.contains("<s>10</s>"))
        XCTAssertTrue(html.contains("<s>removed</s>"))
    }

    func testUserBubbleEscapesRawHTMLAndCppRustGenericsWhileKeepingRealAutolinks() {
        let md = "Use <div class=\"box\">, std::vector<std::string>, Vec<crate::Foo>, <br>, <https://example.com>, <dev@example.com>"
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage
        )
        XCTAssertTrue(html.contains("&lt;div class=&quot;box&quot;&gt;"))
        XCTAssertTrue(html.contains("std::vector&lt;std::string&gt;"))
        XCTAssertTrue(html.contains("Vec&lt;crate::Foo&gt;"))
        XCTAssertTrue(html.contains("&lt;br&gt;"))
        XCTAssertFalse(html.contains("href=\"std::string\""))
        XCTAssertFalse(html.contains("href=\"crate::Foo\""))
        XCTAssertTrue(html.contains("href=\"https://example.com\""))
        XCTAssertTrue(html.contains("href=\"mailto:dev@example.com\""))
    }

    func testUserBubblePreservesNonSequentialOrderedListNumbers() {
        let md = """
        1. first
        3. third
        5. fifth
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage
        )
        XCTAssertTrue(html.contains("<ol>"))
        XCTAssertTrue(html.contains("<li value=\"3\">third</li>"))
        XCTAssertTrue(html.contains("<li value=\"5\">fifth</li>"))
    }

    func testUserBubblePreservesLeadingWhitespaceWithoutBreakingItalicOrAutolinks() {
        let md = "  _italic_ line\n    https://example.com"
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage
        )
        XCTAssertTrue(html.contains("data-leading-whitespace=\"true\">  </span><em>italic</em>"))
        XCTAssertTrue(html.contains("<br/>"))
        XCTAssertTrue(html.contains("data-leading-whitespace=\"true\">    </span><a href=\"https://example.com\""))
    }

    func testUserBubbleProtectsPathUnderscoresFromItalicizing() {
        let md = "Check a/_build_/file.ts and __init__.py and _italic_"
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage
        )
        XCTAssertTrue(html.contains("a/_build_/file.ts"))
        XCTAssertTrue(html.contains("__init__.py"))
        XCTAssertTrue(html.contains("<em>italic</em>"))
    }

    func testUserBubbleInlineTokenReplacementsStaySafeInTablesAndCodeBlocks() {
        let token = "\u{E022}PILL0\u{E023}"
        let pill = "<button type=\"button\" class=\"tl-img-ref-pill\">#1</button>"
        let rep = AlmaWebMarkdownRenderer.InlineTokenReplacement(html: pill, plainText: "#1")

        let md = """
        | Col | Value |
        | --- | --- |
        | img | \(token) |

        ```text
        ref: \(token)
        ```
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            options: .userMessage,
            inlineTokenReplacements: [token: rep]
        )
        // Table cell displays interactive pill, while data-table-payload uses plain text without breaking quotes
        XCTAssertTrue(html.contains("<td style=\"text-align:left\">\(pill)</td>"))
        XCTAssertTrue(html.contains("data-table-payload=\""))
        XCTAssertFalse(html.contains("&lt;button"))
        // Code card attributes & code body use plain text rather than injecting button HTML
        XCTAssertTrue(html.contains("data-code-source=\"ref: #1\""))
        XCTAssertTrue(html.contains("<code>ref: #1</code>"))
    }

    func testUserBubbleExtractionKeepsStandardFencesAndLeadingIndentAfterStrippingQuotedHeader() {
        let raw = """
        @Sources/App.swift (L10-L12)
          indented body

        ```json
        {"ok": true}
        ```
        """
        let fullPrompt = """
        Selected code from `Sources/App.swift` (L10-L12):
        ```swift
        let quoted = true
        ```
        """
        let extracted = AlmaUserBubbleBlock.extractBubbleContent(
            from: raw,
            fullPrompt: fullPrompt,
            hasAttachments: false
        )
        XCTAssertEqual(extracted.quotedCodeBlocks.count, 1)
        XCTAssertEqual(extracted.bodySegments.count, 1)
        if case .text(let md) = extracted.bodySegments[0] {
            XCTAssertTrue(md.hasPrefix("  indented body"))
            XCTAssertTrue(md.contains("```json"))
        } else {
            XCTFail("Expected indented Markdown text segment")
        }
    }

    // MARK: - Composer Live Rich-Text Markdown Parser & Editing

    func testComposerClosingFenceDoesNotCaptureEnterOrInsertNewFence() {
        let text = "```swift\nlet x = 1\n```"
        let endOfClose = NSRange(location: (text as NSString).length, length: 0)
        XCTAssertFalse(AlmaComposerMarkdownEditing.shouldCapturePlainEnter(in: text, selection: endOfClose))
        XCTAssertNil(AlmaComposerMarkdownEditing.editForNewline(in: text, selection: endOfClose, isPlainEnter: true))
        XCTAssertNil(AlmaComposerMarkdownEditing.editForNewline(in: text, selection: endOfClose, isPlainEnter: false))
    }

    func testComposerOpeningFenceWithoutNewlineDoesNotClearOnBackspace() {
        let text = "```swift"
        let endOfOpen = NSRange(location: (text as NSString).length, length: 0)
        XCTAssertNil(AlmaComposerMarkdownEditing.editForBackspace(in: text, selection: endOfOpen))
    }

    func testComposerCodeFenceAutoCloseAndBodyUnwrapPreservesAttachments() {
        let openOnly = "```swift"
        let sel = NSRange(location: (openOnly as NSString).length, length: 0)
        XCTAssertTrue(AlmaComposerMarkdownEditing.shouldCapturePlainEnter(in: openOnly, selection: sel))
        let openEdit = AlmaComposerMarkdownEditing.editForNewline(in: openOnly, selection: sel, isPlainEnter: true)
        XCTAssertEqual(openEdit?.applying(to: openOnly), "```swift\n\n```")
        XCTAssertEqual(openEdit?.selectionAfter, NSRange(location: 9, length: 0))

        // Unwrapping code block with attachment `\u{FFFC}` only deletes open/close fences
        let withAttachment = "```swift\n\u{FFFC} let a = 1\n```"
        let bodyStart = ("```swift\n" as NSString).length
        let unwrap = AlmaComposerMarkdownEditing.editForBackspace(
            in: withAttachment,
            selection: NSRange(location: bodyStart, length: 0)
        )
        XCTAssertNotNil(unwrap)
        XCTAssertEqual(unwrap?.applying(to: withAttachment), "\u{FFFC} let a = 1")
        // Verify no replacement overlaps the attachment character at `bodyStart`
        for rep in unwrap!.replacements {
            XCTAssertFalse(NSLocationInRange(bodyStart, rep.range))
        }
    }

    func testComposerOrderedListRenumberAndTabIndentPreserveInlineAttachments() {
        let ord = "1. first\n2. \u{FFFC} second\n3. \u{FFFC} third"
        let secondAttachPos = (ord as NSString).range(of: "\u{FFFC}").location
        let ordEdit = AlmaComposerMarkdownEditing.editForNewline(
            in: ord,
            selection: NSRange(location: 8, length: 0),
            isPlainEnter: false
        )
        XCTAssertNotNil(ordEdit)
        XCTAssertEqual(ordEdit?.applying(to: ord), "1. first\n2. \n3. \u{FFFC} second\n4. \u{FFFC} third")
        for rep in ordEdit!.replacements {
            XCTAssertFalse(NSLocationInRange(secondAttachPos, rep.range))
        }

        let bullet = "- \u{FFFC} item"
        let attachPos = (bullet as NSString).range(of: "\u{FFFC}").location
        let tabIn = AlmaComposerMarkdownEditing.editForTab(in: bullet, selection: NSRange(location: 4, length: 0), shift: false)
        XCTAssertEqual(tabIn?.applying(to: bullet), "  - \u{FFFC} item")
        for rep in tabIn!.replacements {
            XCTAssertFalse(NSLocationInRange(attachPos, rep.range))
        }
        let indented = tabIn!.applying(to: bullet)
        let indentedAttach = (indented as NSString).range(of: "\u{FFFC}").location
        let tabOut = AlmaComposerMarkdownEditing.editForTab(in: indented, selection: NSRange(location: 6, length: 0), shift: true)
        XCTAssertEqual(tabOut?.applying(to: indented), "- \u{FFFC} item")
        for rep in tabOut!.replacements {
            XCTAssertFalse(NSLocationInRange(indentedAttach, rep.range))
        }
    }

    func testComposerItalicShortcutInsideBoldWrapsToBoldItalicAndTogglesBack() {
        let boldText = "**bold**"
        let sel = NSRange(location: 2, length: 4)
        let italicize = AlmaComposerMarkdownEditing.editForToggleFormattingShortcut(
            in: boldText,
            selection: sel,
            shortcut: .italic
        )
        XCTAssertNotNil(italicize)
        let boldItalic = italicize!.applying(to: boldText)
        XCTAssertEqual(boldItalic, "***bold***")
        XCTAssertEqual(italicize!.selectionAfter, NSRange(location: 3, length: 4))

        let toggleOff = AlmaComposerMarkdownEditing.editForToggleFormattingShortcut(
            in: boldItalic,
            selection: italicize!.selectionAfter,
            shortcut: .italic
        )
        XCTAssertNotNil(toggleOff)
        XCTAssertEqual(toggleOff!.applying(to: boldItalic), "**bold**")
        XCTAssertEqual(toggleOff!.selectionAfter, NSRange(location: 2, length: 4))
    }

    func testComposerTaskCheckboxToggleAndHitTargets() {
        let text = "- [ ] ship it"
        let layout = AlmaComposerMarkdownParser.parseDocument(text)
        guard case .taskList(_, let isChecked, _, let bracketRange, _) = layout.lines[0].kind else {
            return XCTFail("Expected taskList")
        }
        XCTAssertFalse(isChecked)
        let edit = AlmaComposerMarkdownEditing.editForToggleTaskCheckbox(
            in: text,
            checkboxBracketRange: bracketRange,
            currentSelection: NSRange(location: 0, length: 0)
        )
        XCTAssertEqual(edit?.applying(to: text), "- [x] ship it")
    }
}
