import SwiftUI

/// Hosts the AppKit canvas. The canvas is created once and fed documents imperatively by `ViewerModel`.
struct CanvasHost: NSViewRepresentable {
    var isHidden: Bool = false
    var attach: (CodeScrollContainer) -> Void
    var onDetach: (CodeScrollContainer) -> Void = { _ in }

    final class Coordinator {
        var onDetach: (CodeScrollContainer) -> Void
        init(onDetach: @escaping (CodeScrollContainer) -> Void) {
            self.onDetach = onDetach
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onDetach: onDetach)
    }

    func makeNSView(context: Context) -> CodeScrollContainer {
        let container = CodeScrollContainer(frame: .zero)
        container.isHidden = isHidden
        attach(container)
        return container
    }

    func updateNSView(_ view: CodeScrollContainer, context: Context) {
        context.coordinator.onDetach = onDetach
        if view.isHidden != isHidden {
            view.isHidden = isHidden
            view.window?.invalidateCursorRects(for: view)
        }
    }

    static func dismantleNSView(_ view: CodeScrollContainer, coordinator: Coordinator) {
        coordinator.onDetach(view)
    }
}

/// Right column: the diff or file viewer.
struct ViewerPanel: View {
    let project: Project
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @State private var quickAskDraftTarget: ViewerSelectionOverlay?
    @State private var quickAskQuestion = ""
    @State private var markdownSelectionClearToken = 0

    var body: some View {
        let viewer = store.viewer
        let highlightedGroupHunks: GroupHunkFilter? = viewer.request.flatMap {
            $0.root == project.url && $0.source != .file ? project.highlightedGroupHunks(for: $0.path) : nil
        }
        VStack(spacing: 0) {
            ViewerHeader(project: project)
            Rectangle().fill(Color.difHairline).frame(height: 1)
            if viewer.showsConflicts, let request = viewer.request, request.root == project.url {
                ConflictBar(project: project, path: request.path)
            }
            if viewer.findVisible && !viewer.isSpreadsheet && !viewer.isShowingRenderedMarkdown { FindBar() }
            if let doc = viewer.document, case .text = doc.content, !doc.isPlainFile, !doc.isAddedOnly {
                PaneTitles(left: doc.leftTitle, right: doc.rightTitle, unified: store.settings.unified)
            }
            if viewer.isTextDocument, let doc = viewer.document, !doc.isPlainFile {
                SemanticStatusBar(viewer: viewer, doc: doc)
            }
            ZStack {
                // Always mounted, so switching between a diff and an image never rebuilds the canvas.
                CanvasHost(
                    isHidden: viewer.isShowingRenderedMarkdown,
                    attach: { viewer.attach($0) },
                    onDetach: { viewer.detach($0) }
                )
                .opacity(viewer.isShowingRenderedMarkdown ? 0 : 1)
                .allowsHitTesting(!viewer.isShowingRenderedMarkdown)

                // Always mounted so pooled rendered Markdown `NSHostingView`s stay inside the window
                // and flip via `isHidden` (~0.4ms) across file/project switches without rebuilding `LazyVStack`.
                let activeMarkdownDoc: (key: String, source: String, repoRoot: String?, note: String?)? = {
                    let _ = viewer.diffRevision
                    guard viewer.isShowingRenderedMarkdown, let doc = viewer.document else { return nil }
                    let key = viewer.loadedMarkdownDocumentKey
                        ?? viewer.request.map(ViewerModel.markdownDocumentKey(for:))
                        ?? ""
                    guard !key.isEmpty else { return nil }
                    return (
                        key: key,
                        source: viewer.renderedMarkdownSource(for: doc),
                        repoRoot: viewer.loadedMarkdownRepoRootPath ?? viewer.request?.root.path,
                        note: doc.note
                    )
                }()
                let previewTypography = MarkdownTypographyStyle.current(fontSizeOverride: nil, settings: store.settings)
                let previewFileMenuInfo = activeMarkdownDoc != nil
                    ? MarkdownPreviewFilePathInfo.resolve(request: viewer.request, projectRootURL: project.url)
                    : nil
                CachedMarkdownPreviewHost(
                    viewer: viewer,
                    isActive: activeMarkdownDoc != nil,
                    documentKey: activeMarkdownDoc?.key ?? "",
                    markdown: activeMarkdownDoc?.source ?? "",
                    repoRootPath: activeMarkdownDoc?.repoRoot,
                    note: activeMarkdownDoc?.note,
                    fileMenuInfo: previewFileMenuInfo,
                    clearSelectionToken: markdownSelectionClearToken,
                    colorScheme: colorScheme,
                    typography: previewTypography,
                    onOpenURL: { url in
                        handleMarkdownPreviewURL(url, request: viewer.request)
                    },
                    onSelectionChange: { selection in
                        if viewer.selectionOverlay != selection {
                            viewer.selectionOverlay = selection
                        }
                    },
                    onAskSelection: { target in
                        viewer.selectionOverlay = nil
                        withAnimation(.easeOut(duration: 0.16)) {
                            quickAskDraftTarget = target
                        }
                    },
                    onQuoteSelection: { target in
                        store.quoteViewerSelectionIntoCurrentThread(
                            overlay: target,
                            targetProject: project
                        )
                        quickAskQuestion = ""
                        quickAskDraftTarget = nil
                    },
                    onRevealInFinder: { url in
                        if FileManager.default.fileExists(atPath: url.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
                        }
                    },
                    onCopyPath: { text in
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        store.showToast(L("Copied \(text)", "已复制 \(text)"))
                    }
                )
                .opacity(activeMarkdownDoc != nil ? 1 : 0)
                .allowsHitTesting(activeMarkdownDoc != nil)

                overlay(viewer)
                if !viewer.isShowingRenderedMarkdown, let hover = viewer.annotationHover {
                    AnnotationCard(hover: hover, lineHeight: (store.settings.fontSize * 1.5).rounded())
                }
                if !AppEnvironment.isAppStore,
                   store.mergeSession == nil {
                    ViewerSelectionOverlayHost(
                        viewer: viewer,
                        project: project,
                        store: store,
                        quickAskDraftTarget: $quickAskDraftTarget,
                        quickAskQuestion: $quickAskQuestion
                    )
                }
            }
            if store.settings.showLineDiffBar, !viewer.isSpreadsheet, let snapshot = viewer.lineDiffSnapshot {
                LineDiffBarView(
                    snapshot: snapshot,
                    theme: colorScheme == .dark ? .dark : .light,
                    codeFont: CodeFont.current(store.settings),
                    onClose: {
                        store.settings.showLineDiffBar = false
                        store.settings.save()
                    },
                    onJumpToMoveCounterpart: { hunkIndex in
                        viewer.jumpToMoveCounterpart(forHunk: hunkIndex)
                    }
                )
            }
            if viewer.isTextDocument && !viewer.isShowingRenderedMarkdown && (viewer.vimModeEnabled || viewer.shouldShowLSPStatusInFooter) {
                ViewerBottomStatusBar(viewer: viewer)
            }
        }
        .onAppear {
            viewer.setHighlightedGroupHunks(highlightedGroupHunks)
        }
        .onChange(of: highlightedGroupHunks) { _, newValue in
            viewer.setHighlightedGroupHunks(newValue)
        }
        .onChange(of: viewer.request) { _, _ in
            quickAskDraftTarget = nil
            quickAskQuestion = ""
            viewer.selectionOverlay = nil
            markdownSelectionClearToken &+= 1
        }
        .onChange(of: viewer.isShowingRenderedMarkdown) { _, _ in
            quickAskDraftTarget = nil
            quickAskQuestion = ""
            viewer.selectionOverlay = nil
            markdownSelectionClearToken &+= 1
        }
        .onChange(of: store.settings.semanticDiffOptions) { _, _ in
            viewer.syncSemanticOptions()
        }
        .onChange(of: viewer.diffRevision) { _, _ in
            viewer.refreshChangedSymbols()
        }
        .simultaneousGesture(
            TapGesture().onEnded {
                store.lastFocusedContentSurface = .viewer
            }
        )
    }

