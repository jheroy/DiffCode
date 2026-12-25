import SwiftUI

/// Dims the window and floats the active popup near the top, Spotlight-style.
struct PopupLayer: View {
    var popup: Popup
    @Environment(AppStore.self) private var store

    var body: some View {
        switch popup {
        case .gitGraph:
            GitGraphLayer()
        case .dialog:
            if let request = store.dialog {
                ZStack {
                    Color.black.opacity(0.28)
                        .contentShape(Rectangle())
                        .onTapGesture { store.answerDialog(confirmed: false) }
                    DialogView(request: request)
                        .frame(width: UI.s(440))
                        .popupPanel()
                        .padding(24)
                }
            }
        default:
            ZStack(alignment: .top) {
                Color.black.opacity(0.22)
                    .contentShape(Rectangle())
                    .onTapGesture { store.dismissPopup() }
                GeometryReader { proxy in
                    let needsPrimaryCenterX: Bool = {
                        switch popup {
                        case .quickOpen, .findInPath, .references, .fileSymbols, .selectionHistory, .goToLine:
                            return store.mergeSession == nil
                        default:
                            return false
                        }
                    }()
                    let primaryCenterX: CGFloat? = needsPrimaryCenterX
                        ? PrimaryWorkspaceColumnsLayout.compute(windowWidth: proxy.size.width, store: store).primaryPaneCenterX
                        : nil
                    switch popup {
                    case .quickOpen:
                        ResizablePopup(spec: .quickOpen, preferredCenterX: primaryCenterX) { QuickOpenView() }
                    case .findInPath:
                        ResizablePopup(spec: .findInPath, preferredCenterX: primaryCenterX) { FindInPathView() }
                    case .references:
                        ResizablePopup(spec: .references, preferredCenterX: primaryCenterX) { ReferencesPopupView() }
                    case .fileSymbols:
                        ResizablePopup(spec: .fileSymbols, preferredCenterX: primaryCenterX) { FileSymbolsPopupView() }
                    case .selectionHistory:
                        ResizablePopup(spec: .selectionHistory, preferredCenterX: primaryCenterX) { SelectionHistoryPopupView() }
                    case .newThreadProjectPicker:
                        ResizablePopup(spec: .quickOpen) {
                            AgentNewThreadProjectPickerView(
                                mode: .newThread,
                                projects: store.agentWorkspace.projectsSnapshot,
                                activeProjectID: store.currentProject?.id,
                                focusToken: store.agentWorkspace.newThreadProjectPickerFocusToken,
                                onSelectProject: { projectID in
                                    store.dismissPopup(restoreFocus: false)
                                    store.agentWorkspace.onCreateThreadInProject?(projectID, false)
                                },
                                onCreateWithoutProject: {
                                    store.dismissPopup(restoreFocus: false)
                                    store.agentWorkspace.onCreateThreadWithoutProject?()
                                },
                                onAddProject: {
                                    store.dismissPopup(restoreFocus: false)
                                    store.presentAddProject()
                                },
                                onDismiss: {
                                    store.dismissPopup()
                                }
                            )
                        }
                    case .rebindThreadProjectPicker:
                        ResizablePopup(spec: .quickOpen) {
                            if let pending = store.agentWorkspace.pendingThreadWorktreeRebind {
                                AgentNewThreadProjectPickerView(
                                    mode: .rebindThread(
                                        threadTitle: pending.threadTitle,
                                        missingPath: pending.missingPath
                                    ),
                                    projects: store.agentWorkspace.projectsSnapshot,
                                    activeProjectID: pending.preferredProjectID,
                                    focusToken: store.agentWorkspace.rebindThreadProjectPickerFocusToken,
                                    onSelectProject: { projectID in
                                        store.agentWorkspace.pendingThreadWorktreeRebind = nil
                                        store.dismissPopup(restoreFocus: false)
                                        store.agentWorkspace.onCompleteThreadWorktreeRebind?(
                                            pending.id,
                                            projectID,
                                            false,
                                            pending.restoreAsActive
                                        )
                                    },
                                    onSelectProjectForRebind: { projectID, createNewWorktree in
                                        store.agentWorkspace.pendingThreadWorktreeRebind = nil
                                        store.dismissPopup(restoreFocus: false)
                                        store.agentWorkspace.onCompleteThreadWorktreeRebind?(
                                            pending.id,
                                            projectID,
                                            createNewWorktree,
                                            pending.restoreAsActive
                                        )
                                    },
                                    onCreateWithoutProject: {
                                        store.agentWorkspace.pendingThreadWorktreeRebind = nil
                                        store.dismissPopup(restoreFocus: false)
                                        store.agentWorkspace.onCompleteThreadWorktreeRebind?(
                                            pending.id,
                                            nil,
                                            false,
                                            pending.restoreAsActive
                                        )
                                    },
                                    onAddProject: {
                                        store.dismissPopup()
                                        store.presentAddProject()
                                    },
                                    onDismiss: {
                                        store.dismissPopup()
                                    }
                                )
                            } else {
                                Color.clear
                                    .onAppear { store.dismissPopup() }
                            }
                        }
                    case .projectPicker:
                        ResizablePopup(spec: .quickOpen) {
                            AgentNewThreadProjectPickerView(
                                mode: .switchProject,
                                projects: store.workspaceProjectItemsSnapshot(),
                                activeProjectID: store.currentProject?.id,
                                focusToken: store.projectPickerFocusToken,
                                onSelectProject: { projectID in
                                    store.dismissPopup(restoreFocus: false)
                                    if let target = store.project(projectID) {
                                        store.select(target)
                                        store.viewer.focusCanvas()
                                    }
                                },
                                onAddProject: {
                                    store.dismissPopup(restoreFocus: false)
                                    store.presentAddProject()
                                },
                                onDismiss: {
                                    store.dismissPopup()
                                }
                            )
                        }
                    case .goToLine:
                        let goToLineSize = CGSize(width: UI.s(320), height: UI.s(48))
                        let goToLineSpec = PopupSizeSpec(
                            defaultSize: goToLineSize,
                            minSize: goToLineSize,
                            topPadding: 90,
                            horizontalMargin: 48,
                            bottomMargin: 24,
                            userDefaultsKey: "popupSize.goToLine"
                        )
                        let rect = PopupResizeGeometry.centeredRect(
                            size: goToLineSize,
                            spec: goToLineSpec,
                            windowSize: proxy.size,
                            preferredCenterX: primaryCenterX
                        )
                        GoToLineView()
                            .frame(width: rect.width)
                            .popupPanel()
                            .padding(.leading, rect.minX)
                            .padding(.top, rect.minY)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    case .keymap, .settings:
                        Group {
                            switch popup {
                            case .keymap: KeymapView().frame(width: UI.s(720))
                            case .settings: SettingsView().frame(width: UI.s(AppEnvironment.isAppStore ? 560 : 780))
                            default: EmptyView()
                            }
                        }
                        .popupPanel()
                        .padding(.top, 90)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 24) // so a tall popup shrinks (and scrolls) in a short window
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    case .gitGraph, .dialog:
                        EmptyView()
                    }
                }
            }
        }
    }
}

// MARK: - Quick open

struct QuickOpenView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var model = store.quickOpen
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.ui(size: 15, weight: .medium)).foregroundStyle(Color.difText2)
                SearchField(text: $model.query, placeholder: placeholder(model.scope), font: .ui(size: 16),
                            focusToken: model.focusToken,
                            onMove: { model.move($0) },
                            onSubmit: { model.activate() },
                            onCancel: { store.dismissPopup() },
                            onTab: { back in
                                withAnimation(.spring(duration: 0.24, bounce: 0.14)) {
                                    model.cycleScope(back ? -1 : 1)
                                }
                            })
                    .frame(height: UI.s(24))
                if model.isIndexing { ProgressView().controlSize(.small).scaleEffect(0.7) }
                if model.scope != .recent, model.scope != .branches, model.scope != .stashes {
                    let scopeOptions: [(QuickOpenModel.Scope, String)] = AppEnvironment.isAppStore
                        ? [
                            (.all, L("All", "全部")),
                            (.files, L("Files", "文件")),
                            (.symbols, L("Symbols", "符号")),
                            (.actions, L("Actions", "操作")),
                        ]
                        : [
                            (.all, L("All", "全部")),
                            (.files, L("Files", "文件")),
                            (.symbols, L("Symbols", "符号")),
                            (.threads, L("Threads", "会话")),
                            (.actions, L("Actions", "操作")),
                        ]
                    GlassTextSegmentedPicker(
                        options: scopeOptions,
                        selection: Binding(get: { model.scope }, set: { model.setScope($0) }),
                        equalWidth: false,
                        fontSize: 11.5,
                        horizontalPadding: 9,
                        verticalPadding: 3.5
                    )
                }
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(52))

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if model.items.isEmpty {
                Text(emptyText(model))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                                QuickOpenRow(item: item, isSelected: index == model.selected)
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture { model.activate(index) }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: model.selected) { _, index in
                        if model.items.indices.contains(index) {
                            proxy.scrollTo(model.items[index].id)
                        }
                    }
                    .onChange(of: model.items.first?.id) { _, _ in
                        if model.items.indices.contains(model.selected) {
                            proxy.scrollTo(model.items[model.selected].id, anchor: .top)
                        } else if let firstID = model.items.first?.id {
                            proxy.scrollTo(firstID, anchor: .top)
                        }
                    }
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Navigate", "选择"))
                if model.scope == .branches {
                    Hint(keys: "↩", text: L("Compare", "比较"))
                    Spacer()
                    Text(L("Branches compare from where they forked from HEAD · or type a commit", "分支从与 HEAD 的分叉点开始比较 · 也可输入提交哈希"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else if model.scope == .stashes {
                    Hint(keys: "↩", text: L("View", "查看"))
                    Spacer()
                    Text(L("Apply, pop or drop it from the bar over the list", "在列表上方的横条里应用、弹出或删除"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else if model.scope == .threads {
                    Hint(keys: "↩", text: L("Open", "打开"))
                    Hint(keys: "⇥", text: L("Switch tab", "切换标签"))
                    Spacer()
                    Text(L("Includes active and settled threads", "包含活跃与已收尾会话"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else {
                    Hint(keys: "↩", text: L("Open", "打开"))
                    Hint(keys: "⇥", text: L("Switch tab", "切换标签"))
                    Spacer()
                    Text(L("Tip: add :42 to jump to a line", "提示：末尾加 :42 可直接跳到该行"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
    }

    private func placeholder(_ scope: QuickOpenModel.Scope) -> String {
        switch scope {
        case .all:
            return AppEnvironment.isAppStore
                ? L("Search files and actions", "搜索文件和操作")
                : L("Search files, threads and actions", "搜索文件、会话和操作")
        case .files: return L("Go to file — try abbreviations like \"mavm\"", "查找文件 — 支持缩写，例如 mavm")
        case .symbols: return L("Go to symbol — functions, types, methods…", "查找符号 — 函数、结构体、方法…")
        case .threads: return L("Search all threads — title, prompts, or replies…", "搜索所有会话 — 标题、提问或助手回复…")
        case .actions: return L("Find an action", "查找操作")
        case .recent: return L("Recent files", "最近的文件")
        case .branches: return L("Compare the working tree with a branch, tag or commit", "将工作区与分支、标签或提交比较")
        case .stashes: return L("Stashes", "Stash 列表")
        }
    }

    private func emptyText(_ model: QuickOpenModel) -> String {
        if model.scope == .branches {
            return model.isIndexing ? L("Reading branches…", "正在读取分支…") : L("No branches · type a commit hash", "没有分支 · 可输入提交哈希")
        }
        if model.scope == .stashes {
            if model.isIndexing { return L("Reading stashes…", "正在读取 stash…") }
            return model.query.isEmpty ? L("No stashes", "没有 stash") : L("Nothing found", "没有找到")
        }
        if model.scope == .threads {
            if model.isIndexing { return L("Indexing threads…", "正在索引会话…") }
            return model.query.isEmpty ? L("No threads yet", "暂无会话") : L("Nothing found", "没有找到")
        }
        if model.isIndexing {
            return model.scope == .symbols ? L("Indexing symbols…", "正在索引符号…") : L("Indexing files…", "正在索引文件…")
        }
        return model.query.isEmpty ? L("Type to search", "输入以搜索") : L("Nothing found", "没有找到")
    }
}

private struct Hint: View {
    var keys: String
    var text: String

    var body: some View {
        HStack(spacing: 4) {
            KeyCaps(shortcut: keys, size: 10)
            Text(text).font(.ui(size: 11)).foregroundStyle(Color.difText3)
        }
    }
}

private struct SpacingStepperControl: View {
    var value: Double
    var range: ClosedRange<Double>
    var unitSuffix: String = " pt"
    var decreaseHelp: String? = nil
    var increaseHelp: String? = nil
    var onStep: (Double) -> Void
    var onSlide: (Double) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Slider(
                value: Binding(get: { value }, set: { onSlide($0) }),
                in: range,
                step: 0.5
            )
            .frame(width: UI.s(110))
            IconButton(symbol: "minus", help: decreaseHelp ?? L("Decrease spacing", "减小行距")) { onStep(-0.5) }
                .disabled(value <= range.lowerBound)
            Text(String(format: "%.1f%@", value, unitSuffix))
                .font(.ui(size: 12, design: .rounded))
                .frame(width: UI.s(46))
            IconButton(symbol: "plus", help: increaseHelp ?? L("Increase spacing", "增大行距")) { onStep(0.5) }
                .disabled(value >= range.upperBound)
        }
    }
}

/// Compact footer button inside search/preview popups for tuning candidate list row spacing in place.
private struct PopupListSpacingButton: View {
    @Environment(AppStore.self) private var store
    @State private var isPresented = false

    var body: some View {
        let value = store.settings.popupListLineSpacing
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.and.down.text.horizontal")
                    .font(.ui(size: 10, weight: .medium))
                Text(String(format: "%.1f", value))
                    .font(.ui(size: 10.5, weight: .medium, design: .rounded))
            }
            .foregroundStyle(Color.difText3)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.difChip.opacity(0.75)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .difHelp(L("Adjust candidate list row spacing", "调整候选列表行距"))
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Candidate list spacing", "候选列表行距"))
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difText)
                    Spacer(minLength: 10)
                    if abs(value - Settings.defaultPopupListLineSpacing) > 0.01 {
                        Button(L("Reset", "恢复默认")) {
                            store.setPopupListLineSpacing(Settings.defaultPopupListLineSpacing)
                        }
                        .buttonStyle(.plain)
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difAccent)
                    }
                }
                SpacingStepperControl(
                    value: value,
                    range: Settings.popupListLineSpacingRange,
                    onStep: { store.changePopupListLineSpacing(by: $0) },
                    onSlide: { store.setPopupListLineSpacing($0) }
                )
            }
            .padding(12)
        }
    }
}

private struct QuickOpenRow: View {
    var item: QuickOpenModel.Item
    var isSelected: Bool
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 9) {
            switch item {
            case .file(let projectID, let path, let positions, let kind):
                let name = (path as NSString).lastPathComponent
                let directory = (path as NSString).deletingLastPathComponent
                FileIcon(path: path, size: 13)
                Text(FuzzyHighlight.text(name, positions: positions, offset: path.utf8.count - name.utf8.count, base: Color.status(kind)))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(FuzzyHighlight.text(directory, positions: positions, offset: 0, base: Color.difText3, size: 11.5))
                    .font(.ui(size: 11.5))
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 6)
                if projectID != store.selectedProjectID, let owner = store.project(projectID) {
                    Text(owner.name).font(.ui(size: 10.5, weight: .bold)).foregroundStyle(Color.difText3)
                }
                if let kind {
                    Text(kind.letter).font(.ui(size: 10.5, weight: .bold, design: .rounded)).foregroundStyle(Color.status(kind))
                }
            case .excelSheet(let projectID, let path, let sheetName, let positions):
                Image(systemName: "tablecells")
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difAdded)
                    .frame(width: UI.s(18))
                Text(FuzzyHighlight.text(sheetName, positions: positions, offset: 0, base: Color.difText))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .layoutPriority(1)
                Text("(\(path))")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 6)
                if projectID != store.selectedProjectID, let owner = store.project(projectID) {
                    Text(owner.name).font(.ui(size: 10.5, weight: .bold)).foregroundStyle(Color.difText3)
                }
                Text(L("Sheet", "工作表"))
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difAdded)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difAdded.opacity(0.14)))
            case .symbol(let projectID, let symbol, let positions):
                Text(symbol.kind.badge)
                    .font(.ui(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: UI.s(16), height: UI.s(16))
                    .background(Circle().fill(symbol.kind.accentColor))
                    .frame(width: UI.s(18))
                Text(FuzzyHighlight.text(symbol.name, positions: positions, offset: 0, base: Color.difText))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(symbol.detail)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                if projectID != store.selectedProjectID, let owner = store.project(projectID) {
                    Text(owner.name).font(.ui(size: 10.5, weight: .bold)).foregroundStyle(Color.difText3)
                }
                Text("\(symbol.path):\(symbol.line)")
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: UI.s(260), alignment: .trailing)
            case .thread(let candidate):
                QuickOpenThreadRow(candidate: candidate)
            case .action(let command):
                Image(systemName: command.symbol)
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(command.title).font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1)
                Spacer(minLength: 6)
                KeyCaps(shortcut: command.shortcut)
            case .ref(let ref, let positions):
                Image(systemName: ref.kind == .tag ? "tag" : (ref.kind == .remote ? "cloud" : "arrow.triangle.branch"))
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(FuzzyHighlight.text(ref.shortName, positions: positions, offset: 0, base: Color.difText))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if ref.isHead {
                    Text(L("current", "当前")).font(.ui(size: 10.5, weight: .semibold)).foregroundStyle(Color.difAdded)
                }
                Spacer(minLength: 6)
                Text(ref.date.formatted(.relative(presentation: .named)))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            case .revision(let text):
                Image(systemName: "number")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(L("Compare with commit “\(text)”", "与提交“\(text)”比较")).font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1)
                Spacer(minLength: 6)
            case .stash(let entry, let positions):
                Image(systemName: "tray.full")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(FuzzyHighlight.text(entry.title, positions: positions, offset: 0, base: Color.difText))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Text([entry.branch.map { L("on \($0)", "在 \($0)") }, entry.untracked != nil ? L("with new files", "含新文件") : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(entry.date.formatted(.relative(presentation: .named)))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            case .stashChanges(let count):
                Image(systemName: "tray.and.arrow.down")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difAccent)
                    .frame(width: UI.s(18))
                Text(L("Stash Local Changes…", "Stash 本地改动…")).font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1)
                Text(count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                Spacer(minLength: 6)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: store.settings.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
    }
}

