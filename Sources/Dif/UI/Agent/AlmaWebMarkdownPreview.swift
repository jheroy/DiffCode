import AppKit
import Foundation
import SwiftUI
@preconcurrency import WebKit

// MARK: - WebKit-Backed Long Markdown Document Preview Engine

@MainActor
final class AlmaWebMarkdownPreviewController: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private nonisolated static let bridgeName = "difMdBridge"

    let containerView: NSView
    let webView: AlmaWKWebView
    private let userContentController: WKUserContentController

    weak var viewer: ViewerModel?
    weak var scrollProviderBox: MarkdownPreviewScrollProviderBox?
    weak var externalAnchorBox: AlmaMarkdownAnchorBox?

    var onOpenURL: (URL) -> OpenURLAction.Result = { _ in .systemAction }
    var onExternalSelectionChanged: ((text: String, anchorRect: CGRect)?) -> Void = { _ in }
    var onViewerAskSelection: (String, CGRect) -> Void = { _, _ in }
    var onViewerQuoteSelection: (String, CGRect) -> Void = { _, _ in }
    var makeDocumentContextMenuItems: () -> [NSMenuItem] = { [] }

    private var activeDocumentKey: String = ""
    private var activeMarkdown: String = ""
    private var activeRepoRootPath: String? = nil
    private var activeDocumentFilePath: String? = nil
    private var activeNote: String? = nil
    private var activeColorScheme: ColorScheme = .dark
    private var activeTypography: MarkdownTypographyStyle = .current()
    private var activeLiquidGlass: Bool = false
    private var activeViewportWidth: CGFloat = 800
    private var activeNavigation: WKNavigation? = nil
    private var hasLoadedHTML: Bool = false

    private var lastAppliedClearToken: Int = 0
    private var currentScrollOffsetY: CGFloat = 0
    private var currentAnchorRowIndex: Int? = nil
    private var currentAnchorRowDeltaY: CGFloat = 0
    private var currentSelectionText: String = ""
    private var currentSelectionViewportRect: CGRect = .zero

    private var pendingRestoreTarget: ViewerModel.MarkdownPreviewScrollState? = nil
    private nonisolated(unsafe) var revealSafetyWorkItem: DispatchWorkItem? = nil
    private nonisolated(unsafe) var renderTask: Task<Void, Never>? = nil
    private var renderGeneration: UInt64 = 0
    private let viewportPrewarmer = AlmaWebViewportPrewarmer()
    private nonisolated(unsafe) var keyMonitor: Any? = nil

    override init() {
        let ucc = WKUserContentController()
        let webView = AlmaWKWebView(frame: .zero, userContentController: ucc)
        let container = NSView(frame: .zero)
        container.autoresizesSubviews = true
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)

        self.containerView = container
        self.webView = webView
        self.userContentController = ucc
        super.init()

        ucc.add(AlmaWeakScriptMessageHandler(self), name: Self.bridgeName)
        webView.navigationDelegate = self
        webView.contextMenuItemsProvider = { [weak self] in
            self?.buildContextMenuItems() ?? []
        }
        webView.hasCopyableMarkdownSelection = { [weak self] in
            guard let self else { return false }
            return !self.currentSelectionText.isEmpty
        }
        webView.copySelectionAsMarkdownHandler = { [weak self] in
            self?.webView.copySelectionAsMarkdown()
        }
        webView.onKeyboardScrollAction = { [weak self] _ in
            self?.viewportPrewarmer.cancel()
        }
    }

    private final class ControllerDeinitBox: @unchecked Sendable {
        let ucc: WKUserContentController
        let prewarmer: AlmaWebViewportPrewarmer
        let bridgeName: String
        let monitor: Any?

        init(
            ucc: WKUserContentController,
            prewarmer: AlmaWebViewportPrewarmer,
            bridgeName: String,
            monitor: Any?
        ) {
            self.ucc = ucc
            self.prewarmer = prewarmer
            self.bridgeName = bridgeName
            self.monitor = monitor
        }

        @MainActor
        func cleanup() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            prewarmer.cancel()
            ucc.removeScriptMessageHandler(forName: bridgeName)
        }
    }

    deinit {
        renderTask?.cancel()
        revealSafetyWorkItem?.cancel()
        let box = ControllerDeinitBox(
            ucc: userContentController,
            prewarmer: viewportPrewarmer,
            bridgeName: Self.bridgeName,
            monitor: keyMonitor
        )
        keyMonitor = nil
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                box.cleanup()
            }
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
        }
    }

    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let window = self.webView.window,
                  !((window.firstResponder as? NSView)?.isDescendant(of: self.webView) ?? false),
                  AlmaScrollKeyboardSupport.canHandleScrollShortcut(
                      forTargetView: self.webView,
                      in: window,
                      event: event,
                      allowWhenNeutral: true
                  ) else {
                return event
            }
            return self.webView.handleKeyboardScrollEvent(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
    }

    // MARK: - Apply & Live Theme Updates

    func apply(
        viewer: ViewerModel,
        documentKey: String,
        markdown: String,
        repoRootPath: String?,
        documentFilePath: String?,
        note: String?,
        colorScheme: ColorScheme,
        typography: MarkdownTypographyStyle,
        liquidGlassEnabled: Bool,
        viewportSize: CGSize,
        externalSelectionClearToken: Int,
        externalAnchorBox: AlmaMarkdownAnchorBox?,
        scrollProviderBox: MarkdownPreviewScrollProviderBox?
    ) {
        self.viewer = viewer
        self.externalAnchorBox = externalAnchorBox
        self.scrollProviderBox = scrollProviderBox
        if webView.navigationDelegate !== self {
            webView.navigationDelegate = self
        }
        installKeyMonitorIfNeeded()

        if externalSelectionClearToken != lastAppliedClearToken {
            lastAppliedClearToken = externalSelectionClearToken
            clearSelection()
        }

        let newViewportW = viewportSize.width > 1 ? viewportSize.width : activeViewportWidth
        let contentChanged = !hasLoadedHTML
            || activeDocumentKey != documentKey
            || activeMarkdown != markdown
            || activeRepoRootPath != repoRootPath
            || activeDocumentFilePath != documentFilePath
            || activeNote != note

        let themeChanged = activeColorScheme != colorScheme
            || activeTypography != typography
            || activeLiquidGlass != liquidGlassEnabled
        let widthChanged = abs(activeViewportWidth - newViewportW) > 1

        activeColorScheme = colorScheme
        activeTypography = typography
        activeLiquidGlass = liquidGlassEnabled
        activeViewportWidth = newViewportW

        if contentChanged {
            if !activeDocumentKey.isEmpty, activeDocumentKey != documentKey {
                viewer.clearMarkdownCopyAsMarkdown(forKey: activeDocumentKey)
            }
            activeDocumentKey = documentKey
            activeMarkdown = markdown
            activeRepoRootPath = repoRootPath
            activeDocumentFilePath = documentFilePath
            activeNote = note
            installScrollProvider()

            if let target = viewer.consumeMarkdownPreviewRestoreTarget(forKey: documentKey) {
                pendingRestoreTarget = target
            }
            reloadDocumentAsync()
            return
        }

        installScrollProvider()

        if themeChanged || widthChanged {
            pushLiveThemeAndPaddingUpdate()
        }
    }

    private func reloadDocumentAsync() {
        viewportPrewarmer.cancel()
        renderTask?.cancel()
        renderGeneration &+= 1
        activeNavigation = nil
        let gen = renderGeneration

        let markdown = activeMarkdown
        let repoRoot = activeRepoRootPath
        let docFilePath = activeDocumentFilePath
        let note = activeNote
        let isDark = (activeColorScheme == .dark)
        let typography = activeTypography
        let liquidGlass = activeLiquidGlass
        let viewportW = activeViewportWidth
        let horizontalPadding: CGFloat = viewportW < 560 ? 18 : 28
        let contentWidth = min(920, max(240, viewportW - horizontalPadding * 2))
        let mermaidStyle = typography.mermaidTextStyle
        let themeCSS = AlmaWebThemeCSS.dynamicThemeVariablesCSS(
            isDark: isDark,
            typography: typography,
            liquidGlassEnabled: liquidGlass
        )

        if pendingRestoreTarget != nil {
            armZeroFlashRevealGuard()
        }

        renderTask = Task { [weak self] in
            let bodyHTML = await Task.detached(priority: .userInitiated) {
                AlmaWebMarkdownRenderer.renderMarkdownHTML(
                    markdown,
                    repoRootPath: repoRoot,
                    documentFilePath: docFilePath,
                    isStreaming: false,
                    mermaidAvailableWidth: contentWidth,
                    mermaidTextStyle: mermaidStyle,
                    wrapEachTopLevelBlockWithIndex: true
                )
            }.value

            guard !Task.isCancelled, let self, self.renderGeneration == gen else { return }
            let fullHTML = Self.assembleHTMLDocument(
                themeVariablesCSS: themeCSS,
                bodyHTML: bodyHTML,
                note: note,
                horizontalPadding: horizontalPadding
            )
            self.hasLoadedHTML = true
            self.activeNavigation = self.webView.loadHTMLString(fullHTML, baseURL: nil)
        }
    }

    private func pushLiveThemeAndPaddingUpdate() {
        guard hasLoadedHTML else { return }
        let isDark = (activeColorScheme == .dark)
        let themeCSS = AlmaWebThemeCSS.dynamicThemeVariablesCSS(
            isDark: isDark,
            typography: activeTypography,
            liquidGlassEnabled: activeLiquidGlass
        )
        let horizontalPadding: CGFloat = activeViewportWidth < 560 ? 18 : 28
        let cssJSON = Self.jsonStringLiteral(themeCSS)
        let js = """
        (function(){
            var st = document.getElementById('dif-theme-vars');
            if (st) st.textContent = \(cssJSON);
            var wrap = document.getElementById('dif-doc-wrap');
            if (wrap) wrap.style.padding = '22px \(Int(horizontalPadding))px 36px \(Int(horizontalPadding))px';
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func clearSelection() {
        currentSelectionText = ""
        currentSelectionViewportRect = .zero
        onExternalSelectionChanged(nil)
        webView.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges();", completionHandler: nil)
    }

    // MARK: - Scroll Capture & Zero-Flash Restoration

    func installScrollProvider() {
        guard let box = scrollProviderBox else { return }
        box.capture = { [weak self] in
            guard let self, !self.activeDocumentKey.isEmpty else { return nil }
            let state = self.captureCurrentScrollState()
            return (self.activeDocumentKey, state)
        }
        box.restore = { [weak self] state in
            self?.restoreScrollState(state)
        }
        box.prepareForHide = { [weak self] in
            self?.prepareForHide()
        }
        box.prepareForShow = { [weak self] in
            self?.prepareForShow()
        }
        let copyHandler: (@escaping @MainActor (Bool) -> Void) -> Void = { [weak self] completion in
            guard let self else {
                completion(false)
                return
            }
            self.webView.copySelectionAsMarkdown(completion: completion)
        }
        box.copySelectionAsMarkdown = copyHandler
        if let viewer, !activeDocumentKey.isEmpty, viewer.loadedMarkdownDocumentKey == activeDocumentKey {
            viewer.activeMarkdownScrollProvider = box.capture
            viewer.activeMarkdownCopyAsMarkdown = (activeDocumentKey, copyHandler)
        }
    }

    func captureCurrentScrollState() -> ViewerModel.MarkdownPreviewScrollState {
        ViewerModel.MarkdownPreviewScrollState(
            offsetY: currentScrollOffsetY,
            anchorRowIndex: currentAnchorRowIndex,
            anchorRowDeltaY: currentAnchorRowDeltaY
        )
    }

    func restoreScrollState(_ target: ViewerModel.MarkdownPreviewScrollState) {
        pendingRestoreTarget = target
        if hasLoadedHTML {
            applyPendingRestoreTarget()
        } else {
            armZeroFlashRevealGuard()
        }
    }

    func prepareForHide() {
        removeKeyMonitor()
        viewportPrewarmer.cancel()
        currentSelectionText = ""
        currentSelectionViewportRect = .zero
        onExternalSelectionChanged(nil)
        if !activeDocumentKey.isEmpty {
            viewer?.recordMarkdownPreviewScroll(captureCurrentScrollState(), forKey: activeDocumentKey)
            viewer?.clearMarkdownCopyAsMarkdown(forKey: activeDocumentKey)
        }
    }

    func dismantle() {
        prepareForHide()
        if !activeDocumentKey.isEmpty {
            viewer?.clearMarkdownCopyAsMarkdown(forKey: activeDocumentKey)
        }
        renderGeneration &+= 1
        renderTask?.cancel()
        renderTask = nil
        revealSafetyWorkItem?.cancel()
        revealSafetyWorkItem = nil
        if webView.alphaValue < 1 {
            webView.alphaValue = 1
        }
        activeNavigation = nil
        onOpenURL = { _ in .systemAction }
        onExternalSelectionChanged = { _ in }
        onViewerAskSelection = { _, _ in }
        onViewerQuoteSelection = { _, _ in }
        makeDocumentContextMenuItems = { [] }
        scrollProviderBox?.capture = nil
        scrollProviderBox?.restore = nil
        scrollProviderBox?.prepareForHide = nil
        scrollProviderBox?.prepareForShow = nil
        scrollProviderBox?.copySelectionAsMarkdown = nil
        scrollProviderBox = nil
        externalAnchorBox = nil
        viewer = nil
        activeDocumentKey = ""
        activeMarkdown = ""
        activeRepoRootPath = nil
        activeDocumentFilePath = nil
        activeNote = nil
        pendingRestoreTarget = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        if hasLoadedHTML {
            webView.loadHTMLString("", baseURL: nil)
        }
        hasLoadedHTML = false
    }

    func prepareForShow() {
        installKeyMonitorIfNeeded()
        if let viewer,
           !activeDocumentKey.isEmpty,
           let target = viewer.consumeMarkdownPreviewRestoreTarget(forKey: activeDocumentKey) {
            restoreScrollState(target)
        }
    }

    private func armZeroFlashRevealGuard() {
        revealSafetyWorkItem?.cancel()
        webView.alphaValue = 0
        let work = DispatchWorkItem { [weak self] in
            self?.webView.alphaValue = 1
        }
        revealSafetyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func revealWebView() {
        revealSafetyWorkItem?.cancel()
        revealSafetyWorkItem = nil
        if webView.alphaValue < 1 {
            webView.alphaValue = 1
        }
    }

    private func applyPendingRestoreTarget() {
        guard let target = pendingRestoreTarget else {
            revealWebView()
            return
        }
        pendingRestoreTarget = nil
        let anchorIdxJSON = target.anchorRowIndex.map(String.init) ?? "null"
        let deltaY = Double(target.anchorRowDeltaY)
        let offsetY = Double(target.offsetY)
        let js = """
        (function(){
            if (window.__difRestoreScroll) {
                window.__difRestoreScroll(\(offsetY), \(anchorIdxJSON), \(deltaY));
            }
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] _, _ in
            self?.revealWebView()
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, let activeNavigation, navigation === activeNavigation else { return }
        self.activeNavigation = nil
        if pendingRestoreTarget != nil {
            applyPendingRestoreTarget()
        } else {
            revealWebView()
        }
        viewportPrewarmer.schedule(
            from: webView,
            in: containerView,
            startFromBottom: false,
            delaySeconds: 0.20
        )
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if let fragment = url.fragment,
           (url.scheme == "about" || url.absoluteString.hasPrefix("#") || url.path == "blank") {
            let fragJSON = Self.jsonStringLiteral(fragment)
            webView.evaluateJavaScript("""
            (function(){
                var id = \(fragJSON);
                var el = document.getElementById(id) || document.getElementById(decodeURIComponent(id));
                if (el) {
                    var y = el.getBoundingClientRect().top + (window.scrollY || 0) - 16;
                    if (window.__difSmoothScrollTo) window.__difSmoothScrollTo(y, true);
                    else el.scrollIntoView({ behavior: 'smooth', block: 'start' });
                }
            })();
            """, completionHandler: nil)
            decisionHandler(.cancel)
            return
        }
        let result = onOpenURL(url)
        if String(describing: result).contains("systemAction") {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.bridgeName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "scroll":
            let y = CGFloat((body["offsetY"] as? NSNumber)?.doubleValue ?? 0)
            let rowIdx = (body["anchorRowIndex"] as? NSNumber)?.intValue
            let rowDelta = CGFloat((body["anchorRowDeltaY"] as? NSNumber)?.doubleValue ?? 0)
            currentScrollOffsetY = max(0, y)
            currentAnchorRowIndex = rowIdx
            currentAnchorRowDeltaY = rowDelta
            if !activeDocumentKey.isEmpty {
                viewer?.recordMarkdownPreviewScroll(captureCurrentScrollState(), forKey: activeDocumentKey)
            }

        case "selection":
            let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            currentSelectionText = text
            guard !text.isEmpty,
                  let rectDict = body["rect"] as? [String: Any],
                  let x = (rectDict["x"] as? NSNumber)?.doubleValue,
                  let y = (rectDict["y"] as? NSNumber)?.doubleValue,
                  let w = (rectDict["width"] as? NSNumber)?.doubleValue,
                  let h = (rectDict["height"] as? NSNumber)?.doubleValue else {
                currentSelectionViewportRect = .zero
                onExternalSelectionChanged(nil)
                return
            }
            let viewportRect = CGRect(x: x, y: y, width: max(1, w), height: max(1, h))
            currentSelectionViewportRect = viewportRect
            let anchorRect = convertViewportRectToAnchorSpace(viewportRect)
            onExternalSelectionChanged((text, anchorRect))

        case "copyText":
            if let text = body["text"] as? String, !text.isEmpty {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }

        case "openCodeBrowser":
            let code = body["code"] as? String ?? ""
            let lang = body["lang"] as? String ?? "html"
            if !code.isEmpty {
                openSnippetInBrowser(code: code, lang: lang)
            }

        case "openMermaidBrowser":
            let code = body["code"] as? String ?? ""
            if !code.isEmpty {
                openMermaidInBrowser(source: code)
            }

        case "action":
            let action = body["action"] as? String ?? ""
            switch action {
            case "open-code-browser":
                let code = body["code"] as? String ?? ""
                let lang = body["lang"] as? String ?? "html"
                if !code.isEmpty {
                    openSnippetInBrowser(code: code, lang: lang)
                }
            case "open-mermaid-browser":
                let code = body["code"] as? String ?? ""
                if !code.isEmpty {
                    openMermaidInBrowser(source: code)
                }
            case "copy-table-menu":
                if let payload = body["payload"] as? String,
                   let pt = AlmaWebCopyMenuHelper.anchorPoint(from: body, in: webView) {
                    AlmaWebCopyMenuHelper.presentTableCopyMenu(
                        payloadJSON: payload,
                        repoRootPath: activeRepoRootPath,
                        fontSize: activeTypography.baseFontSize,
                        colorScheme: activeColorScheme,
                        webView: webView,
                        anchorPoint: pt,
                        menuID: body["menuID"] as? String
                    )
                }
            case "copy-mermaid-menu":
                if let code = body["code"] as? String,
                   let pt = AlmaWebCopyMenuHelper.anchorPoint(from: body, in: webView) {
                    AlmaWebCopyMenuHelper.presentMermaidCopyMenu(
                        source: code,
                        colorScheme: activeColorScheme,
                        webView: webView,
                        anchorPoint: pt,
                        menuID: body["menuID"] as? String
                    )
                }
            default:
                break
            }

        case "openLink":
            if let raw = body["url"] as? String, !raw.isEmpty,
               let url = URL(string: raw)
                ?? raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)) {
                let result = onOpenURL(url)
                if String(describing: result).contains("systemAction") {
                    NSWorkspace.shared.open(url)
                }
            }

        default:
            break
        }
    }

    private func convertViewportRectToAnchorSpace(_ viewportRect: CGRect) -> CGRect {
        let webLocalRect: CGRect = webView.isFlipped
            ? viewportRect
            : CGRect(
                x: viewportRect.minX,
                y: webView.bounds.height - viewportRect.maxY,
                width: viewportRect.width,
                height: viewportRect.height
            )
        if let targetView = externalAnchorBox?.view,
           targetView.window != nil,
           targetView.window === webView.window {
            return webView.convert(webLocalRect, to: targetView)
        }
        return viewportRect
    }

    private func buildContextMenuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if !currentSelectionText.isEmpty {
            let askItem = NSMenuItem(
                title: L("Ask Agent…", "向 Agent 提问…"),
                action: #selector(handleAskSelectionMenu(_:)),
                keyEquivalent: ""
            )
            askItem.target = self
            askItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            items.append(askItem)

            let quoteItem = NSMenuItem(
                title: L("Insert Selection into Agent Thread", "插入到 Agent 会话输入框"),
                action: #selector(handleQuoteSelectionMenu(_:)),
                keyEquivalent: ""
            )
            quoteItem.target = self
            quoteItem.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)
            items.append(quoteItem)
        }
        let docItems = makeDocumentContextMenuItems()
        if !docItems.isEmpty {
            if !items.isEmpty { items.append(.separator()) }
            items.append(contentsOf: docItems)
        }
        return items
    }

    @objc private func handleAskSelectionMenu(_ sender: Any?) {
        let text = currentSelectionText
        guard !text.isEmpty else { return }
        let rect = convertViewportRectToAnchorSpace(currentSelectionViewportRect)
        onViewerAskSelection(text, rect)
    }

    @objc private func handleQuoteSelectionMenu(_ sender: Any?) {
        let text = currentSelectionText
        guard !text.isEmpty else { return }
        let rect = convertViewportRectToAnchorSpace(currentSelectionViewportRect)
        onViewerQuoteSelection(text, rect)
    }

    // MARK: - Open Snippets in System Browser

    private func openSnippetInBrowser(code: String, lang: String) {
        let ext = (lang == "svg") ? "svg" : "html"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("diffcode-preview-\(UUID().uuidString).\(ext)")
        try? code.write(to: tempURL, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(tempURL)
    }

    private func openMermaidInBrowser(source: String) {
        let esc = AlmaWebMarkdownRenderer.escapeHTML(source)
        let isDark = (activeColorScheme == .dark)
        let html = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Mermaid Preview</title>
        <style>body{margin:24px;background:\(isDark ? "#1E1F22" : "#FFFFFF");color:\(isDark ? "#DFE1E5" : "#1F2329");font-family:-apple-system,sans-serif;display:flex;justify-content:center;}</style>
        </head><body><pre class="mermaid">\(esc)</pre>
        <script type="module">import mermaid from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';mermaid.initialize({startOnLoad:true,theme:'\(isDark ? "dark" : "default")'});</script>
        </body></html>
        """
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("diffcode-mermaid-\(UUID().uuidString).html")
        try? html.write(to: tempURL, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(tempURL)
    }

    // MARK: - HTML Shell Assembly

    private static func jsonStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return str
    }

    private static func assembleHTMLDocument(
        themeVariablesCSS: String,
        bodyHTML: String,
        note: String?,
        horizontalPadding: CGFloat
    ) -> String {
        let noteHTML: String
        if let note, !note.isEmpty {
            noteHTML = "<div class=\"md-note-banner\">\(AlmaWebMarkdownRenderer.escapeHTML(note))</div>"
        } else {
            noteHTML = ""
        }
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8"/>
        <meta name="viewport" content="width=device-width, initial-scale=1"/>
        <style id="dif-theme-vars">\(themeVariablesCSS)</style>
        <style>
        \(AlmaWebThemeCSS.sharedMarkdownCSS)
        #dif-doc-wrap {
            max-width: 976px;
            margin: 0 auto;
            padding: 22px \(Int(horizontalPadding))px 36px \(Int(horizontalPadding))px;
        }
        .md-note-banner {
            display: inline-block;
            font-size: 11.5px;
            font-weight: 500;
            color: var(--dif-text2);
            background: var(--dif-glass-bg-elevated);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            border-radius: 999px;
            padding: 4px 12px;
            margin-bottom: 14px;
        }
        .md-doc-row {
            contain: layout style;
        }
        </style>
        </head>
        <body>
        <div id="dif-doc-wrap">\(noteHTML)\(bodyHTML)</div>
        <script>\(AlmaWebCopyMenuHelper.sharedMarkdownActionHelpersJS)</script>
        <script>
        (function(){
            const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(bridgeName);
            function post(payload) { if (bridge) bridge.postMessage(payload); }

            // Scroll state tracking for instant restoration across tab/project switches
            let scrollRaf = 0;
            function findAnchorRow() {
                const rows = document.querySelectorAll('.md-doc-row');
                const y = window.scrollY || 0;
                if (!rows.length) return { idx: null, delta: 0 };
                let lo = 0, hi = rows.length - 1, best = 0;
                while (lo <= hi) {
                    const mid = (lo + hi) >> 1;
                    const rect = rows[mid].getBoundingClientRect();
                    const top = rect.top + y;
                    if (top <= y + 2) {
                        best = mid;
                        lo = mid + 1;
                    } else {
                        hi = mid - 1;
                    }
                }
                const target = rows[best];
                const idx = parseInt(target.getAttribute('data-row-index') || String(best), 10);
                const top = target.getBoundingClientRect().top + y;
                return { idx: isNaN(idx) ? null : idx, delta: top - y };
            }

            function reportScrollAnchor() {
                const anchor = findAnchorRow();
                post({
                    type: 'scroll',
                    offsetY: window.scrollY || 0,
                    anchorRowIndex: anchor.idx,
                    anchorRowDeltaY: anchor.delta
                });
            }
            window.__difOnSmoothScrollSettled = function() {
                reportScrollAnchor();
                if (window.__difSchedulePrewarm) window.__difSchedulePrewarm('.md-doc-row');
            };
            if (window.__difSchedulePrewarm) {
                requestAnimationFrame(function(){ window.__difSchedulePrewarm('.md-doc-row'); });
            }

            window.addEventListener('scroll', function(){
                if (window.__difIsProgrammaticScrolling) return;
                if (scrollRaf) return;
                scrollRaf = requestAnimationFrame(function(){
                    scrollRaf = 0;
                    reportScrollAnchor();
                });
            }, { passive: true });

            window.__difRestoreScroll = function(offsetY, anchorIdx, deltaY) {
                if (anchorIdx !== null && anchorIdx !== undefined) {
                    const row = document.querySelector('.md-doc-row[data-row-index="' + anchorIdx + '"]');
                    if (row) {
                        const top = row.getBoundingClientRect().top + (window.scrollY || 0);
                        window.scrollTo({ top: Math.max(0, top - (deltaY || 0)), behavior: 'auto' });
                        return;
                    }
                }
                window.scrollTo({ top: Math.max(0, offsetY || 0), behavior: 'auto' });
            };

            // Selection change -> floating Ask / Quote overlay
            let selTimer = 0;
            function emitSelection() {
                const sel = window.getSelection();
                if (!sel || sel.isCollapsed || !sel.rangeCount) {
                    post({ type: 'selection', text: '' });
                    return;
                }
                const text = sel.toString().trim();
                if (!text) {
                    post({ type: 'selection', text: '' });
                    return;
                }
                const rect = sel.getRangeAt(0).getBoundingClientRect();
                if (!rect || (rect.width === 0 && rect.height === 0)) {
                    post({ type: 'selection', text: '' });
                    return;
                }
                post({
                    type: 'selection',
                    text: text,
                    rect: { x: rect.left, y: rect.top, width: rect.width, height: rect.height }
                });
            }
            document.addEventListener('selectionchange', function(){
                clearTimeout(selTimer);
                const sel = window.getSelection();
                if (!sel || sel.isCollapsed || !sel.rangeCount) {
                    post({ type: 'selection', text: '' });
                    return;
                }
                selTimer = setTimeout(emitSelection, 45);
            });

            // Link navigation & Code block Copy / Mermaid Source Toggle / Open in Browser
            document.addEventListener('click', function(e){
                const linkEl = e.target.closest('a[href]');
                if (linkEl) {
                    const href = linkEl.getAttribute('href') || '';
                    if (href && href.charAt(0) !== '#') {
                        e.preventDefault();
                        post({ type: 'openLink', url: href });
                        return;
                    }
                }
                const btn = e.target.closest('button[data-action]');
                if (!btn) return;
                if (window.__difHandleMarkdownButtonClick) {
                    window.__difHandleMarkdownButtonClick(btn, post);
                }
            });
        })();
        </script>
        </body>
        </html>
        """
    }
}

