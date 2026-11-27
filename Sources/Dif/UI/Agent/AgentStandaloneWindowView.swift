import SwiftUI

/// Detached 3-column desktop Agent Workspace window modeled after t3code:
/// Left resizable navigation (Projects/Worktrees + Unsettled/Settled threads),
/// Center conversation + Side Chat split + composer, and optional Right changed-files inspector drawer.
struct AgentStandaloneWindowView: View {
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var sidebarWidth: CGFloat = 272
    @State private var dragStartSidebarWidth: CGFloat? = nil
    @State private var sidebarFilter: String = ""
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
        HStack(spacing: 0) {
            leftSidebarColumn
                .frame(width: sidebarWidth)

            sidebarResizeHandle

            centerWorkspaceColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showInspectorDrawer {
                Rectangle().fill(Color.difHairline).frame(width: 1)
                rightInspectorDrawer
                    .frame(width: 280)
            }
        }
        .frame(minWidth: 920, minHeight: 620)
        .background(Color.difWindow)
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
    }

    // MARK: - Left Column (Projects & Threads)

    private var leftSidebarColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Agent Workspace", "Agent 工作台"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                Button {
                    viewModel.onCreateThread?(.chat)
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("New Thread", "新建会话"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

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
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !filteredProjects.isEmpty {
                        projectsSection
                    }

                    unsettledThreadsSection

                    if !filteredSettledThreads.isEmpty {
                        settledThreadsSection
                    }
                }
                .padding(10)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            sidebarFooterBar
        }
        .background(Color.difSidebar)
    }

    private var sidebarResizeHandle: some View {
        Rectangle()
            .fill(Color.difHairline)
            .frame(width: 1)
            .overlay(
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            NSCursor.resizeLeftRight.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                if dragStartSidebarWidth == nil {
                                    dragStartSidebarWidth = sidebarWidth
                                }
                                let base = dragStartSidebarWidth ?? sidebarWidth
                                sidebarWidth = min(320, max(240, base + value.translation.width))
                            }
                            .onEnded { _ in
                                dragStartSidebarWidth = nil
                            }
                    )
            )
    }

    private var filteredProjects: [WorkspaceProjectItem] {
        guard !sidebarFilter.isEmpty else { return viewModel.projectsSnapshot }
        return viewModel.projectsSnapshot.filter {
            $0.name.localizedCaseInsensitiveContains(sidebarFilter)
                || $0.branch.localizedCaseInsensitiveContains(sidebarFilter)
                || $0.path.localizedCaseInsensitiveContains(sidebarFilter)
        }
    }

    private var projectsSection: some View {
        let items = filteredProjects
        let itemIDs = Set(items.map(\.id))
        let roots = items.filter { $0.parentID == nil || !itemIDs.contains($0.parentID!) }

        return VStack(alignment: .leading, spacing: 5) {
            SectionLabel(text: L("Projects & Worktrees", "项目与 Worktree"))

            ForEach(roots) { root in
                projectRow(root, isChildWorktree: root.isWorktree)
                let worktrees = items.filter { $0.parentID == root.id }
                ForEach(worktrees) { worktree in
                    projectRow(worktree, isChildWorktree: true)
                }
            }
        }
    }

    private func projectRow(_ project: WorkspaceProjectItem, isChildWorktree: Bool) -> some View {
        let isActive = viewModel.activeProjectID == project.id
        return HStack(spacing: 6) {
            Button {
                viewModel.activeProjectID = project.id
                viewModel.onSelectProject?(project.id)
            } label: {
                HStack(spacing: 6) {
                    if isChildWorktree {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(isActive ? Color.difAccent : Color.difText3)
                            .padding(.leading, 10)
                    } else {
                        Image(systemName: "folder.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(isActive ? Color.difAccent : Color.difText2)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(project.name)
                            .font(.ui(size: 11.5, weight: isActive ? .semibold : .medium))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                        if !project.branch.isEmpty {
                            Text(project.branch)
                                .font(.code(9.5))
                                .foregroundStyle(Color.difText3)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if project.changesCount > 0 {
                        Text("\(project.changesCount)")
                            .font(.code(9.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    viewModel.activeProjectID = project.id
                    viewModel.onSelectProject?(project.id)
                    viewModel.onCreateThread?(.chat)
                } label: {
                    Label(L("New Thread", "新建会话"), systemImage: "plus.bubble")
                }

                Button {
                    viewModel.onCreateWorktreeAndThread?(project.id)
                } label: {
                    Label(L("New Worktree Thread", "新建 Worktree 会话"), systemImage: "arrow.triangle.branch")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.ui(size: 10, weight: .bold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(L("New Thread / Worktree Thread", "新建会话 / Worktree 会话"))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isActive ? Color.difSelection.opacity(0.65) : Color.clear)
        )
    }

    private var filteredUnsettledThreads: [AgentThreadRecord] {
        filterThreads(viewModel.unsettledThreads)
    }

    private var filteredSettledThreads: [AgentThreadRecord] {
        filterThreads(viewModel.settledThreads)
    }

    private func filterThreads(_ source: [AgentThreadRecord]) -> [AgentThreadRecord] {
        guard !sidebarFilter.isEmpty else { return source }
        return source.filter {
            $0.title.localizedCaseInsensitiveContains(sidebarFilter)
                || ($0.worktreePath?.localizedCaseInsensitiveContains(sidebarFilter) ?? false)
        }
    }

    private var unsettledThreadsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                SectionLabel(text: L("Unsettled (\(filteredUnsettledThreads.count))", "待处理 (\(filteredUnsettledThreads.count))"))
                Spacer()
            }

            if filteredUnsettledThreads.isEmpty {
                Text(L("No active threads", "暂无待处理会话"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            } else {
                ForEach(filteredUnsettledThreads) { item in
                    threadSidebarRow(item, settled: false)
                }
            }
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
                schedulesInitialTab = .schedules
                showSchedulesSkillsSheet = true
            } label: {
                Image(systemName: "calendar.badge.clock")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)
            }
            .buttonStyle(.plain)
            .help(L("Schedules, Skills, Personas & Permissions", "定时任务、Skills、人设与权限"))

            Button {
                showConnectSheet = true
            } label: {
                Image(systemName: "qrcode")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(viewModel.isConnectRunning ? Color.difAccent : Color.difText2)
            }
            .buttonStyle(.plain)
            .help(L("T3 Connect Pairing & Notifications", "T3 Connect 配对与通知"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Center Column (Header + Timeline + SideChat + Composer)

    private var centerWorkspaceColumn: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 680
            let hasSideChat = viewModel.activeSideChatThread != nil

            VStack(spacing: 0) {
                centerHeaderBar
                Rectangle().fill(Color.difHairline).frame(height: 1)

                if hasSideChat && isWide {
                    HStack(spacing: 0) {
                        centerMainThreadStack
                        Rectangle().fill(Color.difHairline).frame(width: 1)
                        if let sideThread = viewModel.activeSideChatThread {
                            AgentSideChatDrawer(
                                viewModel: viewModel,
                                sideThread: sideThread,
                                isCompact: false,
                                isCollapsed: $isSideChatCollapsed
                            )
                            .frame(width: min(380, max(280, geo.size.width * 0.38)))
                        }
                    }
                } else {
                    VStack(spacing: 0) {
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
                }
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
                    schedulesInitialTab = .personas
                    showSchedulesSkillsSheet = true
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
        .background(Color.difSidebar)
    }
}
