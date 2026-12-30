import SwiftUI

/// Active project group containing >= 1 unsettled threads for standalone Agent workspace navigation.
struct ActiveProjectThreadGroup: Identifiable, Equatable, Sendable {
    let id: String
    let project: WorkspaceProjectItem?
    let title: String
    let threads: [AgentThreadRecord]

    var isDetached: Bool { project == nil }
}

/// Detached 3-column desktop Agent Workspace window modeled after t3code:
/// Left resizable navigation (Active Project -> Unsettled Threads tree + Settled threads),
/// Center conversation + Side Chat split + composer, and optional Right changed-files inspector drawer.
struct AgentStandaloneWindowView: View {
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var sidebarWidth: Double = 272
    @State private var sidebarFilter: String = ""
    @State private var standaloneScopedProjectID: UUID? = nil
    @State private var collapsedProjectGroupIDs: Set<String> = []
    @State private var showInspectorDrawer: Bool = false
    @State private var showConnectSheet: Bool = false
    @State private var showSchedulesSkillsSheet: Bool = false
    @State private var schedulesInitialTab: SchedulesAndSkillsSheet.Tab = .schedules
    @State private var showChangedFilesPopover: Bool = false
    @State private var hoveredThreadID: UUID?
    @State private var selectedSettledThreadIDs: Set<UUID> = []
    @State private var settledSelectionAnchorID: UUID? = nil
    @State private var renamingThread: AgentThreadRecord? = nil
    @State private var renameDraft: String = ""
    @State private var composerDockHeight: CGFloat = 120
    @State private var queuedStripHeight: CGFloat = 0
    @State private var attachmentStripHeight: CGFloat = 0
    @State private var taskStepsInsetState = AgentTaskStepsBottomInsetState()

    private var thread: AgentThreadRecord? { viewModel.selectedThread }

    private var hasQueuedStrip: Bool {
        guard let thread, !thread.queuedMessages.isEmpty, thread.origin != .subagent else { return false }
        return true
    }

    private var hasPendingAttachments: Bool {
        thread?.origin != .subagent && !viewModel.pendingAttachments.isEmpty
    }

    private var dockInsets: AgentComposerDockInsets {
        AgentTimelineScrollView.resolveDockInsets(
            composerDockHeight: composerDockHeight,
            queuedStripHeight: queuedStripHeight,
            hasQueuedStrip: hasQueuedStrip,
            attachmentStripHeight: attachmentStripHeight,
            hasPendingAttachments: hasPendingAttachments,
            taskStepsOverlayHeight: taskStepsInsetState.height
        )
    }