/// Candidate row for `.thread(...)` items in Quick Open / Search Everywhere:
/// displays project icon, title (highlighted), original worktree/branch metadata, status badge,
/// and contextual matched content snippet with ellipses and keyword highlighting.
private struct QuickOpenThreadRow: View {
    let candidate: ThreadSearchCandidate
    @Environment(AppStore.self) private var store

    private var ownerProject: Project? {
        if let projectID = candidate.projectID, let direct = store.project(projectID) {
            return direct
        }
        if let wt = candidate.worktreePath, !wt.isEmpty {
            let norm = CanonicalPathCache.resolve(wt)
            if let matched = store.projects.first(where: { CanonicalPathCache.resolve($0.url.path) == norm }) {
                return matched
            }
        }
        if let repo = candidate.repoRootPath, !repo.isEmpty {
            let norm = CanonicalPathCache.resolve(repo)
            if let matched = store.projects.first(where: { CanonicalPathCache.resolve($0.url.path) == norm }) {
                return matched
            }
        }
        return nil
    }

    private var rootProject: Project? {
        if let owner = ownerProject {
            if let parentID = owner.worktreeOf, let parent = store.project(parentID) {
                return parent
            }
            return owner
        }
        if let repo = candidate.repoRootPath, !repo.isEmpty {
            let norm = CanonicalPathCache.resolve(repo)
            return store.projects.first(where: { CanonicalPathCache.resolve($0.url.path) == norm })
        }
        return nil
    }

    private var customIconData: Data? {
        if let rootProject,
           let data = store.settings.projectCustomIconData(forRepoPath: rootProject.url.path) {
            return data
        }
        if let ownerProject,
           let data = store.settings.projectCustomIconData(forRepoPath: ownerProject.url.path) {
            return data
        }
        if let repo = candidate.repoRootPath, !repo.isEmpty,
           let data = store.settings.projectCustomIconData(forRepoPath: repo) {
            return data
        }
        return nil
    }

    private var avatarName: String? {
        if let rootProject { return rootProject.name }
        if let ownerProject { return ownerProject.name }
        if let repo = candidate.repoRootPath, !repo.isEmpty {
            return (repo as NSString).lastPathComponent
        }
        if let wt = candidate.worktreePath, !wt.isEmpty {
            return (wt as NSString).lastPathComponent
        }
        return nil
    }

    private var worktreeLabel: String? {
        let rootName = rootProject?.name
            ?? candidate.repoRootPath.flatMap { $0.isEmpty ? nil : ($0 as NSString).lastPathComponent }
        let wtName: String? = {
            if let owner = ownerProject, owner.worktreeOf != nil {
                return owner.name
            }
            if let wt = candidate.worktreePath, !wt.isEmpty {
                return (wt as NSString).lastPathComponent
            }
            return ownerProject?.name
        }()
        if let rootName, let wtName, rootName != wtName {
            return "\(rootName) / \(wtName)"
        }
        return wtName ?? rootName
    }

    private var branchLabel: String? {
        if let branch = candidate.branch, !branch.isEmpty {
            return branch
        }
        if let owner = ownerProject, !owner.branchLabel.isEmpty {
            return owner.branchLabel
        }
        return nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let name = avatarName {
                    ProjectAvatar(name: name, size: 20, customIconData: customIconData)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.difChip)
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                    }
                    .frame(width: UI.s(20), height: UI.s(20))
                }
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(FuzzyHighlight.ranges(
                        candidate.title,
                        ranges: candidate.titleHighlightRanges,
                        base: Color.difText,
                        size: 13,
                        weight: .medium
                    ))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                    if candidate.isRunning {
                        statusBadge(L("Running", "运行中"), color: Color.difAccent)
                    } else if candidate.pendingInputKind != nil {
                        statusBadge(L("Waiting", "待处理"), color: Color.orange)
                    } else if candidate.isSettled {
                        statusBadge(L("Settled", "已收尾"), color: Color.difText3)
                    }
                    if candidate.isArchived {
                        statusBadge(L("Archived", "已归档"), color: Color.difText3)
                    }

                    Spacer(minLength: 6)

                    Text(candidate.updatedAt.formatted(.relative(presentation: .named)))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }

                if worktreeLabel != nil || branchLabel != nil {
                    HStack(spacing: 8) {
                        if let wt = worktreeLabel {
                            HStack(spacing: 3) {
                                Image(systemName: "folder")
                                    .font(.ui(size: 9.5))
                                Text(wt)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        if let branch = branchLabel {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.ui(size: 9.5))
                                Text(branch)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                }

                if !candidate.snippetText.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if candidate.matchSource == .userMessage {
                            sourcePill(L("You", "我"), color: Color.difAccent)
                        } else if candidate.matchSource == .assistantReply {
                            sourcePill(L("Agent", "助手"), color: Color.difAdded)
                        }
                        Text(FuzzyHighlight.ranges(
                            candidate.snippetText,
                            ranges: candidate.snippetHighlightRanges,
                            base: candidate.snippetHighlightRanges.isEmpty ? Color.difText3 : Color.difText2,
                            size: 11.5,
                            weight: .regular
                        ))
                        .lineLimit(candidate.snippetHighlightRanges.isEmpty ? 1 : 2)
                        .truncationMode(.tail)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func statusBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.ui(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.13)))
    }

    private func sourcePill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.ui(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 0.5)
            .background(RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(color.opacity(0.14)))
    }
}

/// Text styling goes through the attribute keys (`text[Attr.Foreground.self] = …`): the shorthand
/// `text.foregroundColor = …` forms key paths that SwiftUI has not marked Sendable, which the race checker flags.
enum Attr {
    typealias Foreground = AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute
    typealias Background = AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute
    typealias Font = AttributeScopes.SwiftUIAttributes.FontAttribute
    typealias Ligature = AttributeScopes.AppKitAttributes.LigatureAttribute
}

@MainActor
enum FuzzyHighlight {
    /// Emphasises the characters the fuzzy matcher landed on. `positions` are byte offsets into the full path.
    static func text(
        _ text: String,
        positions: [Int],
        offset: Int,
        base: Color,
        size: CGFloat = 13,
        weight: Font.Weight = .regular
    ) -> AttributedString {
        var result = AttributedString(text)
        result[Attr.Foreground.self] = base
        result[Attr.Font.self] = .ui(size: size, weight: weight)
        guard !positions.isEmpty else { return result }
        let utf8 = text.utf8
        for position in positions {
            let local = position - offset
            guard local >= 0, local < utf8.count else { continue }
            let start = utf8.index(utf8.startIndex, offsetBy: local)
            guard let lower = start.samePosition(in: text), lower < text.endIndex else { continue }
            let upper = text.index(after: lower)
            if let range = Range(lower..<upper, in: result) {
                result[range][Attr.Foreground.self] = Color.difAccent
                result[range][Attr.Font.self] = .ui(size: size, weight: .bold)
            }
        }
        return result
    }

    /// Highlights explicit UTF-16 `HighlightRange` spans inside `text` with accent foreground, bold weight,
    /// and a subtle accent background pill so matched keywords stand out cleanly inside contextual snippets.
    static func ranges(
        _ text: String,
        ranges: [HighlightRange],
        base: Color,
        size: CGFloat = 13,
        weight: Font.Weight = .regular,
        highlightBackground: Color? = Color.difAccent.opacity(0.16)
    ) -> AttributedString {
        var result = AttributedString(text)
        result[Attr.Foreground.self] = base
        result[Attr.Font.self] = .ui(size: size, weight: weight)
        guard !ranges.isEmpty else { return result }
        let nsText = text as NSString
        for span in ranges {
            guard span.location >= 0,
                  span.length > 0,
                  span.location + span.length <= nsText.length,
                  let swiftRange = Range(NSRange(location: span.location, length: span.length), in: text),
                  let attrRange = Range(swiftRange, in: result) else {
                continue
            }
            result[attrRange][Attr.Foreground.self] = Color.difAccent
            result[attrRange][Attr.Font.self] = .ui(size: size, weight: .bold)
            if let highlightBackground {
                result[attrRange][Attr.Background.self] = highlightBackground
            }
        }
        return result
    }
}

// MARK: - Find in Files

/// Hosts the read-only preview canvas inside the Find in Files popup.
private struct PreviewHost: NSViewRepresentable {
    var attach: (CodeScrollContainer) -> Void

    func makeNSView(context: Context) -> CodeScrollContainer {
        let container = CodeScrollContainer(frame: .zero)
        attach(container)
        return container
    }

    func updateNSView(_ view: CodeScrollContainer, context: Context) {}
}