    @ViewBuilder
    private func overlay(_ viewer: ViewerModel) -> some View {
        if viewer.request == nil {
            ViewerEmptyState(project: project)
        } else if let doc = viewer.document {
            switch doc.content {
            case .image(let old, let new):
                ImageDiffView(old: old, new: new, leftTitle: doc.leftTitle, rightTitle: doc.rightTitle)
            case .spreadsheet(let workbook, let fileURL):
                ExcelViewerView(
                    workbook: workbook,
                    fileURL: fileURL,
                    sessionKey: viewer.excelSessionKey(for: fileURL),
                    viewer: viewer
                )
            case .message(let title, let detail):
                EmptyListState(symbol: "doc.questionmark", title: title, detail: detail)
            case .text:
                if !viewer.isShowingRenderedMarkdown, let note = doc.note {
                    VStack {
                        Text(note)
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.difElevated).shadow(color: .black.opacity(0.2), radius: 6, y: 2))
                            .padding(.top, 10)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func handleMarkdownPreviewURL(_ url: URL, request: DiffRequest?) -> OpenURLAction.Result {
        let primaryRoot = request?.root ?? project.url
        switch ExternalOpenParser.resolveMarkdownLink(
            url,
            documentURL: request?.fileURL,
            repoRootURL: primaryRoot
        ) {
        case .localAnchor:
            return .handled
        case .openInApp(var target):
            if request?.isDirectFile == true,
               target.mode == .auto,
               target.line == nil,
               LanguageSpec.detect(path: target.fileURL.path).family == .markdown,
               FileManager.default.fileExists(atPath: target.fileURL.path) {
                target.mode = .file
            }
            store.openTargetsFromAgentChat([target], repoRootHint: primaryRoot.path)
            return .handled
        case .openExternal(let externalURL):
            return ExternalOpenParser.isSafeSystemOpenURL(externalURL) ? .systemAction : .handled
        case .invalidLocal(let path):
            if !path.isEmpty {
                store.showToast(L("Path not found: \(path)", "路径不存在：\(path)"))
            }
            return .handled
        }
    }
}

/// Over a file git is merging: how many conflicts are left, which version the left side shows, and Mark as Resolved.
private struct ConflictBar: View {
    @Bindable var project: Project
    let path: String
    @Environment(AppStore.self) private var store

    var body: some View {
        let count = store.viewer.conflictCount
        HStack(spacing: 10) {
            Image(systemName: count > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.ui(size: 12, weight: .semibold))
                .foregroundStyle(count > 0 ? Color.orange : Color.difAdded)
            Text(count == 0 ? L("No conflicts left", "冲突已全部处理") : (count == 1 ? L("1 conflict", "1 处冲突") : L("\(count) conflicts", "\(count) 处冲突")))
                .font(.ui(size: 12, weight: .semibold))
                .foregroundStyle(Color.difText)
                .fixedSize()
            Text(L("Left:", "左侧：")).font(.ui(size: 11.5)).foregroundStyle(Color.difText3).fixedSize()
            GlassTextSegmentedPicker(
                options: ConflictBase.allCases.map { ($0, $0.title) },
                selection: Binding(get: { project.conflictBase }, set: { base in
                    project.conflictBase = base
                    store.syncViewer()
                }),
                equalWidth: false,
                fontSize: 11,
                horizontalPadding: 8,
                verticalPadding: 3
            )
            .fixedSize()
            .help(L("What the left side shows: HEAD’s version, the common ancestor, or the incoming one", "左侧显示的版本：HEAD 的、共同祖先的，或传入的"))
            Spacer(minLength: 8)
            Button {
                store.openThreeWayMerge(in: project, focusing: path)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.merge")
                        .font(.ui(size: 10.5, weight: .semibold))
                    Text(L("3-Way Merge…", "三方合并…"))
                        .font(.ui(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .frame(height: UI.s(24))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difAccent))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .difHelp(L("Open interactive 3-way merge resolver", "打开交互式三方冲突合并工具"))
            Button {
                store.markResolved(path, in: project)
            } label: {
                Text(L("Mark as Resolved", "标记为已解决"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(count == 0 ? Color.white : Color.difText)
                    .padding(.horizontal, 10)
                    .frame(height: UI.s(24))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(count == 0 ? Color.difAccent : Color.difText.opacity(0.1)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .difHelp(L("Mark all conflicts in this file as resolved", "将该文件的所有冲突标记为已解决"))
        }
        .padding(.horizontal, 12)
        .frame(height: UI.s(36))
        .background((count > 0 ? Color.orange : Color.difAdded).opacity(0.1))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.difHairline).frame(height: 1) }
    }
}

private struct ViewerHeader: View {
    let project: Project
    @Environment(AppStore.self) private var store

    /// How much a narrow column leaves out, least needed first: the counts, then the view toggles (they have
    /// shortcuts and menu items), then the rest of the diff's buttons. Finding and the terminal stay.
    private enum Shed: Int, Comparable {
        case nothing, counts, toggles, buttons
        static func < (a: Shed, b: Shed) -> Bool { a.rawValue < b.rawValue }
    }

    var body: some View {
        // Rather than run past the column's edge, which pushed the terminals sideways with it.
        ViewThatFits(in: .horizontal) {
            row(shedding: .nothing)
            row(shedding: .counts)
            row(shedding: .toggles)
            row(shedding: .buttons)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, leadingInset)
        .padding(.trailing, 10)
        .frame(height: store.titlebarHeight)
        .background(WindowDragArea())
    }

    private func row(shedding shed: Shed) -> some View {
        let viewer = store.viewer
        return HStack(spacing: 8) {
            if (store.canNavigateBack || store.canNavigateForward), shed < .buttons {
                HStack(spacing: 2) {
                    IconButton(symbol: "chevron.left", help: L("Navigate Back (⌘[)", "后退 (⌘[)"), size: 11) {
                        store.navigateBack()
                    }
                    .disabled(!store.canNavigateBack)
                    .opacity(store.canNavigateBack ? 1 : 0.35)
                    IconButton(symbol: "chevron.right", help: L("Navigate Forward (⌘])", "前进 (⌘])"), size: 11) {
                        store.navigateForward()
                    }
                    .disabled(!store.canNavigateForward)
                    .opacity(store.canNavigateForward ? 1 : 0.35)
                }
                .frame(maxHeight: .infinity)
                .titlebarClickGuard(horizontalOutset: 4)
                Divider().frame(height: 14)
            }
            if let request = viewer.request {
                FileIcon(path: request.path, size: 13)
                PathLabel(request: request)
                if viewer.isDirty {
                    // Typed and not yet written; it goes to the file a moment after typing stops.
                    Circle()
                        .fill(Color.difText2)
                        .frame(width: UI.s(7), height: UI.s(7))
                        .help(L("Not saved yet · saved when you pause, or with ⌘S", "尚未写入 · 停止输入片刻后自动保存，或按 ⌘S"))
                }
                if let reason = viewer.readOnlyReason {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.fill").font(.ui(size: 9))
                        Text(reason).font(.ui(size: 10.5))
                    }
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difText3.opacity(0.12)))
                    .lineLimit(1)
                    .fixedSize()
                }
                if let doc = viewer.document, case .text = doc.content, !doc.isPlainFile {
                    // The diff of text being edited changes in place; this follows it.
                    let _ = viewer.diffRevision
                    StatBadge(additions: doc.additions, deletions: doc.deletions)
                    if viewer.hunkCount > 0, shed < .counts {
                        Text(differenceLabel(viewer))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            } else {
                Text(project.name).font(.ui(size: 13, weight: .bold)).foregroundStyle(Color.difText2)
            }
            Spacer(minLength: 8)
            if viewer.request != nil, viewer.loadMilliseconds > 0, shed < .counts {
                // Load time, shown because being fast is the point.
                Text(String(format: "%.0f ms", viewer.loadMilliseconds))
                    .font(.ui(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .fixedSize()
                    .help(L("Time to load, diff and highlight this file", "加载、比较并高亮这个文件所用的时间"))
            }
            if viewer.request != nil || AppEnvironment.hasTerminal || !AppEnvironment.isAppStore {
                let tooltipDelay: Duration = .seconds(2)
                HStack(spacing: 6) {
                    if viewer.request != nil {
                        if (viewer.isTextDocument || viewer.isSpreadsheet), shed < .buttons {
                            IconButton(symbol: "arrow.left", help: L("Previous file (⇧⌘[)", "上一个文件 (⇧⌘[)"), hoverTooltipDelay: tooltipDelay) { store.stepFile(-1) }
                            IconButton(symbol: "arrow.right", help: L("Next file (⇧⌘])", "下一个文件 (⇧⌘])"), hoverTooltipDelay: tooltipDelay) { store.stepFile(1) }
                        }
                        if viewer.isTextDocument, let doc = viewer.document, !doc.isPlainFile, shed < .buttons {
                            IconButton(symbol: "arrow.up", help: L("Previous Difference (⇧F7)", "上一处差异 (⇧F7)"), hoverTooltipDelay: tooltipDelay) { viewer.stepDifference(-1) }
                            IconButton(symbol: "arrow.down", help: L("Next Difference (F7)", "下一处差异 (F7)"), hoverTooltipDelay: tooltipDelay) { viewer.stepDifference(1) }
                            if shed < .toggles {
                                Divider().frame(height: 14)
                                if !doc.isAddedOnly {
                                    GlassSegmentedControl(
                                        options: [
                                            .init(false, help: L("Side-by-Side (⌥⌘V)", "并排视图 (⌥⌘V)")) { isSelected, isHovering in
                                                Image(systemName: "rectangle.split.2x1")
                                                    .font(.ui(size: 13, weight: .medium))
                                                    .foregroundStyle(isSelected ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : (isHovering ? Color.difText : Color.difText2))
                                                    .frame(width: UI.s(26), height: UI.s(22))
                                            },
                                            .init(true, help: L("Unified (⌥⌘V)", "合并视图 (⌥⌘V)")) { isSelected, isHovering in
                                                Image(systemName: "rectangle.grid.1x2")
                                                    .font(.ui(size: 13, weight: .medium))
                                                    .foregroundStyle(isSelected ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : (isHovering ? Color.difText : Color.difText2))
                                                    .frame(width: UI.s(26), height: UI.s(22))
                                            },
                                        ],
                                        selection: store.settings.unified,
                                        equalWidth: false,
                                        trackPadding: 2,
                                        spacing: 2,
                                        hoverTooltipDelay: tooltipDelay,
                                        onSelect: { wantsUnified in
                                            if store.settings.unified != wantsUnified {
                                                viewer.toggleUnified()
                                            }
                                        }
                                    )
                                    IconButton(symbol: "rectangle.split.1x2",
                                               help: L("Toggle inline line diff", "显示/隐藏底部行内对比"),
                                               isActive: store.settings.showLineDiffBar,
                                               hoverTooltipDelay: tooltipDelay) {
                                        store.settings.showLineDiffBar.toggle()
                                        store.settings.save()
                                        if store.settings.showLineDiffBar {
                                            viewer.refreshLineDiff()
                                        }
                                    }
                                }
                                IconButton(symbol: "space", help: L("Ignore Whitespace (⌥⌘W)", "忽略空白差异 (⌥⌘W)"), isActive: store.settings.ignoreWhitespace, hoverTooltipDelay: tooltipDelay) {
                                    viewer.toggleWhitespace()
                                }
                                IconButton(symbol: "text.bubble", help: L("Ignore Comment Changes", "忽略注释变更"), isActive: store.settings.ignoreComments, hoverTooltipDelay: tooltipDelay) {
                                    viewer.toggleIgnoreComments()
                                }
                                if !doc.isAddedOnly {
                                    IconButton(symbol: "rectangle.compress.vertical",
                                               help: L("Collapse Unchanged Lines", "折叠未变更行"),
                                               isActive: store.settings.collapseUnchanged,
                                               hoverTooltipDelay: tooltipDelay) {
                                        viewer.toggleCollapseUnchanged()
                                    }
                                }
                                SemanticOptionsMenu(viewer: viewer, hoverTooltipDelay: tooltipDelay)
                            }
                            Divider().frame(height: 14)
                        } else if (viewer.isTextDocument || (viewer.isSpreadsheet && viewer.request?.isDirectFile == true)), shed < .buttons {
                            Divider().frame(height: 14)
                        }
                        if viewer.isTextDocument, shed < .buttons {
                            let available = (viewer.annotating || viewer.canAnnotate) && !viewer.isShowingRenderedMarkdown
                            IconButton(symbol: "person.text.rectangle", help: L("Annotate with Git Blame", "逐行追溯 (Blame)：每行最后由谁在何时修改"),
                                       isActive: viewer.annotating && !viewer.isShowingRenderedMarkdown, size: 12.5, hoverTooltipDelay: tooltipDelay) {
                                viewer.toggleAnnotate()
                            }
                            .disabled(!available)
                            .opacity(available ? 1 : 0.35)
                            .overlay(alignment: .bottomTrailing) {
                                if viewer.isBlaming && !viewer.isShowingRenderedMarkdown {
                                    ProgressView().controlSize(.mini).scaleEffect(0.5).offset(x: 3, y: 3).allowsHitTesting(false)
                                }
                            }
                        }
                        if !viewer.isSpreadsheet {
                            IconButton(symbol: "magnifyingglass", help: L("Find in File (⌃⇧⌘F)", "在文件中查找 (⌃⇧⌘F)"), isActive: viewer.findVisible && !viewer.isShowingRenderedMarkdown, hoverTooltipDelay: tooltipDelay) {
                                if viewer.findVisible && !viewer.isShowingRenderedMarkdown { viewer.hideFind() } else { viewer.showFind() }
                            }
                        }
                        if viewer.isDirectMarkdownDocument {
                            IconButton(
                                symbol: "doc.richtext",
                                help: viewer.isMarkdownRendered
                                    ? L("Show Plain Text", "切换为纯文本显示")
                                    : L("Render Markdown", "切换为 Markdown 渲染显示"),
                                isActive: viewer.isMarkdownRendered,
                                size: 12.5,
                                hoverTooltipDelay: tooltipDelay
                            ) {
                                viewer.toggleMarkdownRendered()
                            }
                        }
                        if shed < .buttons {
                            if let request = viewer.request, !request.isDirectFile, !viewer.isSpreadsheet {
                                let canOpen = store.canOpenCurrentFile
                                IconButton(
                                    symbol: "doc.plaintext",
                                    help: canOpen
                                        ? L("Open File Content", "直接打开当前文件内容")
                                        : L("This file is not in the working tree", "这个文件不在当前工作区里"),
                                    size: 12.5,
                                    hoverTooltipDelay: tooltipDelay
                                ) {
                                    store.openCurrentFile()
                                }
                                .disabled(!canOpen)
                                .opacity(canOpen ? 1 : 0.35)
                            } else if let request = viewer.request, request.isDirectFile {
                                if store.canShowDiffForCurrentFile {
                                    IconButton(
                                        symbol: "arrow.left.arrow.right",
                                        help: L("Show Diff (⌘D)", "查看差异 (⌘D)"),
                                        size: 12,
                                        hoverTooltipDelay: tooltipDelay
                                    ) {
                                        store.showDiffForCurrentFile()
                                    }
                                }
                                let canOpenDefault = store.canOpenCurrentFileWithDefaultApp
                                IconButton(
                                    symbol: "arrow.up.forward.app",
                                    help: canOpenDefault
                                        ? L("Open with Default App", "使用默认程序打开")
                                        : L("File not found on disk", "磁盘上找不到该文件"),
                                    size: 12.5,
                                    hoverTooltipDelay: tooltipDelay
                                ) {
                                    store.openCurrentFileWithDefaultApp()
                                }
                                .disabled(!canOpenDefault)
                                .opacity(canOpenDefault ? 1 : 0.35)
                            }
                        }
                        if (AppEnvironment.hasTerminal || !AppEnvironment.isAppStore), !viewer.isSpreadsheet || shed < .buttons {
                            Divider().frame(height: 14)
                        }
                    }
                    if AppEnvironment.hasTerminal {
                        TerminalToggle(project: project, hoverTooltipDelay: tooltipDelay)
                    }
                    if !AppEnvironment.isAppStore {
                        AgentPaneToggle(hoverTooltipDelay: tooltipDelay)
                    }
                }
                .frame(maxHeight: .infinity)
                .titlebarClickGuard(horizontalOutset: 4)
            }
        }
    }

    /// Leave room for the traffic lights when this header is the leftmost thing in the window.
    private var leadingInset: CGFloat {
        (!store.sidebarVisible && !store.listVisible && !store.isFullScreen) ? 84 : 14
    }

    private func differenceLabel(_ viewer: ViewerModel) -> String {
        let total = viewer.hunkCount
        if let focused = viewer.focusedHunk {
            return L("\(focused + 1) of \(total) differences", "第 \(focused + 1) / \(total) 处差异")
        }
        return total == 1 ? L("1 difference", "1 处差异") : L("\(total) differences", "\(total) 处差异")
    }
}

/// Shows and hides the terminals. Lights up while they are shown, and carries a dot when one rings while they are hidden.
private struct TerminalToggle: View {
    let project: Project
    var hoverTooltipDelay: Duration? = nil
    @Environment(AppStore.self) private var store

    var body: some View {
        let terminals = store.terminals
        IconButton(symbol: "terminal", help: terminals.isVisible ? L("Hide Terminal (⌥F12)", "隐藏终端 (⌥F12)") : L("Show Terminal (⌥F12)", "显示终端 (⌥F12)"),
                   isActive: terminals.isVisible, size: 12.5, hoverTooltipDelay: hoverTooltipDelay) {
            terminals.toggle()
        }
        .overlay(alignment: .topTrailing) {
            if !terminals.isVisible {
                if terminals.needsAttention(project) {
                    Circle().fill(Color.orange).frame(width: 6, height: 6).offset(x: -3, y: 3).allowsHitTesting(false)
                } else if let completion = terminals.completionStatus(for: project) {
                    Circle()
                        .fill(completion == .failed ? Color.red : Color.green)
                        .frame(width: 6, height: 6)
                        .offset(x: -3, y: 3)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// Shows and hides the Alma-inspired multi-turn Agent Workspace pane (Direct edition only), with quick layout switching.
private struct AgentPaneToggle: View {
    var hoverTooltipDelay: Duration? = nil
    @Environment(AppStore.self) private var store

    private var layoutLabel: String {
        switch store.settings.agentLayoutMode {
        case .rightPane: return L("Right Sidebar", "右侧边栏")
        case .replaceViewer: return L("Center Stage", "主视图居中")
        case .detachedWindow: return L("Detached Window", "独立新窗口")
        }
    }

    var body: some View {
        let threads = store.agentWorkspace.threads
        let hasRunning = threads.contains(where: \.isRunning)
        let hasWaiting = threads.contains(where: { $0.latestTurnStatus == .waitingApproval })
        let hasUnread = threads.contains(where: \.hasUnread)
        let isReturnToAgentInReplaceMode = store.settings.agentLayoutMode == .replaceViewer && !store.agentPaneVisible
        IconButton(
            symbol: isReturnToAgentInReplaceMode ? "sparkles" : "bubble.left.and.text.bubble.right",
            help: isReturnToAgentInReplaceMode
                ? L("Return to Agent conversation (⌥⌘I) · Layout: \(layoutLabel) (Right-click to switch)", "返回 Agent 对话视图 (⌥⌘I) · 布局：\(layoutLabel)（右键切换布局）")
                : (store.agentPaneVisible
                    ? L("Hide Agent Workspace (⌥⌘I) · Layout: \(layoutLabel) (Right-click to switch)", "隐藏 Agent 工作区 (⌥⌘I) · 布局：\(layoutLabel)（右键切换布局）")
                    : L("Show Agent Workspace (⌥⌘I) · Layout: \(layoutLabel) (Right-click to switch)", "显示 Agent 工作区 (⌥⌘I) · 布局：\(layoutLabel)（右键切换布局）")),
            isActive: store.agentPaneVisible || isReturnToAgentInReplaceMode,
            size: 12.5,
            hoverTooltipDelay: hoverTooltipDelay
        ) {
            if isReturnToAgentInReplaceMode {
                store.openAgentWorkspace()
            } else {
                store.toggleAgentPane()
            }
        }
        .contextMenu {
            Button {
                store.createAgentThreadAndOpenPane()
            } label: {
                Label(L("New Agent Thread", "新建 Agent 会话"), systemImage: "plus.bubble")
            }
            Divider()
            Button {
                store.setAgentLayoutMode(.rightPane)
            } label: {
                Label(
                    L("Right Sidebar", "右侧边栏") + (store.settings.agentLayoutMode == .rightPane ? " ✓" : ""),
                    systemImage: "sidebar.right"
                )
            }
            Button {
                store.setAgentLayoutMode(.replaceViewer)
            } label: {
                Label(
                    L("Center Stage (Replace Diff)", "主视图居中（替换 Diff 区）") + (store.settings.agentLayoutMode == .replaceViewer ? " ✓" : ""),
                    systemImage: "rectangle.inset.filled"
                )
            }
            Button {
                store.setAgentLayoutMode(.detachedWindow)
            } label: {
                Label(
                    L("Detached Window", "独立新窗口") + (store.settings.agentLayoutMode == .detachedWindow ? " ✓" : ""),
                    systemImage: "macwindow.on.rectangle"
                )
            }
        }
        .overlay(alignment: .topTrailing) {
            if !store.agentPaneVisible && (hasRunning || hasWaiting || hasUnread) {
                Circle()
                    .fill((hasRunning || hasWaiting) ? Color.orange : Color.difAccent)
                    .frame(width: 6, height: 6)
                    .offset(x: -3, y: 3)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct PathLabel: View {
    var request: DiffRequest

    var body: some View {
        let shown = request.displayPath
        let name = (shown as NSString).lastPathComponent
        let directory = (shown as NSString).deletingLastPathComponent
        HStack(spacing: 6) {
            Text(name)
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.status(request.kind))
                .lineLimit(1)
                .layoutPriority(2)
            // These two give way: asking for no width of their own, a long path never makes the header shed buttons.
            if let old = request.oldPath, old != request.path {
                Text("← " + (old as NSString).lastPathComponent)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .frame(minWidth: 0, idealWidth: 0, alignment: .leading)
            }
            if !directory.isEmpty {
                Text(directory)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(minWidth: 0, idealWidth: 0, alignment: .leading)
            }
        }
        .help(request.isExternalFile ? request.fileURL.path : (request.oldPath.map { "\($0) → \(request.path)" } ?? request.path))
    }
}

/// The commit of the line under the pointer in the Annotate column: what it was, who made it and when.
/// Placed under the line, beside the column; it never takes the pointer, so moving along the column stays smooth.
private struct AnnotationCard: View {
    var hover: AnnotationHover
    var lineHeight: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let width = min(UI.s(360), max(200, proxy.size.width - 24))
            let height = UI.s(96)
            let x = min(max(8, hover.anchor.x + 4), max(8, proxy.size.width - width - 8))
            let below = hover.anchor.y + lineHeight + 4
            let y = below + height > proxy.size.height ? max(4, hover.anchor.y - height - 4) : below
            card
                .frame(width: width, alignment: .leading)
                .offset(x: x, y: y)
        }
        .allowsHitTesting(false)
    }

    private var card: some View {
        let entry = hover.entry
        return VStack(alignment: .leading, spacing: 5) {
            Text(entry.summary.isEmpty ? entry.shortHash : entry.summary)
                .font(.ui(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                Text(entry.author).lineLimit(1)
                Text("·")
                Text(entry.date.formatted(date: .abbreviated, time: .shortened)).lineLimit(1)
                Text("(" + entry.date.formatted(.relative(presentation: .named)) + ")").lineLimit(1)
            }
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText2)
            HStack(spacing: 6) {
                Text(entry.shortHash).font(.code(10.5)).foregroundStyle(Color.difAccent)
                Text(L("Click to show this commit", "点击查看这个提交")).font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.difElevated)
                .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
        )
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 1))
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Revision labels above each pane.
private struct PaneTitles: View {
    var left: String
    var right: String
    var unified: Bool

    var body: some View {
        HStack(spacing: 0) {
            if unified {
                label("\(left) → \(right)")
                Spacer()
            } else {
                label(left).frame(maxWidth: .infinity, alignment: .leading)
                Spacer().frame(width: 44)
                label(right).frame(maxWidth: .infinity, alignment: .leading)
                Spacer().frame(width: 12)
            }
        }
        .frame(height: UI.s(22))
        .background(Color.difText.opacity(0.03))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.difHairline.opacity(0.6)).frame(height: 1) }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.ui(size: 10.5, weight: .medium))
            .foregroundStyle(Color.difText3)
            .padding(.horizontal, 12)
            .lineLimit(1)
    }
}

private struct FindBar: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var viewer = store.viewer
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.ui(size: 12)).foregroundStyle(Color.difText3)
            SearchField(text: $viewer.findQuery, placeholder: L("Find in file", "在文件中查找"),
                        font: .ui(size: 13), focusToken: viewer.findFocusToken,
                        onMove: { viewer.stepFind($0 > 0 ? 1 : -1) },
                        onSubmit: { viewer.stepFind(NSEvent.modifierFlags.contains(.shift) ? -1 : 1) },
                        onCancel: { viewer.hideFind() })
                .frame(height: UI.s(20))
            Text(viewer.findQuery.isEmpty ? "" : (viewer.findCount == 0 ? L("No results", "无结果") : "\(viewer.findIndex)/\(viewer.findCount)"))
                .font(.ui(size: 11, design: .rounded))
                .foregroundStyle(viewer.findCount == 0 ? Color.difRemoved : Color.difText3)
                .fixedSize()
            IconButton(symbol: "chevron.up", help: L("Previous (⇧⌘G)", "上一个 (⇧⌘G)"), size: 11) { viewer.stepFind(-1) }
            IconButton(symbol: "chevron.down", help: L("Next (⌘G)", "下一个 (⌘G)"), size: 11) { viewer.stepFind(1) }
            IconButton(symbol: "xmark", help: L("Close (Esc)", "关闭 (Esc)"), size: 11) { viewer.hideFind() }
        }
        .padding(.horizontal, 12)
        .frame(height: UI.s(34))
        .background(Color.difText.opacity(0.05))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.difHairline).frame(height: 1) }
        .onChange(of: viewer.findQuery) { _, _ in viewer.runFind(reveal: true) }
    }
}

/// Shown when nothing is open: the shortcuts worth knowing, as in an empty IntelliJ editor.
private struct ViewerEmptyState: View {
    let project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let hints: [(String, String)] = [
            (L("Search Everywhere", "随处搜索"), L("Double ⇧", "双击 ⇧")),
            (L("Go to File", "查找文件"), "⌘P"),
            (L("Find in Files", "在文件中查找"), "⌘F"),
            (L("Recent Files", "最近的文件"), "⌘E"),
            (L("Next / Previous Difference", "下一处 / 上一处差异"), "F7 / ⇧F7"),
            (L("Git Log", "提交历史"), "⌘9"),
        ]
        let clean = project.hasLoaded && project.changes.isEmpty && project.tab == .changes
        // A tall terminal can leave little room: the shortcuts go first, then the "clean" badge.
        ViewThatFits(in: .vertical) {
            content(clean: clean, hints: hints)
            content(clean: clean, hints: [])
            Color.clear
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(clean: Bool, hints: [(String, String)]) -> some View {
        VStack(spacing: 22) {
            if clean {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.ui(size: 34))
                        .foregroundStyle(Color.difAdded.opacity(0.85))
                    Text(L("Working tree clean", "工作区很干净"))
                        .font(.ui(size: 15, weight: .medium))
                        .foregroundStyle(Color.difText2)
                }
            } else if project.tab == .groups {
                VStack(spacing: 8) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.ui(size: 32))
                        .foregroundStyle(Color.difAccent.opacity(0.8))
                    Text(L("Select a file or hunk in a group", "在左侧点击分组内的文件或改动块查看代码"))
                        .font(.ui(size: 14, weight: .medium))
                        .foregroundStyle(Color.difText2)
                    Text(L("Only hunks belonging to the selected group are shown in the diff.", "右侧仅显示当前选中分组的改动，其他改动自动隐藏。"))
                        .font(.ui(size: 12))
                        .foregroundStyle(Color.difText3)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)
            }
            if !hints.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                    ForEach(hints, id: \.0) { hint in
                        GridRow {
                            Text(hint.0).font(.ui(size: 13)).foregroundStyle(Color.difText2)
                            KeyCaps(shortcut: hint.1, size: 12)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }
}

/// Isolates observation of `viewer.selectionOverlay` so selection changes and scroll-driven
/// popup repositioning never trigger `ViewerPanel` or `MarkdownFilePreviewView` re-evaluation.
private struct ViewerSelectionOverlayHost: View {
    let viewer: ViewerModel
    let project: Project
    let store: AppStore
    @Binding var quickAskDraftTarget: ViewerSelectionOverlay?
    @Binding var quickAskQuestion: String

    var body: some View {
        Group {
            if viewer.selectionOverlay != nil || quickAskDraftTarget != nil {
                SelectionQuickAskOverlay(
                    selection: viewer.selectionOverlay,
                    draftTarget: $quickAskDraftTarget,
                    questionText: $quickAskQuestion,
                    filePath: viewer.request?.path ?? "selection",
                    isDiff: viewer.document?.isPlainFile == false,
                    providerName: store.agentWorkspace.selectedModelSelection.provider.displayName,
                    runtimeMode: store.agentWorkspace.selectedRuntimeMode,
                    onAskInNewThread: { target, question in
                        store.createAgentThreadFromViewerSelection(
                            overlay: target,
                            question: question,
                            targetProject: project
                        )
                        quickAskQuestion = ""
                        quickAskDraftTarget = nil
                    },
                    onQuoteToCurrentThread: { target in
                        store.quoteViewerSelectionIntoCurrentThread(
                            overlay: target,
                            targetProject: project
                        )
                        quickAskQuestion = ""
                        quickAskDraftTarget = nil
                    }
                )
            }
        }
    }
}

/// Reference box allowing a pooled Markdown preview host to keep its live `NSScrollView` scroll provider reachable across detach/re-attach.
@MainActor
final class MarkdownPreviewScrollProviderBox {
    var capture: (() -> (documentKey: String, state: ViewerModel.MarkdownPreviewScrollState)?)?
    var restore: ((ViewerModel.MarkdownPreviewScrollState) -> Void)?
    var prepareForHide: (() -> Void)?
}

/// Observable token relay so a pooled `NSHostingView` can clear text selections without being torn down.
@Observable
@MainActor
final class MarkdownPreviewSelectionClearRelay {
    var clearToken: Int = 0
}

/// Resolved file path metadata for the Markdown preview context menu.
struct MarkdownPreviewFilePathInfo: Equatable, Sendable {
    let fileURL: URL
    let relativePath: String?
    let absolutePath: String

    static func resolve(request: DiffRequest?, projectRootURL: URL?) -> MarkdownPreviewFilePathInfo? {
        guard let request else { return nil }
        let fileURL = request.fileURL
        let absolutePath = fileURL.standardizedFileURL.path
        let relativePath: String? = {
            if let projectRootURL,
               let rel = LSPTargetResolver.relativePath(of: fileURL, inside: projectRootURL) {
                return rel
            }
            if !request.isExternalFile,
               let rel = LSPTargetResolver.relativePath(of: fileURL, inside: request.root) {
                return rel
            }
            if request.isExternalFile,
               let workspaceRoot = request.lspRepoRoot,
               workspaceRoot.path != "/",
               let rel = LSPTargetResolver.relativePath(of: fileURL, inside: workspaceRoot) {
                return rel
            }
            return nil
        }()
        return MarkdownPreviewFilePathInfo(
            fileURL: fileURL,
            relativePath: relativePath,
            absolutePath: absolutePath
        )
    }

    @MainActor
    func makeNSMenuItems(
        onRevealInFinder: @escaping @MainActor (URL) -> Void,
        onCopyPath: @escaping @MainActor (String) -> Void
    ) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let revealItem = ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
            onRevealInFinder(fileURL)
        }
        revealItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        items.append(revealItem)
        items.append(.separator())
        if let relativePath {
            let copyRelItem = ClosureMenuItem(L("Copy Relative Path", "复制相对工程路径")) {
                onCopyPath(relativePath)
            }
            copyRelItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            items.append(copyRelItem)
        }
        let copyAbsItem = ClosureMenuItem(L("Copy Absolute Path", "复制绝对路径")) {
            onCopyPath(absolutePath)
        }
        copyAbsItem.image = NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: nil)
        items.append(copyAbsItem)
        return items
    }
}

/// Mutable callback box updated on every `updateNSView` so pooled `NSHostingView`s never hold stale closures.
@Observable
@MainActor
final class MarkdownPreviewCallbackBox {
    var fileMenuInfo: MarkdownPreviewFilePathInfo? = nil
    @ObservationIgnored var onOpenURL: (URL) -> OpenURLAction.Result = { _ in .systemAction }
    @ObservationIgnored var onSelectionChange: (ViewerSelectionOverlay?) -> Void = { _ in }
    @ObservationIgnored var onAskSelection: (ViewerSelectionOverlay) -> Void = { _ in }
    @ObservationIgnored var onQuoteSelection: (ViewerSelectionOverlay) -> Void = { _ in }
    @ObservationIgnored var onRevealInFinder: (URL) -> Void = { _ in }
    @ObservationIgnored var onCopyPath: (String) -> Void = { _ in }