// MARK: - SwiftUI Representable

struct AlmaWebMarkdownPreviewRepresentable: NSViewRepresentable {
    let controller: AlmaWebMarkdownPreviewController
    let viewer: ViewerModel
    let documentKey: String
    let markdown: String
    let repoRootPath: String?
    let documentFilePath: String?
    let note: String?
    let colorScheme: ColorScheme
    let typography: MarkdownTypographyStyle
    let liquidGlassEnabled: Bool
    let viewportSize: CGSize
    let externalSelectionClearToken: Int
    let externalAnchorBox: AlmaMarkdownAnchorBox
    let scrollProviderBox: MarkdownPreviewScrollProviderBox?
    let onOpenURL: (URL) -> OpenURLAction.Result
    let onExternalSelectionChanged: ((text: String, anchorRect: CGRect)?) -> Void
    let onViewerAskSelection: (String, CGRect) -> Void
    let onViewerQuoteSelection: (String, CGRect) -> Void
    let makeDocumentContextMenuItems: () -> [NSMenuItem]

    final class Coordinator {
        weak var controller: AlmaWebMarkdownPreviewController?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.controller = controller
        sync(controller)
        return controller.containerView
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.controller = controller
        sync(controller)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.controller?.dismantle()
        coordinator.controller = nil
    }

    private func sync(_ target: AlmaWebMarkdownPreviewController) {
        target.onOpenURL = onOpenURL
        target.onExternalSelectionChanged = onExternalSelectionChanged
        target.onViewerAskSelection = onViewerAskSelection
        target.onViewerQuoteSelection = onViewerQuoteSelection
        target.makeDocumentContextMenuItems = makeDocumentContextMenuItems
        target.apply(
            viewer: viewer,
            documentKey: documentKey,
            markdown: markdown,
            repoRootPath: repoRootPath,
            documentFilePath: documentFilePath,
            note: note,
            colorScheme: colorScheme,
            typography: typography,
            liquidGlassEnabled: liquidGlassEnabled,
            viewportSize: viewportSize,
            externalSelectionClearToken: externalSelectionClearToken,
            externalAnchorBox: externalAnchorBox,
            scrollProviderBox: scrollProviderBox
        )
    }
}
