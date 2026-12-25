import AppKit
import XCTest
@preconcurrency import WebKit
@testable import DifKit

final class MarkdownCopyAsMarkdownTests: XCTestCase {
    // MARK: - Rendered HTML Metadata Attributes

    func testRenderedHTMLIncludesCodeLangDiffLangAndOriginalImageSource() {
        let md = """
        ![diagram](assets/arch.png)

        ```swift
        let answer = 42
        ```

        ```diff
        -old
        +new
        ```
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: "/tmp/demo-repo"
        )
        XCTAssertTrue(html.contains("data-md-src=\"assets/arch.png\""))
        XCTAssertTrue(html.contains("data-code-lang=\"swift\""))
        XCTAssertTrue(html.contains("data-code-lang=\"diff\""))
    }

    // MARK: - Native Serializer Unit Tests

    func testNativeSerializerConvertsTabListsNestedBlockquotesThematicRulesAndMixedFonts() {
        let storage = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: 13)
        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let boldAltFont = NSFont.boldSystemFont(ofSize: 13.5)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)

        storage.append(NSAttributedString(string: "Section Title\n", attributes: [
            .font: boldFont,
            .almaHeadingLevel: NSNumber(value: 2),
        ]))
        // Simulate CJK/Latin font fallback split inside a single bold span
        storage.append(NSAttributedString(string: "中文", attributes: [.font: boldFont]))
        storage.append(NSAttributedString(string: "English", attributes: [.font: boldAltFont]))
        storage.append(NSAttributedString(string: " ", attributes: [.font: baseFont]))
        storage.append(NSAttributedString(string: "italic", attributes: [.font: italicFont]))
        storage.append(NSAttributedString(string: " ", attributes: [.font: baseFont]))
        storage.append(NSAttributedString(string: "code()", attributes: [
            .font: baseFont,
            .almaInlineCodeChip: NSNumber(value: true),
            .link: URL(string: "https://example.com/path (1)")!,
        ]))
        storage.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
        // Nested 2-level blockquote with blank line and thematic rule
        storage.append(NSAttributedString(string: "Nested quote", attributes: [
            .font: baseFont,
            .almaBlockquoteStripe: "1@16,2@48" as NSString,
        ]))
        storage.append(NSAttributedString(string: "\n", attributes: [
            .font: baseFont,
            .almaBlockquoteStripe: "1@16,2@48" as NSString,
        ]))
        storage.append(NSAttributedString(string: "\n", attributes: [
            .font: baseFont,
            .almaBlockquoteStripe: "1@16,2@48" as NSString,
        ]))
        storage.append(NSAttributedString(string: " ", attributes: [
            .font: baseFont,
            .almaBlockquoteStripe: "1@16,2@48" as NSString,
            .almaThematicRule: NSNumber(value: true),
        ]))
        storage.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
        // Tab-separated bullets, tasks, and ordered list markers (as emitted by MarkdownCoalescedProseBuilder)
        storage.append(NSAttributedString(string: "•\tBullet item\n☑\tDone task\n☐\tTodo task\n12.\tTwelfth item", attributes: [
            .font: baseFont,
        ]))

        let result = AlmaNativeMarkdownSelectionSerializer.serializeAttributedSelection(
            storage,
            range: NSRange(location: 0, length: storage.length)
        )
        XCTAssertTrue(result.contains("## Section Title"))
        XCTAssertFalse(result.contains("## **Section Title**"))
        XCTAssertTrue(result.contains("**中文English**"))
        XCTAssertFalse(result.contains("**中文****English**"))
        XCTAssertTrue(result.contains("*italic*"))
        XCTAssertTrue(result.contains("[`code()`](<https://example.com/path (1)>)"))
        XCTAssertTrue(result.contains("> > Nested quote"))
        XCTAssertTrue(result.contains("> >\n> > ---"))
        XCTAssertTrue(result.contains("- Bullet item"))
        XCTAssertTrue(result.contains("- [x] Done task"))
        XCTAssertTrue(result.contains("- [ ] Todo task"))
        XCTAssertTrue(result.contains("12. Twelfth item"))
    }

    @MainActor
    func testNativeAttributedBuilderPreservesInlineCodeOnHighlightedAndLinkedRuns() {
        var hasLinks = false
        var hasLinkOrUnderline = false
        let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "<mark>`foo()`</mark> and [<kbd>Cmd</kbd>](https://example.com/api)",
            rawFallbackText: "<mark>`foo()`</mark> and [<kbd>Cmd</kbd>](https://example.com/api)",
            fontSize: 13,
            weight: .regular,
            color: .primary,
            isHeading: false,
            role: .body,
            typography: .current(),
            colorScheme: .dark,
            hasLinks: &hasLinks,
            hasLinkOrUnderline: &hasLinkOrUnderline
        )
        let md = AlmaNativeMarkdownSelectionSerializer.serializeAttributedSelection(
            attr,
            range: NSRange(location: 0, length: attr.length)
        )
        XCTAssertEqual(md, "`foo()` and [`Cmd`](https://example.com/api)")
    }

    func testNativeSerializerHandlesCRLFCodeBlockAndFragment() {
        let code = NSAttributedString(string: "let a = 1\r\nlet b = 2")
        let firstLine = AlmaNativeMarkdownSelectionSerializer.serializeAttributedSelection(
            code,
            range: NSRange(location: 0, length: 9), // "let a = 1" right before \r\n
            codeBlockLanguage: "swift"
        )
        XCTAssertEqual(firstLine, "```swift\nlet a = 1\n```")

        let fragment = AlmaNativeMarkdownSelectionSerializer.serializeAttributedSelection(
            code,
            range: NSRange(location: 4, length: 1), // "a"
            codeBlockLanguage: "swift"
        )
        XCTAssertEqual(fragment, "`a`")
    }

    func testNativeSerializerHandlesTableEmptyLeadingCellPipeEscapeAndNewlines() {
        let headers = ["Col", "Expr"]
        let alignments: [MarkdownTableAlignment] = [.leading, .trailing]
        let rows = [
            ["a | b", "x \\| y\nline2"],
            ["", "emptyLead"],
        ]
        let rendered = MarkdownTableView.markdownSource(headers: headers, alignments: alignments, rows: rows)
        XCTAssertTrue(rendered.contains("| a \\| b | x \\| y<br>line2 |"))
        XCTAssertFalse(rendered.contains("\\\\|"))

        let partialWithEmptyLeading = AlmaNativeMarkdownSelectionSerializer.serializeTableSelection(
            headers: headers,
            alignments: alignments,
            rows: rows,
            selectedPlainText: "\temptyLead\nfoo\tbar",
            fullTablePlainText: "Col\tExpr\na | b\tx | y\n\temptyLead"
        )
        XCTAssertEqual(partialWithEmptyLeading, "|  | emptyLead |\n| :--- | ---: |\n| foo | bar |")
    }

    @MainActor
    func testPoolReleaseClearsMermaidAndTableMarkdownMetadata() {
        let mermaid = MermaidTextSelectionNSView.Pool.acquire()
        mermaid.mermaidSource = "flowchart LR\n  A --> B"
        // Without active text selection, copySelectedMarkdown must return false
        XCTAssertFalse(mermaid.copySelectedMarkdown(to: NSPasteboard.withUniqueName()))
        MermaidTextSelectionNSView.Pool.release(mermaid)
        XCTAssertEqual(mermaid.mermaidSource, "")

        let table = MarkdownNativeTableRepresentable.Pool.acquire()
        table.markdownHeaders = ["H"]
        table.markdownAlignments = [.center]
        table.markdownRows = [["V"]]
        MarkdownNativeTableRepresentable.Pool.release(table)
        XCTAssertTrue(table.markdownHeaders.isEmpty)
        XCTAssertTrue(table.markdownAlignments.isEmpty)
        XCTAssertTrue(table.markdownRows.isEmpty)
    }

    @MainActor
    func testPreviewControllerRegistersCopyHandlerOnFirstApplyAndClearsOnHideAndDismantle() {
        let viewer = ViewerModel()
        viewer.loadedMarkdownDocumentKey = "doc-a.md"
        let boxA = MarkdownPreviewScrollProviderBox()
        let controllerA = AlmaWebMarkdownPreviewController()

        controllerA.apply(
            viewer: viewer,
            documentKey: "doc-a.md",
            markdown: "# Hello A",
            repoRootPath: nil,
            documentFilePath: nil,
            note: nil,
            colorScheme: .dark,
            typography: .current(),
            liquidGlassEnabled: false,
            viewportSize: CGSize(width: 800, height: 600),
            externalSelectionClearToken: 0,
            externalAnchorBox: nil,
            scrollProviderBox: boxA
        )
        XCTAssertEqual(viewer.activeMarkdownCopyAsMarkdown?.documentKey, "doc-a.md")

        // Switch to doc-b.md: Viewer updates loadedMarkdownDocumentKey before outgoing hides,
        // and pooled hidden doc-a re-runs apply() due to clearToken increment.
        viewer.loadedMarkdownDocumentKey = "doc-b.md"
        controllerA.prepareForHide()
        XCTAssertNil(viewer.activeMarkdownCopyAsMarkdown)

        // Hidden doc-a re-applying on clearToken must keep nil when doc-b is empty/not mounted
        controllerA.apply(
            viewer: viewer,
            documentKey: "doc-a.md",
            markdown: "# Hello A",
            repoRootPath: nil,
            documentFilePath: nil,
            note: nil,
            colorScheme: .dark,
            typography: .current(),
            liquidGlassEnabled: false,
            viewportSize: CGSize(width: 800, height: 600),
            externalSelectionClearToken: 1,
            externalAnchorBox: nil,
            scrollProviderBox: boxA
        )
        XCTAssertNil(viewer.activeMarkdownCopyAsMarkdown)

        // Mount doc-b and verify another clearToken apply on hidden doc-a never overwrites doc-b
        let boxB = MarkdownPreviewScrollProviderBox()
        let controllerB = AlmaWebMarkdownPreviewController()
        controllerB.apply(
            viewer: viewer,
            documentKey: "doc-b.md",
            markdown: "# Hello B",
            repoRootPath: nil,
            documentFilePath: nil,
            note: nil,
            colorScheme: .dark,
            typography: .current(),
            liquidGlassEnabled: false,
            viewportSize: CGSize(width: 800, height: 600),
            externalSelectionClearToken: 0,
            externalAnchorBox: nil,
            scrollProviderBox: boxB
        )
        XCTAssertEqual(viewer.activeMarkdownCopyAsMarkdown?.documentKey, "doc-b.md")

        controllerA.apply(
            viewer: viewer,
            documentKey: "doc-a.md",
            markdown: "# Hello A",
            repoRootPath: nil,
            documentFilePath: nil,
            note: nil,
            colorScheme: .dark,
            typography: .current(),
            liquidGlassEnabled: false,
            viewportSize: CGSize(width: 800, height: 600),
            externalSelectionClearToken: 2,
            externalAnchorBox: nil,
            scrollProviderBox: boxA
        )
        XCTAssertEqual(viewer.activeMarkdownCopyAsMarkdown?.documentKey, "doc-b.md")

        controllerA.dismantle()
        XCTAssertEqual(viewer.activeMarkdownCopyAsMarkdown?.documentKey, "doc-b.md")
        XCTAssertNil(boxA.copySelectionAsMarkdown)

        controllerB.dismantle()
        XCTAssertNil(viewer.activeMarkdownCopyAsMarkdown)
        XCTAssertNil(boxB.copySelectionAsMarkdown)
    }

    // MARK: - WebKit End-to-End Selection Serialization Tests

    @MainActor
    func testWebSelectionSerializerPreservesMarkdownAndHandlesEdgeCases() async throws {
        let ucc = WKUserContentController()
        let webView = AlmaWKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), userContentController: ucc)

        // Unconfigured AlmaWKWebView defaults to enabled for Copy as Markdown
        let probeMenuItem = AlmaMarkdownCopyUI.makeMenuItem(target: webView)
        XCTAssertTrue(webView.validateUserInterfaceItem(probeMenuItem))

        let sourceMarkdown = """
        # Main Heading

        Paragraph with **bold**, *italic*, ~~strike~~, ```` ```inline``` ````, and [Link](https://example.com/a b).

        ![Diagram](images/flow.png)

        > Blockquote line

        8. Eighth
        9. Ninth
        10. Tenth
            - Nested child

        - [x] Shipped
        - [ ] Pending

        ```swift
        let x = 1
        let y = 2
        ```

        | Col A | Col B |
        | :--- | ---: |
        | **v1** | `v2` |
        | a \\| b | v4 |

        ```mermaid
        flowchart LR
          A[Start] --> B[End]
        ```
        """
        let bodyHTML = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            sourceMarkdown,
            repoRootPath: "/tmp/repo"
        )
        let extraTimelineNoise = """
        <p><img class="md-img" src="dif-asset://local?path=/tmp/x.png" data-md-src="images/file (1).png" alt="Diag [1]"/></p>
        <div class="tl-activity-cluster"><div class="tl-activity-hdr">Thought 3s</div><div class="tl-activity-body"><p>HIDDEN_THOUGHT</p></div></div>
        <div class="tl-p-think"><div class="tl-p-think-collapse"><p>HIDDEN_PANEL_THINK</p></div></div>
        <div class="tl-user-footer">USER_FOOTER_NOISE</div>
        <div class="tl-p-dur">4.2s</div>
        <div hidden>HIDDEN_ATTR_NOISE</div>
        """
        let html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body><div id=\"root\">\(bodyHTML)\(extraTimelineNoise)</div></body></html>"

        let loaded = expectation(description: "webView loaded")
        final class NavDelegate: NSObject, WKNavigationDelegate {
            let onFinish: @MainActor () -> Void
            init(_ onFinish: @escaping @MainActor () -> Void) { self.onFinish = onFinish }
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                onFinish()
            }
        }
        let navDelegate = NavDelegate { loaded.fulfill() }
        webView.navigationDelegate = navDelegate
        webView.loadHTMLString(html, baseURL: nil)
        await fulfillment(of: [loaded], timeout: 5.0)

        func eval(_ js: String) async throws -> String {
            try await withCheckedThrowingContinuation { cont in
                webView.evaluateJavaScript(js) { val, err in
                    if let err { cont.resume(throwing: err) }
                    else { cont.resume(returning: (val as? String) ?? "") }
                }
            }
        }

        // 1. Full document selection skips collapsed/hidden/noise UI elements
        let fullMD = try await eval("""
        (function(){
            const r = document.createRange();
            r.selectNodeContents(document.getElementById('root'));
            const s = window.getSelection();
            s.removeAllRanges();
            s.addRange(r);
            return window.__difSelectionToMarkdown();
        })();
        """)
        XCTAssertTrue(fullMD.contains("# Main Heading"))
        XCTAssertTrue(fullMD.contains("[Link](<https://example.com/a b>)"))
        XCTAssertTrue(fullMD.contains("![Diagram](images/flow.png)"))
        XCTAssertTrue(fullMD.contains("![Diag [1\\]](<images/file (1).png>)"))
        XCTAssertFalse(fullMD.contains("dif-asset://"))
        XCTAssertTrue(fullMD.contains("10. Tenth\n    - Nested child"))
        XCTAssertTrue(fullMD.contains("| a \\| b | v4 |"))
        XCTAssertFalse(fullMD.contains("\\\\|"))
        XCTAssertFalse(fullMD.contains("HIDDEN_THOUGHT"))
        XCTAssertFalse(fullMD.contains("HIDDEN_PANEL_THINK"))
        XCTAssertFalse(fullMD.contains("USER_FOOTER_NOISE"))
        XCTAssertFalse(fullMD.contains("4.2s"))
        XCTAssertFalse(fullMD.contains("HIDDEN_ATTR_NOISE"))

        // 2. Selection starting on <OL> element node boundary preserves item number
        let olElementBoundary = try await eval("""
        (function(){
            const ol = document.querySelector('ol');
            const r = document.createRange();
            r.setStart(ol, 1);
            r.setEnd(ol, 3);
            const s = window.getSelection();
            s.removeAllRanges();
            s.addRange(r);
            return window.__difSelectionToMarkdown();
        })();
        """)
        XCTAssertTrue(olElementBoundary.hasPrefix("9. Ninth\n10. Tenth"))

        // 3. Selection touching only .md-code-hdr must not leak unselected data-code-source
        let headerOnlyLeak = try await eval("""
        (function(){
            const hdr = document.querySelector('.md-code-card:not(.md-mermaid-card) .md-code-hdr');
            const r = document.createRange();
            r.selectNodeContents(hdr);
            const s = window.getSelection();
            s.removeAllRanges();
            s.addRange(r);
            return window.__difSelectionToMarkdown();
        })();
        """)
        XCTAssertEqual(headerOnlyLeak, "")

        // 4. Context menu injects "Copy as Markdown" right below "Copy"
        webView.hasCopyableMarkdownSelection = { true }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        let dummyEvent = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        webView.willOpenMenu(menu, with: dummyEvent)
        XCTAssertGreaterThanOrEqual(menu.items.count, 2)
        XCTAssertEqual(menu.items[1].action, #selector(AlmaMarkdownCopyActionResponder.copyAsMarkdown(_:)))

        _ = navDelegate
    }
}