    func makeDocumentNSMenuItems() -> [NSMenuItem] {
        guard let info = fileMenuInfo else { return [] }
        return info.makeNSMenuItems(
            onRevealInFinder: onRevealInFinder,
            onCopyPath: onCopyPath
        )
    }
}

/// 4-slot LRU pool keeping recently viewed rendered Markdown `NSHostingView`s alive in memory across
/// file and project switches so returning to a large scrolled Markdown file is instantaneous (<2ms).
@MainActor
final class MarkdownPreviewHostPool {
    static let maxCachedDocuments = 4
    static let maxPoolableBytes = 2_000_000
    static let maxTotalPooledBytes = 1_500_000
    static let largeHiddenDocumentThresholdBytes = 128_000

    @MainActor
    final class Entry {
        let documentKey: String
        let markdown: String
        let repoRootPath: String?
        let note: String?
        let colorScheme: ColorScheme
        let typography: MarkdownTypographyStyle
        let callbackBox: MarkdownPreviewCallbackBox
        let clearRelay: MarkdownPreviewSelectionClearRelay
        let scrollProviderBox: MarkdownPreviewScrollProviderBox
        let hostingView: NSHostingView<AnyView>

        init(
            documentKey: String,
            markdown: String,
            repoRootPath: String?,
            note: String?,
            colorScheme: ColorScheme,
            typography: MarkdownTypographyStyle = .current(),
            callbackBox: MarkdownPreviewCallbackBox,
            clearRelay: MarkdownPreviewSelectionClearRelay,
            scrollProviderBox: MarkdownPreviewScrollProviderBox,
            hostingView: NSHostingView<AnyView>
        ) {
            self.documentKey = documentKey
            self.markdown = markdown
            self.repoRootPath = repoRootPath
            self.note = note
            self.colorScheme = colorScheme
            self.typography = typography
            self.callbackBox = callbackBox
            self.clearRelay = clearRelay
            self.scrollProviderBox = scrollProviderBox
            self.hostingView = hostingView
        }

