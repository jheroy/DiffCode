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
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var sidebarWidth: Double = 272
    @State private var sidebarFilter: String = ""
    @State private var standaloneScopedProjectID: UUID? = nil
    @State private var collapsedProjectGroupIDs: Set<String> = []
    @State private var showSettledSection: Bool = false
    @State private var showInspectorDrawer: Bool = false
    @State private var showConnectSheet: Bool = false
    @State private var showSchedulesSkillsSheet: Bool = false
    @State private var schedulesInitialTab: SchedulesAndSkillsSheet.Tab = .schedules
    @State private var showChangedFilesPopover: Bool = false
    @State private var isSideChatCollapsed: Bool = false
    @State private var hoveredThreadID: UUID?

    private var thread: AgentThreadRecord? { viewModel.selectedThread }

    var body: some View {
        ZStack {
            Color(NSColor.dyn(0xECEFF5, 0x0B0C0F, lightAlpha: 0.52, darkAlpha: 0.64))
            WindowDragArea()

            HStack(spacing: 0) {
                leftSidebarColumn
                    .frame(width: sidebarWidth)
                    .islandCard(background: .difSidebar)

                ResizeHandle(width: $sidebarWidth, range: 240...360, islandGap: true)

                centerWorkspaceColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showInspectorDrawer {
                    Spacer().frame(width: IslandStyle.gap)
                    rightInspectorDrawer
                        .frame(width: 280)
                        .islandCard(background: .difSidebar)
                }
            }
            .padding(IslandStyle.outerPadding)
        }
        .frame(minWidth: 920, minHeight: 620)
        .ignoresSafeArea()
        .sheet(isPresented: $showConnectSheet) {
            ConnectPairingSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showSchedulesSkillsSheet) {
            SchedulesAndSkillsSheet(viewModel: viewModel, initialTab: schedulesInitialTab)
        }
        .sheet(item: $viewModel.pendingRollbackTurnTarget) { target in
            AlmaRollbackFilesSheet(
                turnNumber: target.turnNumber,
                files: target.turn.changedFiles,
                repoRootPath: target.repoRootPath,
                onOpenFileDiff: { file in
                    viewModel.onOpenTurnChangedFileDiff?(file)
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
        .onChange(of: viewModel.connectSheetToken) { _, _ in
            showConnectSheet = true
        }
        .onChange(of: viewModel.schedulesSheetToken) { _, _ in
            schedulesInitialTab = .schedules
            showSchedulesSkillsSheet = true
        }
        .onChange(of: viewModel.activeSideChatThreadID) { _, newValue in
            if newValue != nil {
                isSideChatCollapsed = false
            }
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
        return URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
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
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .glassRecessed(cornerRadius: 8)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    activeProjectThreadsSection

                    if !filteredSettledThreads.isEmpty {
                        settledThreadsSection
                    }
                }
                .padding(10)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            sidebarFooterBar
        }
    }

    private var newThreadHeaderMenu: some View {
        Menu {
            if viewModel.projectsSnapshot.isEmpty {
                Button {
                    viewModel.onCreateThread?(.chat)
                } label: {
                    Label(L("New Thread", "新建会话"), systemImage: "plus.bubble")
                }
            } else {
                Section(L("New Thread in Project", "在项目中新建会话")) {
                    ForEach(viewModel.projectsSnapshot) { project in
                        Menu {
                            Button {
                                createThread(in: project.id, createNewWorktree: false)
                            } label: {
                                Label(L("New Thread", "新建会话"), systemImage: "plus.bubble")
                            }

                            Button {
                                createThread(in: project.id, createNewWorktree: true)
                            } label: {
                                Label(L("New Worktree Thread", "新建 Worktree 会话"), systemImage: "arrow.triangle.branch")
                            }
                        } label: {
                            Label(
                                project.isWorktree && !project.branch.isEmpty
                                    ? "\(project.name) (\(project.branch))"
                                    : project.name,
                                systemImage: project.isWorktree ? "arrow.triangle.branch" : "folder"
                            )
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText2)
                .frame(width: UI.s(24), height: UI.s(24))
                .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("New Thread", "新建会话"))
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

            if groups.isEmpty {
                Text(L("No active threads", "暂无待处理会话"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            } else {
                ForEach(groups) { group in
                    let isCollapsed = !isFiltering && collapsedProjectGroupIDs.contains(group.id)
                    VStack(alignment: .leading, spacing: 3) {
                        activeProjectGroupHeader(group, isCollapsed: isCollapsed)

                        if !isCollapsed {
                            ForEach(group.threads) { item in
                                threadSidebarRow(item, settled: false)
                                    .padding(.leading, 12)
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
                withAnimation(.snappy(duration: 0.16)) {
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
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.ui(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 10)

                    Image(systemName: group.project == nil ? "tray" : "folder.fill")
                        .font(.ui(size: 11))
                        .foregroundStyle(isLocallyScoped ? Color.difAccent : Color.difText2)

                    Text(group.title)
                        .font(.ui(size: 11.5, weight: isLocallyScoped ? .semibold : .medium))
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

            if let project = group.project {
                Menu {
                    Button {
                        createThread(in: project.id, createNewWorktree: false)
                    } label: {
                        Label(L("New Thread", "新建会话"), systemImage: "plus.bubble")
                    }

                    Button {
                        createThread(in: project.id, createNewWorktree: true)
                    } label: {
                        Label(L("New Worktree Thread", "新建 Worktree 会话"), systemImage: "arrow.triangle.branch")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L("New Thread / Worktree Thread", "新建会话 / Worktree 会话"))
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
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    showSettledSection.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showSettledSection ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 9, weight: .bold))
                        .foregroundStyle(Color.difText3)
                    SectionLabel(text: L("Settled (\(filteredSettledThreads.count))", "已沉淀 (\(filteredSettledThreads.count))"))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showSettledSection {
                ForEach(filteredSettledThreads) { item in
                    threadSidebarRow(item, settled: true)
                }
            }
        }
    }

    private func threadSidebarRow(_ item: AgentThreadRecord, settled: Bool) -> some View {
        let isSelected = item.id == thread?.id
        let isHovering = hoveredThreadID == item.id

        return HStack(spacing: 6) {
            Button {
                viewModel.selectedThreadID = item.id
                viewModel.onSelectThread?(item.id)
            } label: {
                HStack(spacing: 6) {
                    if item.isRunning {
                        AlmaWorkingDotGrid()
                    } else if item.hasUnread {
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
                        Text(item.title)
                            .font(.ui(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(settled && !isSelected ? Color.difText2 : Color.difText)
                            .lineLimit(1)
                            .truncationMode(.tail)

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
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovering || isSelected {
                Button {
                    viewModel.onSetThreadSettled?(item.id, !settled)
                } label: {
                    Image(systemName: settled ? "arrow.uturn.backward.circle" : "checkmark.circle")
                        .font(.ui(size: 11))
                        .foregroundStyle(settled ? Color.difText2 : Color.difAdded)
                }
                .buttonStyle(.plain)
                .help(settled ? L("Reopen as Active", "重新标记为待处理") : L("Settle Thread", "标记为已沉淀"))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.difSelection.opacity(0.65) : (isHovering ? Color.difHover : Color.clear))
        )
        .onHover { hovering in
            hoveredThreadID = hovering ? item.id : (hoveredThreadID == item.id ? nil : hoveredThreadID)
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

            Spacer()

            Button {
                if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                    onOpenSettingsTab("agent")
                } else {
                    schedulesInitialTab = .schedules
                    showSchedulesSkillsSheet = true
                }
            } label: {
                Image(systemName: "calendar.badge.clock")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)
            }
            .buttonStyle(.plain)
            .help(L("Schedules, Skills, Personas & Permissions", "定时任务、Skills、人设与权限"))

            Button {
                if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                    onOpenSettingsTab("agent")
                } else {
                    showConnectSheet = true
                }
            } label: {
                Image(systemName: "qrcode")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(viewModel.isConnectRunning ? Color.difAccent : Color.difText2)
            }
            .buttonStyle(.plain)
            .help(L("T3 Connect Pairing & Notifications", "T3 Connect 配对与通知"))

            if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                Button {
                    onOpenSettingsTab("providers")
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText2)
                }
                .buttonStyle(.plain)
                .help(L("Providers & Model Instances Settings", "Providers 与模型实例设置"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Center Column (Header + Timeline + SideChat + Composer)

    private var centerWorkspaceColumn: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 680
            let hasSideChat = viewModel.activeSideChatThread != nil

            if hasSideChat && isWide {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        centerHeaderBar
                        Rectangle().fill(Color.difHairline).frame(height: 1)
                        centerMainThreadStack
                    }
                    .islandCard(background: .difWindow)

                    Spacer().frame(width: IslandStyle.gap)

                    if let sideThread = viewModel.activeSideChatThread {
                        AgentSideChatDrawer(
                            viewModel: viewModel,
                            sideThread: sideThread,
                            isCompact: false,
                            isCollapsed: $isSideChatCollapsed,
                            isStandaloneIsland: true
                        )
                        .frame(width: min(380, max(280, geo.size.width * 0.38)))
                        .islandCard(background: .difPanel)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    centerHeaderBar
                    Rectangle().fill(Color.difHairline).frame(height: 1)
                    centerMainThreadStack

                    if let sideThread = viewModel.activeSideChatThread {
                        Rectangle().fill(Color.difHairline).frame(height: 1)
                        AgentSideChatDrawer(
                            viewModel: viewModel,
                            sideThread: sideThread,
                            isCompact: true,
                            isCollapsed: $isSideChatCollapsed
                        )
                        .frame(height: isSideChatCollapsed ? 38 : min(320, max(210, geo.size.height * 0.44)))
                    }
                }
                .islandCard(background: .difWindow)
            }
        }
    }

    private var centerMainThreadStack: some View {
        VStack(spacing: 0) {
            AgentTimelineScrollView(viewModel: viewModel, thread: thread)

            if let thread, !thread.queuedMessages.isEmpty {
                Rectangle().fill(Color.difHairline).frame(height: 1)
                AgentQueuedMessagesStrip(viewModel: viewModel, thread: thread)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            AgentComposerPanel(
                viewModel: viewModel,
                thread: thread,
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

    private var centerHeaderBar: some View {
        let changedFiles = viewModel.activeThreadAggregatedChangedFiles
        return HStack(spacing: 6) {
            if thread?.isRunning == true {
                AlmaWorkingDotGrid()
            } else {
                Image(systemName: thread?.isSettled == true ? "checkmark.circle.fill" : "sparkles")
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(thread?.isSettled == true ? Color.difAdded : Color.difAccent)
            }

            Text(thread?.title ?? L("New Agent Thread", "新建 Agent 会话"))
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .truncationMode(.middle)

            if let branch = activeContextLabel {
                HStack(spacing: 3.5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.ui(size: 9.5, weight: .semibold))
                    Text(branch)
                        .font(.code(10))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 7)
                .frame(height: UI.s(22))
                .background(Capsule().fill(Color.difChip))
            }

            if !changedFiles.isEmpty {
                AgentChangedFilesPopoverButton(
                    files: changedFiles,
                    isPresented: $showChangedFilesPopover,
                    onOpenDiff: { file in
                        viewModel.onOpenTurnChangedFileDiff?(file)
                    }
                )
            }

            Spacer(minLength: 6)

            if let thread {
                Button {
                    viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: thread.isSettled ? "checkmark.circle.fill" : "tray.and.arrow.down")
                            .font(.ui(size: 10.5))
                        Text(thread.isSettled ? L("Settled", "已沉淀") : L("Settle", "沉淀"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(thread.isSettled ? Color.difAdded : Color.difText2)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(thread.isSettled ? .accent : .neutral, in: Capsule())
                }
                .buttonStyle(.plain)

                AgentThreadActionsMenu(viewModel: viewModel, thread: thread)
            }

            Button {
                withAnimation(.snappy(duration: 0.18)) {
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
            .help(L("Toggle Session Changed Files Drawer", "切换会话改动文件抽屉"))

            AgentLayoutModeSwitcher(
                currentMode: viewModel.layoutMode,
                onSelect: { mode in
                    viewModel.layoutMode = mode
                    viewModel.onChangeLayoutMode?(mode)
                }
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(WindowDragArea())
    }

    private var activeContextLabel: String? {
        if let branch = viewModel.activeBranchName, !branch.isEmpty {
            return branch
        }
        if let path = thread?.worktreePath ?? viewModel.activeWorktreePath, !path.isEmpty {
            return (path as NSString).lastPathComponent
        }
        return nil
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
                ScrollView {
                    AgentChangedFilesListView(files: changedFiles) { file in
                        viewModel.onOpenTurnChangedFileDiff?(file)
                    }
                    .padding(10)
                }
            }
        }
    }
}