    var body: some View {
        ZStack {
            (panelLiquidGlass
                ? Color(NSColor.dyn(0xECEFF5, 0x0B0C0F, lightAlpha: 0.52, darkAlpha: 0.64))
                : Color.difIslandFrame)
            WindowDragArea()

            HStack(spacing: 0) {
                leftSidebarColumn
                    .frame(width: sidebarWidth)
                    .islandCard(background: .difSidebar)

                ResizeHandle(width: $sidebarWidth, range: 240...360, islandGap: true)

                centerWorkspaceColumn
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

                if viewModel.isSwarmBoardDrawerPresented,
                   let boardState = viewModel.effectiveSwarmBoardState(for: thread) {
                    let parentThread = viewModel.effectiveSwarmParentThread(for: thread)
                    ResizeHandle(
                        width: $viewModel.swarmBoardDrawerWidth,
                        range: 300...520,
                        islandGap: true,
                        invertDirection: true
                    )
                    AgentSwarmBoardDrawer(
                        boardState: boardState,
                        subagentEntries: parentThread?.subagentEntries ?? [],
                        repoRootPath: parentThread?.worktreePath ?? parentThread?.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot,
                        initialHighlightedSeq: viewModel.swarmBoardHighlightedSeq,
                        isCompactOverlay: false,
                        onOpenMemberSession: { memberName, conversationID in
                            viewModel.presentSwarmMemberSession(
                                memberName: memberName,
                                conversationID: conversationID,
                                for: thread
                            )
                        },
                        onOpenURL: viewModel.onOpenLink,
                        onClose: {
                            withAnimation(.snappy(duration: 0.18)) {
                                viewModel.isSwarmBoardDrawerPresented = false
                            }
                        }
                    )
                    .id(thread?.id)
                    .frame(width: CGFloat(viewModel.swarmBoardDrawerWidth))
                    .islandCard(background: .difSidebar)
                    .geometryGroup()
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if showInspectorDrawer {
                    Spacer().frame(width: IslandStyle.gap)
                    rightInspectorDrawer
                        .frame(width: 280)
                        .islandCard(background: .difSidebar)
                        .geometryGroup()
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(IslandStyle.outerPadding)
        }
        .frame(minWidth: 720, minHeight: 520)
        .environment(\.almaLiquidGlassEnabled, Settings.shared.agentContentLiquidGlass)
        .ignoresSafeArea()
        .sheet(isPresented: $showConnectSheet) {
            ConnectPairingSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showSchedulesSkillsSheet) {
            SchedulesAndSkillsSheet(viewModel: viewModel, initialTab: schedulesInitialTab)
        }
        .sheet(item: $renamingThread) { target in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Rename Thread", "重命名会话"))
                    .font(.ui(size: 13, weight: .semibold))
                TextField(L("Thread title", "会话标题"), text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            viewModel.onRenameThread?(target.id, trimmed)
                        }
                        renamingThread = nil
                    }
                HStack {
                    Button {
                        renamingThread = nil
                        viewModel.onRegenerateThreadTitle?(target.id)
                    } label: {
                        Label(L("AI Generate", "AI 生成标题"), systemImage: "wand.and.stars")
                    }
                    .difHelp(L("Generate a new title with AI", "使用 AI 重新生成会话标题"))
                    Spacer()
                    Button(L("Cancel", "取消")) {
                        renamingThread = nil
                    }
                    .difHelp(L("Cancel renaming", "取消重命名"))
                    Button(L("Save", "保存")) {
                        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            viewModel.onRenameThread?(target.id, trimmed)
                        }
                        renamingThread = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .difHelp(L("Save thread title", "保存会话标题"))
                }
            }
            .padding(16)
            .frame(width: 340)
        }
        .sheet(
            item: Binding(
                get: {
                    viewModel.layoutMode == .detachedWindow ? viewModel.pendingRollbackTurnTarget : nil
                },
                set: { newValue in
                    viewModel.pendingRollbackTurnTarget = newValue
                }
            )
        ) { target in
            AlmaRollbackFilesSheet(
                turnNumber: target.turnNumber,
                files: target.files,
                repoRootPath: target.repoRootPath,
                includesSubsequentTurnChanges: target.includesSubsequentTurnChanges,
                initialRollbackConversationToo: target.rollbackConversationToo,
                onOpenFileDiff: { file in
                    let scope = TurnChangesScope(
                        title: L("Turn \(target.turnNumber) Changes", "第 \(target.turnNumber) 轮变更"),
                        files: target.files,
                        repoRootPath: target.repoRootPath
                    )
                    viewModel.onOpenTurnChangedFileDiff?(file, scope)
                },
                onConfirm: { rollbackConversationToo in
                    let filesOnly = !rollbackConversationToo
                    if let onRollbackTurnFiles = viewModel.onRollbackTurnFiles {
                        onRollbackTurnFiles(target.threadID, target.turn.id, filesOnly)
                    } else {
                        viewModel.onRollbackCheckpoint?(target.threadID, target.turn.id, filesOnly)
                    }
                }
            )
        }
        .sheet(
            item: Binding<SkillExtractionErrorSheetPresentation?>(
                get: {
                    guard let presentation = viewModel.activeSkillExtractionErrorPresentation,
                          presentation.presentInDetachedWindow else {
                        return nil
                    }
                    return presentation
                },
                set: { (newValue: SkillExtractionErrorSheetPresentation?) in
                    if newValue == nil {
                        if viewModel.activeSkillExtractionErrorPresentation?.presentInDetachedWindow == true {
                            viewModel.activeSkillExtractionErrorPresentation = nil
                        }
                    } else {
                        viewModel.activeSkillExtractionErrorPresentation = newValue
                    }
                }
            )
        ) { presentation in
            SkillExtractionErrorDetailSheet(detail: presentation.detail)
        }
        .onChange(of: viewModel.isSwarmBoardDrawerPresented) { _, presented in
            if presented && showInspectorDrawer {
                showInspectorDrawer = false
            }
        }
        .onChange(of: viewModel.connectSheetToken) { _, _ in
            guard viewModel.layoutMode == .detachedWindow else { return }
            showConnectSheet = true
        }
        .onChange(of: viewModel.schedulesSheetToken) { _, _ in
            guard viewModel.layoutMode == .detachedWindow else { return }
            schedulesInitialTab = .schedules
            showSchedulesSkillsSheet = true
        }
        .onDisappear {
            viewModel.isMainComposerFocused = false
            viewModel.isSideChatComposerFocused = false
        }
        .overlay {
            if viewModel.layoutMode == .detachedWindow,
               let previewTarget = viewModel.activeImagePreview {
                AgentImageLightboxOverlay(
                    target: previewTarget,
                    onDismiss: { viewModel.activeImagePreview = nil }
                )
                .transition(.opacity.animation(.easeOut(duration: 0.14)))
            }
            if viewModel.layoutMode == .detachedWindow,
               viewModel.newThreadProjectPickerPresented {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.22)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            viewModel.newThreadProjectPickerPresented = false
                        }
                    AgentNewThreadProjectPickerView(
                        mode: .newThread,
                        projects: viewModel.projectsSnapshot,
                        activeProjectID: viewModel.selectedThread?.projectID ?? viewModel.activeProjectID,
                        focusToken: viewModel.newThreadProjectPickerFocusToken,
                        onSelectProject: { projectID in
                            viewModel.newThreadProjectPickerPresented = false
                            viewModel.onCreateThreadInProject?(projectID, false)
                        },
                        onCreateWithoutProject: {
                            viewModel.newThreadProjectPickerPresented = false
                            viewModel.onCreateThreadWithoutProject?()
                        },
                        onAddProject: viewModel.onAddProject.map { addAction in
                            {
                                viewModel.newThreadProjectPickerPresented = false
                                addAction()
                            }
                        },
                        onDismiss: {
                            viewModel.newThreadProjectPickerPresented = false
                        }
                    )
                    .frame(width: UI.s(640), height: UI.s(440))
                    .popupPanel()
                    .padding(.top, UI.s(76))
                    .padding(.horizontal, 24)
                }
                .transition(.opacity.animation(.easeOut(duration: 0.12)))
            }
            if viewModel.layoutMode == .detachedWindow,
               viewModel.rebindThreadProjectPickerPresented,
               let pending = viewModel.pendingThreadWorktreeRebind {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.22)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            viewModel.rebindThreadProjectPickerPresented = false
                            viewModel.pendingThreadWorktreeRebind = nil
                            viewModel.onCancelThreadWorktreeRebind?(pending.id)
                        }
                    AgentNewThreadProjectPickerView(
                        mode: .rebindThread(
                            threadTitle: pending.threadTitle,
                            missingPath: pending.missingPath
                        ),
                        projects: viewModel.projectsSnapshot,
                        activeProjectID: pending.preferredProjectID,
                        focusToken: viewModel.rebindThreadProjectPickerFocusToken,
                        onSelectProject: { projectID in
                            viewModel.rebindThreadProjectPickerPresented = false
                            viewModel.pendingThreadWorktreeRebind = nil
                            viewModel.onCompleteThreadWorktreeRebind?(
                                pending.id,
                                projectID,
                                false,
                                pending.restoreAsActive
                            )
                        },
                        onSelectProjectForRebind: { projectID, createNewWorktree in
                            viewModel.rebindThreadProjectPickerPresented = false
                            viewModel.pendingThreadWorktreeRebind = nil
                            viewModel.onCompleteThreadWorktreeRebind?(
                                pending.id,
                                projectID,
                                createNewWorktree,
                                pending.restoreAsActive
                            )
                        },
                        onCreateWithoutProject: {
                            viewModel.rebindThreadProjectPickerPresented = false
                            viewModel.pendingThreadWorktreeRebind = nil
                            viewModel.onCompleteThreadWorktreeRebind?(
                                pending.id,
                                nil,
                                false,
                                pending.restoreAsActive
                            )
                        },
                        onAddProject: viewModel.onAddProject.map { addAction in
                            {
                                viewModel.rebindThreadProjectPickerPresented = false
                                viewModel.pendingThreadWorktreeRebind = nil
                                viewModel.onCancelThreadWorktreeRebind?(pending.id)
                                addAction()
                            }
                        },
                        onDismiss: {
                            viewModel.rebindThreadProjectPickerPresented = false
                            viewModel.pendingThreadWorktreeRebind = nil
                            viewModel.onCancelThreadWorktreeRebind?(pending.id)
                        }
                    )
                    .frame(width: UI.s(640), height: UI.s(440))
                    .popupPanel()
                    .padding(.top, UI.s(76))
                    .padding(.horizontal, 24)
                }
                .transition(.opacity.animation(.easeOut(duration: 0.12)))
            }
        }
    }

    // MARK: - Active Project Grouping Helper

    /// Groups unsettled threads under their owning root project (`projects`), omitting idle projects with 0 unsettled threads.
    static func buildActiveProjectGroups(
        projects: [WorkspaceProjectItem],
        unsettledThreads: [AgentThreadRecord],
        filter: String
    ) -> [ActiveProjectThreadGroup] {
        let trimmedFilter = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFiltering = !trimmedFilter.isEmpty

        let projectsByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var projectsByCanonicalPath: [String: WorkspaceProjectItem] = [:]
        for item in projects {
            guard let canonical = canonicalPath(item.path) else { continue }
            if let existing = projectsByCanonicalPath[canonical] {
                if existing.isWorktree && !item.isWorktree {
                    projectsByCanonicalPath[canonical] = item
                }
            } else {
                projectsByCanonicalPath[canonical] = item
            }
        }

        func rootProject(startingAt item: WorkspaceProjectItem) -> WorkspaceProjectItem {
            var current = item
            var visited: Set<UUID> = [current.id]
            while let parentID = current.parentID,
                  let parent = projectsByID[parentID],
                  visited.insert(parent.id).inserted {
                current = parent
            }
            return current
        }

        func resolveOwner(for thread: AgentThreadRecord) -> (root: WorkspaceProjectItem, matched: WorkspaceProjectItem)? {
            if let pid = thread.projectID, let matched = projectsByID[pid] {
                return (rootProject(startingAt: matched), matched)
            }
            if let wtPath = canonicalPath(thread.worktreePath), let matched = projectsByCanonicalPath[wtPath] {
                return (rootProject(startingAt: matched), matched)
            }
            if let repoPath = canonicalPath(thread.repoRootPath), let matched = projectsByCanonicalPath[repoPath] {
                return (rootProject(startingAt: matched), matched)
            }
            return nil
        }

        func matchesProject(_ item: WorkspaceProjectItem) -> Bool {
            item.name.localizedCaseInsensitiveContains(trimmedFilter)
                || item.branch.localizedCaseInsensitiveContains(trimmedFilter)
                || item.path.localizedCaseInsensitiveContains(trimmedFilter)
        }

        func matchesThread(_ thread: AgentThreadRecord) -> Bool {
            thread.title.localizedCaseInsensitiveContains(trimmedFilter)
                || (thread.worktreePath?.localizedCaseInsensitiveContains(trimmedFilter) ?? false)
                || (thread.repoRootPath?.localizedCaseInsensitiveContains(trimmedFilter) ?? false)
        }

        var threadsByRootID: [UUID: [AgentThreadRecord]] = [:]
        var detachedThreads: [AgentThreadRecord] = []

        for thread in unsettledThreads {
            if let resolved = resolveOwner(for: thread) {
                if isFiltering {
                    let hit = matchesThread(thread)
                        || matchesProject(resolved.root)
                        || matchesProject(resolved.matched)
                    guard hit else { continue }
                }
                threadsByRootID[resolved.root.id, default: []].append(thread)
            } else {
                if isFiltering {
                    guard matchesThread(thread) else { continue }
                }
                detachedThreads.append(thread)
            }
        }

        var groups: [ActiveProjectThreadGroup] = []
        var emittedRootIDs: Set<UUID> = []
        for project in projects {
            guard emittedRootIDs.insert(project.id).inserted,
                  let grouped = threadsByRootID[project.id],
                  !grouped.isEmpty else {
                continue
            }
            groups.append(
                ActiveProjectThreadGroup(
                    id: project.id.uuidString,
                    project: project,
                    title: project.name,
                    threads: grouped
                )
            )
        }

        if !detachedThreads.isEmpty {
            groups.append(
                ActiveProjectThreadGroup(
                    id: "other-detached",
                    project: nil,
                    title: L("Other / Detached", "其他 / 独立会话"),
                    threads: detachedThreads
                )
            )
        }

        return groups
    }

    private static func canonicalPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return CanonicalPathCache.resolve(trimmed)
    }

    // MARK: - Left Column (Active Project -> Unsettled Threads Tree)

    private var leftSidebarColumn: some View {
        VStack(spacing: 0) {
            WindowDragArea().frame(height: 28)

            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Agent Workspace", "Agent 工作台"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                newThreadHeaderMenu
                    .titlebarClickGuard(horizontalOutset: 4)
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 8)
            .background(WindowDragArea())

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                TextField(L("Filter projects or threads…", "筛选项目或会话…"), text: $sidebarFilter)
                    .textFieldStyle(.plain)
                    .font(.ui(size: 11.5))
                if !sidebarFilter.isEmpty {
                    Button {
                        sidebarFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Clear filter", "清空筛选"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .glassRecessed(cornerRadius: 8)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        activeProjectThreadsSection
                    }
                    .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !filteredSettledThreads.isEmpty {
                    Rectangle().fill(Color.difHairline).frame(height: 1)

                    settledThreadsSection
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            sidebarFooterBar
        }
    }

    private var newThreadHeaderMenu: some View {
        Button {
            if let scoped = standaloneScopedProjectID ?? viewModel.activeProjectID ?? viewModel.projectsSnapshot.first?.id {
                createThread(in: scoped, createNewWorktree: false)
            } else {
                viewModel.onCreateThread?(.chat)
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText2)
                .frame(width: UI.s(24), height: UI.s(24))
                .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .difHelp(L("New Thread", "新建会话"))
    }

    private func createThread(in projectID: UUID, createNewWorktree: Bool) {
        if let onCreateThreadInProject = viewModel.onCreateThreadInProject {
            onCreateThreadInProject(projectID, createNewWorktree)
        } else if createNewWorktree {
            if let onCreateWorktreeAndThread = viewModel.onCreateWorktreeAndThread {
                onCreateWorktreeAndThread(projectID)
            } else {
                viewModel.onCreateThread?(.chat)
            }
        } else {
            viewModel.onCreateThread?(.chat)
        }
    }

    private var activeProjectGroups: [ActiveProjectThreadGroup] {
        Self.buildActiveProjectGroups(
            projects: viewModel.projectsSnapshot,
            unsettledThreads: viewModel.unsettledThreads,
            filter: sidebarFilter
        )
    }

    private var activeProjectThreadsSection: some View {
        let groups = activeProjectGroups
        let totalCount = groups.reduce(0) { $0 + $1.threads.count }
        let isFiltering = !sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionLabel(text: L("Unsettled (\(totalCount))", "待处理 (\(totalCount))"))
                Spacer()
            }

            if groups.isEmpty && viewModel.visibleDraftThreads.isEmpty {
                Text(L("No active threads", "暂无待处理会话"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            } else {
                if !viewModel.visibleDraftThreads.isEmpty {
                    ForEach(viewModel.visibleDraftThreads) { draft in
                        HStack(spacing: 6) {
                            Button {
                                viewModel.onSelectDraft?(draft.id)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.pencil")
                                        .font(.ui(size: 11, weight: .semibold))
                                        .foregroundStyle(Color.orange)
                                    Text(draft.sidebarPreviewTitle)
                                        .font(.ui(size: 12, weight: viewModel.selectedThread == nil && viewModel.activeDraftID == draft.id ? .semibold : .medium))
                                        .foregroundStyle(Color.difText)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(viewModel.selectedThread == nil && viewModel.activeDraftID == draft.id ? Color.difSelection : Color.orange.opacity(0.06))
                                )
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Open unsent draft thread “\(draft.sidebarPreviewTitle)”", "切换到草稿会话“\(draft.sidebarPreviewTitle)”"))

                            Button {
                                viewModel.onDiscardDraft?(draft.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Discard Draft", "丢弃草稿"))
                        }
                        .padding(.horizontal, 4)
                    }
                }
                ForEach(groups) { group in
                    let isCollapsed = !isFiltering && collapsedProjectGroupIDs.contains(group.id)
                    VStack(alignment: .leading, spacing: 3) {
                        activeProjectGroupHeader(group, isCollapsed: isCollapsed)

                        AlmaCollapsibleContent(isExpanded: !isCollapsed) {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(group.threads) { item in
                                    VStack(alignment: .leading, spacing: 2) {
                                        threadSidebarRow(item, settled: false)
                                            .padding(.leading, 12)

                                        if let children = viewModel.sidebarChildThreadsByParentID[item.id], !children.isEmpty {
                                            standaloneChildSubtree(children, nestingLevel: 0, visited: [item.id])
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func activeProjectGroupHeader(_ group: ActiveProjectThreadGroup, isCollapsed: Bool) -> some View {
        let isLocallyScoped = group.project != nil && standaloneScopedProjectID == group.project?.id

        return HStack(spacing: 6) {
            Button {
                withAnimation(.almaDisclosureSpring) {
                    if collapsedProjectGroupIDs.contains(group.id) {
                        collapsedProjectGroupIDs.remove(group.id)
                    } else {
                        collapsedProjectGroupIDs.insert(group.id)
                    }
                }
                if let project = group.project {
                    standaloneScopedProjectID = project.id
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.ui(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .animation(.almaDisclosureSpring, value: isCollapsed)
                        .frame(width: 10)

                    if let project = group.project {
                        ProjectAvatar(
                            name: project.name,
                            size: 14,
                            customIconData: project.customIconData
                        )
                    } else {
                        Image(systemName: "tray")
                            .font(.ui(size: 11))
                            .foregroundStyle(isLocallyScoped ? Color.difAccent : Color.difText2)
                    }

                    Text(group.title)
                        .font(.ui(size: 11.5, weight: .bold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    Text("\(group.threads.count)")
                        .font(.code(9.5, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.difChip))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(isCollapsed ? L("Expand threads in \(group.title)", "展开 \(group.title) 的会话") : L("Collapse threads in \(group.title)", "折叠 \(group.title) 的会话"))

            if let project = group.project {
                Button {
                    createThread(in: project.id, createNewWorktree: false)
                } label: {
                    Image(systemName: "plus")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .difHelp(L("New Thread", "新建会话"))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isLocallyScoped ? Color.difSelection.opacity(0.45) : Color.clear)
        )
    }

    private var filteredSettledThreads: [AgentThreadRecord] {
        filterThreads(viewModel.settledThreads)
    }

    private func filterThreads(_ source: [AgentThreadRecord]) -> [AgentThreadRecord] {
        let trimmed = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return source }
        return source.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || ($0.worktreePath?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || ($0.repoRootPath?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    private var settledThreadsSection: some View {
        let settledItems = filteredSettledThreads
        let orderedSettledIDs = settledItems.map(\.id)
        let activeMultiCount = selectedSettledThreadIDs.count

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                SectionLabel(text: L("Settled", "已收尾"))
                Text("\(settledItems.count)")
                    .font(.ui(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.difText.opacity(0.08)))
                if activeMultiCount > 1 {
                    HStack(spacing: 3) {
                        Text(L("\(activeMultiCount) selected", "已选 \(activeMultiCount)"))
                            .font(.ui(size: 9.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.difAccent)
                        Button {
                            selectedSettledThreadIDs.removeAll()
                            settledSelectionAnchorID = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.ui(size: 7.5, weight: .bold))
                                .foregroundStyle(Color.difAccent)
                        }
                        .buttonStyle(.plain)
                        .help(L("Clear Selection", "取消多选"))
                    }
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 6)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(settledItems) { item in
                        threadSidebarRow(item, settled: true, orderedSettledIDs: orderedSettledIDs)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .onChange(of: orderedSettledIDs) { _, newIDs in
            let pruned = SettledThreadMultiSelection.prune(
                selectedIDs: selectedSettledThreadIDs,
                anchorID: settledSelectionAnchorID,
                validIDs: Set(newIDs)
            )
            selectedSettledThreadIDs = pruned.selectedIDs
            settledSelectionAnchorID = pruned.anchorID
        }
    }

    private func standaloneChildSubtree(
        _ children: [SidebarChildThreadItem],
        nestingLevel: Int,
        visited: Set<UUID>
    ) -> AnyView {
        let clampedLevel = min(max(0, nestingLevel), 2)
        let indent = CGFloat(26 + clampedLevel * 14)
        return AnyView(
            VStack(alignment: .leading, spacing: 2) {
                ForEach(children) { child in
                    standaloneChildThreadRow(child)
                        .padding(.leading, indent)
                    if let cid = child.threadID,
                       !visited.contains(cid),
                       let grandChildren = viewModel.sidebarChildThreadsByParentID[cid],
                       !grandChildren.isEmpty {
                        standaloneChildSubtree(
                            grandChildren,
                            nestingLevel: nestingLevel + 1,
                            visited: visited.union([cid])
                        )
                    }
                }
            }
        )
    }

    private func standaloneChildThreadRow(_ child: SidebarChildThreadItem) -> some View {
        let isSelected: Bool = {
            if child.isSideChat {
                return viewModel.activeSideChatThreadID == child.threadID && !viewModel.isSideChatMinimizedToOrb
            }
            return child.threadID != nil && child.threadID == thread?.id
        }()
        return HStack(spacing: 5) {
            Button {
                switch child.kind {
                case .thread(let summary):
                    if child.isSideChat {
                        viewModel.openReferencedSideChat(summary.id)
                    } else {
                        viewModel.selectThreadForUI(summary.id)
                    }
                case .legacySubagent(let parentID, let subagentID, _, _):
                    viewModel.selectThreadForUI(parentID)
                    viewModel.openLegacySubagentPreview(parentThreadID: parentID, subagentID: subagentID)
                }
            } label: {
                HStack(spacing: 5) {
                    Group {
                        if let pending = child.pendingInputKind {
                            AlmaPendingInputStatusIcon(kind: pending, size: 10)
                        } else if child.isActive {
                            let tint: Color = child.isSideChat ? .indigo : (child.isReviewChild ? .difAccent : (child.isCLISpawnedChild ? .teal : .difAccent))
                            AlmaWorkingDotGrid(phase: child.dotIndicatorPhase, size: 10.5, tint: tint)
                        } else if child.showsUnreadIndicator {
                            Circle()
                                .fill(Color.difAccent)
                                .frame(width: 5.5, height: 5.5)
                        } else if child.isSideChat {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.indigo.opacity(0.85))
                        } else if child.isReviewChild {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.difAccent.opacity(0.9))
                        } else {
                            AlmaSubagentStatusIcon(status: child.status, size: 10)
                        }
                    }
                    .frame(width: 12, height: 12)

                    if child.isSideChat {
                        Text(L("Side", "旁聊"))
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.indigo)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.indigo.opacity(0.14)))
                    } else if child.isReviewChild {
                        Text(L("Review", "审查"))
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                    } else if child.isCLISpawnedChild, let providerRaw = child.providerRawValue, !providerRaw.isEmpty {
                        Text(providerRaw)
                            .font(.code(8.5, weight: .semibold))
                            .foregroundStyle(Color.teal)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.teal.opacity(0.14)))
                    }

                    Text(child.title)
                        .font(.ui(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle((isSelected || child.isActive) ? Color.difText : Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)
                }
                .padding(.leading, 7)
                .padding(.trailing, child.isShared ? 2 : 7)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(
                child.isShared
                    ? "\(child.title)\n\(SessionShareLifecycleGuard.sidebarShareTooltip(visitorCount: child.shareVisitorCount, pendingApprovalCount: child.sharePendingApprovalCount))"
                    : child.title
            )

            if child.isShared, let childThreadID = child.threadID {
                SidebarSharedSessionBadge(
                    visitorCount: child.shareVisitorCount,
                    pendingApprovalCount: child.sharePendingApprovalCount
                ) {
                    if child.isSideChat {
                        viewModel.openReferencedSideChat(childThreadID)
                    } else {
                        viewModel.selectThreadForUI(childThreadID)
                    }
                    viewModel.requestedSharePopoverThreadID = childThreadID
                }
                .padding(.trailing, 6)
                .fixedSize()
            }
        }
        .sidebarThreadRowChrome(
            cornerRadius: 6.5,
            isSelected: isSelected,
            isShared: child.isShared,
            hasPendingShareApproval: child.sharePendingApprovalCount > 0,
            showDefaultSelectionBorder: false
        )
    }

    private func threadSidebarRow(
        _ item: AgentThreadRecord,
        settled: Bool,
        orderedSettledIDs: [UUID] = []
    ) -> some View {
        let isSelected = item.id == thread?.id
        let isMultiSelected = settled && selectedSettledThreadIDs.count > 1 && selectedSettledThreadIDs.contains(item.id)
        let isHighlighted = isSelected || isMultiSelected
        let isHovering = hoveredThreadID == item.id
        let share = viewModel.shareBadgeState(for: item.id)
        let contextTargets = settled
            ? SettledThreadMultiSelection.targetIDsForContextMenu(
                rowID: item.id,
                selectedIDs: selectedSettledThreadIDs,
                orderedIDs: orderedSettledIDs
            )
            : [item.id]
        let isBatchContext = settled && contextTargets.count > 1

        return HStack(spacing: 6) {
            Button {
                if settled {
                    let modifiers = NSApp.currentEvent?.modifierFlags ?? []
                    let outcome = SettledThreadMultiSelection.handleClick(
                        clickedID: item.id,
                        orderedIDs: orderedSettledIDs,
                        currentSelectedIDs: selectedSettledThreadIDs,
                        activeThreadID: thread?.id,
                        anchorID: settledSelectionAnchorID,
                        isCommandPressed: modifiers.contains(.command),
                        isShiftPressed: modifiers.contains(.shift)
                    )
                    selectedSettledThreadIDs = outcome.selectedIDs
                    settledSelectionAnchorID = outcome.anchorID
                    guard outcome.shouldOpenClickedThread else { return }
                }
                viewModel.selectThreadForUI(item.id)
            } label: {
                HStack(spacing: 6) {
                    let hasUnsent = viewModel.sidebarThreadIDsWithUnsentDraft.contains(item.id)
                    let showsUnreadDot = item.showsUnreadIndicator
                    let hasPriorityLeadingStatus = item.pendingInputKind != nil || item.isRunning || hasUnsent || showsUnreadDot
                    if let pendingInput = item.pendingInputKind {
                        AlmaPendingInputStatusIcon(kind: pendingInput, size: 11)
                    } else if item.isRunning {
                        AlmaWorkingDotGrid(phase: AlmaDotIndicatorPhase.resolve(for: item))
                    } else if hasUnsent {
                        Image(systemName: "square.and.pencil")
                            .font(.ui(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.orange)
                    } else if showsUnreadDot {
                        Circle()
                            .fill(Color.difAccent)
                            .frame(width: 6.5, height: 6.5)
                    } else if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.ui(size: 9.5))
                            .foregroundStyle(Color.difAccent)
                    } else {
                        Image(systemName: settled ? "checkmark.circle.fill" : "bubble.left")
                            .font(.ui(size: 10))
                            .foregroundStyle(settled ? Color.difAdded : Color.difText3)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(item.title)
                                .font(.ui(size: 11.5, weight: isHighlighted ? .semibold : .medium))
                                .foregroundStyle(settled && !isHighlighted ? Color.difText2 : Color.difText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if item.isPinned && hasPriorityLeadingStatus {
                                Image(systemName: "pin.fill")
                                    .font(.ui(size: 8.5, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                    .fixedSize()
                            }
                        }

                        HStack(spacing: 5) {
                            if let worktreePath = item.worktreePath, !worktreePath.isEmpty {
                                HStack(spacing: 2.5) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.ui(size: 8.5))
                                    Text((worktreePath as NSString).lastPathComponent)
                                        .font(.code(9))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.difSelection.opacity(0.45)))
                            }
                            Text(item.updatedAt.formatted(.relative(presentation: .named)))
                                .font(.ui(size: 9.5))
                                .foregroundStyle(Color.difText3)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                }
                .padding(.leading, 7)
                .padding(.trailing, (isHovering || isSelected || share.isShared) ? 2 : 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(
                share.isShared
                    ? "\(item.title)\n\(SessionShareLifecycleGuard.sidebarShareTooltip(visitorCount: share.visitorCount, pendingApprovalCount: share.pendingApprovalCount))"
                    : item.title
            )

            if share.isShared {
                SidebarSharedSessionBadge(
                    visitorCount: share.visitorCount,
                    pendingApprovalCount: share.pendingApprovalCount
                ) {
                    if settled {
                        selectedSettledThreadIDs.removeAll()
                        settledSelectionAnchorID = nil
                    }
                    viewModel.selectThreadForUI(item.id)
                    viewModel.requestedSharePopoverThreadID = item.id
                }
                .padding(.trailing, (isHovering || isSelected) ? 0 : 6)
                .fixedSize()
            }

            if isHovering || isSelected {
                HStack(spacing: 4) {
                    Button {
                        viewModel.onPinThread?(item.id, !item.isPinned)
                    } label: {
                        Image(systemName: item.isPinned ? "pin.fill" : "pin")
                            .font(.ui(size: 10.5))
                            .foregroundStyle(item.isPinned ? Color.difAccent : Color.difText2)
                    }
                    .buttonStyle(.plain)
                    .difHelp(item.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"))

                    Button {
                        viewModel.onSetThreadSettled?(item.id, !settled)
                    } label: {
                        Image(systemName: settled ? "arrow.uturn.backward.circle" : "checkmark.circle")
                            .font(.ui(size: 11))
                            .foregroundStyle(settled ? Color.difText2 : Color.difAdded)
                    }
                    .buttonStyle(.plain)
                    .difHelp(settled ? L("Reopen as Active", "重新标记为待处理") : L("Settle Thread", "标记为已收尾"))
                }
                .padding(.trailing, 7)
            }
        }
        .sidebarThreadRowChrome(
            cornerRadius: 7,
            isSelected: isSelected,
            isMultiSelected: isMultiSelected,
            isHovering: isHovering,
            isShared: share.isShared,
            hasPendingShareApproval: share.pendingApprovalCount > 0,
            selectedFillOpacity: 0.65,
            showDefaultSelectionBorder: false
        )
        .onHover { hovering in
            hoveredThreadID = hovering ? item.id : (hoveredThreadID == item.id ? nil : hoveredThreadID)
        }
        .contextMenu {
            if isBatchContext {
                Button {
                    for id in contextTargets {
                        viewModel.onSetThreadSettled?(id, false)
                    }
                    selectedSettledThreadIDs.removeAll()
                    settledSelectionAnchorID = nil
                } label: {
                    Label(
                        L("Reopen \(contextTargets.count) Threads", "重新标记 \(contextTargets.count) 个会话为待处理"),
                        systemImage: "arrow.uturn.backward.circle"
                    )
                }

                Button {
                    selectedSettledThreadIDs.removeAll()
                    settledSelectionAnchorID = nil
                } label: {
                    Label(L("Clear Selection", "取消多选"), systemImage: "xmark.circle")
                }

                Divider()

                Button(role: .destructive) {
                    viewModel.onDeleteThreads?(contextTargets)
                } label: {
                    Label(
                        L("Delete \(contextTargets.count) Threads…", "删除选中的 \(contextTargets.count) 个会话…"),
                        systemImage: "trash"
                    )
                }
            } else {
                Button {
                    viewModel.selectThreadForUI(item.id)
                } label: {
                    Label(L("Select Thread", "切换到此会话"), systemImage: "bubble.left.and.text.bubble.right")
                }

                Button {
                    renameDraft = item.title
                    renamingThread = item
                } label: {
                    Label(L("Rename Thread…", "重命名会话…"), systemImage: "pencil")
                }

                AgentThreadContextMenuItems(viewModel: viewModel, thread: item)
            }
        }
    }

    private var sidebarFooterBar: some View {
        HStack(spacing: 8) {
            Button {
                viewModel.includeArchivedThreads.toggle()
            } label: {
                Label(
                    viewModel.includeArchivedThreads ? L("Archived On", "显示已归档") : L("Archived Off", "隐藏已归档"),
                    systemImage: "archivebox"
                )
                .font(.ui(size: 10.5, weight: .medium))
                .foregroundStyle(viewModel.includeArchivedThreads ? Color.difAccent : Color.difText2)
            }
            .buttonStyle(.plain)
            .difHelp(viewModel.includeArchivedThreads ? L("Hide archived threads", "隐藏已归档会话") : L("Show archived threads", "显示已归档会话"))

            Spacer()

            if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                let outdatedCount = viewModel.availableProviders.filter {
                    $0.isInstalled && $0.versionAdvisory?.status == .behindLatest
                }.count
                let isUpdatingAny = !viewModel.updatingProviderInstanceIDs.isEmpty
                    || viewModel.availableProviders.contains { $0.updateState?.status.isActive == true }
                Button {
                    onOpenSettingsTab("providers")
                } label: {
                    HStack(spacing: 4) {
                        if isUpdatingAny {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.55)
                                .frame(width: 11, height: 11)
                        } else if outdatedCount > 0 {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                        }
                        Image(systemName: "slider.horizontal.3")
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText2)
                    }
                }
                .buttonStyle(.plain)
                .difHelp(
                    isUpdatingAny
                        ? L("Updating provider CLIs…", "正在更新 Provider CLI…")
                        : (outdatedCount > 0
                            ? L("\(outdatedCount) provider CLI update(s) available", "有 \(outdatedCount) 个 Provider CLI 可更新")
                            : L("Providers & Model Instances Settings", "Providers 与模型实例设置"))
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Center Column (Header + Timeline + SideChat + Composer)

    private var centerWorkspaceColumn: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                centerHeaderBar
                    .frame(minWidth: 0, maxWidth: .infinity)
                Rectangle().fill(Color.difHairline).frame(height: 1)
                AgentGuestRiskAlertBanner(viewModel: viewModel)
                AgentSessionAttentionBanner(viewModel: viewModel)
                centerMainThreadStack(availableWidth: geo.size.width)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .clipped()
            .islandCard(background: .difWindow)
            .overlay(alignment: .bottom) {
                AgentTaskStepsOverlay(
                    threadID: thread?.id,
                    turnID: thread?.turns.last?.id,
                    steps: thread?.currentTurnTaskSteps ?? [],
                    isTurnActive: thread?.turns.last?.status.isActive ?? (thread?.isRunning ?? false),
                    containerWidth: geo.size.width,
                    containerHeight: geo.size.height,
                    chatWidthMode: viewModel.effectiveChatWidthMode,
                    composerDockHeight: dockInsets.taskStepsDockHeight,
                    onHeightChange: { newHeight in
                        taskStepsInsetState.updateHeight(newHeight, threadID: thread?.id)
                    }
                )
            }
            .onAppear {
                taskStepsInsetState.syncThread(thread?.id)
            }
            .onChange(of: thread?.id) { _, newThreadID in
                taskStepsInsetState.syncThread(newThreadID)
                showChangedFilesPopover = false
            }
            .overlay(alignment: .bottom) {
                AgentFloatingQuestionOverlay(
                    viewModel: viewModel,
                    thread: thread,
                    containerSize: geo.size,
                    composerDockHeight: dockInsets.floatingQuestionDockHeight
                )
            }
            .overlay {
                AgentSideChatOverlayHost(
                    viewModel: viewModel,
                    containerSize: geo.size
                )
            }
            .overlay {
                if viewModel.layoutMode == .detachedWindow,
                   let subagentTarget = viewModel.activeSubagentPreview {
                    AgentSubagentPreviewOverlay(
                        viewModel: viewModel,
                        target: subagentTarget,
                        onDismiss: { viewModel.activeSubagentPreview = nil },
                        onOpenFullThread: { childThreadID in
                            viewModel.openFullSubagentThread(childThreadID)
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: IslandStyle.cornerRadius, style: .continuous))
                    .transition(.opacity.animation(.easeOut(duration: 0.14)))
                }
            }
            .overlay {
                if viewModel.layoutMode == .detachedWindow,
                   let overlayTarget = viewModel.activeChangedFilesAIOverlay {
                    makeAgentChangedFilesAIOverlay(viewModel: viewModel, target: overlayTarget)
                        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.cornerRadius, style: .continuous))
                        .transition(.opacity.animation(.easeOut(duration: 0.14)))
                }
            }
            .overlay(alignment: .top) {
                if let message = viewModel.standaloneToastMessage {
                    let hasTopBanner = viewModel.activeGuestRiskAlert != nil
                        || viewModel.activeSessionAttentionAlert != nil
                    AutoDismissToastCapsule(
                        message: message,
                        action: viewModel.standaloneToastAction,
                        duration: viewModel.standaloneToastDuration,
                        fontSize: 12,
                        verticalPadding: 7,
                        onDismiss: { viewModel.dismissStandaloneToast() }
                    )
                    .id(viewModel.standaloneToastID)
                    .padding(.top, hasTopBanner ? 116 : 50)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: viewModel.standaloneToastMessage != nil)
        }
        .background(
            AgentSurfaceClickMonitorBridge {
                viewModel.acknowledgeActiveThreadInteraction()
            }
        )
    }

    private func centerMainThreadStack(availableWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            if let thread, thread.origin == .subagent || thread.spawnedByThreadID != nil {
                AgentSubagentHeaderBanner(
                    viewModel: viewModel,
                    subagentThread: thread
                )
                Rectangle().fill(Color.difHairline).frame(height: 1)
            } else if let thread {
                if thread.origin == .review || thread.origin == .grouping {
                    AgentReadOnlyContextHeaderBanner(
                        viewModel: viewModel,
                        thread: thread
                    )
                    Rectangle().fill(Color.difHairline).frame(height: 1)
                }
                let cliChildren = viewModel.cliChildThreads(for: thread.id)
                if !thread.subagentEntries.isEmpty || !cliChildren.isEmpty || thread.swarmBoardState != nil {
                    AgentParentSubagentsStrip(
                        viewModel: viewModel,
                        entries: thread.subagentEntries,
                        cliChildren: cliChildren,
                        parentThread: thread
                    )
                    Rectangle().fill(Color.difHairline).frame(height: 1)
                }
            }

            ZStack(alignment: .bottom) {
                AgentTimelineScrollView(
                    viewModel: viewModel,
                    thread: thread,
                    containerWidth: availableWidth,
                    bottomOverlayInset: dockInsets.timelineBottomOverlayInset,
                    bottomInsetAnimationToken: taskStepsInsetState.animationToken
                )

                VStack(spacing: 6) {
                    if let thread, thread.origin != .subagent {
                        AgentGuestPendingMessagesStrip(viewModel: viewModel, thread: thread, containerWidth: availableWidth)
                    }

                    if let thread, !thread.queuedMessages.isEmpty, thread.origin != .subagent {
                        AgentQueuedMessagesStrip(viewModel: viewModel, thread: thread, containerWidth: availableWidth)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                                if abs(newHeight - queuedStripHeight) > 0.5 {
                                    queuedStripHeight = newHeight
                                }
                            }
                            .onDisappear {
                                queuedStripHeight = 0
                            }
                    }

                    if let thread, thread.origin == .subagent {
                        AgentSubagentFooterBar(
                            viewModel: viewModel,
                            subagentThread: thread
                        )
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                            if abs(newHeight - composerDockHeight) > 0.5 {
                                composerDockHeight = newHeight
                            }
                        }
                    } else {
                        AgentComposerPanel(
                            viewModel: viewModel,
                            thread: thread,
                            containerWidth: availableWidth,
                            isFlatAlmaMode: true,
                            onComposerDockHeightChange: { newHeight in
                                if abs(newHeight - composerDockHeight) > 0.5 {
                                    composerDockHeight = newHeight
                                }
                            },
                            onAttachmentStripHeightChange: { newHeight in
                                if abs(newHeight - attachmentStripHeight) > 0.5 {
                                    attachmentStripHeight = newHeight
                                }
                            },
                            onOpenPersonasManager: {
                                if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                                    onOpenSettingsTab("agent")
                                } else {
                                    schedulesInitialTab = .personas
                                    showSchedulesSkillsSheet = true
                                }
                            }
                        )
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }

    private var centerHeaderBar: some View {
        let changedFiles = viewModel.activeThreadAggregatedChangedFiles
        return HStack(spacing: 6) {
            if let pendingInput = thread?.pendingInputKind {
                AlmaPendingInputStatusIcon(kind: pendingInput, size: 12)
            } else if let thread, thread.isRunning {
                AlmaWorkingDotGrid(phase: AlmaDotIndicatorPhase.resolve(for: thread))
            } else if thread == nil && viewModel.activeDraft?.hasUserContent == true {
                Image(systemName: "square.and.pencil")
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.orange)
            } else if thread == nil && viewModel.activeDraft == nil && viewModel.hasClosedActiveSession {
                Image(systemName: "bubble.left")
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            } else {
                Image(systemName: thread?.isSettled == true ? "checkmark.circle.fill" : "sparkles")
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(thread?.isSettled == true ? Color.difAdded : Color.difAccent)
            }

            let isShowingDraftPreview = thread == nil && viewModel.activeDraft?.hasUserContent == true
            Text(
                thread?.title
                    ?? (isShowingDraftPreview ? viewModel.activeDraft?.headerPreviewTitle : nil)
                    ?? (viewModel.activeDraft == nil && viewModel.hasClosedActiveSession
                        ? L("No Active Thread", "无打开会话")
                        : L("New Agent Thread", "新建 Agent 会话"))
            )
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .truncationMode(isShowingDraftPreview ? .tail : .middle)
                .frame(maxWidth: isShowingDraftPreview ? UI.s(240) : nil, alignment: .leading)

            if !changedFiles.isEmpty {
                AgentChangedFilesPopoverButton(
                    files: changedFiles,
                    aiState: thread.map { viewModel.changedFilesAIState(for: $0.id) } ?? AgentChangedFilesAITaskState(),
                    isThreadRunning: thread?.isRunning ?? false,
                    isPresented: $showChangedFilesPopover,
                    onOpenDiff: { file in
                        let scope = TurnChangesScope(
                            title: L("Session Changes", "会话变更"),
                            files: changedFiles,
                            repoRootPath: thread?.worktreePath ?? thread?.repoRootPath
                        )
                        viewModel.onOpenTurnChangedFileDiff?(file, scope)
                    },
                    onAICommit: thread.map { currentThread in
                        { viewModel.onAICommitChangedFiles?(currentThread.id, changedFiles) }
                    },
                    onGenerateCommitMessage: thread.map { currentThread in
                        { viewModel.onGenerateChangedFilesCommitMessage?(currentThread.id, changedFiles) }
                    },
                    onReview: thread.map { currentThread in
                        { preset in viewModel.onReviewChangedFiles?(currentThread.id, changedFiles, preset) }
                    },
                    onManageReviewPrompts: {
                        viewModel.onOpenSettingsTab?(SettingsTab.ai.rawValue)
                    },
                    onOpenReviewResult: thread.map { currentThread in
                        { viewModel.onOpenChangedFilesReview?(currentThread.id) }
                    },
                    onOpenCommitMessageEditor: thread.map { currentThread in
                        { viewModel.activeChangedFilesAIOverlay = .commitMessage(threadID: currentThread.id) }
                    },
                    onPopoverOpened: thread.map { currentThread in
                        { viewModel.onChangedFilesPopoverOpened?(currentThread.id, changedFiles) }
                    }
                )
            }

            if let thread {
                let aiState = viewModel.changedFilesAIState(for: thread.id)
                if !aiState.isIdle {
                    AgentChangedFilesAIStatusBadges(
                        threadID: thread.id,
                        state: aiState,
                        onOpenReviewResult: {
                            viewModel.onOpenChangedFilesReview?(thread.id)
                        },
                        onOpenCommitMessageEditor: {
                            viewModel.activeChangedFilesAIOverlay = .commitMessage(threadID: thread.id)
                        },
                        onOpenRunningReview: {
                            viewModel.onOpenChangedFilesReview?(thread.id)
                        },
                        onCancelCommitMessage: {
                            viewModel.onCancelChangedFilesCommitMessage?(thread.id)
                        },
                        onCancelAICommit: {
                            viewModel.onCancelChangedFilesAICommit?(thread.id)
                        },
                        onDismissReviewState: {
                            viewModel.updateChangedFilesAIState(for: thread.id) { $0.review = .idle }
                        },
                        onDismissCommitMessageState: {
                            viewModel.updateChangedFilesAIState(for: thread.id) { $0.commitMessage = .idle }
                        },
                        onDismissAICommitState: {
                            viewModel.updateChangedFilesAIState(for: thread.id) { $0.aiCommit = .idle }
                        }
                    )
                }
            }

            Spacer(minLength: 6)

            GlassGroup(spacing: 5) {
                HStack(spacing: 6) {
                    if let thread {
                        if !thread.isNestedChildThread {
                            Button {
                                viewModel.onPinThread?(thread.id, !thread.isPinned)
                            } label: {
                                Image(systemName: thread.isPinned ? "pin.fill" : "pin")
                                    .font(.ui(size: 10.5, weight: .medium))
                                    .foregroundStyle(thread.isPinned ? Color.difAccent : Color.difText2)
                                    .frame(width: UI.s(22), height: UI.s(22))
                                    .liquidGlassControl(thread.isPinned ? .accent : .neutral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .difHelp(thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"))

                            AgentThreadMuteAndDailyResetToolbarControls(viewModel: viewModel, thread: thread)
                        }

                        Button {
                            viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: thread.isSettled ? "checkmark.circle.fill" : "tray.and.arrow.down")
                                    .font(.ui(size: 10.5))
                                Text(thread.isSettled ? L("Settled", "已收尾") : L("Settle", "收尾"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(thread.isSettled ? Color.difAdded : Color.difText2)
                            .padding(.horizontal, 8)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(thread.isSettled ? .accent : .neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(thread.isSettled ? L("Reopen thread as active", "重新标记为待处理会话") : L("Mark thread as settled", "将当前会话标记为已收尾"))

                        if !AppEnvironment.isAppStore && thread.origin != .subagent && !thread.isArchived {
                            AgentSessionShareToolbarButton(viewModel: viewModel, thread: thread, compact: false)
                        }

                        AgentThreadActionsMenu(viewModel: viewModel, thread: thread)
                    }

                    if let boardState = viewModel.effectiveSwarmBoardState(for: thread) {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                if !viewModel.isSwarmBoardDrawerPresented {
                                    showInspectorDrawer = false
                                }
                                viewModel.toggleSwarmBoardDrawer()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bubble.left.and.text.bubble.right.fill")
                                    .font(.ui(size: 10.5))
                                Text(L("Board", "论坛"))
                                    .font(.ui(size: 10.5, weight: .medium))
                                if !boardState.messages.isEmpty {
                                    Text("\(boardState.messages.count)")
                                        .font(.code(9.5, weight: .bold))
                                }
                            }
                            .foregroundStyle(viewModel.isSwarmBoardDrawerPresented ? Color.difAccent : Color.difText2)
                            .padding(.horizontal, 7)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(viewModel.isSwarmBoardDrawerPresented ? .accent : .neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Toggle Swarm Board Forum Drawer", "切换 Swarm Board 论坛抽屉"))
                    }

                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            if !showInspectorDrawer {
                                viewModel.isSwarmBoardDrawerPresented = false
                            }
                            showInspectorDrawer.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sidebar.right")
                                .font(.ui(size: 11))
                            if !changedFiles.isEmpty {
                                Text("\(changedFiles.count)")
                                    .font(.code(9.5, weight: .bold))
                            }
                        }
                        .foregroundStyle(showInspectorDrawer ? Color.difAccent : Color.difText2)
                        .padding(.horizontal, 7)
                        .frame(height: UI.s(22))
                        .liquidGlassControl(showInspectorDrawer ? .accent : .neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Toggle Session Changed Files Drawer", "切换会话改动文件抽屉"))

                    AgentTimelineStyleSwitcher()

                    AgentChatWidthSwitcher(
                        currentMode: viewModel.chatWidthMode,
                        onSelect: { mode in
                            viewModel.chatWidthMode = mode
                            viewModel.onChangeChatWidthMode?(mode)
                        }
                    )

                    AgentLayoutModeSwitcher(
                        currentMode: viewModel.layoutMode,
                        onSelect: { mode in
                            viewModel.layoutMode = mode
                            viewModel.onChangeLayoutMode?(mode)
                        }
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(WindowDragArea())
    }

    // MARK: - Right Collapsible Inspector Drawer

    private var rightInspectorDrawer: some View {
        let changedFiles = viewModel.activeThreadAggregatedChangedFiles
        let totalAdded = changedFiles.reduce(0) { $0 + $1.additions }
        let totalDeleted = changedFiles.reduce(0) { $0 + $1.deletions }

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Session Changes", "会话改动文件"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                if totalAdded > 0 {
                    Text("+\(totalAdded)")
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(Color.difAdded)
                }
                if totalDeleted > 0 {
                    Text("-\(totalDeleted)")
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(WindowDragArea())

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if changedFiles.isEmpty {
                EmptyListState(
                    symbol: "doc.badge.gearshape",
                    title: L("No File Changes Yet", "暂无文件改动"),
                    detail: L(
                        "Files modified by agent turns in this thread will appear here for quick diff review.",
                        "本会话各轮次修改过的文件将汇总在此，点击即可查看 Diff。"
                    )
                )
            } else {
                let previewStatusByPath = viewModel.selectedThread
                    .map { viewModel.changedFilesAIState(for: $0.id).hunkPreviewByPath } ?? [:]
                ScrollView {
                    AgentChangedFilesListView(
                        files: changedFiles,
                        previewStatusByPath: previewStatusByPath
                    ) { file in
                        let scope = TurnChangesScope(
                            title: L("Session Changes", "会话变更"),
                            files: changedFiles,
                            repoRootPath: viewModel.selectedThread?.worktreePath ?? viewModel.selectedThread?.repoRootPath
                        )
                        viewModel.onOpenTurnChangedFileDiff?(file, scope)
                    }
                    .padding(10)
                }
                .onAppear {
                    if let currentThread = viewModel.selectedThread {
                        viewModel.onChangedFilesPopoverOpened?(currentThread.id, changedFiles)
                    }
                }
                .onChange(of: viewModel.selectedThread?.id) { _, _ in
                    if let currentThread = viewModel.selectedThread, !changedFiles.isEmpty {
                        viewModel.onChangedFilesPopoverOpened?(currentThread.id, changedFiles)
                    }
                }
                .onChange(of: changedFiles) { _, updated in
                    if let currentThread = viewModel.selectedThread, !updated.isEmpty {
                        viewModel.onChangedFilesPopoverOpened?(currentThread.id, updated)
                    }
                }
            }
        }
    }
}