        func matches(
            markdown: String,
            repoRootPath: String?,
            note: String?,
            colorScheme: ColorScheme,
            typography: MarkdownTypographyStyle = .current()
        ) -> Bool {
            self.colorScheme == colorScheme
                && self.typography == typography
                && self.repoRootPath == repoRootPath
                && self.note == note
                && self.markdown.utf8.count == markdown.utf8.count
                && self.markdown == markdown
        }
    }

    private var entriesByKey: [String: Entry] = [:]
    private var lruOrder: [String] = []
    private var totalPooledBytes: Int = 0
    private var activeDocumentKey: String?
    nonisolated(unsafe) private var didHideObserver: NSObjectProtocol?
    nonisolated(unsafe) private var memoryPressureSource: DispatchSourceMemoryPressure?

    init() {
        didHideObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.trimInactiveSlots()
            }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private final class PoolDeinitBox: @unchecked Sendable {
        let observers: [NSObjectProtocol]
        let memorySource: DispatchSourceMemoryPressure?
        init(observers: [NSObjectProtocol], memorySource: DispatchSourceMemoryPressure?) {
            self.observers = observers
            self.memorySource = memorySource
        }
        func cleanup() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            memorySource?.cancel()
        }
    }

    deinit {
        let box = PoolDeinitBox(
            observers: [didHideObserver].compactMap { $0 },
            memorySource: memoryPressureSource
        )
        if Thread.isMainThread {
            box.cleanup()
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
        }
    }

    var cachedCount: Int { entriesByKey.count }
    var cachedTotalBytes: Int { totalPooledBytes }
    var activeKey: String? { activeDocumentKey }

    func setActiveDocumentKey(_ key: String?) {
        activeDocumentKey = (key?.isEmpty == false) ? key : nil
    }

    static func pool(for viewer: ViewerModel) -> MarkdownPreviewHostPool {
        if let existing = viewer.markdownPreviewHostPool as? MarkdownPreviewHostPool {
            return existing
        }
        let created = MarkdownPreviewHostPool()
        viewer.markdownPreviewHostPool = created
        return created
    }

    func matchingEntry(
        documentKey: String,
        markdown: String,
        repoRootPath: String?,
        note: String?,
        colorScheme: ColorScheme,
        typography: MarkdownTypographyStyle = .current()
    ) -> Entry? {
        guard !documentKey.isEmpty, let existing = entriesByKey[documentKey] else { return nil }
        guard existing.matches(
            markdown: markdown,
            repoRootPath: repoRootPath,
            note: note,
            colorScheme: colorScheme,
            typography: typography
        ) else {
            removeEntry(forKey: documentKey)
            return nil
        }
        touch(documentKey)
        return existing
    }

    func store(_ entry: Entry) {
        let entryBytes = entry.markdown.utf8.count
        guard !entry.documentKey.isEmpty, entryBytes <= Self.maxPoolableBytes else { return }
        if let replaced = entriesByKey[entry.documentKey] {
            totalPooledBytes = max(0, totalPooledBytes - replaced.markdown.utf8.count)
            if replaced !== entry {
                replaced.hostingView.removeFromSuperviewWithoutNeedingDisplay()
            }
        }
        entriesByKey[entry.documentKey] = entry
        totalPooledBytes += entryBytes
        touch(entry.documentKey)
        while lruOrder.count > Self.maxCachedDocuments || (lruOrder.count > 1 && totalPooledBytes > Self.maxTotalPooledBytes) {
            guard let oldestIndex = lruOrder.firstIndex(where: { $0 != entry.documentKey }) else { break }
            let oldest = lruOrder.remove(at: oldestIndex)
            if let evicted = entriesByKey.removeValue(forKey: oldest) {
                totalPooledBytes = max(0, totalPooledBytes - evicted.markdown.utf8.count)
                evicted.hostingView.removeFromSuperviewWithoutNeedingDisplay()
            }
        }
    }

    func trimHiddenEntries(
        excludingKey activeKey: String? = nil,
        largeThresholdBytes: Int = largeHiddenDocumentThresholdBytes,
        maxHiddenEntries: Int = 2
    ) {
        let largeHiddenKeys = lruOrder.filter { key in
            guard key != activeKey, let entry = entriesByKey[key] else { return false }
            return entry.markdown.utf8.count >= largeThresholdBytes
        }
        for key in largeHiddenKeys {
            removeEntry(forKey: key)
        }
        let allowedHidden = max(0, maxHiddenEntries)
        var hiddenKeys = lruOrder.filter { $0 != activeKey }
        while hiddenKeys.count > allowedHidden {
            let oldest = hiddenKeys.removeFirst()
            removeEntry(forKey: oldest)
        }
    }

    /// Evicts all hidden background slots while keeping the currently active document mounted.
    func trimInactiveSlots(keeping explicitActiveKey: String? = nil) {
        let keepKey = explicitActiveKey ?? activeDocumentKey
        trimHiddenEntries(
            excludingKey: keepKey,
            largeThresholdBytes: Self.largeHiddenDocumentThresholdBytes,
            maxHiddenEntries: 0
        )
    }

    func handleMemoryPressure() {
        trimInactiveSlots()
    }

    func removeEntry(forKey key: String) {
        if let removed = entriesByKey.removeValue(forKey: key) {
            totalPooledBytes = max(0, totalPooledBytes - removed.markdown.utf8.count)
            removed.hostingView.removeFromSuperviewWithoutNeedingDisplay()
        }
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
    }

    func removeAll() {
        for entry in entriesByKey.values {
            entry.hostingView.removeFromSuperviewWithoutNeedingDisplay()
        }
        entriesByKey.removeAll()
        lruOrder.removeAll()
        totalPooledBytes = 0
    }

    private func touch(_ key: String) {
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
    }
}

/// AppKit container that keeps pooled `MarkdownFilePreviewView` instances mounted inside the window and switches
/// them via `isHidden` (~0.4ms) so returning to a large scrolled Markdown file never rebuilds `LazyVStack`.
private struct CachedMarkdownPreviewHost: NSViewRepresentable {
    let viewer: ViewerModel
    let isActive: Bool
    let documentKey: String
    let markdown: String
    let repoRootPath: String?
    let note: String?
    let fileMenuInfo: MarkdownPreviewFilePathInfo?
    let clearSelectionToken: Int
    let colorScheme: ColorScheme
    let typography: MarkdownTypographyStyle
    let onOpenURL: (URL) -> OpenURLAction.Result
    let onSelectionChange: (ViewerSelectionOverlay?) -> Void
    let onAskSelection: (ViewerSelectionOverlay) -> Void
    let onQuoteSelection: (ViewerSelectionOverlay) -> Void
    let onRevealInFinder: (URL) -> Void
    let onCopyPath: (String) -> Void

    @MainActor
    final class Coordinator {
        weak var viewer: ViewerModel?
        var activeEntry: MarkdownPreviewHostPool.Entry?
        var lastClearSelectionToken: Int = 0
    }