struct FindInPathView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    @AppStorage("popupSplit.findInPath") private var splitRatio: Double = 0.45

    var body: some View {
        @Bindable var model = store.finder
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass").font(.ui(size: 15, weight: .medium)).foregroundStyle(Color.difText2)
                SearchField(text: $model.query, placeholder: L("Find in files", "在文件中查找"), font: .ui(size: 16),
                            focusToken: model.focusToken,
                            onMove: { model.move($0) },
                            onSubmit: { model.activate() },
                            onCancel: { store.dismissPopup() })
                    .frame(height: UI.s(24))
                OptionToggle(label: "Aa", help: L("Match case", "区分大小写"), isOn: model.options.caseSensitive) {
                    model.options.caseSensitive.toggle()
                    model.search()
                }
                OptionToggle(label: "W", help: L("Whole words", "全词匹配"), isOn: model.options.wholeWord) {
                    model.options.wholeWord.toggle()
                    model.search()
                }
                OptionToggle(label: ".*", help: L("Regular expression", "正则表达式"), isOn: model.options.regex) {
                    model.options.regex.toggle()
                    model.search()
                }
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(52))

            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "doc").font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
                    TextField(L("File mask, e.g. *.kt", "文件过滤，例如 *.kt"), text: $model.options.fileMask)
                        .textFieldStyle(.plain)
                        .font(.ui(size: 12))
                        .frame(width: UI.s(150))
                        .onSubmit { model.search() }
                }
                .padding(.horizontal, 9)
                .frame(height: UI.s(24))
                .glassRecessed(in: Capsule())
                if store.projects.count > 1 {
                    GlassTextSegmentedPicker(
                        options: [
                            (false, L("This Project", "当前项目")),
                            (true, L("All Projects", "所有项目")),
                        ],
                        selection: Binding(get: { model.allProjects }, set: {
                            model.allProjects = $0
                            model.search()
                        }),
                        equalWidth: false,
                        fontSize: 11.5,
                        horizontalPadding: 9,
                        verticalPadding: 3.5
                    )
                }
                FileFilterPickerButton(scope: .findInPath, style: .popupPill, projectURL: model.activeFilterProjectURL)
                Spacer()
                if model.isSearching { ProgressView().controlSize(.small).scaleEffect(0.65) }
                Text(summary(model))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(model.errorText == nil ? Color.difText3 : Color.difRemoved)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            GeometryReader { geo in
                let previewHeaderHeight = UI.s(26)
                let availableHeight = max(144, geo.size.height - previewHeaderHeight - 1)
                let listHeight = PopupResizeGeometry.splitListHeight(
                    availableHeight: availableHeight,
                    ratio: splitRatio
                )

                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(model.hits.enumerated()), id: \.element.id) { index, hit in
                                    FindHitRow(hit: hit, isSelected: index == model.selected,
                                               projectName: model.allProjects ? store.project(hit.projectID)?.name : nil)
                                        .id(index)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            model.select(index)
                                            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { model.activate() }
                                        }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .frame(height: listHeight)
                        .onChange(of: model.selected) { _, index in proxy.scrollTo(index) }
                    }

                    PopupSplitDivider(availableHeight: availableHeight, ratio: $splitRatio)

                    HStack(spacing: 6) {
                        if !model.previewPath.isEmpty {
                            FileIcon(path: model.previewPath, size: 11)
                            Text(model.previewPath).font(.ui(size: 11.5)).foregroundStyle(Color.difText2).lineLimit(1).truncationMode(.head)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: previewHeaderHeight)
                    .background(panelLiquidGlass ? Color.difText.opacity(0.04) : Color.difPanel.opacity(0.6))

                    ZStack {
                        PreviewHost { model.attachPreview($0) }
                        if model.previewDocument == nil {
                            if !panelLiquidGlass {
                                Color.difWindow
                            }
                            Text(model.query.count < 2 ? L("Type at least two characters", "至少输入两个字符") : (model.isSearching ? "" : L("No matches", "没有匹配项")))
                                .font(.ui(size: 12.5))
                                .foregroundStyle(Color.difText3)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Navigate", "选择"))
                Hint(keys: "↩", text: L("Open in viewer", "在查看器中打开"))
                Hint(keys: "Esc", text: L("Close", "关闭"))
                Spacer()
                PopupListSpacingButton()
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
        .onChange(of: model.query) { _, _ in model.queryChanged() }
        .onChange(of: store.settings.fileFilterRevision) { _, _ in model.refilter() }
    }

    private func summary(_ model: FindInPathModel) -> String {
        if let error = model.errorText { return error }
        guard !model.hits.isEmpty else {
            return model.totalHitCount > 0
                ? L("0 of \(model.totalHitCount) matches", "0 / \(model.totalHitCount) 处匹配")
                : ""
        }
        let count = model.truncated ? "\(model.hits.count)+" : "\(model.hits.count)"
        if model.hasActiveFileFilter && model.hits.count != model.totalHitCount {
            return L("\(count) / \(model.totalHitCount) matches in \(model.fileCount) files", "\(model.fileCount) 个文件中有 \(count) / \(model.totalHitCount) 处匹配")
        }
        return L("\(count) matches in \(model.fileCount) files", "\(model.fileCount) 个文件中有 \(count) 处匹配")
    }
}

private struct OptionToggle: View {
    var label: String
    var help: String
    var isOn: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.ui(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(isOn ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(28), height: UI.s(24))
                .liquidGlassControl(isOn ? .accent : .neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct FindHitRow: View {
    var hit: FindInPathModel.Hit
    var isSelected: Bool
    var projectName: String?
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 10) {
            Text(snippet)
                .font(.code(12))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if let projectName {
                Text(projectName).font(.ui(size: 10.5, weight: .bold)).foregroundStyle(Color.difText3).lineLimit(1)
            }
            Text(hit.path)
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText2)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: UI.s(280), alignment: .trailing)
            Text("\(hit.line)")
                .font(.ui(size: 11, design: .monospaced))
                .foregroundStyle(Color.difText3)
                .frame(minWidth: 34, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: store.settings.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
        .help(hit.path)
    }

    private var snippet: AttributedString {
        let ns = hit.text as NSString
        guard let match = hit.match, match.upperBound <= ns.length else {
            var plain = AttributedString(String(hit.text.prefix(240)))
            plain[Attr.Foreground.self] = Color.difText
            return plain
        }
        var before = AttributedString(ns.substring(to: match.lowerBound))
        before[Attr.Foreground.self] = Color.difText2
        var middle = AttributedString(ns.substring(with: NSRange(location: match.lowerBound, length: match.count)))
        middle[Attr.Foreground.self] = Color.difText
        middle[Attr.Background.self] = Color(NSColor(hex: 0xE8B339, alpha: 0.38))
        let tailEnd = min(ns.length, match.upperBound + 200)
        var after = AttributedString(ns.substring(with: NSRange(location: match.upperBound, length: tailEnd - match.upperBound)))
        after[Attr.Foreground.self] = Color.difText2
        return before + middle + after
    }
}

// MARK: - LSP References & Definitions Picker

struct ReferencesPopupView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    @AppStorage("popupSplit.references") private var splitRatio: Double = 0.45

    var body: some View {
        @Bindable var model = store.references
        VStack(spacing: 0) {
            // Header: title + count + filter field + close button
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.ui(size: 13.5, weight: .medium))
                    .foregroundStyle(Color.difAccent)

                Text(model.title)
                    .font(.ui(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Text(countLabel(model))
                    .font(.ui(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difChip))

                Spacer(minLength: 8)

                if !model.showsAccessFilter {
                    FileFilterPickerButton(scope: .references, style: .popupPill, projectURL: model.activeFilterProjectURL)
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                    SearchField(
                        text: $model.filterQuery,
                        placeholder: L("Filter by path or code…", "按路径或代码过滤…"),
                        font: .ui(size: 12.5),
                        focusToken: model.focusToken,
                        onMove: { model.move($0) },
                        onSubmit: { model.activate() },
                        onCancel: { store.dismissPopup() },
                        onTab: model.showsAccessFilter ? { back in
                            withAnimation(.spring(duration: 0.24, bounce: 0.14)) {
                                model.cycleAccessFilter(back ? -1 : 1)
                            }
                        } : nil
                    )
                    .frame(width: UI.s(175), height: UI.s(20))
                    if !model.filterQuery.isEmpty {
                        Button {
                            model.filterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Clear filter", "清空筛选"))
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: UI.s(26))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))

                Button {
                    store.dismissPopup()
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                }
                .buttonStyle(.plain)
                .help(L("Close (Esc)", "关闭 (Esc)"))
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(46))

            if model.showsAccessFilter {
                let counts = model.accessFilterCounts
                HStack(spacing: 10) {
                    GlassTextSegmentedPicker(
                        options: [
                            (ReferenceAccessFilter.all, L("All \(counts.all)", "全部 \(counts.all)")),
                            (.read, L("Read \(counts.read)", "读 \(counts.read)")),
                            (.write, L("Write \(counts.write)", "写 \(counts.write)")),
                        ],
                        selection: $model.accessFilter,
                        equalWidth: false,
                        fontSize: 11.5,
                        horizontalPadding: 9,
                        verticalPadding: 3.5,
                        helps: [
                            .all: L("Show all references (Tab to switch)", "显示全部引用 (Tab 切换)"),
                            .read: L("Show read references only (Tab to switch)", "仅显示读引用 (Tab 切换)"),
                            .write: L("Show write references only (Tab to switch)", "仅显示写引用 (Tab 切换)"),
                        ]
                    )
                    Spacer(minLength: 8)
                    FileFilterPickerButton(scope: .references, style: .popupPill, projectURL: model.activeFilterProjectURL)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            GeometryReader { geo in
                let previewHeaderHeight = UI.s(28)
                let availableHeight = max(144, geo.size.height - previewHeaderHeight - 1)
                let listHeight = PopupResizeGeometry.splitListHeight(
                    availableHeight: availableHeight,
                    ratio: splitRatio
                )

                VStack(spacing: 0) {
                    // Top section: scrollable reference list
                    if model.filteredItems.isEmpty {
                        VStack(spacing: 6) {
                            Text(emptyReferencesText(model))
                                .font(.ui(size: 12.5))
                                .foregroundStyle(Color.difText3)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: listHeight)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(Array(model.filteredItems.enumerated()), id: \.element.id) { index, item in
                                        ReferenceItemRow(
                                            item: item,
                                            isSelected: index == model.selectedIndex,
                                            showAccessBadge: model.showsAccessFilter
                                        )
                                            .id(item.id)
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                model.select(index)
                                                if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                                                    model.activate(index)
                                                }
                                            }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .frame(height: listHeight)
                            .onChange(of: model.selectedIndex) { _, _ in
                                if let id = model.selectedItem?.id {
                                    proxy.scrollTo(id)
                                }
                            }
                        }
                    }

                    PopupSplitDivider(availableHeight: availableHeight, ratio: $splitRatio)

                    // Preview sub-header with path:line and explicit Jump button
                    HStack(spacing: 8) {
                        if let item = model.selectedItem {
                            FileIcon(path: item.displayPath, size: 11.5)
                            Text("\(item.displayPath):\(item.lineNumber)")
                                .font(.ui(size: 11.5, design: .monospaced))
                                .foregroundStyle(Color.difText2)
                                .lineLimit(1)
                                .truncationMode(.head)
                            if item.isDeclaration {
                                Text(L("Declaration", "声明"))
                                    .font(.ui(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                            }
                            if model.showsAccessFilter {
                                ReferenceAccessBadge(kind: item.accessKind, compact: false)
                            }
                        }
                        Spacer(minLength: 8)
                        if model.selectedItem != nil {
                            Button {
                                model.activate()
                            } label: {
                                HStack(spacing: 4) {
                                    Text(L("Jump", "跳转"))
                                        .font(.ui(size: 11, weight: .semibold))
                                    Text("⏎")
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difAccent.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Jump to selected reference (⏎)", "跳转到选中引用位置 (⏎)"))
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: previewHeaderHeight)
                    .background(panelLiquidGlass ? Color.difText.opacity(0.04) : Color.difPanel.opacity(0.65))

                    // Bottom section: full-file syntax-highlighted code preview
                    ZStack {
                        PreviewHost { model.attachPreview($0) }
                        if model.previewDocument == nil {
                            if !panelLiquidGlass {
                                Color.difWindow
                            }
                            Text(model.isLoadingPreviews
                                 ? L("Loading preview…", "正在加载预览…")
                                 : (model.filteredItems.isEmpty
                                    ? emptyReferencesText(model)
                                    : L("Preview unavailable", "无法预览该文件")))
                                .font(.ui(size: 12.5))
                                .foregroundStyle(Color.difText3)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            // Footer hints
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Preview", "预览"))
                Hint(keys: "⏎", text: L("or Double-Click Jump", "或双击跳转"))
                if model.showsAccessFilter {
                    Hint(keys: "⇥", text: L("All/Read/Write", "全部/读/写"))
                }
                Hint(keys: "Esc", text: L("Close", "关闭"))
                Spacer()
                if model.isLoadingPreviews {
                    ProgressView().controlSize(.small).scaleEffect(0.6)
                }
                PopupListSpacingButton()
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
        .onChange(of: store.settings.fileFilterRevision) { _, _ in model.refilter() }
    }

    private func emptyReferencesText(_ model: ReferencesPickerModel) -> String {
        switch model.accessFilter {
        case .all: return L("No matching references", "没有匹配的引用")
        case .read: return L("No matching read references", "没有匹配的读引用")
        case .write: return L("No matching write references", "没有匹配的写引用")
        }
    }

    private func countLabel(_ model: ReferencesPickerModel) -> String {
        let isFiltered = !model.filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.hasActiveFileFilter
            || model.accessFilter != .all
        if !isFiltered {
            return "\(model.items.count)"
        }
        return "\(model.filteredItems.count) / \(model.items.count)"
    }
}

private struct ReferenceAccessBadge: View {
    var kind: ReferenceAccessKind
    var compact: Bool

    var body: some View {
        switch kind {
        case .read:
            badge(label: L("Read", "读"), color: Color.difAdded)
        case .write:
            badge(label: L("Write", "写"), color: Color(NSColor.dyn(0xC9561E, 0xEC8B5E)))
        case .declaration, .unknown:
            EmptyView()
        }
    }

    private func badge(label: String, color: Color) -> some View {
        Text(label)
            .font(.ui(size: compact ? 9.5 : 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, compact ? 5 : 6)
            .padding(.vertical, compact ? 1 : 1.5)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

private struct ReferenceItemRow: View {
    var item: ReferenceItem
    var isSelected: Bool
    var showAccessBadge: Bool
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 8) {
            FileIcon(path: item.displayPath, size: 12)

            Text(previewSnippet)
                .font(.code(12))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if item.isDeclaration {
                Text(L("Def", "声明"))
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.difAccent.opacity(0.14)))
            }

            if showAccessBadge {
                ReferenceAccessBadge(kind: item.accessKind, compact: true)
            }

            Spacer(minLength: 8)

            Text(item.displayPath)
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText2)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: 260, alignment: .trailing)

            Text(":\(item.lineNumber)")
                .font(.ui(size: 11, design: .monospaced))
                .foregroundStyle(Color.difText3)
                .frame(minWidth: 40, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: store.settings.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
        .help("\(item.displayPath):\(item.lineNumber)")
    }

    private var previewSnippet: AttributedString {
        guard !item.linePreview.isEmpty else {
            var placeholder = AttributedString("…")
            placeholder[Attr.Foreground.self] = Color.difText3
            return placeholder
        }
        let ns = item.linePreview as NSString
        guard let match = item.matchRangeInPreview,
              match.lowerBound >= 0,
              match.upperBound <= ns.length,
              match.lowerBound < match.upperBound else {
            var plain = AttributedString(String(item.linePreview.prefix(240)))
            plain[Attr.Foreground.self] = Color.difText
            return plain
        }
        var before = AttributedString(ns.substring(to: match.lowerBound))
        before[Attr.Foreground.self] = Color.difText2
        var middle = AttributedString(ns.substring(with: NSRange(location: match.lowerBound, length: match.count)))
        middle[Attr.Foreground.self] = Color.difText
        middle[Attr.Background.self] = Color(NSColor.dyn(0xF5C242, 0xE8B339, lightAlpha: 0.42, darkAlpha: 0.36))
        let tailEnd = min(ns.length, match.upperBound + 200)
        var after = AttributedString(ns.substring(with: NSRange(location: match.upperBound, length: tailEnd - match.upperBound)))
        after[Attr.Foreground.self] = Color.difText2
        return before + middle + after
    }
}

private struct ReferenceCodePreviewView: View {
    var context: ReferencePreviewContext?
    var isLoading: Bool
    var settings: Settings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass

    var body: some View {
        let theme: CanvasTheme = colorScheme == .dark ? .dark : .light
        let codeFont = CodeFont.current(settings)
        ZStack {
            if !panelLiquidGlass {
                Color(cgColor: theme.background)
            }
            if let context, !context.lines.isEmpty {
                let maxDigits = max(3, String(context.lines.last?.lineNumber ?? 1).count)
                let gutterWidth = max(38, CGFloat(maxDigits) * codeFont.charWidth + 16)
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(context.lines) { line in
                            HStack(spacing: 0) {
                                Rectangle()
                                    .fill(line.isMatchedLine ? Color.difAccent : Color.clear)
                                    .frame(width: 2.5)

                                Text("\(line.lineNumber)")
                                    .font(Font(codeFont.font))
                                    .foregroundStyle(Color(cgColor: line.isMatchedLine ? theme.gutterTextStrong : theme.gutterText))
                                    .frame(width: gutterWidth, alignment: .trailing)
                                    .padding(.trailing, 12)

                                Text(highlightedLine(line, theme: theme, language: context.language, codeFont: codeFont))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)

                                Spacer(minLength: 20)
                            }
                            .frame(minHeight: codeFont.lineHeight)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.isMatchedLine ? Color(cgColor: theme.focusLine) : Color.clear)
                        }
                    }
                    .padding(.vertical, 6)
                }
            } else {
                Text(isLoading ? L("Loading preview…", "正在加载预览…") : L("Preview unavailable", "无法预览该文件"))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText3)
            }
        }
    }

    private func highlightedLine(
        _ line: ReferencePreviewLine,
        theme: CanvasTheme,
        language: LanguageSpec,
        codeFont: CodeFont
    ) -> AttributedString {
        if line.text.isEmpty {
            var empty = AttributedString(" ")
            empty[Attr.Font.self] = Font(codeFont.regularFont as NSFont)
            return empty
        }
        var result = AttributedString(line.text)
        result[Attr.Foreground.self] = Color(cgColor: theme.text)
        result[Attr.Font.self] = Font(codeFont.regularFont as NSFont)
        result[Attr.Ligature.self] = codeFont.ligatures ? 1 : 0

        let utf16Len = (line.text as NSString).length
        let styles = theme.styles(for: language)

        for span in line.spans {
            let start = max(0, min(Int(span.start), utf16Len))
            let end = max(start, min(Int(span.start + span.length), utf16Len))
            guard end > start else { continue }
            let idx = Int(span.kind.rawValue)
            guard idx < styles.count else { continue }
            let style = styles[idx]
            if let range = utf16Range(start..<end, in: line.text, attributed: result) {
                result[range][Attr.Foreground.self] = Color(cgColor: style.color)
                if style.bold || style.italic {
                    result[range][Attr.Font.self] = Font(codeFont.ctFont(bold: style.bold, italic: style.italic) as NSFont)
                }
            }
        }

        if let hl = line.highlightRange {
            let start = max(0, min(hl.lowerBound, utf16Len))
            let end = max(start, min(hl.upperBound, utf16Len))
            if end > start, let range = utf16Range(start..<end, in: line.text, attributed: result) {
                result[range][Attr.Background.self] = Color(
                    NSColor.dyn(0xF5C242, 0xE8B339, lightAlpha: 0.44, darkAlpha: 0.38)
                )
            }
        }

        return result
    }

    private func utf16Range(
        _ range: Range<Int>,
        in text: String,
        attributed: AttributedString
    ) -> Range<AttributedString.Index>? {
        let utf16 = text.utf16
        guard range.lowerBound >= 0, range.upperBound <= utf16.count, range.lowerBound < range.upperBound else {
            return nil
        }
        let start16 = utf16.index(utf16.startIndex, offsetBy: range.lowerBound)
        let end16 = utf16.index(utf16.startIndex, offsetBy: range.upperBound)
        guard let start = start16.samePosition(in: text),
              let end = end16.samePosition(in: text),
              start < end else {
            return nil
        }
        return Range(start..<end, in: attributed)
    }
}

// MARK: - File Structure / Symbols Picker (⌘R)

struct FileSymbolsPopupView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    @AppStorage("popupSplit.fileSymbols") private var splitRatio: Double = 0.45

    var body: some View {
        @Bindable var model = store.fileSymbols
        VStack(spacing: 0) {
            // Header: outline icon + filename + count badge + kind filter pills + search field + close button
            HStack(spacing: 10) {
                Image(systemName: "list.bullet.indent")
                    .font(.ui(size: 13.5, weight: .medium))
                    .foregroundStyle(Color.difAccent)

                Text(model.title)
                    .font(.ui(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Text(countLabel(model))
                    .font(.ui(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difChip))

                Spacer(minLength: 8)

                GlassTextSegmentedPicker(
                    options: FileSymbolFilter.allCases.map { ($0, $0.title) },
                    selection: Binding(get: { model.kindFilter }, set: { model.kindFilter = $0 }),
                    equalWidth: false,
                    fontSize: 11.5,
                    horizontalPadding: 9,
                    verticalPadding: 3.5
                )

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                    SearchField(
                        text: $model.filterQuery,
                        placeholder: L("Filter symbols…", "搜索函数 / 结构体…"),
                        font: .ui(size: 12.5),
                        focusToken: model.focusToken,
                        onMove: { model.move($0) },
                        onSubmit: { model.activate() },
                        onCancel: { store.dismissPopup() },
                        onTab: { model.cycleFilter($0 ? -1 : 1) }
                    )
                    .frame(width: UI.s(185), height: UI.s(20))
                    if !model.filterQuery.isEmpty {
                        Button {
                            model.filterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Clear filter", "清空筛选"))
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: UI.s(26))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))

                Button {
                    store.dismissPopup()
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                }
                .buttonStyle(.plain)
                .help(L("Close (Esc)", "关闭 (Esc)"))
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(46))

            Rectangle().fill(Color.difHairline).frame(height: 1)

            GeometryReader { geo in
                let previewHeaderHeight = UI.s(28)
                let availableHeight = max(144, geo.size.height - previewHeaderHeight - 1)
                let listHeight = PopupResizeGeometry.splitListHeight(
                    availableHeight: availableHeight,
                    ratio: splitRatio
                )

                VStack(spacing: 0) {
                    // Top section: scrollable symbol list
                    if model.filteredItems.isEmpty {
                        VStack(spacing: 6) {
                            Text(model.allItems.isEmpty
                                 ? L("No symbols found in this file", "当前文件中未找到符号")
                                 : L("No matching symbols", "没有匹配的符号"))
                                .font(.ui(size: 12.5))
                                .foregroundStyle(Color.difText3)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: listHeight)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(Array(model.filteredItems.enumerated()), id: \.element.id) { index, item in
                                        FileSymbolRow(
                                            item: item,
                                            positions: model.positions(for: item),
                                            isSelected: index == model.selectedIndex
                                        )
                                        .id(item.id)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            model.select(index)
                                            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                                                model.activate(index)
                                            }
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .frame(height: listHeight)
                            .onAppear {
                                if let id = model.selectedItem?.id {
                                    proxy.scrollTo(id, anchor: .center)
                                }
                            }
                            .onChange(of: model.selectedIndex) { _, _ in
                                if let id = model.selectedItem?.id {
                                    proxy.scrollTo(id)
                                }
                            }
                            .onChange(of: model.filteredItems.first?.id) { _, _ in
                                if let id = model.selectedItem?.id {
                                    proxy.scrollTo(id, anchor: .top)
                                }
                            }
                        }
                    }

                    PopupSplitDivider(availableHeight: availableHeight, ratio: $splitRatio)

                    // Preview sub-header with filename : lineNumber and Jump button
                    HStack(spacing: 8) {
                        if let item = model.selectedItem {
                            FileIcon(path: model.displayPath, size: 11.5)
                            Text("\(model.title) : \(item.lineNumber)")
                                .font(.ui(size: 11.5, design: .monospaced))
                                .foregroundStyle(Color.difText2)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Text(item.kind.label)
                                .font(.ui(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(item.kind.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(item.kind.accentColor.opacity(0.14)))
                        }
                        Spacer(minLength: 8)
                        if model.selectedItem != nil {
                            Button {
                                model.activate()
                            } label: {
                                HStack(spacing: 4) {
                                    Text(L("Jump", "跳转"))
                                        .font(.ui(size: 11, weight: .semibold))
                                    Text("⏎")
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difAccent.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Jump to selected symbol (⏎)", "跳转到选中符号位置 (⏎)"))
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: previewHeaderHeight)
                    .background(panelLiquidGlass ? Color.difText.opacity(0.04) : Color.difPanel.opacity(0.65))

                    // Bottom section: syntax-highlighted code context preview
                    ReferenceCodePreviewView(
                        context: model.previewContext,
                        isLoading: false,
                        settings: store.settings
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            // Footer hints
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Preview", "预览"))
                Hint(keys: "⏎", text: L("or Double-Click Jump", "或双击跳转"))
                Hint(keys: "Esc", text: L("Close", "关闭"))
                Spacer()
                Hint(keys: "⇥", text: L("Filter", "切换分类"))
                PopupListSpacingButton()
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
    }

    private func countLabel(_ model: FileSymbolsModel) -> String {
        let isFiltered = !model.filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.kindFilter != .all
        if !isFiltered {
            return "\(model.allItems.count)"
        }
        return "\(model.filteredItems.count) / \(model.allItems.count)"
    }
}

private struct FileSymbolRow: View {
    var item: FileSymbolItem
    var positions: [Int]
    var isSelected: Bool
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 8) {
            Text(item.kind.badge)
                .font(.ui(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(item.kind.accentColor)
                .frame(width: UI.s(16), height: UI.s(16))
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(item.kind.accentColor.opacity(0.16))
                )

            Text(FuzzyHighlight.text(
                item.name,
                positions: positions,
                offset: 0,
                base: item.isExported ? Color.difText : Color.difText.opacity(0.88),
                size: 12.5,
                weight: item.isExported ? .semibold : .regular
            ))
            .font(.ui(size: 12.5, weight: item.isExported ? .semibold : .regular))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(1)

            if !item.detail.isEmpty {
                Text(item.detail)
                    .font(.code(11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Text(":\(item.lineNumber)")
                .font(.ui(size: 11, design: .monospaced))
                .foregroundStyle(Color.difText3)
                .frame(minWidth: 40, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: store.settings.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
        .help("\(item.kind.label) \(item.name)\(item.detail.isEmpty ? "" : " \(item.detail)") (:\(item.lineNumber))")
    }
}

// MARK: - Selection History Preview (⌘B)

struct SelectionHistoryPopupView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    @AppStorage("popupSplit.selectionHistory") private var splitRatio: Double = 0.38
    @State private var showCommitBody = false

    var body: some View {
        @Bindable var model = store.selectionHistory
        VStack(spacing: 0) {
            headerBar(model: model)
            Rectangle().fill(Color.difHairline).frame(height: 1)
            splitBody(model: model)
            Rectangle().fill(Color.difHairline).frame(height: 1)
            footerBar(model: model)
        }
        .onChange(of: model.selectedIndex) { _, _ in
            showCommitBody = false
        }
    }

    private func headerBar(model: SelectionHistoryModel) -> some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.ui(size: 13.5, weight: .medium))
                .foregroundStyle(Color.difAccent)

            Text(L("History for Selection", "选中行历史"))
                .font(.ui(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .layoutPriority(1)

            if !model.fileName.isEmpty {
                HStack(spacing: 5) {
                    FileIcon(path: model.displayPath, size: 11)
                    Text(model.lineRangeLabel.isEmpty ? model.fileName : "\(model.fileName) : \(model.lineRangeLabel)")
                        .font(.ui(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                .help(model.displayPath)
            }

            if !model.entries.isEmpty {
                Text(countLabel(model))
                    .font(.ui(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difChip))
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                SearchField(
                    text: $model.filterQuery,
                    placeholder: L("Filter commits, author, hash…", "搜索提交信息、作者、哈希…"),
                    font: .ui(size: 12.5),
                    focusToken: model.focusToken,
                    onMove: { model.move($0) },
                    onSubmit: { model.activate() },
                    onCancel: { store.dismissPopup() },
                    onTab: { _ in model.toggleUnified() }
                )
                .frame(width: UI.s(210), height: UI.s(20))
                if !model.filterQuery.isEmpty {
                    Button {
                        model.filterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Clear commit filter", "清空提交搜索"))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: UI.s(26))
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))

            Button {
                store.dismissPopup()
            } label: {
                Image(systemName: "xmark")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(24), height: UI.s(24))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
            }
            .buttonStyle(.plain)
            .help(L("Close (Esc)", "关闭 (Esc)"))
        }
        .padding(.horizontal, 14)
        .frame(height: UI.s(46))
    }

    private func splitBody(model: SelectionHistoryModel) -> some View {
        GeometryReader { geo in
            let entry = model.selectedEntry
            let hasBody = entry.map { !$0.commit.body.isEmpty && $0.commit.body != $0.commit.subject } ?? false
            let previewHeaderHeight = UI.s(30)
            let bodyStripHeight: CGFloat = hasBody && showCommitBody ? UI.s(54) : 0
            let showsPaneTitles: Bool = {
                if let doc = model.previewDocument, case .text = doc.content { return true }
                return false
            }()
            let paneTitlesHeight: CGFloat = showsPaneTitles ? UI.s(22) : 0
            let availableHeight = max(144, geo.size.height - previewHeaderHeight - bodyStripHeight - paneTitlesHeight - 1)
            let listHeight = PopupResizeGeometry.splitListHeight(
                availableHeight: availableHeight,
                ratio: splitRatio
            )

            VStack(spacing: 0) {
                commitListPane(model: model, height: listHeight)

                PopupSplitDivider(availableHeight: availableHeight, ratio: $splitRatio, defaultRatio: 0.38)

                previewSubHeader(model: model, entry: entry, hasBody: hasBody, height: previewHeaderHeight)

                if hasBody && showCommitBody, let entry {
                    ScrollView {
                        Text(entry.commit.body)
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(height: bodyStripHeight)
                    .background(panelLiquidGlass ? Color.difText.opacity(0.04) : Color.difPanel.opacity(0.45))
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color.difHairline.opacity(0.6)).frame(height: 1)
                    }
                }

                if let doc = model.previewDocument, case .text = doc.content {
                    SelectionHistoryPaneTitles(left: doc.leftTitle, right: doc.rightTitle, unified: model.unified)
                        .frame(height: paneTitlesHeight)
                }

                ZStack {
                    PreviewHost { model.attachPreview($0) }
                    if let doc = model.previewDocument {
                        if case .message(let title, let detail) = doc.content {
                            EmptyListState(symbol: "doc.questionmark", title: title, detail: detail)
                                .background(panelLiquidGlass ? Color.clear : Color.difWindow)
                        }
                    } else {
                        if !panelLiquidGlass {
                            Color.difWindow
                        }
                        Text(previewEmptyMessage(model))
                            .font(.ui(size: 12.5))
                            .foregroundStyle(Color.difText3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func commitListPane(model: SelectionHistoryModel, height: CGFloat) -> some View {
        if model.isLoading && model.entries.isEmpty {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("Loading selection history…", "正在加载选中行历史…"))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText3)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
        } else if let error = model.errorMessage, model.entries.isEmpty {
            VStack(spacing: 6) {
                Text(error)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difRemoved)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
        } else if model.filteredEntries.isEmpty {
            VStack(spacing: 6) {
                Text(model.entries.isEmpty
                     ? L("No commits found for these lines", "这些行没有找到提交记录")
                     : L("No matching commits", "没有匹配的提交"))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText3)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.filteredEntries.enumerated()), id: \.element.id) { index, entry in
                            SelectionHistoryCommitRow(entry: entry, isSelected: index == model.selectedIndex)
                                .id(entry.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.select(index)
                                    if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                                        model.activate(index)
                                    }
                                }
                                .contextMenu {
                                    Button(L("Open in Log", "在日志中打开")) { model.activate(index) }
                                    Divider()
                                    Button(L("Copy Hash", "复制哈希")) { model.copyHash(index) }
                                    Button(L("Copy Message", "复制提交信息")) { model.copyMessage(index) }
                                }
                        }

                        if model.hasMore && model.filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack {
                                Spacer()
                                if model.isLoadingMore {
                                    ProgressView().controlSize(.small).scaleEffect(0.7)
                                } else {
                                    Button(L("Load more commits…", "加载更多提交…")) {
                                        model.loadMore()
                                    }
                                    .buttonStyle(.plain)
                                    .font(.ui(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.difAccent)
                                    .difHelp(L("Fetch earlier Git commits", "加载更多历史提交记录"))
                                }
                                Spacer()
                            }
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: height)
                .onChange(of: model.selectedIndex) { _, _ in
                    if let id = model.selectedEntry?.id {
                        proxy.scrollTo(id)
                    }
                }
                .onChange(of: model.filteredEntries.first?.id) { _, _ in
                    if let id = model.selectedEntry?.id {
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
            }
        }
    }

    private func previewSubHeader(
        model: SelectionHistoryModel,
        entry: LineHistoryEntry?,
        hasBody: Bool,
        height: CGFloat
    ) -> some View {
        HStack(spacing: 8) {
            if let entry {
                let path = entry.displayPath.isEmpty ? model.displayPath : entry.displayPath
                FileIcon(path: path, size: 11.5)
                Text(entry.isRename ? "\(entry.oldPath ?? "") → \(entry.newPath ?? "")" : path)
                    .font(.ui(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.head)

                if let rangeText = trackedRangeLabel(for: entry) {
                    Text(rangeText)
                        .font(.ui(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.difChip))
                        .fixedSize()
                }

                if !entry.sectionHeader.isEmpty {
                    Text(entry.sectionHeader)
                        .font(.code(11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 8)

            if hasBody {
                Button {
                    showCommitBody.toggle()
                } label: {
                    Image(systemName: showCommitBody ? "text.bubble.fill" : "text.bubble")
                        .font(.ui(size: 11))
                        .foregroundStyle(showCommitBody ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .liquidGlassControl(.neutral, in: Capsule(), isVisible: showCommitBody)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Show full commit message", "显示完整提交说明"))
            }

            GlassTextSegmentedPicker(
                options: [
                    (false, L("Side-by-Side", "双栏")),
                    (true, L("Unified", "单栏")),
                ],
                selection: Binding(get: { model.unified }, set: { model.setUnified($0) }),
                equalWidth: false,
                fontSize: 11.5,
                horizontalPadding: 9,
                verticalPadding: 3.5
            )

            if let entry {
                Button {
                    model.copyHash()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.ui(size: 10))
                        Text(entry.commit.shortHash)
                            .font(.ui(size: 10.5, design: .monospaced))
                    }
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                }
                .buttonStyle(.plain)
                .help(L("Copy commit hash", "复制提交哈希"))

                Button {
                    model.activate()
                } label: {
                    HStack(spacing: 4) {
                        Text(L("Open in Log", "在日志中打开"))
                            .font(.ui(size: 11, weight: .semibold))
                        Text("⏎")
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difAccent.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .difHelp(L("Open this commit in Git log panel (⏎)", "在 Git 日志面板中打开此提交 (⏎)"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: height)
        .background(panelLiquidGlass ? Color.difText.opacity(0.04) : Color.difPanel.opacity(0.65))
    }

    private func footerBar(model: SelectionHistoryModel) -> some View {
        HStack(spacing: 14) {
            Hint(keys: "↑↓", text: L("Switch Commit", "切换提交"))
            Hint(keys: "⏎", text: L("Open in Log", "在日志中打开"))
            Hint(keys: "⇥", text: L("Side-by-Side / Unified", "切换双栏 / 单栏"))
            Hint(keys: "Esc", text: L("Close", "关闭"))
            Spacer()
            if model.isLoading || model.isLoadingMore {
                ProgressView().controlSize(.small).scaleEffect(0.6)
            }
            PopupListSpacingButton()
        }
        .padding(.horizontal, 14)
        .frame(height: UI.s(30))
    }

    private func countLabel(_ model: SelectionHistoryModel) -> String {
        let suffix = model.hasMore ? "+" : ""
        let isFiltered = !model.filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !isFiltered {
            return "\(model.entries.count)\(suffix)"
        }
        return "\(model.filteredEntries.count) / \(model.entries.count)\(suffix)"
    }

    private func previewEmptyMessage(_ model: SelectionHistoryModel) -> String {
        if model.isLoading { return L("Loading preview…", "正在加载预览…") }
        if let error = model.errorMessage, model.entries.isEmpty { return error }
        return model.entries.isEmpty
            ? L("No commits found for these lines", "这些行没有找到提交记录")
            : L("No matching commits", "没有匹配的提交")
    }

    private func trackedRangeLabel(for entry: LineHistoryEntry) -> String? {
        func format(_ range: ClosedRange<Int>) -> String {
            range.count > 1 ? "L\(range.lowerBound)–\(range.upperBound)" : "L\(range.lowerBound)"
        }
        switch (entry.leftLineRange, entry.rightLineRange) {
        case (let left?, let right?):
            return left == right ? format(right) : "\(format(left)) → \(format(right))"
        case (nil, let right?):
            return "+ \(format(right))"
        case (let left?, nil):
            return "− \(format(left))"
        case (nil, nil):
            return nil
        }
    }
}

private struct SelectionHistoryCommitRow: View {
    var entry: LineHistoryEntry
    var isSelected: Bool
    @Environment(AppStore.self) private var store

    @MainActor
    private static let relativeDate: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        HStack(spacing: 8) {
            ForEach(entry.commit.refs.prefix(2), id: \.self) { ref in
                RefChip(ref: ref)
            }

            Text(entry.commit.subject)
                .font(.ui(size: 12.5, weight: isSelected ? .medium : .regular))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Spacer(minLength: 8)

            if entry.additions > 0 || entry.deletions > 0 {
                HStack(spacing: 4) {
                    if entry.additions > 0 {
                        Text("+\(entry.additions)")
                            .foregroundStyle(Color.difAdded)
                    }
                    if entry.deletions > 0 {
                        Text("-\(entry.deletions)")
                            .foregroundStyle(Color.difRemoved)
                    }
                }
                .font(.code(11))
                .monospacedDigit()
                .fixedSize()
            }

            Text(entry.commit.author)
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText2)
                .lineLimit(1)
                .frame(maxWidth: 120, alignment: .trailing)

            Text(Self.relativeDate.localizedString(for: entry.commit.date, relativeTo: Date()))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize()

            if entry.commit.isMerge {
                Image(systemName: "arrow.triangle.merge")
                    .font(.ui(size: 9))
                    .foregroundStyle(Color.difText3)
            }

            Text(entry.commit.shortHash)
                .font(.code(11))
                .foregroundStyle(Color.difText3)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PopupCandidateListLayout.rowVerticalPadding(
            lineSpacing: store.settings.popupListLineSpacing,
            uiScale: UI.scale
        ))
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
        .help("\(entry.commit.shortHash) · \(entry.commit.subject)\n\(entry.commit.author)")
    }
}

private struct SelectionHistoryPaneTitles: View {
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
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
        .background(panelLiquidGlass ? Color.difText.opacity(0.03) : Color.difWindow)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.difHairline.opacity(0.6)).frame(height: 1)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.ui(size: 10.5, weight: .medium))
            .foregroundStyle(Color.difText3)
            .padding(.horizontal, 12)
            .lineLimit(1)
    }
}

// MARK: - Go to line

struct GoToLineView: View {
    @Environment(AppStore.self) private var store
    @State private var text = ""

    var body: some View {
        let total = store.viewer.document?.right.lines.count ?? 0
        HStack(spacing: 10) {
            Image(systemName: "arrow.right.to.line").font(.ui(size: 14, weight: .medium)).foregroundStyle(Color.difText2)
            SearchField(text: $text, placeholder: L("Line number (1–\(total))", "行号 (1–\(total))"), font: .systemFont(ofSize: 15 * UI.scale),
                        focusToken: 1,
                        onSubmit: {
                            let digits = text.split(separator: ":").first.map(String.init) ?? text
                            store.dismissPopup(restoreFocus: false)
                            if let line = Int(digits.trimmingCharacters(in: .whitespaces)) {
                                store.recordCurrentJumpOriginIfDifferent(targetLine1Based: line)
                                store.viewer.reveal(line: line)
                            }
                            store.viewer.focusCanvas()
                        },
                        onCancel: { store.dismissPopup() })
                .frame(height: UI.s(22))
        }
        .padding(.horizontal, 16)
        .frame(height: UI.s(48))
    }
}

// MARK: - Keymap

struct KeymapView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let commands = store.commands
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Keymap", "快捷键")).font(.ui(size: 15, weight: .semibold)).foregroundStyle(Color.difText)
                Text(L("Aligned with GoLand's macOS keymap & ~/.ideavimrc", "与 GoLand macOS 键位及 ~/.ideavimrc 保持一致"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                Spacer()
                KeyCaps(shortcut: "Esc")
            }
            .padding(.horizontal, 20)
            .frame(height: UI.s(48))
            Rectangle().fill(Color.difHairline).frame(height: 1)
            ScrollView {
                HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 18) {
                        column(commands, groups: AppEnvironment.hasTerminal ? [.navigate, .terminal] : [.navigate])
                        vimExtras
                    }
                    VStack(alignment: .leading, spacing: 18) {
                        column(commands, groups: [.view])
                        column(commands, groups: [.git, .file])
                        extras
                    }
                }
                .padding(20)
            }
            .frame(maxHeight: 620)
        }
    }

    private func column(_ commands: [AppCommand], groups: [AppCommand.Group]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 7) {
                    SectionLabel(text: group.title)
                    ForEach(commands.filter { $0.group == group && !$0.shortcut.isEmpty }) { command in
                        shortcutRow(command.title.replacingOccurrences(of: "…", with: ""), command.shortcut)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var extras: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: L("In the viewer", "查看器内"))
            shortcutRow(L("Next / Previous Difference", "下一处 / 上一处差异"), "⌘↓ / ⌘↑ · F7 / ⇧F7")
            shortcutRow(L("Next / Previous Change", "下一处 / 上一处变更"), "⌃⌥⇧↓ / ⌃⌥⇧↑")
            shortcutRow(L("Find in File", "在文件中查找"), "⌃⇧⌘F")
            shortcutRow(L("Next / Previous Occurrence", "下一个 / 上一个匹配"), "⌘G / ⇧⌘G")
            shortcutRow(L("Next / Previous Symbol Usage", "下一个 / 上一个符号引用"), "⌃⌥↓ / ⌃⌥↑")
            shortcutRow(L("Expand / Shrink Selection", "扩大 / 缩小选区"), "⌘. / ⌘;")
            shortcutRow(
                AppEnvironment.isAppStore
                    ? L("Find in Files (Secondary)", "在文件中查找（备用）")
                    : L("Search All Threads", "搜索所有会话"),
                "⇧⌘F"
            )
            shortcutRow(L("File Structure", "文件结构"), "⌘R / ⌘F12")
            shortcutRow(L("Back to the File List", "回到文件列表"), "Esc / ⌘H")
            shortcutRow(L("Zoom Text", "缩放文字"), L("Pinch", "双指捏合"))
            if AppEnvironment.hasLSP {
                shortcutRow(L("Navigate Back / Forward", "后退 / 前进"), L("⌥⌘← / ⌥⌘→ · Side Buttons", "⌥⌘← / ⌥⌘→ · 鼠标侧键"))
                shortcutRow(L("Go to Definition / References", "跳转到声明 / 查看引用"), L("⌘+Click / Middle Click", "⌘+Click / 鼠标中键"))
                shortcutRow(L("Go to Implementation", "跳转到实现"), L("⌥⌘+Click / ⌥+Middle Click", "⌥⌘+Click / ⌥+中键"))
            }
            if AppEnvironment.hasTerminal {
                shortcutRow(L("Toggle Terminal (Secondary)", "开关终端（备用）"), "⌥F12")
                shortcutRow(L("Close Terminal (when focused)", "关闭终端（聚焦时）"), "⌘W")
                shortcutRow(L("Next / Previous Terminal (when focused)", "下一个 / 上一个终端（聚焦时）"), "⇧⌘] / ⇧⌘[")
            }
        }
    }

    private var vimExtras: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "Vim (~/.ideavimrc)")
            shortcutRow(L("Leader Key", "前导键 (Leader)"), "Space")
            shortcutRow(L("Go to Definition / References", "定义 / 引用"), "gd / gr · Space r")
            shortcutRow(L("Go to Implementation / Interfaces", "跳转实现 / 接口"), "gi / gu")
            shortcutRow(L("Go to Type Definition", "跳转类型定义"), "gy")
            shortcutRow(L("Go to File / Everywhere / Action", "文件 / 随处 / 操作"), "⌘P / ⌃P · Space a · ga")
            shortcutRow(L("Go to Symbol", "查找符号"), "gs")
            shortcutRow(L("Git Pull / Push / Graph", "拉取 / 推送 / 分支树"), "gl / gp / gb")
            shortcutRow(L("Locate File / Tree / Maximize", "定位 / 文件树 / 最大化"), "Space e / ⌃E / Space o")
            shortcutRow(L("Navigate Back / Forward", "后退 / 前进"), "⌃O / ⌃I")
            shortcutRow(L("Prev / Next Function", "上一个 / 下一个函数"), "[[ / ]]")
            shortcutRow(L("Function Text Objects", "函数文本对象"), "vif / vaf")
            shortcutRow(L("Expand / Shrink Selection", "扩大 / 缩小选区"), "↩ / ⌫")
            shortcutRow(L("Toggle Comment", "切换注释"), "gcc / gc")
            shortcutRow(L("Visual Block Mode", "列选模式 (Visual Block)"), "⌃V")
            shortcutRow(L("Visual Surround", "可视化包围"), "\" ' ( { [")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shortcutRow(_ title: String, _ shortcut: String) -> some View {
        HStack {
            Text(title).font(.ui(size: 12.5)).foregroundStyle(Color.difText2).lineLimit(1)
            Spacer(minLength: 12)
            KeyCaps(shortcut: shortcut)
        }
    }
}

// MARK: - Settings

enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case markdown
    case editor
    case diff
    case filters
    case ai
    case agent
    case providers

    var id: String { rawValue }

    static var visibleCases: [SettingsTab] {
        AppEnvironment.isAppStore ? [.general, .markdown, .editor, .diff, .filters] : allCases
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .markdown: return "doc.richtext"
        case .editor: return "textformat"
        case .diff: return "arrow.left.arrow.right"
        case .filters: return "line.3.horizontal.decrease.circle"
        case .ai: return "sparkles"
        case .agent: return "sparkles.rectangle.stack"
        case .providers: return "cpu"
        }
    }

    @MainActor var title: String {
        switch self {
        case .general: return L("General", "通用")
        case .markdown: return AppEnvironment.isAppStore ? L("Markdown", "Markdown") : L("Agent & MD", "Agent / MD")
        case .editor: return L("Editor", "编辑器")
        case .diff: return AppEnvironment.hasLSP ? L("Diff & Jump", "对比与跳转") : L("Diff", "差异")
        case .filters: return L("Filters", "筛选")
        case .ai: return "AI"
        case .agent: return "Agent"
        case .providers: return L("Providers", "Provider")
        }
    }
}

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var settingsTabNamespace
    @AppStorage("settings.selectedTab") private var selectedTabRaw: String = SettingsTab.general.rawValue
    @State private var tabSlideForward = true
    /// Installed monospace families for the code/terminal font pickers, initialized from cache when warm.
    @State private var families: [String] = SystemFonts.cachedInstalledFontFamilyListsIfPresent()?.monospace ?? []
    /// All installed font families for interface and Markdown reading font pickers.
    @State private var allFontFamilies: [String] = SystemFonts.cachedInstalledFontFamilyListsIfPresent()?.all ?? []
    @State private var didRefreshAIProviderModels = false
    /// Weights genuinely available for the currently selected code, UI, and Markdown font families.
    @State private var availableWeights: [CodeFontWeight] = CodeFontWeight.allCases
    @State private var availableUIWeights: [CodeFontWeight] = CodeFontWeight.allCases
    @State private var availableMarkdownWeights: [CodeFontWeight] = CodeFontWeight.allCases
    @State private var typographyExpanded = true
    @State private var expandedMarkdownSlots: Set<MarkdownFontSlot> = []

    private var activeTab: SettingsTab {
        if let tab = SettingsTab(rawValue: selectedTabRaw), SettingsTab.visibleCases.contains(tab) {
            return tab
        }
        return .general
    }

    var body: some View {
        @Bindable var settings = store.settings
        let codeFont = CodeFont.current(settings)
        let previewTheme: CanvasTheme = colorScheme == .dark ? .dark : .light
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Settings", "设置")).font(.ui(size: 15, weight: .semibold)).foregroundStyle(Color.difText)
                Spacer()
                KeyCaps(shortcut: "Esc")
            }
            .padding(.horizontal, 20)
            .frame(height: UI.s(44))

            HStack {
                GlassSegmentedControl(
                    options: SettingsTab.visibleCases.map { tab in
                        .init(tab) { isSelected, isHovering in
                            HStack(spacing: 6) {
                                Image(systemName: tab.symbol)
                                    .font(.ui(size: 11.5, weight: .medium))
                                    .foregroundStyle(isSelected ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : (isHovering ? Color.difText2 : Color.difText3))
                                Text(tab.title)
                                    .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? Color.difText : (isHovering ? Color.difText : Color.difText2))
                            }
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                        }
                    },
                    selection: activeTab,
                    equalWidth: false,
                    trackPadding: 3,
                    externalNamespace: settingsTabNamespace,
                    onSelect: { tab in
                        let tabs = SettingsTab.visibleCases
                        if let oldIdx = tabs.firstIndex(of: activeTab), let newIdx = tabs.firstIndex(of: tab) {
                            tabSlideForward = newIdx >= oldIdx
                        }
                        selectedTabRaw = tab.rawValue
                    }
                )
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            Group {
                switch activeTab {
                case .general, .markdown, .editor, .diff, .ai:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            switch activeTab {
                            case .general:
                                generalTab(settings: settings)
                            case .markdown:
                                markdownTab(settings: settings)
                            case .editor:
                                editorTab(settings: settings, codeFont: codeFont, previewTheme: previewTheme)
                            case .diff:
                                diffTab(settings: settings)
                            case .ai:
                                if !AppEnvironment.isAppStore {
                                    aiTab(settings: settings)
                                }
                            case .filters, .agent, .providers:
                                EmptyView()
                            }
                        }
                        .padding(20)
                    }
                case .filters:
                    FileFilterListsManagerView(settings: settings)
                        .padding(20)
                case .agent:
                    if !AppEnvironment.isAppStore {
                        AgentSettingsPanel(
                            settings: settings,
                            store: store,
                            viewModel: store.agentWorkspace
                        )
                    }
                case .providers:
                    if !AppEnvironment.isAppStore {
                        ProvidersSettingsPanel(
                            store: store,
                            viewModel: store.agentWorkspace
                        )
                    }
                }
            }
            .id(activeTab)
            .transition(.asymmetric(
                insertion: .move(edge: tabSlideForward ? .trailing : .leading).combined(with: .opacity),
                removal: .opacity
            ))
            .clipped()
            .animation(.spring(duration: 0.26, bounce: 0.12), value: activeTab)
            .frame(
                minHeight: UI.s(220),
                idealHeight: UI.s(AppEnvironment.isAppStore ? 460 : 580),
                maxHeight: UI.s(AppEnvironment.isAppStore ? 520 : 640)
            )
        }
        .onAppear {
            settings.reloadLanguage()
            availableWeights = MonospaceFonts.availableWeights(for: settings.codeFontFamily)
            availableUIWeights = SystemFonts.availableWeights(for: settings.uiFontFamily)
            availableMarkdownWeights = SystemFonts.availableWeights(for: settings.markdownFontFamily ?? settings.uiFontFamily)
            if SettingsTab(rawValue: selectedTabRaw).map({ !SettingsTab.visibleCases.contains($0) }) ?? true {
                selectedTabRaw = SettingsTab.general.rawValue
            }
        }
        .task {
            if families.isEmpty || allFontFamilies.isEmpty {
                let fontLists = await SystemFonts.loadInstalledFontFamiliesIncrementally()
                guard !Task.isCancelled else { return }
                families = fontLists.monospace
                allFontFamilies = fontLists.all
            }
        }
        .task(id: activeTab) {
            guard !AppEnvironment.isAppStore,
                  !didRefreshAIProviderModels,
                  activeTab == .ai || activeTab == .agent || activeTab == .providers else { return }
            didRefreshAIProviderModels = true
            store.startAgentServicesIfNeeded()
            await store.refreshAgentAvailability(forceRefresh: false)
            var loadedProviders: Set<AgentProvider> = []
            var refreshedKinds: Set<T3ProviderKind> = []
            for task in Settings.AITask.allCases {
                let selection = settings.aiTaskModelSelection(for: task)
                if let legacy = selection.provider.legacyAgentProvider, loadedProviders.insert(legacy).inserted {
                    store.loadAgentModels(for: legacy, forceRefresh: false)
                }
                if refreshedKinds.insert(selection.provider).inserted {
                    await store.refreshProviderModels(for: selection.provider, forceRefresh: false)
                }
            }
            if store.agentWorkspace.providerInstances.isEmpty {
                await store.refreshProvidersAndModels()
            }
        }
        .onChange(of: settings.codeFontFamily) { _, family in
            availableWeights = MonospaceFonts.availableWeights(for: family)
        }
        .onChange(of: settings.uiFontFamily) { _, family in
            availableUIWeights = SystemFonts.availableWeights(for: family)
            availableMarkdownWeights = SystemFonts.availableWeights(for: settings.markdownFontFamily ?? family)
        }
        .onChange(of: settings.markdownFontFamily) { _, family in
            availableMarkdownWeights = SystemFonts.availableWeights(for: family ?? settings.uiFontFamily)
        }
        .onChange(of: settings.appearance) { _, _ in
            settings.save()
            settings.applyAppearance()
        }
        .onChange(of: settings.panelLiquidGlass) { _, _ in
            settings.save()
            store.applyWindowGlassState()
        }
        .onChange(of: settings.keepGlassWhenInactive) { _, _ in
            settings.save()
            store.applyWindowGlassState()
        }
        .onChange(of: settings.agentContentLiquidGlass) { _, _ in
            settings.save()
        }
        .onChange(of: settings.agentTimelineDisplayStyle) { _, _ in
            settings.save()
        }
        .onChange(of: settings.agentSendAnimationStyle) { _, _ in
            settings.save()
        }
        .onChange(of: settings.markdownPreviewLiquidGlass) { _, _ in
            settings.save()
        }
        .onChange(of: settings.unified) { _, _ in
            settings.save()
            store.viewer.container?.setMode(store.viewer.canvasMode)
        }
        .onChange(of: settings.lspJumpOpenMode) { _, _ in
            settings.save()
        }
        .onChange(of: settings.lspIdleTimeout) { _, _ in
            settings.save()
            store.applyLSPIdleTimeout()
        }
        .onChange(of: settings.autoFetchEnabled) { _, _ in
            settings.save()
            store.applyAutoFetchSettings()
        }
        .onChange(of: settings.autoFetchInterval) { _, _ in
            settings.save()
            store.applyAutoFetchSettings()
        }
        .onChange(of: settings.vimMode) { _, enabled in
            settings.save()
            store.viewer.setVimMode(enabled)
        }
        .onChange(of: settings.vimRelativeLineNumbers) { _, enabled in
            settings.save()
            store.viewer.setVimRelativeLineNumbers(enabled)
        }
        .onChange(of: settings.vimCursorColorHex) { _, hex in
            settings.save()
            store.viewer.setVimCursorColorHex(hex)
        }
        .onChange(of: settings.stickyLines) { _, enabled in
            settings.save()
            store.viewer.setStickyLines(enabled)
        }
        .onChange(of: settings.stickyLinesMaxCount) { _, count in
            settings.save()
            store.viewer.setStickyLinesMaxCount(count)
        }
        .onChange(of: settings.formatGoOnSave) { _, _ in
            settings.save()
        }
        .onChange(of: settings.fileCacheLimit) { _, newValue in
            store.updateFileCacheLimit(newValue)
        }
        .onDisappear {
            if NSColorPanel.sharedColorPanelExists && NSColorPanel.shared.isVisible {
                NSColorPanel.shared.close()
            }
        }
        .onChange(of: settings.aiCommitProvider) { _, provider in
            if !AppEnvironment.isAppStore {
                store.loadAgentModels(for: provider, forceRefresh: false)
            }
        }
        .onChange(of: settings.aiGroupingProvider) { _, provider in
            if !AppEnvironment.isAppStore {
                store.loadAgentModels(for: provider, forceRefresh: false)
            }
        }
        .onChange(of: settings.aiReviewProvider) { _, provider in
            if !AppEnvironment.isAppStore {
                store.loadAgentModels(for: provider, forceRefresh: false)
            }
        }
        .onChange(of: settings.aiReviewRuntimeMode) { _, _ in
            settings.save()
        }
        .onChange(of: settings.commitMessageFormat) { _, _ in
            settings.save()
        }
    }

    @ViewBuilder
    private func generalTab(settings: Settings) -> some View {
        @Bindable var settings = settings
        row(L("Appearance", "外观")) {
            GlassTextSegmentedPicker(
                options: Settings.Appearance.allCases.map { ($0, $0.title) },
                selection: $settings.appearance
            )
            .frame(width: UI.s(240))
        }
        row(L("Panel & pane style", "主面板与窗格质感")) {
            GlassTextSegmentedPicker(
                options: [
                    (true, L("Liquid Glass", "液态玻璃")),
                    (false, L("Classic Solid", "经典纯色"))
                ],
                selection: $settings.panelLiquidGlass,
                helps: [
                    true: L(
                        "Translucent Liquid Glass shell and floating glass panes.",
                        "半透明液态玻璃主面板与悬浮玻璃窗格。"
                    ),
                    false: L(
                        "Classic opaque solid colors without Liquid Glass translucency or backdrop blur.",
                        "经典不透明纯色主面板与窗格，无液态玻璃透明与背景模糊。"
                    )
                ]
            )
            .frame(width: UI.s(240))
        }
        row(L("Keep glass active when unfocused", "失焦时保持玻璃透明")) {
            Toggle("", isOn: $settings.keepGlassWhenInactive)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(!settings.panelLiquidGlass)
                .opacity(settings.panelLiquidGlass ? 1 : 0.45)
                .difHelp(
                    L(
                        "Off by default to reduce GPU usage when the window is in the background.",
                        "默认关闭，窗口失焦或退居后台时自动降级玻璃渲染以大幅降低 GPU 占用。"
                    )
                )
        }
        VStack(alignment: .trailing, spacing: 8) {
            row(L("Language", "语言")) {
                GlassTextSegmentedPicker(
                    options: Settings.Language.allCases.map { ($0, $0.title) },
                    selection: Binding(get: { settings.language }, set: { settings.chooseLanguage($0) })
                )
                .frame(width: UI.s(240))
            }
            if settings.languageNeedsRestart {
                HStack(spacing: 8) {
                    Text(L("Shows after \(appName) restarts", "重启 \(appName) 后生效"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                    BannerButton(title: L("Restart Now", "立即重启"), prominent: true) { store.restart() }
                }
            }
        }
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(L("Interface Typography", "界面文字"))
            row(L("Interface font", "界面字体")) {
                fontPicker(
                    settings.uiFontFamily,
                    choices: allFontFamilies,
                    defaultTitle: L("System Default", "系统默认")
                ) { store.chooseInterfaceFont($0) }
            }
            row(L("Interface font size", "界面字号")) {
                stepper(settings.uiFontSize, down: L("Smaller", "减小"), up: L("Larger", "增大")) { store.changeInterfaceFontSize(by: $0) }
            }
            row(L("Interface font weight", "界面字重")) {
                weightPicker(
                    settings.uiFontWeight,
                    options: availableUIWeights,
                    useLocalizedLabel: true
                ) { store.chooseInterfaceFontWeight($0) }
            }
            row(L("Search & preview list spacing", "搜索与预览列表行距")) {
                spacingControl(
                    value: settings.popupListLineSpacing,
                    range: Settings.popupListLineSpacingRange,
                    onStep: { store.changePopupListLineSpacing(by: $0) },
                    onSlide: { store.setPopupListLineSpacing($0) }
                )
            }
            .difHelp(L(
                "Vertical row spacing for Quick Open, Find in Files, References, Symbols, and History candidate lists",
                "控制快速打开、文件中查找、引用预览、文件符号与选中行历史等候选列表的行距（可调小）"
            ))
        }
        .padding(.top, 4)

        if AppEnvironment.hasTerminal {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(L("Terminal", "终端"))
                row(L("Terminal font", "终端字体")) {
                    monospaceFontPicker(settings.terminalFontFamily) { store.chooseTerminalFont($0) }
                }
                row(L("Terminal font size", "终端字号")) {
                    stepper(settings.terminalFontSize, down: L("Smaller", "减小"), up: L("Larger", "增大")) { store.changeTerminalFontSize(by: $0) }
                }
                row(L("Terminal font weight", "终端字重")) {
                    weightPicker(
                        settings.terminalFontWeight,
                        options: MonospaceFonts.availableWeights(for: settings.terminalFontFamily),
                        useLocalizedLabel: true
                    ) { store.chooseTerminalFontWeight($0) }
                }
            }
            .padding(.top, 4)
        }

        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(L("Storage & Cache", "存储与缓存"))
            row(L("Per-project file position cache", "单项目文件与位置缓存上限")) {
                HStack(spacing: 8) {
                    Slider(
                        value: Binding(
                            get: { Double(settings.fileCacheLimit) },
                            set: { settings.fileCacheLimit = Int($0.rounded()) }
                        ),
                        in: Double(Settings.fileCacheLimitRange.lowerBound)...Double(Settings.fileCacheLimitRange.upperBound),
                        step: 5
                    )
                    .frame(width: UI.s(110))
                    IconButton(symbol: "minus", help: L("Decrease", "减少")) {
                        settings.fileCacheLimit = max(
                            Settings.fileCacheLimitRange.lowerBound,
                            settings.fileCacheLimit - 1
                        )
                    }
                    .disabled(settings.fileCacheLimit <= Settings.fileCacheLimitRange.lowerBound)
                    Text("\(settings.fileCacheLimit)")
                        .font(.ui(size: 12.5, design: .rounded))
                        .frame(width: UI.s(36))
                    IconButton(symbol: "plus", help: L("Increase", "增加")) {
                        settings.fileCacheLimit = min(
                            Settings.fileCacheLimitRange.upperBound,
                            settings.fileCacheLimit + 1
                        )
                    }
                    .disabled(settings.fileCacheLimit >= Settings.fileCacheLimitRange.upperBound)
                }
            }
            Text(L(
                "Persists up to this many recently opened files, scroll offsets, and cursor positions per project across restarts (default 30).",
                "按项目持久化最近打开的文件及其滚动位置和光标行号（默认 30 条），超出上限按最近最少使用自动淘汰。"
            ))
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText3)
            .fixedSize(horizontal: false, vertical: true)
            row(L("Temporary files & caches", "缓存与临时文件")) {
                BannerButton(
                    title: store.isCleaningStorageCaches
                        ? L("Cleaning…", "正在清理…")
                        : L("Clean Now", "立即清理"),
                    prominent: false
                ) {
                    store.cleanStorageCaches()
                }
                .disabled(store.isCleaningStorageCaches)
                .opacity(store.isCleaningStorageCaches ? 0.55 : 1)
            }
            if !AppEnvironment.isAppStore {
                row(L("Saved AI review reports", "已保存的 AI 审查报告")) {
                    BannerButton(title: L("Clear Reports…", "清空报告…"), prominent: false) {
                        store.confirmClearAIReviewReports(reopenSettingsOnDismiss: true)
                    }
                }
            }
            Text(
                AppEnvironment.isAppStore
                    ? L(
                        "Cleaning caches only removes unused icon caches, diagnostic logs, and orphaned temp folders. Your repositories and folder permissions are never touched.",
                        "清理缓存只会移除未被使用的图标缓存、诊断日志以及残留临时目录，绝不会影响代码仓库和文件夹访问权限。"
                    )
                    : L(
                        "Cleaning caches only removes expired checkpoints, unreferenced attachments/icons, diagnostic logs, and orphaned temp folders. Your repositories, active threads, and drafts are never touched.",
                        "清理缓存只会移除过期检查点、未被使用的附件和图标缓存、诊断日志以及残留临时目录，绝不会影响代码仓库、活跃会话和草稿。"
                    )
            )
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText3)
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func markdownTab(settings: Settings) -> some View {
        let hasAnyCustomFont = settings.markdownFontFamily != nil
            || settings.markdownHeadingFontFamily != nil
            || !settings.markdownFontOverrides.isEmpty
            || !settings.markdownSlotStyles.isEmpty

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionHeader(L("Live Preview", "实时排版预览"))
                Spacer(minLength: 8)
                Button {
                    store.resetAllMarkdownFonts()
                } label: {
                    Text(L("Reset Fonts", "恢复默认字体"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(hasAnyCustomFont ? Color.difAccent : Color.difText3)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!hasAnyCustomFont)
                .difHelp(L("Clear all custom Agent & Markdown font overrides", "重置所有 Agent 回答与 Markdown 预览自定义字体"))
            }

            AlmaMarkdownView(
                markdown: L(
                    """
                    # Heading 1 · ## Heading 2 · ### Heading 3
                    Body text with **bold**, *italic*, ***bold italic***, <mark>highlight</mark>, <light>light</light>, <u>underline</u>, ~~strike~~, [link](https://example.com), and `inlineCode`.

                    > Blockquote text with *emphasis* and multi-line breathing room.

                    - Level 1 bullet item
                      - Level 2 nested bullet item
                    - [x] Completed task item

                    | Column | Role |
                    | :--- | :--- |
                    | Header | Body cell |
                    """,
                    """
                    # 一级标题预览
                    ## 二级标题预览
                    ### 三级标题预览
                    正文排版：**粗体**、*斜体*、***粗斜体***、<mark>重点高亮</mark>、<light>细体</light>、<u>下划线</u>、~~删除线~~、[文件链接](https://example.com) 与 `行内代码`。

                    > 引用文本示例：支持单独设置引用字体、斜体与行间距效果。

                    - 一级列表项与圆点
                      - 二级嵌套列表项与圆点
                    - [x] 任务列表项示例

                    | 表格标题 | 表格内容 |
                    | :--- | :--- |
                    | 表头样式 | 单元格内容示例 |
                    """
                )
            )
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difChip.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 1))
            .environment(\.almaLiquidGlassEnabled, settings.markdownPreviewLiquidGlass)
        }

        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(L("Panel Surfaces", "面板质感"))
            if !AppEnvironment.isAppStore {
                row(L("Conversation display mode", "Agent 会话显示模式")) {
                    Picker("", selection: Binding(
                        get: { settings.agentTimelineDisplayStyle },
                        set: { style in
                            settings.agentTimelineDisplayStyle = style
                            settings.save()
                        }
                    )) {
                        Text(L("Panels", "面板格式")).tag(Settings.AgentTimelineDisplayStyle.panels)
                        Text(L("Text Focused", "文字为主")).tag(Settings.AgentTimelineDisplayStyle.text)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                }
                row(L("Agent conversation card surface", "Agent 会话卡片框质感")) {
                    Picker("", selection: Binding(
                        get: { settings.agentContentLiquidGlass },
                        set: { enabled in
                            settings.agentContentLiquidGlass = enabled
                            settings.save()
                        }
                    )) {
                        Text(L("Pure Flat", "纯扁平")).tag(false)
                        Text(L("Liquid Glass", "磨砂液态玻璃")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                }
                row(L("Message send animation", "消息发送动效")) {
                    Picker("", selection: Binding(
                        get: { settings.agentSendAnimationStyle },
                        set: { style in
                            settings.agentSendAnimationStyle = style
                            settings.save()
                        }
                    )) {
                        ForEach(Settings.AgentSendAnimationStyle.allCases) { style in
                            Text(style.displayTitle).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 210)
                }
                Text(settings.agentSendAnimationStyle.displayDetail)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)

                row(L("Rich text Markdown composer", "输入框实时 Markdown 渲染")) {
                    Toggle("", isOn: Binding(
                        get: { settings.composerRichTextMarkdown },
                        set: { enabled in
                            settings.composerRichTextMarkdown = enabled
                            settings.save()
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }
                Text(L(
                    "Show formatted Markdown (headings, bold, italic, inline code, lists, tasks, quotes, and code blocks) as you type. Move the cursor into styled text to edit its raw Markdown syntax.",
                    "输入时实时渲染标题、粗体、斜体、行内代码、列表、待办、引用和代码块样式；光标移入带样式的文字时自动显示原始 Markdown 符号方便编辑，关闭后保持纯文本输入。"
                ))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
            }
            row(L("Liquid Glass cards in Markdown preview", "Markdown 预览卡片使用液态玻璃")) {
                Toggle("", isOn: Binding(
                    get: { settings.markdownPreviewLiquidGlass },
                    set: { enabled in
                        settings.markdownPreviewLiquidGlass = enabled
                        settings.save()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
            Text(AppEnvironment.isAppStore
                ? L(
                    "Applies frosted translucent glass surfaces (backdrop blur, luminous rim, and subtle depth) to Markdown preview cards such as code blocks, tables, quotes, and diagrams. When disabled, solid cards keep their exact colors, borders, and corner radii (off by default).",
                    "开启后为 Markdown 预览中的代码块、表格、引用、图表和提示横幅等卡片应用半透明磨砂液态玻璃质感（含背景模糊、柔和高光边框与微投影）；关闭时保持原有纯色卡片、边框和圆角样式（默认关闭）。"
                )
                : L(
                    "Toggle frosted translucent glass surfaces (backdrop blur, luminous rim, and subtle depth) independently for web-rendered cards in Agent conversations (message bubbles, code blocks, tables, quotes, diagrams, tool & approval cards) and Markdown file previews. Disabled keeps solid cards with original colors, borders, and corner radii (off by default).",
                    "可分别为 Agent 会话网页内容区（消息气泡、代码块、表格、引用、图表、工具详情、子代理与审批卡片等）和 Markdown 文件预览区的卡片独立开启或关闭半透明磨砂液态玻璃质感（含背景模糊、柔和高光边框与微投影）；关闭时保留原有纯色卡片、边框与圆角样式（默认关闭）。"
                ))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)

        markdownTextBrightnessSection(settings: settings)

        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(L("Base Reading & Line Spacing", "基础阅读与行间距"))
            markdownSlotRow(.body, settings: settings)
            markdownSlotRow(.headingDefault, settings: settings)
            row(L("Reading font size", "阅读字号")) {
                stepper(settings.markdownFontSize, down: L("Smaller", "减小"), up: L("Larger", "增大")) { store.changeMarkdownFontSize(by: $0) }
            }
            row(L("Main weight", "常规字重")) {
                weightPicker(
                    settings.markdownFontWeight,
                    options: availableMarkdownWeights,
                    useLocalizedLabel: true
                ) { store.chooseMarkdownFontWeight($0) }
            }
            row(L("Bold weight", "粗体字重")) {
                weightPicker(
                    settings.markdownBoldFontWeight,
                    options: availableMarkdownWeights,
                    useLocalizedLabel: true
                ) { store.chooseMarkdownBoldFontWeight($0) }
            }
            row(L("Body line spacing", "正文行间距")) {
                spacingControl(
                    value: settings.markdownLineSpacing,
                    range: Settings.markdownLineSpacingRange,
                    onStep: { store.changeMarkdownLineSpacing(by: $0) },
                    onSlide: { store.setMarkdownLineSpacing($0) }
                )
            }
            row(L("Code block line spacing", "代码块行距")) {
                spacingControl(
                    value: settings.markdownCodeLineSpacing,
                    range: Settings.markdownCodeLineSpacingRange,
                    onStep: { store.changeMarkdownCodeLineSpacing(by: $0) },
                    onSlide: { store.setMarkdownCodeLineSpacing($0) }
                )
            }
            row(L("Synthetic bold strength", "合成加粗强度")) {
                spacingControl(
                    value: settings.markdownFauxBoldStrength,
                    range: Settings.markdownFauxBoldStrengthRange,
                    unitSuffix: "%",
                    decreaseHelp: L("Decrease synthetic bold strength", "减小合成加粗强度"),
                    increaseHelp: L("Increase synthetic bold strength", "增大合成加粗强度"),
                    onStep: { store.changeMarkdownFauxBoldStrength(by: $0) },
                    onSlide: { store.setMarkdownFauxBoldStrength($0) }
                )
            }
            .difHelp(L("Stroke thickness used to synthesize bold when the selected font lacks a bold face", "当所选字体没有原生粗体字形时，软件描边合成加粗的强度"))
        }
        .padding(.top, 4)

        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(L("Heading Fonts", "各级标题字体"))
            ForEach(MarkdownFontSlot.headingSlots) { slot in
                markdownSlotRow(slot, settings: settings)
            }
        }
        .padding(.top, 4)

        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(L("Blocks, Lists, Tables & Diagrams", "区块、列表、表格与图表"))
            ForEach(MarkdownFontSlot.blockAndListSlots) { slot in
                markdownSlotRow(slot, settings: settings)
            }
        }
        .padding(.top, 4)

        if !AppEnvironment.isAppStore {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(L("Agent Conversation Blocks", "Agent 对话专属区块"))
                ForEach(MarkdownFontSlot.agentSlots) { slot in
                    markdownSlotRow(slot, settings: settings)
                }
            }
            .padding(.top, 4)
        }
    }

    private func effectiveFamilyForWeightLookup(slot: MarkdownFontSlot, settings: Settings) -> String? {
        let bodyFamily = settings.markdownFontFamily ?? settings.uiFontFamily
        let slotFamily = settings.markdownSlotStyle(for: slot).fontFamily
        switch slot {
        case .body:
            return bodyFamily
        case .headingDefault:
            return settings.markdownHeadingFontFamily ?? bodyFamily
        case .h1, .h2, .h3, .h4To6:
            return slotFamily ?? settings.markdownHeadingFontFamily ?? bodyFamily
        case .listLevel2:
            return slotFamily ?? settings.markdownSlotStyle(for: .listLevel1).fontFamily ?? bodyFamily
        case .taskList:
            return slotFamily ?? settings.markdownSlotStyle(for: .listLevel1).fontFamily ?? bodyFamily
        case .code, .toolOutput:
            return slotFamily ?? settings.codeFontFamily
        case .orderedMarker, .link:
            return slotFamily
        case .blockquote, .listLevel1, .tableHeader, .tableBody, .mermaid, .thinking, .userBubble:
            return slotFamily ?? bodyFamily
        }
    }

    private func slotDetailSummary(_ style: MarkdownSlotStyle) -> String? {
        var parts: [String] = []
        if let size = style.fontSize {
            let formatted = abs(size.rounded() - size) < 0.01 ? "\(Int(size))" : String(format: "%.1f", size)
            parts.append("\(formatted)pt")
        }
        if let weight = style.fontWeight {
            parts.append(weight.localizedLabel)
        }
        if style.emphasis != .regular {
            parts.append(style.emphasis.shortTitle)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func markdownSlotRow(_ slot: MarkdownFontSlot, settings: Settings) -> some View {
        let slotStyle = settings.markdownSlotStyle(for: slot)
        let isExpanded = expandedMarkdownSlots.contains(slot)
        let summary = slotDetailSummary(slotStyle)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(slot.title)
                        .font(.ui(size: 13))
                        .foregroundStyle(Color.difText2)
                    if let summary, !isExpanded {
                        Text(summary)
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                fontPicker(
                    slotStyle.fontFamily,
                    choices: allFontFamilies,
                    defaultTitle: slot.defaultFallbackTitle
                ) { store.chooseMarkdownSlotFont($0, for: slot) }

                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        if isExpanded {
                            expandedMarkdownSlots.remove(slot)
                        } else {
                            expandedMarkdownSlots.insert(slot)
                        }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle((isExpanded || slotStyle.hasDetailCustomization) ? Color.difAccent : Color.difText3)
                        .frame(width: UI.s(26), height: UI.s(24))
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill((isExpanded || slotStyle.hasDetailCustomization) ? Color.difAccent.opacity(0.14) : Color.difChip.opacity(0.75))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder((isExpanded || slotStyle.hasDetailCustomization) ? Color.difAccent.opacity(0.45) : Color.difHairline, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .difHelp(L("Configure size, weight, bold & italic for \(slot.title)", "配置「\(slot.title)」的字号、字重与粗斜体"))
            }

            if isExpanded {
                let effectiveFamily = effectiveFamilyForWeightLookup(slot: slot, settings: settings)
                let weightOptions = SystemFonts.availableWeights(for: effectiveFamily)
                markdownSlotDetailCard(
                    slot: slot,
                    slotStyle: slotStyle,
                    effectiveFamily: effectiveFamily,
                    weightOptions: weightOptions,
                    settings: settings
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    @ViewBuilder
    private func markdownSlotDetailCard(
        slot: MarkdownFontSlot,
        slotStyle: MarkdownSlotStyle,
        effectiveFamily: String?,
        weightOptions: [CodeFontWeight],
        settings: Settings
    ) -> some View {
        let range = Settings.markdownSlotFontSizeRange
        let defaultPt = slot.suggestedDefaultFontSize(baseFontSize: settings.markdownFontSize)
        let activePt = slotStyle.fontSize ?? defaultPt
        let sizeText: String = {
            if let explicit = slotStyle.fontSize {
                return abs(explicit.rounded() - explicit) < 0.01 ? "\(Int(explicit)) pt" : String(format: "%.1f pt", explicit)
            }
            let defStr = abs(defaultPt.rounded() - defaultPt) < 0.01 ? "\(Int(defaultPt))" : String(format: "%.1f", defaultPt)
            return L("Default (\(defStr))", "默认 (\(defStr))")
        }()
        let baseWeight = slotStyle.fontWeight ?? settings.markdownFontWeight
        let boldCheckTarget = MarkdownTypographyStyle.current(settings: settings).boostedBoldWeight(from: baseWeight)
        let lacksTrueBold = slotStyle.emphasis.isBold
            && !SystemFonts.canRenderBoldDifference(
                family: effectiveFamily,
                baseWeight: baseWeight,
                boldWeight: boldCheckTarget,
                italic: slotStyle.emphasis.isItalic,
                design: (slot == .code || slot == .toolOutput) ? .monospaced : .default
            )

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text(L("Size", "字号"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                    IconButton(symbol: "minus", help: L("Decrease font size", "减小字号")) {
                        store.changeMarkdownSlotFontSize(by: -0.5, for: slot)
                    }
                    .disabled(activePt <= range.lowerBound)
                    Text(sizeText)
                        .font(.ui(size: 11.5, design: .rounded))
                        .foregroundStyle(slotStyle.fontSize != nil ? Color.difText : Color.difText3)
                        .frame(minWidth: UI.s(54), alignment: .center)
                    IconButton(symbol: "plus", help: L("Increase font size", "增大字号")) {
                        store.changeMarkdownSlotFontSize(by: 0.5, for: slot)
                    }
                    .disabled(activePt >= range.upperBound)
                    if slotStyle.fontSize != nil {
                        Button {
                            store.setMarkdownSlotFontSize(nil, for: slot)
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.ui(size: 10))
                                .foregroundStyle(Color.difText3)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Reset size to default", "恢复默认字号"))
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    Text(L("Weight", "字重"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                    Picker("", selection: Binding<CodeFontWeight?>(
                        get: {
                            slotStyle.fontWeight.map { SystemFonts.nearestWeight($0, in: weightOptions) }
                        },
                        set: { store.chooseMarkdownSlotWeight($0, for: slot) }
                    )) {
                        Text(L("Default", "默认")).tag(Optional<CodeFontWeight>.none)
                        ForEach(weightOptions) { w in
                            Text(w.localizedLabel).tag(Optional(w))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(110))
                }
            }

            HStack(spacing: 8) {
                Text(L("Style", "样式"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)

                HStack(spacing: 4) {
                    ForEach(MarkdownSlotEmphasis.allCases) { mode in
                        let selected = slotStyle.emphasis == mode
                        Button {
                            store.setMarkdownSlotEmphasis(mode, for: slot)
                        } label: {
                            Text(mode.shortTitle)
                                .font(.ui(
                                    size: 11,
                                    weight: selected ? .semibold : .medium
                                ))
                                .foregroundStyle(selected ? Color.difAccent : Color.difText2)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(selected ? Color.difAccent.opacity(0.16) : Color.difPanel.opacity(0.65))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(selected ? Color.difAccent.opacity(0.55) : Color.difHairline, lineWidth: 0.75)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if lacksTrueBold {
                    Text(L("No bold face · faux bold enabled", "该字体无粗体 · 已启用软件合成加粗"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if !slotStyle.isEmpty {
                    Button {
                        store.resetMarkdownSlotStyle(for: slot)
                    } label: {
                        Text(L("Reset", "重置"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difChip.opacity(0.35)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }

    private func spacingControl(
        value: Double,
        range: ClosedRange<Double>,
        unitSuffix: String = " pt",
        decreaseHelp: String? = nil,
        increaseHelp: String? = nil,
        onStep: @escaping (Double) -> Void,
        onSlide: @escaping (Double) -> Void
    ) -> some View {
        SpacingStepperControl(
            value: value,
            range: range,
            unitSuffix: unitSuffix,
            decreaseHelp: decreaseHelp,
            increaseHelp: increaseHelp,
            onStep: onStep,
            onSlide: onSlide
        )
    }

    @ViewBuilder
    private func markdownTextBrightnessSection(settings: Settings) -> some View {
        let isDark = colorScheme == .dark
        let activePreset = settings.activeMarkdownBrightnessPreset
        let hasCustom = settings.hasCustomMarkdownTextBrightness

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionHeader(L("Text Grayscale & Brightness", "正文色彩灰度"))
                Spacer(minLength: 8)
                Button {
                    store.resetMarkdownTextBrightness()
                } label: {
                    Text(L("Reset Grayscale", "恢复默认灰度"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(hasCustom ? Color.difAccent : Color.difText3)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!hasCustom)
                .difHelp(L("Restore balanced default grayscale levels for all text roles", "恢复普通内容、标题、加粗与重点的默认灰度设置"))
            }

            row(L("Contrast preset", "灰度预设")) {
                HStack(spacing: 5) {
                    ForEach(MarkdownTextBrightnessPreset.allCases) { preset in
                        let selected = activePreset == preset
                        Button {
                            store.applyMarkdownTextBrightnessPreset(preset)
                        } label: {
                            Text(preset.title)
                                .font(.ui(size: 11, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.difAccent : Color.difText2)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? Color.difAccent.opacity(0.16) : Color.difChip.opacity(0.65))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(selected ? Color.difAccent.opacity(0.55) : Color.difHairline, lineWidth: 0.75)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ForEach(MarkdownTextToneRole.allCases) { role in
                markdownBrightnessRow(role: role, settings: settings, isDark: isDark)
            }

            Text(L(
                "Lower percentages soften glaring white text in dark mode; light mode adapts contrast automatically.",
                "深色模式下调低百分比可柔和正文灰度、减少刺眼白字；浅色模式会自动适配对应对比度。"
            ))
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText3)
        }
        .padding(.top, 4)
    }

    private func markdownBrightnessRow(role: MarkdownTextToneRole, settings: Settings, isDark: Bool) -> some View {
        let value = settings.markdownBrightness(for: role)
        let defaultValue = Settings.defaultMarkdownBrightness(for: role)
        let isCustom = abs(value - defaultValue) > 0.01
        let swatchColor = Color(MarkdownTypographyStyle.nsColor(forBrightness: value, isDark: isDark))
        let range = Settings.markdownTextBrightnessRange

        return HStack(spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(swatchColor)
                    .frame(width: UI.s(10), height: UI.s(10))
                    .overlay(Circle().strokeBorder(Color.difHairline, lineWidth: 0.75))
                Text(role.title)
                    .font(.ui(size: 13))
                    .foregroundStyle(Color.difText2)
            }
            Spacer(minLength: 8)
            if isCustom {
                Button {
                    store.resetMarkdownTextBrightness(for: role)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.ui(size: 10))
                        .foregroundStyle(Color.difText3)
                }
                .buttonStyle(.plain)
                .difHelp(L("Reset \(role.title) to default", "恢复「\(role.title)」默认灰度"))
            }
            Slider(
                value: Binding(
                    get: { value },
                    set: { store.setMarkdownTextBrightness($0, for: role) }
                ),
                in: range,
                step: 1
            )
            .frame(width: UI.s(120))
            IconButton(symbol: "minus", help: L("Soften \(role.title)", "降低「\(role.title)」亮度")) {
                store.changeMarkdownTextBrightness(by: -2, for: role)
            }
            .disabled(value <= range.lowerBound)
            Text("\(Int(value.rounded()))%")
                .font(.ui(size: 12, design: .rounded))
                .foregroundStyle(isCustom ? Color.difText : Color.difText2)
                .frame(width: UI.s(40), alignment: .center)
            IconButton(symbol: "plus", help: L("Brighten \(role.title)", "提高「\(role.title)」亮度")) {
                store.changeMarkdownTextBrightness(by: 2, for: role)
            }
            .disabled(value >= range.upperBound)
        }
        .difHelp(role.helpText)
    }

    @ViewBuilder
    private func editorTab(settings: Settings, codeFont: CodeFont, previewTheme: CanvasTheme) -> some View {
        @Bindable var settings = settings
        row(L("Code font", "代码字体")) {
            monospaceFontPicker(settings.codeFontFamily) { store.chooseCodeFont($0) }
        }
        row(L("Code font size", "代码字号")) {
            stepper(settings.fontSize, down: "⌃⇧,", up: "⌃⇧.") { store.viewer.changeFontSize(by: $0) }
        }
        row(L("Enable ligatures", "启用连字")) {
            Toggle("", isOn: Binding(
                get: { settings.codeFontLigatures },
                set: { store.setCodeFontLigatures($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        }
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.18)) { typographyExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: typographyExpanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 12)
                    Text(L("Typography Settings", "排版设置"))
                        .font(.ui(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(typographyExpanded ? L("Collapse typography settings", "收起字体排版设置") : L("Expand typography settings", "展开配置代码字体粗细与排版预览"))

            if typographyExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    row(L("Main weight", "常规字重")) {
                        weightPicker(settings.codeFontMainWeight) { store.chooseCodeFontMainWeight($0) }
                    }
                    row(L("Bold weight", "粗体字重")) {
                        weightPicker(settings.codeFontBoldWeight) { store.chooseCodeFontBoldWeight($0) }
                    }
                    TypographyPreviewView(codeFont: codeFont, theme: previewTheme)
                        .frame(height: codeFont.lineHeight * 2 + 16)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.difHairline, lineWidth: 1)
                        )
                }
                .padding(.leading, 18)
            }
        }
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(L("Vim Mode", "Vim 模式"))
            VStack(alignment: .leading, spacing: 4) {
                row(L("Vim Mode", "Vim 模式")) {
                    Toggle("", isOn: $settings.vimMode)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                Text(L("Normal/Insert/Visual · Space leader · ~/.ideavimrc",
                       "Normal/Insert/Visual · Space 前导键 · ~/.ideavimrc"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            }
            if settings.vimMode {
                row(L("Relative line numbers", "相对行号")) {
                    Toggle("", isOn: $settings.vimRelativeLineNumbers)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .padding(.leading, 12)
                row(L("Cursor color", "光标颜色")) {
                    HStack(spacing: 8) {
                        if let hex = settings.vimCursorColorHex {
                            Text(hex)
                                .font(.ui(size: 11, design: .monospaced))
                                .foregroundStyle(Color.difText3)
                            Button(L("Reset", "恢复默认")) {
                                settings.vimCursorColorHex = nil
                            }
                            .buttonStyle(.plain)
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difAccent)
                            .difHelp(L("Restore theme default Vim cursor color", "恢复主题默认 Vim 光标颜色"))
                        } else {
                            Text(L("Theme default", "跟随主题"))
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText3)
                        }
                        ColorPicker(
                            "",
                            selection: vimCursorColorBinding(settings: settings, previewTheme: previewTheme),
                            supportsOpacity: false
                        )
                        .labelsHidden()
                    }
                }
                .padding(.leading, 12)
            }
        }
        .padding(.top, 4)
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(L("Sticky Lines", "粘性行"))
            VStack(alignment: .leading, spacing: 4) {
                row(L("Show sticky lines", "显示粘性行 (Sticky Lines)")) {
                    Toggle("", isOn: $settings.stickyLines)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                Text(L("Pin enclosing functions, methods, structs and classes while scrolling",
                       "滚动时在顶部固定当前所在的函数、方法、结构体或类声明"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            }
            if settings.stickyLines {
                row(L("Maximum pinned lines", "最多固定行数")) {
                    HStack(spacing: 8) {
                        IconButton(symbol: "minus", help: L("Decrease", "减少")) {
                            settings.stickyLinesMaxCount = max(
                                Settings.stickyLinesRange.lowerBound,
                                settings.stickyLinesMaxCount - 1
                            )
                        }
                        .disabled(settings.stickyLinesMaxCount <= Settings.stickyLinesRange.lowerBound)
                        Text("\(settings.stickyLinesMaxCount)")
                            .font(.ui(size: 12.5, design: .rounded))
                            .frame(width: UI.s(36))
                        IconButton(symbol: "plus", help: L("Increase", "增加")) {
                            settings.stickyLinesMaxCount = min(
                                Settings.stickyLinesRange.upperBound,
                                settings.stickyLinesMaxCount + 1
                            )
                        }
                        .disabled(settings.stickyLinesMaxCount >= Settings.stickyLinesRange.upperBound)
                    }
                }
                .padding(.leading, 12)
            }
        }
        .padding(.top, 4)
        if !AppEnvironment.isAppStore {
            VStack(alignment: .leading, spacing: 10) {
                sectionHeader(L("Formatting", "格式化"))
                VStack(alignment: .leading, spacing: 4) {
                    row(L("Format Go files on save (go fmt)", "保存 Go 文件时自动执行 go fmt")) {
                        Toggle("", isOn: $settings.formatGoOnSave)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                    }
                    Text(L("Automatically runs gofmt on the current .go file after saving.",
                           "保存 .go 文件后自动对当前文件执行 go fmt 格式化。"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private func diffTab(settings: Settings) -> some View {
        @Bindable var settings = settings
        row(L("Default view", "默认视图")) {
            GlassTextSegmentedPicker(
                options: [
                    (false, L("Side-by-side", "并排")),
                    (true, L("Unified", "合并")),
                ],
                selection: $settings.unified
            )
            .frame(width: UI.s(240))
        }
        row(L("Auto-open 3-way merge on conflicts", "遇到冲突时自动打开三方合并")) {
            Toggle("", isOn: Binding(
                get: { settings.autoOpenThreeWayMerge },
                set: { settings.autoOpenThreeWayMerge = $0; settings.save() }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        }
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(L("Remote & Auto-Fetch", "远程与自动获取"))
            row(L("Auto-fetch remote commits", "自动 fetch 远程提交")) {
                Toggle("", isOn: $settings.autoFetchEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            if settings.autoFetchEnabled {
                row(L("Check interval", "自动检查间隔")) {
                    Picker("", selection: $settings.autoFetchInterval) {
                        ForEach(Settings.AutoFetchInterval.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(240))
                }
            }
            Text(L(
                "Silently fetches remote commits on launch, window focus, project switch, and periodically while visible. GitHub remotes (github.com) apply cooldown and rate-limit backoff; self-hosted GitLab and other non-GitHub remotes are not throttled. You can right-click any project in the sidebar to disable auto-fetch individually. When the 1Password SSH agent is detected, DiffCode automatically enables OpenSSH connection reuse to avoid repeated prompts.",
                "在启动、窗口聚焦唤醒、切换项目以及界面可见时定期静默 fetch 远程提交。GitHub 远端（github.com）会自动应用冷却与限流退避保护，自部署 GitLab 等非 GitHub 远端不限流。右键点击侧边栏中的项目可单独关闭该项目的自动拉取；检测到 1Password SSH 代理时会自动复用 SSH 连接以减少重复授权弹窗。"
            ))
            .font(.ui(size: 11.5))
            .foregroundStyle(Color.difText3)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
        if AppEnvironment.hasLSP {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader(L("LSP Navigation", "LSP 跳转"))
                row(L("Open jumped file as", "跳转目标打开方式")) {
                    GlassTextSegmentedPicker(
                        options: Settings.LSPJumpOpenMode.allCases.map { ($0, $0.title) },
                        selection: $settings.lspJumpOpenMode
                    )
                    .frame(width: UI.s(240))
                }
                Text(L("Applies to cross-file LSP jumps to modified files. Same-file jumps stay in the current view.",
                       "用于跨文件 LSP 跳转到有变更的文件；当前文件内跳转始终保持在当前视图。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
                row(L("Release idle LSP server after", "切走后释放空闲 LSP 服务")) {
                    Picker("", selection: $settings.lspIdleTimeout) {
                        ForEach(Settings.LSPIdleTimeout.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(240))
                }
                Text(L("Open files keep their language server warm. After switching to another workspace or non-LSP file, idle servers shut down automatically after this delay.",
                       "当前打开的文件会保持语言服务常驻；切换到其他项目或非 LSP 文件后，超过该时长自动释放内存。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 1)
        }
    }

    private func aiTab(settings: Settings) -> some View {
        @Bindable var settings = settings
        let isDefaultFormat = settings.commitMessageFormat == Settings.defaultCommitMessageFormat

        return VStack(alignment: .leading, spacing: 14) {
            if !AppEnvironment.isAppStore {
                ThreadTitleSettingsSection(settings: settings, viewModel: store.agentWorkspace)
            }

            sectionHeader(L("Commit, Grouping & Code Review", "提交信息、变更分组与代码审查"))

            // Independent per-task Provider + Model selectors sharing the same model list cache.
            VStack(alignment: .leading, spacing: 8) {
                aiTaskConfigRow(
                    title: L("Commit Message", "提交信息"),
                    task: .commit,
                    settings: settings
                )
                aiTaskConfigRow(
                    title: L("AI Grouping", "变更分组"),
                    task: .grouping,
                    settings: settings
                )
                aiTaskConfigRow(
                    title: L("Code Review", "代码审查"),
                    task: .review,
                    settings: settings
                )
                row(L("Review tool permission", "审查工具权限")) {
                    Picker("", selection: $settings.aiReviewRuntimeMode) {
                        Text(L("Read Only", "只读")).tag(RuntimeMode.readOnly)
                        Text(L("Approvals", "需审批")).tag(RuntimeMode.approvalRequired)
                        Text(L("Auto-Edit", "自动编辑")).tag(RuntimeMode.autoAcceptEdits)
                        Text(L("Full Access", "完全权限")).tag(RuntimeMode.fullAccess)
                        Text(L("Disabled", "禁用工具")).tag(RuntimeMode.disabled)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(240))
                }
                Text(L(
                    "Default tool and file-edit permission policy applied when launching automatic AI code reviews.",
                    "发起自动代码审查时默认使用的工具与文件编辑权限策略。"
                ))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
                row(L("Grouping filter lists", "分组筛选名单")) {
                    FileFilterPickerButton(
                        scope: .aiGrouping,
                        style: .settingsRow,
                        projectURL: store.currentProject?.url,
                        onManage: {
                            selectedTabRaw = SettingsTab.filters.rawValue
                        }
                    )
                    .disabled(store.currentProject == nil)
                    .opacity(store.currentProject == nil ? 0.5 : 1)
                }
                if let currentProject = store.currentProject {
                    Text(L(
                        "Applies only to the current project “\(currentProject.name)” and is remembered independently per project. Manage lists in Settings → Filters.",
                        "仅作用于当前项目「\(currentProject.name)」，并按项目独立记忆上次选择；可在「设置 → 筛选」中统一管理名单。"
                    ))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(L(
                        "Open a project first to configure its AI grouping filter lists (selections are remembered per project).",
                        "请先打开一个项目后再配置 AI 分组筛选名单（筛选选择按项目独立记忆）。"
                    ))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L("Commit format", "提交格式"))
                        .font(.ui(size: 13))
                        .foregroundStyle(Color.difText2)
                    Spacer()
                    Button {
                        settings.resetCommitMessageFormat()
                    } label: {
                        Text(L("Reset Default", "恢复默认"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(isDefaultFormat ? Color.difText3 : Color.difAccent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                    }
                    .buttonStyle(.plain)
                    .disabled(isDefaultFormat)
                    .difHelp(L("Restore built-in commit message prompt template", "恢复默认的 AI 提交信息格式模板"))
                }
                TextEditor(text: $settings.commitMessageFormat)
                    .font(.ui(size: 11.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: UI.s(140))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 1)
                    )
                    .clearSharedWindowUndoOnDisappear()
            }

            Divider().overlay(Color.difHairline)

            AIReviewPromptPresetsSection(settings: settings)
        }
    }

    private func aiTaskConfigRow(title: String, task: Settings.AITask, settings: Settings) -> some View {
        let selection = settings.aiTaskModelSelection(for: task)
        let legacyProvider = selection.provider.legacyAgentProvider
        let legacyAvailability = legacyProvider.flatMap { store.availability(for: $0) }
        let t3Health = store.agentWorkspace.availableProviders.first {
            ($0.instanceID != nil && $0.instanceID == selection.instanceID) || $0.provider == selection.provider
        }
        let isMissingCLI: Bool = {
            guard !selection.provider.isHTTPAPI else { return false }
            if let t3Health { return !t3Health.isInstalled }
            if store.agentAvailabilityChecked, let legacyAvailability { return !legacyAvailability.isInstalled }
            return false
        }()
        let isLoadingModels = legacyProvider.map { store.loadingModelsProviders.contains($0) } ?? false
        let modelError = legacyProvider.flatMap { store.agentModelErrors[$0] }

        return VStack(alignment: .leading, spacing: 4) {
            row(title) {
                UnifiedProviderModelPicker(
                    selection: selection,
                    instances: store.agentWorkspace.providerInstances,
                    availableModels: store.agentWorkspace.availableModels,
                    availableProviders: store.agentWorkspace.availableProviders,
                    style: .settingsRow,
                    isRefreshing: isLoadingModels,
                    showRefreshButton: true,
                    onSelect: { updated in
                        store.selectAITaskModelSelection(updated, for: task)
                    },
                    onRefresh: {
                        Task {
                            await store.refreshAgentAvailability(forceRefresh: true)
                            if let legacy = selection.provider.legacyAgentProvider {
                                store.loadAgentModels(for: legacy, forceRefresh: true)
                            }
                            await store.refreshProviderModels(for: selection.provider, forceRefresh: true)
                        }
                    },
                    onManageProviders: store.agentWorkspace.onOpenSettingsTab.map { fn in
                        {
                            store.dismissPopup(restoreFocus: false)
                            fn("providers")
                        }
                    }
                )
            }
            if isMissingCLI {
                Text(L("\(selection.provider.displayName) CLI not found in PATH",
                       "未在 PATH 中找到 \(selection.provider.displayName)"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difRemoved)
                    .lineLimit(1)
            } else if let modelError, !modelError.isEmpty {
                Text(modelError)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difRemoved)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func vimCursorColorBinding(settings: Settings, previewTheme: CanvasTheme) -> Binding<Color> {
        Binding(
            get: {
                if let hex = settings.vimCursorColorHex, let ns = NSColor.fromHex(hex) {
                    return Color(nsColor: ns)
                }
                return Color(nsColor: NSColor(cgColor: previewTheme.text) ?? .textColor)
            },
            set: { newColor in
                if let hex = NSColor(newColor).hexString {
                    settings.vimCursorColorHex = hex
                }
            }
        )
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).font(.ui(size: 13)).foregroundStyle(Color.difText2)
            Spacer()
            content()
        }
    }

    /// "Default" and the installed monospace families for code and terminal pickers.
    private func monospaceFontPicker(_ selection: String?, choose: @escaping (String?) -> Void) -> some View {
        fontPicker(
            selection,
            choices: families,
            defaultTitle: L("Default (\(MonospaceFonts.defaultName))", "默认（\(MonospaceFonts.defaultName)）"),
            choose: choose
        )
    }

    /// Font picker with live search, keyboard navigation, and inline typeface samples. A picked family that has since
    /// been uninstalled stays in the list, marked, so the picker never shows a blank.
    private func fontPicker(
        _ selection: String?,
        choices availableList: [String],
        defaultTitle: String,
        choose: @escaping (String?) -> Void
    ) -> some View {
        SearchableFontPicker(
            selection: selection,
            availableList: availableList,
            defaultTitle: defaultTitle,
            choose: choose
        )
    }

    private func weightPicker(
        _ selection: CodeFontWeight,
        options: [CodeFontWeight]? = nil,
        useLocalizedLabel: Bool = false,
        choose: @escaping (CodeFontWeight) -> Void
    ) -> some View {
        let pool = options ?? availableWeights
        let resolvedOptions = pool.isEmpty ? CodeFontWeight.allCases : pool
        let resolved = SystemFonts.nearestWeight(selection, in: resolvedOptions)
        return Picker("", selection: Binding(get: { resolved }, set: { choose($0) })) {
            ForEach(resolvedOptions) { weight in
                Text(useLocalizedLabel ? weight.localizedLabel : weight.title).tag(weight)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240))
    }

    private func stepper(_ value: Double, down: String, up: String, change: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            IconButton(symbol: "minus", help: down) { change(-1) }
            Text("\(Int(value)) pt").font(.ui(size: 12.5, design: .rounded)).frame(width: UI.s(44))
            IconButton(symbol: "plus", help: up) { change(1) }
        }
    }
}

/// CoreText-backed live preview of the current `CodeFont` (Main weight, Bold weight, Italic, and Ligatures).
private struct TypographyPreviewView: NSViewRepresentable {
    let codeFont: CodeFont
    let theme: CanvasTheme

    func makeNSView(context: Context) -> PreviewCanvas {
        let view = PreviewCanvas()
        view.update(codeFont: codeFont, theme: theme)
        return view
    }

    func updateNSView(_ view: PreviewCanvas, context: Context) {
        view.update(codeFont: codeFont, theme: theme)
    }

    final class PreviewCanvas: NSView {
        private static let sampleLines = [
            "func DeleteSignup(lid int64) {",
            "    if lid <= 0 && ok != nil { return }",
        ]
        private static let sampleSpans = Highlighter.highlight(sampleLines, language: .go)
        private static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)

        private var codeFont = CodeFont(size: 12)
        private var theme: CanvasTheme = .dark
        private var ctLines: [CTLine] = []

        override var isFlipped: Bool { true }

        func update(codeFont: CodeFont, theme: CanvasTheme) {
            let needsRebuild = ctLines.isEmpty || self.codeFont != codeFont || self.theme.isDark != theme.isDark
            self.codeFont = codeFont
            self.theme = theme
            if needsRebuild {
                rebuildLines()
                needsDisplay = true
            }
        }

        private func rebuildLines() {
            let styles = theme.styles(for: .go)
            let defaultColor = styles.first?.color ?? theme.text
            let ligatureValue = codeFont.ligatures ? 1 : 0
            ctLines = Self.sampleLines.enumerated().map { index, text in
                let attributed = NSMutableAttributedString(string: text, attributes: [
                    Self.fontKey: codeFont.regularFont,
                    Self.colorKey: defaultColor,
                    .ligature: ligatureValue,
                ])
                let length = attributed.length
                let spans = index < Self.sampleSpans.count ? Self.sampleSpans[index] : []
                for span in spans where span.kind != .plain {
                    let start = Int(span.start)
                    let count = min(Int(span.length), length - start)
                    guard start < length, count > 0 else { continue }
                    let kindIndex = Int(span.kind.rawValue)
                    let style = kindIndex < styles.count ? styles[kindIndex] : TokenStyle(defaultColor)
                    let range = NSRange(location: start, length: count)
                    attributed.addAttribute(Self.colorKey, value: style.color, range: range)
                    if style.bold || style.italic {
                        attributed.addAttribute(
                            Self.fontKey,
                            value: codeFont.ctFont(bold: style.bold, italic: style.italic),
                            range: range
                        )
                    }
                }
                return CTLineCreateWithAttributedString(attributed)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.setFillColor(theme.background)
            ctx.fill(bounds)
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            let lh = codeFont.lineHeight
            for (index, line) in ctLines.enumerated() {
                ctx.textPosition = CGPoint(x: 10, y: 8 + CGFloat(index) * lh + codeFont.baseline)
                CTLineDraw(line, ctx)
            }
        }
    }
}

/// Searchable popover font picker shared across Interface, Markdown, Code, and Terminal font settings.
struct SearchableFontPicker: View {
    let selection: String?
    let availableList: [String]
    let defaultTitle: String
    let choose: (String?) -> Void

    @State private var isPresented = false
    @State private var isHoveringTrigger = false

    struct Entry: Identifiable, Equatable {
        enum ID: Hashable {
            case defaultItem
            case family(String)
        }

        let id: ID
        let family: String?
        let label: String
        let isMissing: Bool
    }

    static func filteredEntries(
        query: String,
        availableList: [String],
        selection: String?,
        defaultTitle: String
    ) -> (entries: [Entry], missingFamily: String?) {
        let missing = selection.flatMap { availableList.isEmpty || availableList.contains($0) ? nil : $0 }
        let choices = availableList.isEmpty ? selection.map { [$0] } ?? [] : availableList + (missing.map { [$0] } ?? [])

        var allEntries: [Entry] = [
            Entry(id: .defaultItem, family: nil, label: defaultTitle, isMissing: false),
        ]
        for family in choices {
            let isMissing = family == missing
            let label = isMissing ? family + L(" (not installed)", "（未安装）") : family
            allEntries.append(Entry(id: .family(family), family: family, label: label, isMissing: isMissing))
        }

        let terms = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !terms.isEmpty else {
            return (allEntries, missing)
        }

        let filtered = allEntries.filter { entry in
            terms.allSatisfy { term in
                entry.label.localizedCaseInsensitiveContains(term)
                    || (entry.family?.localizedCaseInsensitiveContains(term) ?? false)
            }
        }
        return (filtered, missing)
    }

    private var triggerLabel: String {
        guard let selection, !selection.isEmpty else { return defaultTitle }
        if !availableList.isEmpty && !availableList.contains(selection) {
            return selection + L(" (not installed)", "（未安装）")
        }
        return selection
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(triggerLabel)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 10)
            .frame(width: UI.s(240), height: UI.s(26))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHoveringTrigger ? Color.difHover : Color.difChip)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isPresented ? Color.difAccent.opacity(0.6) : Color.difHairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringTrigger = $0 }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SearchableFontPopoverContent(
                selection: selection,
                availableList: availableList,
                defaultTitle: defaultTitle,
                onSelect: { picked in
                    choose(picked)
                    isPresented = false
                },
                onDismiss: {
                    isPresented = false
                }
            )
        }
    }
}

private struct SearchableFontPopoverContent: View {
    let selection: String?
    let availableList: [String]
    let defaultTitle: String
    let onSelect: (String?) -> Void
    let onDismiss: () -> Void

    @State private var query = ""
    @State private var highlightedRow = 0
    @State private var hoveredID: SearchableFontPicker.Entry.ID? = nil
    @State private var focusToken = 1

    var body: some View {
        let result = SearchableFontPicker.filteredEntries(
            query: query,
            availableList: availableList,
            selection: selection,
            defaultTitle: defaultTitle
        )
        let entries = result.entries

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                SearchField(
                    text: $query,
                    placeholder: L("Search fonts…", "搜索字体…"),
                    font: .ui(size: 12.5),
                    focusToken: focusToken,
                    onMove: { delta in
                        guard !entries.isEmpty else { return }
                        highlightedRow = max(0, min(entries.count - 1, highlightedRow + delta))
                    },
                    onSubmit: {
                        if entries.indices.contains(highlightedRow) {
                            onSelect(entries[highlightedRow].family)
                        }
                    },
                    onCancel: {
                        onDismiss()
                    }
                )
                .frame(height: UI.s(20))

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "textformat.abc")
                        .font(.ui(size: 18, weight: .light))
                        .foregroundStyle(Color.difText3)
                    Text(L("No matching fonts", "没有匹配的字体"))
                        .font(.ui(size: 12))
                        .foregroundStyle(Color.difText3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let showSeparatorAfterDefault = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && entries.count > 1
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { offset, entry in
                                let isActive = entry.family == selection
                                let isHighlighted = offset == highlightedRow
                                let isHovered = hoveredID == entry.id

                                Button {
                                    onSelect(entry.family)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "checkmark")
                                            .font(.ui(size: 10, weight: .semibold))
                                            .foregroundStyle(Color.difAccent)
                                            .opacity(isActive ? 1 : 0)
                                            .frame(width: UI.s(13))

                                        Text(entry.label)
                                            .font(.ui(size: 12.5, weight: isActive ? .semibold : .regular))
                                            .foregroundStyle(entry.isMissing ? Color.difText3 : Color.difText)
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Spacer(minLength: 6)

                                        if let fam = entry.family, !entry.isMissing {
                                            Text("Aa 字")
                                                .font(sampleFont(for: fam))
                                                .foregroundStyle(Color.difText3)
                                                .lineLimit(1)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(height: UI.s(26))
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(isHighlighted ? Color.difSelection : (isHovered ? Color.difHover : Color.clear))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(entry.id)
                                .onHover { hovering in
                                    hoveredID = hovering ? entry.id : (hoveredID == entry.id ? nil : hoveredID)
                                }

                                if showSeparatorAfterDefault && entry.id == .defaultItem {
                                    Rectangle()
                                        .fill(Color.difHairline)
                                        .frame(height: 1)
                                        .padding(.vertical, 3)
                                        .padding(.horizontal, 6)
                                }
                            }
                        }
                        .padding(5)
                    }
                    .onAppear {
                        let initialID: SearchableFontPicker.Entry.ID = selection.map { .family($0) } ?? .defaultItem
                        if let pos = entries.firstIndex(where: { $0.id == initialID }) {
                            highlightedRow = pos
                            proxy.scrollTo(entries[pos].id, anchor: .center)
                        } else {
                            highlightedRow = 0
                        }
                        focusToken += 1
                    }
                    .onChange(of: query) { _, _ in
                        highlightedRow = 0
                        if let first = entries.first {
                            proxy.scrollTo(first.id, anchor: .top)
                        }
                    }
                    .onChange(of: highlightedRow) { _, newValue in
                        if entries.indices.contains(newValue) {
                            proxy.scrollTo(entries[newValue].id)
                        }
                    }
                }
            }
        }
        .frame(width: UI.s(290), height: UI.s(340))
        .background(Color.difElevated)
    }

    private func sampleFont(for family: String) -> Font {
        if let ns = SystemFonts.regular(family, size: 12 * UI.scale) {
            return Font(ns as CTFont)
        }
        return .ui(size: 12)
    }
}

/// Manages multiple customizable AI Code Review prompt presets inside Settings → AI.
private struct AIReviewPromptPresetsSection: View {
    @Bindable var settings: Settings
    @State private var selectedPresetID: UUID?

    private var presets: [AIReviewPromptPreset] {
        settings.effectiveReviewPromptPresets
    }

    private var activePreset: AIReviewPromptPreset {
        if let selectedPresetID,
           let matched = presets.first(where: { $0.id == selectedPresetID }) {
            return matched
        }
        return settings.defaultReviewPromptPreset
    }

    var body: some View {
        let current = activePreset
        let isDefaultPreset = current.id == settings.defaultReviewPromptPresetID
        let defaultTemplate = AICodeReviewer.defaultPromptTemplate(isChinese: Localization.isChinese)
        let isDefaultBody = current.prompt == defaultTemplate
        let canDelete = presets.count > 1

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(L("Code Review Prompts", "代码审查提示词"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Text(L("\(presets.count) preset(s)", "共 \(presets.count) 套"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difChip))
                Spacer()
                Button {
                    let created = settings.addReviewPromptPreset()
                    selectedPresetID = created.id
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "plus")
                            .font(.ui(size: 10, weight: .bold))
                        Text(L("Add Prompt", "新增提示词"))
                            .font(.ui(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                }
                .buttonStyle(.plain)
                .difHelp(L("Add another code review prompt preset", "新增一套代码审查提示词"))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(presets) { preset in
                        let isSelected = preset.id == current.id
                        let isDefault = preset.id == settings.defaultReviewPromptPresetID
                        Button {
                            selectedPresetID = preset.id
                        } label: {
                            HStack(spacing: 4) {
                                if isDefault {
                                    Image(systemName: "star.fill")
                                        .font(.ui(size: 9))
                                        .foregroundStyle(isSelected ? Color.difAccent : Color.orange)
                                }
                                if preset.autoFixInSourceSession {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.ui(size: 9, weight: .semibold))
                                        .foregroundStyle(isSelected ? Color.difAccent : Color.teal)
                                }
                                Text(preset.displayName)
                                    .font(.ui(size: 11.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? Color.difAccent : Color.difText2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.difSelection : Color.difChip)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isSelected ? Color.difAccent.opacity(0.55) : Color.difHairline, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField(
                        L("Prompt name", "提示词名称"),
                        text: Binding(
                            get: { activePreset.name },
                            set: { newValue in
                                var copy = activePreset
                                copy.name = newValue
                                settings.updateReviewPromptPreset(copy)
                            }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12))

                    if isDefaultPreset {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.ui(size: 9))
                            Text(L("Default", "默认"))
                                .font(.ui(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                    } else {
                        Button {
                            settings.setDefaultReviewPromptPreset(id: current.id)
                        } label: {
                            Text(L("Set Default", "设为默认"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Use this prompt by default when running code review", "将此提示词设为默认审查提示词"))
                    }

                    Button {
                        settings.resetReviewPromptPresetToDefault(id: current.id)
                    } label: {
                        Text(L("Reset Default", "恢复默认"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(isDefaultBody ? Color.difText3 : Color.difAccent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                    }
                    .buttonStyle(.plain)
                    .disabled(isDefaultBody)
                    .difHelp(L("Restore this preset to the built-in review prompt template", "将当前提示词正文恢复为内置默认审查模板"))

                    if canDelete {
                        Button {
                            let deletingID = current.id
                            settings.deleteReviewPromptPreset(id: deletingID)
                            selectedPresetID = settings.effectiveReviewPromptPresets.first?.id
                        } label: {
                            Image(systemName: "trash")
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difRemoved)
                                .frame(width: UI.s(24), height: UI.s(22))
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difRemoved.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Delete this review prompt preset", "删除这套审查提示词"))
                    }
                }

                if current.isBuiltInDefault {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                        Text(L(
                            "Built-in default review prompt stays read-only. Add a custom prompt to enable automatic send-back fix & re-review.",
                            "内置默认提示词保持仅审查不修改；点击右上角「新增提示词」后可勾选「审查后自动发回原会话修复并复核」。"
                        ))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle(
                            isOn: Binding(
                                get: { activePreset.autoFixInSourceSession },
                                set: { newValue in
                                    var copy = activePreset
                                    copy.autoFixInSourceSession = newValue
                                    settings.updateReviewPromptPreset(copy)
                                }
                            )
                        ) {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.ui(size: 10.5, weight: .semibold))
                                    .foregroundStyle(activePreset.autoFixInSourceSession ? Color.teal : Color.difText3)
                                Text(L(
                                    "Send review issues back to source session to auto-fix & re-review",
                                    "审查后自动发回原会话修复并复核"
                                ))
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.difText)
                            }
                        }
                        .toggleStyle(.checkbox)

                        Text(L(
                            "When enabled and reviewing a session's changed files, the review session automatically enables dif CLI control, sends actionable issues back to the original session to fix, and re-verifies once fixes finish.",
                            "勾选后，对会话变更使用该提示词发起审查时，审查会话会自动开启 dif 可操作档并带上原会话元数据；若发现问题将自动发回原会话修复，修复完成后再复核一遍。"
                        ))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 18)
                    }
                    .padding(.vertical, 2)
                }

                TextEditor(
                    text: Binding(
                        get: { activePreset.prompt },
                        set: { newValue in
                            var copy = activePreset
                            copy.prompt = newValue
                            settings.updateReviewPromptPreset(copy)
                        }
                    )
                )
                .font(.ui(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: UI.s(180))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 1)
                )
                .clearSharedWindowUndoOnDisappear()

                Text(L("When multiple presets are configured, clicking Review lets you choose one. Repository path, clickable file links, review context, and line-numbered diffs are attached automatically (optional placeholders: {{report_title}}, {{repo_root}}, {{example_link}}).",
                       "配置多套提示词后，点击「审查」按钮可直接选择其中一套执行。系统会自动附加仓库路径、可点击文件链接、审查上下文与带行号 Diff（也支持可选占位符：{{report_title}}、{{repo_root}}、{{example_link}}）。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if selectedPresetID == nil {
                selectedPresetID = settings.defaultReviewPromptPresetID
            }
        }
    }
}