    final class ContainerView: NSView {
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            for sub in subviews where !sub.isHidden && sub.frame != bounds {
                sub.frame = bounds
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ContainerView {
        let container = ContainerView(frame: .zero)
        container.autoresizesSubviews = true
        context.coordinator.viewer = viewer
        context.coordinator.lastClearSelectionToken = clearSelectionToken
        syncHostedPreview(in: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        context.coordinator.viewer = viewer
        syncHostedPreview(in: nsView, coordinator: context.coordinator)
        if context.coordinator.lastClearSelectionToken != clearSelectionToken {
            context.coordinator.lastClearSelectionToken = clearSelectionToken
            context.coordinator.activeEntry?.clearRelay.clearToken += 1
        }
    }

    static func dismantleNSView(_ nsView: ContainerView, coordinator: Coordinator) {
        if let active = coordinator.activeEntry {
            if let captured = active.scrollProviderBox.capture?() {
                coordinator.viewer?.recordMarkdownPreviewScroll(captured.state, forKey: captured.documentKey)
            }
            active.scrollProviderBox.prepareForHide?()
            active.clearRelay.clearToken += 1
            active.hostingView.isHidden = true
            active.hostingView.removeFromSuperviewWithoutNeedingDisplay()
            if coordinator.viewer?.loadedMarkdownDocumentKey == active.documentKey {
                coordinator.viewer?.activeMarkdownScrollProvider = nil
            }
        }
        if let viewer = coordinator.viewer {
            let pool = MarkdownPreviewHostPool.pool(for: viewer)
            pool.setActiveDocumentKey(nil)
            pool.trimHiddenEntries(
                excludingKey: nil,
                largeThresholdBytes: MarkdownPreviewHostPool.largeHiddenDocumentThresholdBytes,
                maxHiddenEntries: 1
            )
        }
        coordinator.activeEntry = nil
    }

    @MainActor
    private func hideOutgoing(_ outgoing: MarkdownPreviewHostPool.Entry) {
        if let captured = outgoing.scrollProviderBox.capture?() {
            viewer.recordMarkdownPreviewScroll(captured.state, forKey: captured.documentKey)
        }
        outgoing.scrollProviderBox.prepareForHide?()
        outgoing.clearRelay.clearToken += 1
        outgoing.hostingView.isHidden = true
        outgoing.hostingView.window?.invalidateCursorRects(for: outgoing.hostingView)
    }

    @MainActor
    private func syncHostedPreview(in container: ContainerView, coordinator: Coordinator) {
        let pool = MarkdownPreviewHostPool.pool(for: viewer)

        guard isActive, !documentKey.isEmpty else {
            if let outgoing = coordinator.activeEntry {
                hideOutgoing(outgoing)
                if viewer.loadedMarkdownDocumentKey == outgoing.documentKey {
                    viewer.activeMarkdownScrollProvider = nil
                }
                coordinator.activeEntry = nil
            }
            pool.setActiveDocumentKey(nil)
            pool.trimHiddenEntries(excludingKey: nil)
            return
        }

        if let current = coordinator.activeEntry,
           current.documentKey == documentKey,
           current.matches(
               markdown: markdown,
               repoRootPath: repoRootPath,
               note: note,
               colorScheme: colorScheme,
               typography: typography
           ) {
            pool.setActiveDocumentKey(current.documentKey)
            updateCallbacks(on: current.callbackBox)
            if let capture = current.scrollProviderBox.capture {
                viewer.activeMarkdownScrollProvider = capture
            }
            reveal(current.hostingView, in: container)
            return
        }

        if let outgoing = coordinator.activeEntry {
            hideOutgoing(outgoing)
        }

        if let cached = pool.matchingEntry(
            documentKey: documentKey,
            markdown: markdown,
            repoRootPath: repoRootPath,
            note: note,
            colorScheme: colorScheme,
            typography: typography
        ) {
            pool.setActiveDocumentKey(cached.documentKey)
            updateCallbacks(on: cached.callbackBox)
            let target = viewer.consumeMarkdownPreviewRestoreTarget(forKey: documentKey)
            if let capture = cached.scrollProviderBox.capture {
                viewer.activeMarkdownScrollProvider = capture
            }
            reveal(cached.hostingView, in: container)
            if let target {
                cached.scrollProviderBox.restore?(target)
            }
            coordinator.activeEntry = cached
            return
        }

        let callbackBox = MarkdownPreviewCallbackBox()
        updateCallbacks(on: callbackBox)
        let clearRelay = MarkdownPreviewSelectionClearRelay()
        let scrollProviderBox = MarkdownPreviewScrollProviderBox()

        let rootView = AnyView(
            MarkdownFilePreviewView(
                viewer: viewer,
                documentKey: documentKey,
                markdown: markdown,
                repoRootPath: repoRootPath,
                note: note,
                clearSelectionToken: clearSelectionToken,
                clearRelay: clearRelay,
                scrollProviderBox: scrollProviderBox,
                callbackBox: callbackBox,
                onOpenURL: { url in callbackBox.onOpenURL(url) },
                onSelectionChange: { sel in callbackBox.onSelectionChange(sel) },
                onAskSelection: { target in callbackBox.onAskSelection(target) },
                onQuoteSelection: { target in callbackBox.onQuoteSelection(target) }
            )
            .environment(\.colorScheme, colorScheme)
            .environment(\.almaMarkdownTypography, typography)
        )
        let hostingView = NSHostingView(rootView: rootView)
        let entry = MarkdownPreviewHostPool.Entry(
            documentKey: documentKey,
            markdown: markdown,
            repoRootPath: repoRootPath,
            note: note,
            colorScheme: colorScheme,
            typography: typography,
            callbackBox: callbackBox,
            clearRelay: clearRelay,
            scrollProviderBox: scrollProviderBox,
            hostingView: hostingView
        )
        pool.store(entry)
        pool.setActiveDocumentKey(entry.documentKey)
        reveal(hostingView, in: container)
        coordinator.activeEntry = entry
    }

    @MainActor
    private func updateCallbacks(on box: MarkdownPreviewCallbackBox) {
        if box.fileMenuInfo != fileMenuInfo {
            box.fileMenuInfo = fileMenuInfo
        }
        box.onOpenURL = onOpenURL
        box.onSelectionChange = onSelectionChange
        box.onAskSelection = onAskSelection
        box.onQuoteSelection = onQuoteSelection
        box.onRevealInFinder = onRevealInFinder
        box.onCopyPath = onCopyPath
    }

    @MainActor
    private func reveal(_ hostingView: NSView, in container: NSView) {
        if hostingView.superview !== container {
            hostingView.removeFromSuperviewWithoutNeedingDisplay()
            hostingView.frame = container.bounds
            hostingView.autoresizingMask = [.width, .height]
            hostingView.isHidden = false
            container.addSubview(hostingView)
            hostingView.window?.invalidateCursorRects(for: hostingView)
        } else {
            if hostingView.frame != container.bounds {
                hostingView.frame = container.bounds
            }
            if hostingView.isHidden {
                hostingView.isHidden = false
                hostingView.window?.invalidateCursorRects(for: hostingView)
            }
        }
    }
}

/// AppKit `NSScrollView` bridge that synchronously captures and flicker-free restores scroll positions
/// for `MarkdownFilePreviewView` (compatible with both eager `VStack` and large `LazyVStack` previews).
private struct MarkdownPreviewScrollBridge: NSViewRepresentable {
    let viewer: ViewerModel
    let documentKey: String
    let anchorRegistry: AlmaMarkdownRowAnchorRegistry
    let scrollProxy: ScrollViewProxy
    var scrollProviderBox: MarkdownPreviewScrollProviderBox? = nil

    @MainActor
    final class Coordinator {
        weak var viewer: ViewerModel?
        weak var scrollView: NSScrollView?
        weak var anchorRegistry: AlmaMarkdownRowAnchorRegistry?
        weak var scrollProviderBox: MarkdownPreviewScrollProviderBox?
        var scrollProxy: ScrollViewProxy?
        var documentKey: String = ""
        var isRestoring = false
        var hasUserScrolledSinceAttach = false
        var pendingTarget: ViewerModel.MarkdownPreviewScrollState?
        nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
        nonisolated(unsafe) var liveScrollStartObserver: NSObjectProtocol?
        nonisolated(unsafe) var liveScrollEndObserver: NSObjectProtocol?
        nonisolated(unsafe) var docFrameObserver: NSObjectProtocol?
        nonisolated(unsafe) var restoreTask: Task<Void, Never>?
        nonisolated(unsafe) var recordDebounceTimer: Timer?

        private final class TimerCleanupBox: @unchecked Sendable {
            let timer: Timer
            init(_ timer: Timer) { self.timer = timer }
            func invalidate() { timer.invalidate() }
        }

        deinit {
            restoreTask?.cancel()
            if let timer = recordDebounceTimer {
                let box = TimerCleanupBox(timer)
                if Thread.isMainThread {
                    box.invalidate()
                } else {
                    DispatchQueue.main.async { box.invalidate() }
                }
            }
            if let obs = boundsObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = liveScrollStartObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = liveScrollEndObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = docFrameObserver { NotificationCenter.default.removeObserver(obs) }
        }

        func detachObservers() {
            restoreTask?.cancel()
            restoreTask = nil
            recordDebounceTimer?.invalidate()
            recordDebounceTimer = nil
            if let obs = boundsObserver { NotificationCenter.default.removeObserver(obs); boundsObserver = nil }
            if let obs = liveScrollStartObserver { NotificationCenter.default.removeObserver(obs); liveScrollStartObserver = nil }
            if let obs = liveScrollEndObserver { NotificationCenter.default.removeObserver(obs); liveScrollEndObserver = nil }
            if let obs = docFrameObserver { NotificationCenter.default.removeObserver(obs); docFrameObserver = nil }
        }

        static func topOffsetY(of scrollView: NSScrollView) -> CGFloat? {
            guard let docView = scrollView.documentView else { return nil }
            let clipView = scrollView.contentView
            let clipBounds = clipView.bounds
            let docHeight = docView.bounds.height
            let visibleHeight = clipBounds.height
            let maxY = max(0, docHeight - visibleHeight)
            let raw: CGFloat = clipView.isFlipped
                ? clipBounds.origin.y
                : max(0, docHeight - visibleHeight - clipBounds.origin.y)
            return min(maxY, max(0, raw))
        }

        @discardableResult
        static func scrollToTopOffsetY(_ offsetY: CGFloat, in scrollView: NSScrollView) -> Bool {
            guard let docView = scrollView.documentView else { return false }
            let clipView = scrollView.contentView
            let clipBounds = clipView.bounds
            let docHeight = docView.bounds.height
            let visibleHeight = clipBounds.height
            guard docHeight > 1, visibleHeight > 1 else { return false }
            let maxY = max(0, docHeight - visibleHeight)
            let clamped = min(maxY, max(0, offsetY))
            let desiredOriginY: CGFloat = clipView.isFlipped
                ? clamped
                : max(0, docHeight - visibleHeight - clamped)
            let currentOrigin = clipBounds.origin
            if abs(currentOrigin.y - desiredOriginY) > 0.5 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clipView.setBoundsOrigin(NSPoint(x: currentOrigin.x, y: desiredOriginY))
                scrollView.reflectScrolledClipView(clipView)
                CATransaction.commit()
            }
            return maxY + 1 >= offsetY
        }

        private func isScrollViewLaidOut(in scrollView: NSScrollView) -> Bool {
            guard scrollView.window != nil,
                  !scrollView.isHiddenOrHasHiddenAncestor,
                  scrollView.contentView.bounds.height > 10,
                  scrollView.contentView.bounds.width > 10,
                  let docView = scrollView.documentView,
                  docView.bounds.height > 10 else {
                return false
            }
            return true
        }

        private var isScrollViewReadyForCapture: Bool {
            guard !isRestoring, let scrollView else { return false }
            return isScrollViewLaidOut(in: scrollView)
        }

        func captureCurrentState() -> ViewerModel.MarkdownPreviewScrollState? {
            guard isScrollViewReadyForCapture, let scrollView, let offsetY = Self.topOffsetY(of: scrollView) else {
                return nil
            }
            let anchor = anchorRegistry?.topmostVisibleRow(in: scrollView)
            return ViewerModel.MarkdownPreviewScrollState(
                offsetY: offsetY,
                anchorRowIndex: anchor?.rowIndex,
                anchorRowDeltaY: anchor?.deltaY ?? 0
            )
        }

        func attach(to newScrollView: NSScrollView, key: String) {
            let scrollViewChanged = (scrollView !== newScrollView)
            let keyChanged = (documentKey != key)
            guard scrollViewChanged || keyChanged else { return }

            if keyChanged, !documentKey.isEmpty, !isRestoring, let state = captureCurrentState() {
                viewer?.recordMarkdownPreviewScroll(state, forKey: documentKey)
            }

            detachObservers()
            revealDocumentImmediately()

            scrollView = newScrollView
            documentKey = key
            hasUserScrolledSinceAttach = false

            let clipView = newScrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsChanged()
                }
            }
            liveScrollStartObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: newScrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleUserScrollStart()
                }
            }
            liveScrollEndObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: newScrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.flushRecordNow()
                }
            }
            if let docView = newScrollView.documentView {
                docView.postsFrameChangedNotifications = true
                docFrameObserver = NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification,
                    object: docView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reapplyPendingRestoreIfNeeded()
                    }
                }
            }

            registerProvider()
            beginRestoreIfNeeded(forKey: key)
        }

        func registerProvider() {
            let provider: () -> (documentKey: String, state: ViewerModel.MarkdownPreviewScrollState)? = { [weak self] in
                guard let self, !self.documentKey.isEmpty, let state = self.captureCurrentState() else {
                    return nil
                }
                return (self.documentKey, state)
            }
            scrollProviderBox?.capture = provider
            scrollProviderBox?.restore = { [weak self] target in
                self?.restoreToTargetIfNeeded(target)
            }
            scrollProviderBox?.prepareForHide = { [weak self] in
                self?.prepareForHide()
            }
            viewer?.activeMarkdownScrollProvider = provider
        }

        func prepareForHide() {
            recordDebounceTimer?.invalidate()
            recordDebounceTimer = nil
            if isRestoring {
                finishRestoration()
            }
        }

        func handleUserScrollStart() {
            hasUserScrolledSinceAttach = true
            if isRestoring {
                finishRestoration()
            }
        }

        func handleBoundsChanged() {
            guard isScrollViewReadyForCapture, !documentKey.isEmpty else {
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
                    self?.flushRecordNow()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            recordDebounceTimer = timer
        }

        func flushRecordNow() {
            recordDebounceTimer?.invalidate()
            recordDebounceTimer = nil
            guard !isRestoring, !documentKey.isEmpty, let state = captureCurrentState() else { return }
            viewer?.recordMarkdownPreviewScroll(state, forKey: documentKey)
        }

        private func revealDocumentImmediately() {
            guard let docView = scrollView?.documentView else { return }
            if docView.alphaValue < 0.99 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                docView.alphaValue = 1
                CATransaction.commit()
            }
        }

        private func finishRestoration() {
            restoreTask?.cancel()
            restoreTask = nil
            isRestoring = false
            pendingTarget = nil
            revealDocumentImmediately()
        }

        private func isAlreadyAtTarget(_ target: ViewerModel.MarkdownPreviewScrollState, in scrollView: NSScrollView) -> Bool {
            guard isScrollViewLaidOut(in: scrollView) else { return false }
            if let rowIndex = target.anchorRowIndex {
                if let currentDelta = anchorRegistry?.verticalDelta(forRowIndex: rowIndex, in: scrollView) {
                    return abs(currentDelta - target.anchorRowDeltaY) <= 2.0
                }
                if target.offsetY > 2 {
                    return false
                }
            }
            guard let currentOffset = Self.topOffsetY(of: scrollView) else { return false }
            let docHeight = scrollView.documentView?.bounds.height ?? 0
            let visibleHeight = scrollView.contentView.bounds.height
            let clampedTarget = min(max(0, docHeight - visibleHeight), max(0, target.offsetY))
            return abs(currentOffset - clampedTarget) <= 2.0
        }

        private func applyExactTarget(_ target: ViewerModel.MarkdownPreviewScrollState, in scrollView: NSScrollView) -> Bool {
            guard isScrollViewLaidOut(in: scrollView) else { return false }
            // Prefer row-anchor alignment when that row is mounted (immune to width/font reflow drift in LazyVStack).
            if let rowIndex = target.anchorRowIndex,
               let currentDelta = anchorRegistry?.verticalDelta(forRowIndex: rowIndex, in: scrollView),
               let currentTop = Self.topOffsetY(of: scrollView) {
                let desiredTop = currentTop + (currentDelta - target.anchorRowDeltaY)
                if abs(desiredTop - currentTop) > 0.5 {
                    _ = Self.scrollToTopOffsetY(desiredTop, in: scrollView)
                }
                return true
            }
            return Self.scrollToTopOffsetY(target.offsetY, in: scrollView)
        }

        private func reapplyPendingRestoreIfNeeded() {
            guard isRestoring, !hasUserScrolledSinceAttach, let scrollView, let target = pendingTarget else { return }
            _ = applyExactTarget(target, in: scrollView)
        }

        func nudgePendingRestoreIfNeeded() {
            reapplyPendingRestoreIfNeeded()
        }

        func restoreToTargetIfNeeded(_ target: ViewerModel.MarkdownPreviewScrollState) {
            guard target.offsetY > 1 || (target.anchorRowIndex ?? 0) > 0 else { return }
            if let scrollView, isAlreadyAtTarget(target, in: scrollView) {
                return
            }
            beginRestore(target: target)
        }

        private func beginRestoreIfNeeded(forKey key: String) {
            guard !key.isEmpty, let viewer else { return }
            guard let target = viewer.consumeMarkdownPreviewRestoreTarget(forKey: key),
                  target.offsetY > 1 || (target.anchorRowIndex ?? 0) > 0 else {
                finishRestoration()
                return
            }
            beginRestore(target: target)
        }

        private func beginRestore(target: ViewerModel.MarkdownPreviewScrollState) {
            guard let scrollView else { return }
            restoreTask?.cancel()
            restoreTask = nil
            recordDebounceTimer?.invalidate()
            recordDebounceTimer = nil

            hasUserScrolledSinceAttach = false
            isRestoring = true
            pendingTarget = target

            // Hide document layer in the same transaction before first paint so top-of-doc never flashes.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollView.documentView?.alphaValue = 0
            CATransaction.commit()

            var reachedImmediately = false
            if isScrollViewLaidOut(in: scrollView) {
                scrollView.layoutSubtreeIfNeeded()
                scrollView.documentView?.layoutSubtreeIfNeeded()
                if let anchorIndex = target.anchorRowIndex,
                   anchorRegistry?.verticalDelta(forRowIndex: anchorIndex, in: scrollView) != nil {
                    reachedImmediately = applyExactTarget(target, in: scrollView)
                } else if target.anchorRowIndex == nil {
                    reachedImmediately = Self.scrollToTopOffsetY(target.offsetY, in: scrollView)
                }
            }

            restoreTask = Task { @MainActor [weak self] in
                if reachedImmediately {
                    await Task.yield()
                    guard let self, !Task.isCancelled, !self.hasUserScrolledSinceAttach, let sv = self.scrollView else {
                        self?.finishRestoration()
                        return
                    }
                    _ = self.applyExactTarget(target, in: sv)
                    self.finishRestoration()
                    return
                }

                // Wait until the scroll view is in a window with non-zero viewport bounds, then materialize any
                // LazyVStack anchor row and wait briefly for SwiftUI layout before revealing.
                var didSendScrollTo = false
                var lastDocHeight: CGFloat = -1
                var stableHeightTicks = 0

                for tick in 0..<28 {
                    if tick == 0 {
                        await Task.yield()
                    } else {
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                    guard let self, !Task.isCancelled, !self.hasUserScrolledSinceAttach, let sv = self.scrollView else {
                        self?.finishRestoration()
                        return
                    }
                    guard self.isScrollViewLaidOut(in: sv) else {
                        continue
                    }

                    sv.layoutSubtreeIfNeeded()
                    sv.documentView?.layoutSubtreeIfNeeded()

                    if let anchorIndex = target.anchorRowIndex {
                        if self.anchorRegistry?.verticalDelta(forRowIndex: anchorIndex, in: sv) != nil {
                            _ = self.applyExactTarget(target, in: sv)
                            try? await Task.sleep(for: .milliseconds(16))
                            guard !Task.isCancelled, !self.hasUserScrolledSinceAttach, let sv2 = self.scrollView else {
                                self.finishRestoration()
                                return
                            }
                            _ = self.applyExactTarget(target, in: sv2)
                            self.finishRestoration()
                            return
                        }
                        if !didSendScrollTo, let proxy = self.scrollProxy {
                            didSendScrollTo = true
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                proxy.scrollTo(AlmaMarkdownRowAnchorID(index: anchorIndex), anchor: .top)
                            }
                            continue
                        }
                    } else if Self.scrollToTopOffsetY(target.offsetY, in: sv) {
                        try? await Task.sleep(for: .milliseconds(16))
                        guard !Task.isCancelled, !self.hasUserScrolledSinceAttach, let sv2 = self.scrollView else {
                            self.finishRestoration()
                            return
                        }
                        _ = Self.scrollToTopOffsetY(target.offsetY, in: sv2)
                        self.finishRestoration()
                        return
                    }

                    let currentDocHeight = sv.documentView?.bounds.height ?? 0
                    if abs(currentDocHeight - lastDocHeight) <= 1.0 {
                        stableHeightTicks += 1
                    } else {
                        lastDocHeight = currentDocHeight
                        stableHeightTicks = 0
                    }
                    if didSendScrollTo && stableHeightTicks >= 4 {
                        break
                    }
                }

                guard let self, !Task.isCancelled, !self.hasUserScrolledSinceAttach, let svFinal = self.scrollView else {
                    self?.finishRestoration()
                    return
                }
                if self.isScrollViewLaidOut(in: svFinal) {
                    _ = self.applyExactTarget(target, in: svFinal)
                }
                self.finishRestoration()
            }
        }

        func dismantle() {
            if !isRestoring, !documentKey.isEmpty, let state = captureCurrentState() {
                viewer?.recordMarkdownPreviewScroll(state, forKey: documentKey)
            }
            revealDocumentImmediately()
            detachObservers()
            scrollView = nil
            if let viewer, viewer.activeMarkdownScrollProvider != nil {
                // Keep any newer preview's provider intact; clear only if this view was the last active one.
                if viewer.loadedMarkdownDocumentKey == documentKey {
                    viewer.activeMarkdownScrollProvider = nil
                }
            }
        }
    }

    final class ProbeView: NSView {
        weak var coordinator: Coordinator?
        var pendingKey: String = ""

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            tryAttach()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tryAttach()
        }

        override func layout() {
            super.layout()
            tryAttach()
        }

        func tryAttach() {
            if let sv = enclosingScrollView {
                coordinator?.attach(to: sv, key: pendingKey)
                coordinator?.nudgePendingRestoreIfNeeded()
            } else if window != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let sv = self.enclosingScrollView else { return }
                    self.coordinator?.attach(to: sv, key: self.pendingKey)
                    self.coordinator?.nudgePendingRestoreIfNeeded()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ProbeView {
        let coord = context.coordinator
        coord.viewer = viewer
        coord.anchorRegistry = anchorRegistry
        coord.scrollProviderBox = scrollProviderBox
        coord.scrollProxy = scrollProxy
        let view = ProbeView(frame: .zero)
        view.coordinator = coord
        view.pendingKey = documentKey
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        let coord = context.coordinator
        coord.viewer = viewer
        coord.anchorRegistry = anchorRegistry
        coord.scrollProviderBox = scrollProviderBox
        coord.scrollProxy = scrollProxy
        nsView.pendingKey = documentKey
        nsView.tryAttach()
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        coordinator.dismantle()
    }
}

/// Collision-free memoization box for resolving selected text back to Markdown source line numbers.
@MainActor
final class MarkdownPreviewLineRangeMemoBox {
    private var lastMarkdownUTF8Count: Int = -1
    private var lastMarkdown: String = ""
    private var lastSelectedText: String = ""
    private var lastRange: ClosedRange<Int> = 1...1

    func resolve(selectedText: String, in markdown: String) -> ClosedRange<Int> {
        let bytes = markdown.utf8.count
        if lastMarkdownUTF8Count == bytes,
           lastSelectedText == selectedText,
           lastMarkdown == markdown {
            return lastRange
        }
        let computed = MarkdownDocumentSourceLocator.lineRange(forSelectedText: selectedText, in: markdown)
        lastMarkdownUTF8Count = bytes
        lastMarkdown = markdown
        lastSelectedText = selectedText
        lastRange = computed
        return computed
    }
}

/// Rendered Markdown preview overlay for directly opened `.md` / `.markdown` / `.mdx` files.
private struct MarkdownFilePreviewView: View {
    @Environment(\.almaMarkdownTypography) private var envTypography
    let viewer: ViewerModel
    let documentKey: String
    let markdown: String
    let repoRootPath: String?
    var fontSize: CGFloat? = nil
    let note: String?
    var clearSelectionToken: Int = 0
    var clearRelay: MarkdownPreviewSelectionClearRelay? = nil
    var scrollProviderBox: MarkdownPreviewScrollProviderBox? = nil
    var callbackBox: MarkdownPreviewCallbackBox? = nil
    let onOpenURL: (URL) -> OpenURLAction.Result
    var onSelectionChange: (ViewerSelectionOverlay?) -> Void = { _ in }
    var onAskSelection: (ViewerSelectionOverlay) -> Void = { _ in }
    var onQuoteSelection: (ViewerSelectionOverlay) -> Void = { _ in }

    @State private var anchorBox = AlmaMarkdownAnchorBox()
    @State private var rowAnchorRegistry = AlmaMarkdownRowAnchorRegistry()
    @State private var lineRangeMemo = MarkdownPreviewLineRangeMemoBox()

    private func makeOverlay(text: String, anchorRect: CGRect) -> ViewerSelectionOverlay {
        let range = lineRangeMemo.resolve(selectedText: text, in: markdown)
        return ViewerSelectionOverlay(
            text: text,
            lineRange: range,
            pane: .right,
            anchorRect: anchorRect
        )
    }

    var body: some View {
        GeometryReader { geo in
            let horizontalPadding: CGFloat = geo.size.width < 560 ? 18 : 28
            let contentWidth = min(920, max(240, geo.size.width - horizontalPadding * 2))

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let note, !note.isEmpty {
                            Text(note)
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.difElevated))
                                .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
                        }

                        if !AlmaThreadTurnView.hasNonWhitespaceContent(markdown) {
                            EmptyListState(
                                symbol: "doc.richtext",
                                title: L("Empty Markdown File", "Markdown 文件内容为空"),
                                detail: L("Switch to plain text to start writing.", "可点击右上角按钮切换回纯文本进行编辑。")
                            )
                            .frame(maxWidth: .infinity, minHeight: max(180, geo.size.height - 96))
                        } else {
                            AlmaMarkdownView(
                                markdown: markdown,
                                repoRootPath: repoRootPath,
                                fontSize: fontSize,
                                isStreaming: false,
                                useLazyLayout: markdown.utf8.count > 2_000,
                                showsBuiltInSelectionPill: false,
                                enableMultiBlockSelection: true,
                                externalSelectionClearToken: clearSelectionToken + (clearRelay?.clearToken ?? 0),
                                onOpenURL: onOpenURL,
                                onExternalSelectionChanged: { update in
                                    if let update {
                                        onSelectionChange(makeOverlay(text: update.text, anchorRect: update.anchorRect))
                                    } else {
                                        onSelectionChange(nil)
                                    }
                                },
                                onViewerAskSelection: { text, rect in
                                    onAskSelection(makeOverlay(text: text, anchorRect: rect))
                                },
                                onViewerQuoteSelection: { text, rect in
                                    onQuoteSelection(makeOverlay(text: text, anchorRect: rect))
                                },
                                onDocumentContextMenuItems: {
                                    callbackBox?.makeDocumentNSMenuItems() ?? []
                                },
                                rowAnchorRegistry: rowAnchorRegistry
                            )
                            .equatable()
                            .environment(\.almaMarkdownMaxWidth, contentWidth)
                            .environment(\.almaTimelineViewportHeight, geo.size.height)
                            .environment(\.almaMarkdownExternalAnchorBox, anchorBox)
                        }
                    }
                    .frame(maxWidth: 920, alignment: .leading)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, 22)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .contextMenu {
                        markdownPreviewContextMenu()
                    }
                    .background(
                        MarkdownPreviewScrollBridge(
                            viewer: viewer,
                            documentKey: documentKey,
                            anchorRegistry: rowAnchorRegistry,
                            scrollProxy: scrollProxy,
                            scrollProviderBox: scrollProviderBox
                        )
                        .allowsHitTesting(false)
                    )
                }
                .id(documentKey)
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .background(
                AlmaMarkdownAnchorBoxBridge(box: anchorBox)
                    .allowsHitTesting(false)
            )
            .task(id: PrewarmKey(
                markdownCount: markdown.utf8.count,
                markdownPrefix: String(markdown.prefix(64)),
                markdownSuffix: String(markdown.suffix(64)),
                repoRootPath: repoRootPath,
                widthBucket: Int(contentWidth / 64),
                mermaidStyle: (envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)).mermaidTextStyle
            )) {
                let source = markdown
                let root = repoRootPath
                let width = contentWidth
                let mermaidStyle = (envTypography ?? MarkdownTypographyStyle.current(fontSizeOverride: fontSize)).mermaidTextStyle
                await Task.detached(priority: .utility) {
                    MarkdownBlockCache.shared.prewarm(
                        markdowns: [source],
                        repoRootPath: root,
                        mermaidAvailableWidth: width,
                        mermaidTextStyle: mermaidStyle
                    )
                }.value
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func markdownPreviewContextMenu() -> some View {
        if let info = callbackBox?.fileMenuInfo {
            Button {
                callbackBox?.onRevealInFinder(info.fileURL)
            } label: {
                Label(L("Reveal in Finder", "在 Finder 中显示"), systemImage: "folder")
            }
            Divider()
            if let relativePath = info.relativePath {
                Button {
                    callbackBox?.onCopyPath(relativePath)
                } label: {
                    Label(L("Copy Relative Path", "复制相对工程路径"), systemImage: "doc.on.doc")
                }
            }
            Button {
                callbackBox?.onCopyPath(info.absolutePath)
            } label: {
                Label(L("Copy Absolute Path", "复制绝对路径"), systemImage: "doc.on.doc.fill")
            }
        }
    }

    private struct PrewarmKey: Hashable {
        let markdownCount: Int
        let markdownPrefix: String
        let markdownSuffix: String
        let repoRootPath: String?
        let widthBucket: Int
        let mermaidStyle: MermaidTextStyle
    }
}

/// Before/after for image files.
private struct ImageDiffView: View {
    var old: Data?
    var new: Data?
    var leftTitle: String
    var rightTitle: String

    var body: some View {
        HStack(spacing: 16) {
            if let old { ImagePane(data: old, title: leftTitle.isEmpty ? L("Before", "之前") : leftTitle, tint: Color.difRemoved) }
            if let new { ImagePane(data: new, title: rightTitle.isEmpty ? L("Current", "当前") : rightTitle, tint: Color.difAdded) }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ImagePane: View {
    var data: Data
    var title: String
    var tint: Color

    var body: some View {
        let image = NSImage(data: data)
        let pixels: CGSize = {
            guard let rep = image?.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return .zero }
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }()
        VStack(spacing: 10) {
            GeometryReader { proxy in
                // Fit the pane, but never magnify beyond 4x: icons stay inspectable, nothing turns to mush.
                let fit = pixels == .zero ? 1 : min((proxy.size.width - 24) / pixels.width, (proxy.size.height - 24) / pixels.height)
                let scale = max(0.01, min(fit, 4))
                ZStack {
                    Checkerboard()
                    if let image, pixels != .zero {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(scale > 1 ? .none : .high)
                            .frame(width: pixels.width * scale, height: pixels.height * scale)
                    } else {
                        Text(L("Cannot preview this image", "无法预览该图片")).font(.ui(size: 12)).foregroundStyle(Color.difText3)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .overlay(alignment: .bottomTrailing) {
                    if pixels != .zero {
                        Text("\(Int((scale * 100).rounded()))%")
                            .font(.ui(size: 10.5, weight: .medium, design: .rounded))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.difElevated.opacity(0.9)))
                            .padding(8)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.5), lineWidth: 1))
            HStack(spacing: 8) {
                Text(title).font(.ui(size: 12, weight: .semibold)).foregroundStyle(tint)
                if pixels != .zero {
                    Text("\(Int(pixels.width)) × \(Int(pixels.height))")
                }
                Text(data.count.byteSizeString)
            }
            .font(.ui(size: 11.5, design: .rounded))
            .foregroundStyle(Color.difText2)
        }
    }
}

/// The transparency grid behind an image. A pattern colour on a bare layer: the compositor
/// tiles one 20 pt image, so the grid costs no backing store however large the pane is.
private struct Checkerboard: NSViewRepresentable {
    final class PatternView: NSView {
        override var wantsUpdateLayer: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func updateLayer() {
            // Colours are resolved to concrete values here so the grid follows light/dark changes.
            var base = CGColor(gray: 0.5, alpha: 1), check = CGColor(gray: 0.6, alpha: 1)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                base = Palette.panel.cgColor
                check = Palette.hover.cgColor
            }
            let cell = 10, scale = 2
            let side = cell * 2 * scale
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.setFillColor(base)
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            ctx.setFillColor(check)
            ctx.fill(CGRect(x: 0, y: 0, width: cell * scale, height: cell * scale))
            ctx.fill(CGRect(x: cell * scale, y: cell * scale, width: cell * scale, height: cell * scale))
            guard let tile = ctx.makeImage() else { return }
            let image = NSImage(cgImage: tile, size: NSSize(width: cell * 2, height: cell * 2))
            layer?.backgroundColor = NSColor(patternImage: image).cgColor
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
    }

    func makeNSView(context: Context) -> PatternView { PatternView(frame: .zero) }
    func updateNSView(_ view: PatternView, context: Context) {}
}

/// Unified compact footer status bar: Vim mode/command line/cursor position and live LSP server status.
private struct ViewerBottomStatusBar: View {
    let viewer: ViewerModel

    private var pillColor: Color {
        switch viewer.vimMode {
        case .normal: return Color.difAccent
        case .insert: return Color.difAdded
        case .visual, .visualLine, .visualBlock: return Color.purple
        case .commandLine: return Color.orange
        }
    }

    private var commandNSFont: NSFont {
        let scaled = 11.5 * UI.scale
        if let family = Settings.shared.codeFontFamily, let font = MonospaceFonts.regular(family, size: scaled) {
            return font
        }
        return NSFont(name: "JetBrainsMono-Regular", size: scaled) ?? .monospacedSystemFont(ofSize: scaled, weight: .regular)
    }

    private var nonVimTrailingLabel: String? {
        if let name = viewer.document?.language.name, !name.isEmpty {
            return name
        }
        if let rootName = viewer.lspStatus?.workspaceRoot.lastPathComponent, !rootName.isEmpty {
            return rootName
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 8) {
            if viewer.vimModeEnabled {
                Text(viewer.vimMode.label)
                    .font(.system(size: 10 * UI.scale, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(pillColor))
                    .fixedSize()

                if case .commandLine(let prefix, _) = viewer.vimMode {
                    HStack(spacing: 1) {
                        Text(prefix)
                            .font(.code(11.5))
                            .foregroundStyle(Color.difText)
                            .fixedSize()
                        VimCommandField(
                            text: Binding(
                                get: { viewer.vimCommandBuffer },
                                set: { viewer.updateVimCommandBuffer($0) }
                            ),
                            font: commandNSFont,
                            focusToken: viewer.vimCommandFocusToken,
                            onSubmit: { viewer.submitVimCommand($0) },
                            onCancel: { viewer.cancelVimCommand(restoreFocus: true) },
                            onEndEditingExternally: { viewer.cancelVimCommand(restoreFocus: false) }
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: UI.s(16))
                    }
                } else {
                    Spacer(minLength: 8)
                }

                if !viewer.vimPendingKeys.isEmpty {
                    Text(viewer.vimPendingKeys)
                        .font(.code(11))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.difText.opacity(0.08)))
                        .fixedSize()
                }

                if viewer.shouldShowLSPStatusInFooter, let status = viewer.lspStatus {
                    LSPFooterStatusBadge(info: status) {
                        viewer.retryLSPConnection()
                    }
                    .layoutPriority(1)
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(width: 1, height: UI.s(11))
                }

                Text("Ln \(viewer.vimCursorLine), Col \(viewer.vimCursorColumn)")
                    .font(.system(size: 10.5 * UI.scale, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
            } else {
                if viewer.shouldShowLSPStatusInFooter, let status = viewer.lspStatus {
                    LSPFooterStatusBadge(info: status) {
                        viewer.retryLSPConnection()
                    }
                }

                Spacer(minLength: 8)

                if let label = nonVimTrailingLabel {
                    Text(label)
                        .font(.system(size: 10.5 * UI.scale, weight: .regular))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: UI.s(22))
        .background(Color.difText.opacity(0.05))
        .overlay(alignment: .top) { Rectangle().fill(Color.difHairline).frame(height: 1) }
    }
}

/// Compact LSP lifecycle badge rendered inside `ViewerBottomStatusBar`.
private struct LSPFooterStatusBadge: View {
    let info: LSPStatusInfo
    let onRetry: () -> Void
    @State private var isHoveringRetry = false

    private var indexingLabel: String {
        guard case .indexing(let title, let message, let percentage) = info.phase else {
            return ""
        }
        let taskTitle = !title.isEmpty
            ? title
            : (message?.isEmpty == false ? message! : L("Indexing...", "正在索引..."))
        if let percentage {
            return "\(info.serverName) · \(taskTitle) (\(percentage)%)"
        }
        if let message, !message.isEmpty, message != taskTitle {
            return "\(info.serverName) · \(taskTitle): \(message)"
        }
        return "\(info.serverName) · \(taskTitle)"
    }

    private var helpText: String {
        var lines: [String] = [
            L("Server: \(info.serverName) (\(info.serverID))", "服务：\(info.serverName) (\(info.serverID))")
        ]
        if let path = info.executablePath, !path.isEmpty {
            lines.append(L("Executable: \(path)", "可执行文件：\(path)"))
        }
        lines.append(L("Workspace: \(info.workspaceRoot.path)", "工作区根目录：\(info.workspaceRoot.path)"))

        switch info.phase {
        case .starting:
            lines.append(L("Status: Starting language server...", "状态：正在启动语言服务..."))
        case .indexing(let title, let message, let percentage):
            var parts: [String] = []
            if !title.isEmpty { parts.append(title) }
            if let message, !message.isEmpty, message != title { parts.append(message) }
            if let percentage { parts.append("\(percentage)%") }
            let summary = parts.isEmpty ? L("Indexing...", "正在索引...") : parts.joined(separator: " · ")
            lines.append(L("Progress: \(summary)", "进度：\(summary)"))
        case .ready:
            lines.append(L(
                "Status: Ready · ⌘+Click symbols to jump to definition",
                "状态：就绪 · 按住 ⌘+Click 符号可跳转到定义"
            ))
        case .error(let message):
            lines.append(L("Error: \(message)", "异常：\(message)"))
            if let detail = info.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !detail.isEmpty,
               detail != message {
                lines.append(L("Details:\n\(detail)", "详情：\n\(detail)"))
            }
            lines.append(L("Click to restart language server", "点击重试并重启语言服务"))
        case .unavailable:
            lines.append(L(
                "Status: \(info.serverName) is not installed or not found in PATH",
                "状态：未检测到 \(info.serverName)（未安装或不在 PATH 中）"
            ))
            lines.append(L("Click to re-check installation", "点击重新检测是否已安装"))
        }

        if case .error = info.phase {
            // Already included error details above.
        } else if let detail = info.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !detail.isEmpty {
            lines.append(detail)
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        Group {
            switch info.phase {
            case .starting:
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.6)
                        .frame(width: UI.s(11), height: UI.s(11))
                    Text(L("LSP: Loading \(info.serverName)...", "LSP: 正在加载 \(info.serverName)..."))
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            case .indexing:
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.6)
                        .frame(width: UI.s(11), height: UI.s(11))
                    Text(L("LSP: \(indexingLabel)", "LSP: \(indexingLabel)"))
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            case .ready:
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.difAdded)
                        .frame(width: UI.s(6), height: UI.s(6))
                    Text(L("LSP: \(info.serverName) Ready", "LSP: \(info.serverName) 就绪"))
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            case .error:
                Button(action: onRetry) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.difRemoved)
                            .frame(width: UI.s(6), height: UI.s(6))
                        Text(L("LSP: \(info.serverName) Error · Retry", "LSP: \(info.serverName) 异常 · 点击重试"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(isHoveringRetry ? Color.difText : Color.difRemoved)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isHoveringRetry ? Color.difRemoved.opacity(0.14) : Color.difRemoved.opacity(0.08))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringRetry = $0 }
            case .unavailable:
                Button(action: onRetry) {
                    HStack(spacing: 5) {
                        Circle()
                            .strokeBorder(Color.difText3.opacity(0.75), lineWidth: 1)
                            .frame(width: UI.s(6), height: UI.s(6))
                        Text(L("LSP: \(info.serverName) Not Installed", "LSP: 未安装 \(info.serverName)"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(isHoveringRetry ? Color.difText2 : Color.difText3)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isHoveringRetry ? Color.difText.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringRetry = $0 }
            }
        }
        .difHelp(helpText)
    }
}

// MARK: - SemanticDiff toolbar menu & status strip

/// Compact menu in `ViewerHeader` exposing all Stage 1 SemanticDiff toggles and fold actions.
private struct SemanticOptionsMenu: View {
    let viewer: ViewerModel
    var hoverTooltipDelay: Duration? = nil
    @Environment(AppStore.self) private var store
    @State private var hovered = false

    private var hasActiveFilter: Bool {
        store.settings.ignoreComments
            || (viewer.isJSONDocument && store.settings.normalizeJSON)
            || store.settings.collapseUnchanged
    }

    var body: some View {
        Menu {
            Toggle(L("Ignore Comment Changes", "忽略注释变更"), isOn: Binding(
                get: { store.settings.ignoreComments },
                set: { _ in viewer.toggleIgnoreComments() }
            ))
            Toggle(L("Collapse Unchanged Lines", "折叠未变更行"), isOn: Binding(
                get: { store.settings.collapseUnchanged },
                set: { _ in viewer.toggleCollapseUnchanged() }
            ))
            Toggle(L("Detect Moved Code Blocks", "检测移动代码块"), isOn: Binding(
                get: { store.settings.detectMoves },
                set: { _ in viewer.toggleDetectMoves() }
            ))
            Toggle(L("Highlight Cross-Hunk Renames", "高亮跨区块重命名"), isOn: Binding(
                get: { store.settings.detectRenames },
                set: { _ in viewer.toggleDetectRenames() }
            ))
            if viewer.isJSONDocument {
                Divider()
                Toggle(L("Normalize JSON Structure (Read-Only)", "JSON 语义规范化（只读）"), isOn: Binding(
                    get: { store.settings.normalizeJSON },
                    set: { _ in viewer.toggleNormalizeJSON() }
                ))
            }
            if viewer.activeFoldRegionCount > 0 || !viewer.expandedFoldSegments.isEmpty {
                Divider()
                Button(L("Expand All Folds", "展开全部折叠")) {
                    viewer.expandAllFolds()
                }
                .disabled(viewer.activeFoldRegionCount == 0)
                Button(L("Collapse All Unchanged", "重新折叠未变更行")) {
                    viewer.collapseAllFolds()
                }
                .disabled(!viewer.canCollapseUnchanged || viewer.expandedFoldSegments.isEmpty)
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 12 * UI.scale, weight: .medium))
                .foregroundStyle(hasActiveFilter ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : (hovered ? Color.difText : Color.difText2))
                .frame(width: UI.s(26), height: UI.s(24))
                .liquidGlassControl(.accent, in: Capsule(), isVisible: hasActiveFilter)
                .overlay(alignment: .topTrailing) {
                    if hasActiveFilter {
                        Circle()
                            .fill(Color.difAccent)
                            .frame(width: 5, height: 5)
                            .offset(x: -3, y: 3)
                            .allowsHitTesting(false)
                    }
                }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .modifier(SemanticTooltipBridge(text: L("Semantic Diff Options", "语义 Diff 选项"), delay: hoverTooltipDelay))
    }
}

private struct SemanticTooltipBridge: ViewModifier {
    let text: String
    let delay: Duration?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let delay {
            content.delayedHoverTooltip(text, delay: delay)
        } else {
            content.difHelp(text)
        }
    }
}

/// Slim status bar shown above the canvas only when SemanticDiff metadata or changed symbols are present.
private struct SemanticStatusBar: View {
    let viewer: ViewerModel
    let doc: DiffDocument
    @Environment(AppStore.self) private var store
    @State private var showRenamePopover = false

    private var hasItems: Bool {
        doc.isGroupFiltered
            || doc.hiddenCommentHunkCount > 0
            || doc.isJSONNormalized
            || viewer.movedPairCount > 0
            || !doc.renameGroups.isEmpty
            || viewer.hiddenFoldLineCount > 0
            || !viewer.changedSymbols.isEmpty
    }

    var body: some View {
        let _ = viewer.diffRevision
        if hasItems {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if doc.isGroupFiltered {
                        HStack(spacing: 4) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 9.5 * UI.scale, weight: .semibold))
                            Text(L("Group view (current group only · read-only)", "分组视图（仅显示本组改动 · 只读）"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .liquidGlassControl(.accent, in: Capsule(), interactive: false)
                        .fixedSize()
                        .help(L("Showing only changes belonging to the selected AI group", "当前仅展示所选 AI 分组的改动，其他改动已完全隐藏"))
                    }

                    if doc.hiddenCommentHunkCount > 0 {
                        let count = doc.hiddenCommentHunkCount
                        SemanticPill(
                            symbol: "text.bubble",
                            label: count == 1
                                ? L("1 comment change hidden", "已隐藏 1 处注释变更")
                                : L("\(count) comment changes hidden", "已隐藏 \(count) 处注释变更"),
                            tint: Color.difAccent,
                            bg: Color.difAccent.opacity(0.10),
                            border: Color.difAccent.opacity(0.28),
                            help: L("Click to show comment changes", "点击取消隐藏，显示注释变更")
                        ) {
                            viewer.toggleIgnoreComments()
                        }
                    }

                    if doc.isJSONNormalized {
                        SemanticPill(
                            symbol: "curlybraces",
                            label: L("JSON Normalized (Read-Only)", "JSON 已规范化（只读）"),
                            tint: Color.difAccent,
                            bg: Color.difAccent.opacity(0.10),
                            border: Color.difAccent.opacity(0.28),
                            help: L("Click to return to raw editable JSON", "点击关闭规范化，恢复原始可编辑 JSON")
                        ) {
                            viewer.toggleNormalizeJSON()
                        }
                    }

                    if viewer.movedPairCount > 0 {
                        let count = viewer.movedPairCount
                        SemanticPill(
                            symbol: "arrow.left.arrow.right",
                            label: count == 1
                                ? L("1 moved block", "检测到 1 处移动")
                                : L("\(count) moved blocks", "检测到 \(count) 处移动"),
                            tint: Color.difMovedAccent,
                            bg: Color.difMovedBg,
                            border: Color.difMovedBorder.opacity(0.65),
                            help: L("Click to jump between moved blocks", "点击在移动代码块之间跳转")
                        ) {
                            viewer.stepMovedHunk()
                        }
                    }

                    if !doc.renameGroups.isEmpty {
                        let count = doc.renameGroups.count
                        SemanticPill(
                            symbol: "tag",
                            label: count == 1
                                ? L("1 rename group", "1 组重命名")
                                : L("\(count) rename groups", "\(count) 组重命名"),
                            tint: Color.difRenameAccent(at: doc.renameGroups[0].colorIndex),
                            bg: Color.difRenameAccent(at: doc.renameGroups[0].colorIndex).opacity(0.12),
                            border: Color.difRenameAccent(at: doc.renameGroups[0].colorIndex).opacity(0.35),
                            help: L("Inspect and jump to cross-hunk identifier renames", "查看并跳转到跨区块标识符重命名")
                        ) {
                            showRenamePopover.toggle()
                        }
                        .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
                            RenameGroupsPopover(groups: doc.renameGroups) { group in
                                showRenamePopover = false
                                viewer.jumpToRenameGroup(group)
                            }
                        }
                    }

                    if viewer.hiddenFoldLineCount > 0 {
                        let hidden = viewer.hiddenFoldLineCount
                        SemanticPill(
                            symbol: "rectangle.expand.vertical",
                            label: L("\(hidden) lines folded · Expand", "已折叠 \(hidden) 行 · 展开"),
                            tint: Color.difFoldText,
                            bg: Color.difFoldBg,
                            border: Color.difHairline,
                            help: L("Expand all collapsed unchanged sections", "展开全部折叠的未变更代码段")
                        ) {
                            viewer.expandAllFolds()
                        }
                    }

                    if !viewer.changedSymbols.isEmpty {
                        ChangedSymbolsMenu(symbols: viewer.changedSymbols) { item in
                            viewer.jumpToChangedSymbol(item)
                        } onShowAll: {
                            store.showFileSymbols()
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
            .frame(height: UI.s(28))
            .background(Color.difText.opacity(0.03))
            .overlay(alignment: .bottom) { Rectangle().fill(Color.difHairline.opacity(0.65)).frame(height: 1) }
        }
    }
}

private struct SemanticPill: View {
    var symbol: String
    var label: String
    var tint: Color
    var bg: Color
    var border: Color
    var help: String
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5 * UI.scale, weight: .semibold))
                Text(label)
                    .font(.ui(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .liquidGlassControl(.tinted(tint), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovered = $0 }
        .help(help)
    }
}

private struct RenameGroupsPopover: View {
    let groups: [RenameGroup]
    let onSelect: (RenameGroup) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Detected Cross-Hunk Renames", "检测到的跨区块重命名"))
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(groups) { group in
                        Button {
                            onSelect(group)
                        } label: {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(Color.difRenameAccent(at: group.colorIndex))
                                    .frame(width: 7, height: 7)
                                Text(group.oldName)
                                    .font(.code(11))
                                    .foregroundStyle(Color.difText2)
                                    .lineLimit(1)
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                                Text(group.newName)
                                    .font(.code(11, weight: .semibold))
                                    .foregroundStyle(Color.difText)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text("×\(group.occurrenceCount)")
                                    .font(.ui(size: 10, weight: .medium, design: .rounded))
                                    .foregroundStyle(Color.difRenameAccent(at: group.colorIndex))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.difRenameAccent(at: group.colorIndex).opacity(0.14)))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difHover))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Jump to rename pair “\(group.oldName) → \(group.newName)”", "跳转到跨区块重命名 “\(group.oldName) → \(group.newName)”"))
                    }
                }
            }
            .frame(maxHeight: 240)
        }
        .padding(10)
        .frame(minWidth: 260, maxWidth: 380)
    }
}

private struct ChangedSymbolsMenu: View {
    let symbols: [ChangedFileSymbol]
    let onSelect: (ChangedFileSymbol) -> Void
    let onShowAll: () -> Void
    @State private var hovered = false

    var body: some View {
        let count = symbols.count
        Menu {
            ForEach(symbols.prefix(40)) { item in
                Button {
                    onSelect(item)
                } label: {
                    let hunks = item.hunkIndices.count
                    let suffix = hunks == 1 ? L("1 change", "1 处改动") : L("\(hunks) changes", "\(hunks) 处改动")
                    Text("\(item.symbol.name)  ·  L\(item.symbol.lineNumber) (\(suffix))")
                }
            }
            Divider()
            Button(L("All File Symbols… (⌘R)", "全部文件符号… (⌘R)")) {
                onShowAll()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "function")
                    .font(.system(size: 9.5 * UI.scale, weight: .semibold))
                Text(count == 1 ? L("1 changed symbol", "1 个变更符号") : L("\(count) changed symbols", "\(count) 个变更符号"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8 * UI.scale, weight: .semibold))
            }
            .foregroundStyle(Color.difText2)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(hovered ? Color.difHover : Color.difChip))
            .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .difHelp(L("Jump to symbols modified in this diff", "跳转到本次变更涉及的符号"))
    }
}

/// Cursor-style floating selection pill & inline Quick-Ask composer anchored to selected editor/diff lines.
private struct SelectionQuickAskOverlay: View {
    let selection: ViewerSelectionOverlay?
    @Binding var draftTarget: ViewerSelectionOverlay?
    @Binding var questionText: String
    let filePath: String
    let isDiff: Bool
    let providerName: String
    let runtimeMode: RuntimeMode
    let onAskInNewThread: (ViewerSelectionOverlay, String) -> Void
    let onQuoteToCurrentThread: (ViewerSelectionOverlay) -> Void

    private static let bubbleArrowHeight: CGFloat = 8

    @Environment(\.colorScheme) private var colorScheme
    @State private var cardSize: CGSize = CGSize(
        width: UI.s(420),
        height: AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3, fontSize: 12.5) + UI.s(158)
    )
    @State private var editorHeight: CGFloat = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3, fontSize: 12.5)
    @State private var isEditorFocused: Bool = false
    @State private var focusToken: Int = 1

    private var activeTarget: ViewerSelectionOverlay? {
        draftTarget ?? selection
    }

    private func lineLabel(for range: ClosedRange<Int>) -> String {
        range.lowerBound == range.upperBound
            ? "L\(range.lowerBound)"
            : "L\(range.lowerBound)-L\(range.upperBound)"
    }

    private var runtimeModeShortLabel: String {
        switch runtimeMode {
        case .disabled: return L("Chat Only", "仅对话")
        case .readOnly: return L("Read-only", "只读")
        case .approvalRequired: return L("Approval", "需确认")
        case .autoAcceptEdits: return L("Auto-edit", "自动编辑")
        case .fullAccess: return L("Full access", "完全访问")
        }
    }

    private var snippetPreview: String {
        guard let target = activeTarget else { return "" }
        let lines = target.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(4)
            .map(String.init)
        var text = lines.joined(separator: "\n")
        if target.text.split(separator: "\n", omittingEmptySubsequences: false).count > 4 {
            text += "\n…"
        }
        return text
    }

    var body: some View {
        GeometryReader { proxy in
            if let target = activeTarget {
                if draftTarget != nil {
                    // Transparent click-outside backdrop to dismiss the quick-ask card cleanly.
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            dismissQuickAsk()
                        }

                    let cardWidth = min(UI.s(420), max(280, proxy.size.width - 28))
                    let effectiveBubbleSize = CGSize(
                        width: cardWidth,
                        height: max(cardSize.height, UI.s(180))
                    )
                    if let placement = AlmaSelectionPillLayout.resolveBubblePlacement(
                        anchorRect: target.anchorRect,
                        containerSize: proxy.size,
                        bubbleSize: effectiveBubbleSize,
                        visibleTopY: 0,
                        visibleBottomY: proxy.size.height,
                        bottomExclusionInset: 0,
                        clampToVisibleBounds: false,
                        gap: 6
                    ) {
                        quickAskCard(for: target, arrowEdge: placement.arrowEdge)
                            .frame(width: cardWidth)
                            .popoverBubblePanel(
                                cornerRadius: 13,
                                arrowWidth: 20,
                                arrowHeight: Self.bubbleArrowHeight,
                                arrowEdge: placement.arrowEdge,
                                arrowCenterX: placement.arrowCenterX
                            )
                            .background {
                                GeometryReader { cardProxy in
                                    Color.clear
                                        .onChange(of: cardProxy.size, initial: true) { _, newSize in
                                            if abs(cardSize.width - newSize.width) > 0.5
                                                || abs(cardSize.height - newSize.height) > 0.5 {
                                                cardSize = newSize
                                            }
                                        }
                                }
                                AlmaExternalSelectionPillHostBridge()
                                    .allowsHitTesting(false)
                            }
                            .offset(x: placement.x, y: placement.y)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                } else {
                    let pillEstWidth = UI.s(170)
                    let pillHeight = UI.s(30)
                    let x = min(max(12, target.anchorRect.minX), max(12, proxy.size.width - pillEstWidth - 12))
                    let below = target.anchorRect.maxY + 6
                    let above = target.anchorRect.minY - pillHeight - 6
                    let y = (below + pillHeight <= proxy.size.height - 8)
                        ? below
                        : max(8, above)

                    floatingPill(for: target)
                        .offset(x: x, y: y)
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topLeading)))
                }
            }
        }
    }

    private func floatingPill(for target: ViewerSelectionOverlay) -> some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    draftTarget = target
                    focusToken &+= 1
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                    Text(L("Ask Agent", "向 Agent 提问"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(L("Ask Agent about this selection in a new thread", "围绕选中代码创建新会话提问"))

            Rectangle()
                .fill(Color.difHairline)
                .frame(width: 1, height: 14)

            Button {
                onQuoteToCurrentThread(target)
            } label: {
                Image(systemName: "text.quote")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(L("Insert selection into current Agent thread", "插入到当前会话输入框"))
        }
        .glassCapsule()
        .background(AlmaExternalSelectionPillHostBridge().allowsHitTesting(false))
        .glassExteriorShadow(in: Capsule(), color: .black.opacity(0.24), radius: 8, y: 3)
    }

    private func quickAskCard(for target: ViewerSelectionOverlay, arrowEdge: AlmaPopoverArrowEdge) -> some View {
        let dark = colorScheme == .dark
        let trimmed = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                FileIcon(path: filePath, size: 12)
                Text((filePath as NSString).lastPathComponent)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)

                Text(lineLabel(for: target.lineRange))
                    .font(.code(10, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difSelection.opacity(0.75)))

                if isDiff {
                    Text(target.pane == .left ? "HEAD" : L("Current", "当前"))
                        .font(.ui(size: 9.5, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.difChip))
                }

                Spacer(minLength: 4)

                Button {
                    onQuoteToCurrentThread(target)
                } label: {
                    Image(systemName: "text.quote")
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText2)
                }
                .buttonStyle(.plain)
                .help(L("Quote in current thread instead", "改为插入当前会话"))

                Button {
                    dismissQuickAsk()
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: UI.s(18), height: UI.s(18))
                }
                .buttonStyle(.plain)
                .difHelp(L("Dismiss quick ask popup", "关闭快速提问悬浮框"))
            }

            if !snippetPreview.isEmpty {
                Text(snippetPreview)
                    .font(.code(10.5))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(dark ? Color.black.opacity(0.22) : Color.black.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 0.75)
                    )
            }

            AlmaMultilineAnnotationEditor(
                text: $questionText,
                placeholder: L(
                    "Ask in new thread… (Enter to send, Shift+Enter for newline)",
                    "输入问题（Enter 创建新会话并发送，Shift+Enter 换行）…"
                ),
                fontSize: 12.5,
                minLines: 3,
                maxLines: 6,
                focusToken: focusToken,
                onHeightChange: { updated in
                    if abs(editorHeight - updated) > 0.5 {
                        editorHeight = updated
                    }
                },
                onFocusChange: { focused in
                    isEditorFocused = focused
                },
                onSubmit: {
                    let latestTrimmed = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !latestTrimmed.isEmpty else { return }
                    onAskInNewThread(target, latestTrimmed)
                },
                onCancel: {
                    dismissQuickAsk()
                }
            )
            .frame(height: editorHeight)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(dark ? Color.black.opacity(0.24) : Color.black.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isEditorFocused ? Color.difAccent.opacity(0.6) : Color.difHairline,
                        lineWidth: isEditorFocused ? 1 : 0.75
                    )
            )

            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.ui(size: 10))
                    .foregroundStyle(Color.difAccent)
                Text("\(providerName) · \(runtimeModeShortLabel)")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    guard !trimmed.isEmpty else { return }
                    onAskInNewThread(target, trimmed)
                } label: {
                    HStack(spacing: 4) {
                        Text(L("New Thread", "新会话提问"))
                            .font(.ui(size: 11, weight: .semibold))
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.ui(size: 12))
                    }
                    .foregroundStyle(trimmed.isEmpty ? Color.difText3 : Color.difAccent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .liquidGlassControl(trimmed.isEmpty ? .neutral : .accent, in: Capsule(), interactive: !trimmed.isEmpty)
                .disabled(trimmed.isEmpty)
                .difHelp(L("Create a new Agent thread with this question (Enter)", "新建 Agent 会话并发送此问题 (Enter)"))
            }
        }
        .padding(.horizontal, 11)
        .padding(.top, 11 + (arrowEdge == .top ? Self.bubbleArrowHeight : 0))
        .padding(.bottom, 11 + (arrowEdge == .bottom ? Self.bubbleArrowHeight : 0))
        .contentShape(Rectangle())
        .onAppear {
            editorHeight = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3, fontSize: 12.5)
            focusToken &+= 1
        }
    }

    private func dismissQuickAsk() {
        withAnimation(.easeOut(duration: 0.14)) {
            draftTarget = nil
            questionText = ""
        }
    }
}
