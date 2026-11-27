import SwiftUI

/// Middle-column panel for `ProjectTab.threads`: project-scoped Agent threads grouped into Pinned, Active, and Settled.
struct ProjectThreadsPanel: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    @State private var includeLinkedWorktrees = false
    @State private var showSettledSection = false
    @State private var hoveredThreadID: UUID?

    private var repoRootPath: String? {
        project.worktreeOf.flatMap { store.project($0)?.url.path } ?? project.url.path
    }

    private var scopedThreads: [AgentThreadRecord] {
        store.agentWorkspace.threads(
            forProjectID: project.id,
            projectPath: project.url.path,
            repoRootPath: repoRootPath,
            includeLinkedWorktrees: includeLinkedWorktrees
        )
    }

    private var pinnedThreads: [AgentThreadRecord] {
        scopedThreads.filter(\.isPinned)
    }

    private var activeThreads: [AgentThreadRecord] {
        scopedThreads.filter { !$0.isPinned && !$0.isSettled }
    }

    private var settledThreads: [AgentThreadRecord] {
        scopedThreads.filter { !$0.isPinned && $0.isSettled }
    }

    var body: some View {
        VStack(spacing: 0) {
            ProjectTabsHeader(project: project)
            if AppEnvironment.isAppStore {
                EmptyListState(
                    symbol: "bubble.left.and.sparkles",
                    title: L("Unavailable in App Store Edition", "App Store 沙盒版暂不支持"),
                    detail: L(
                        "The Mac App Store sandbox cannot invoke local AI agent CLIs.",
                        "App Store 沙盒版暂不支持调用本地 AI Agent 命令。"
                    )
                )
            } else {
                toolbarStrip
                Rectangle().fill(Color.difHairline).frame(height: 1)

                if scopedThreads.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if !pinnedThreads.isEmpty {
                                threadSection(
                                    title: L("Pinned", "置顶"),
                                    items: pinnedThreads,
                                    settled: false
                                )
                            }

                            threadSection(
                                title: L("Active (\(activeThreads.count))", "待处理 (\(activeThreads.count))"),
                                items: activeThreads,
                                settled: false,
                                emptyMessage: L("No active threads", "暂无待处理会话")
                            )

                            if !settledThreads.isEmpty {
                                collapsibleSettledSection
                            }
                        }
                        .padding(10)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .islandCard(background: .difPanel)
        .onAppear {
            if !AppEnvironment.isAppStore {
                store.startAgentServicesIfNeeded()
            }
        }
    }

    // MARK: - Controls

    private var toolbarStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    store.createAgentThread(in: project, createNewWorktree: false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.bubble")
                            .font(.ui(size: 10.5, weight: .semibold))
                        Text(L("New Thread", "新建会话"))
                            .font(.ui(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(24))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    store.createAgentThread(in: project, createNewWorktree: true)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.ui(size: 10.5, weight: .semibold))
                        Text(L("New Worktree Thread", "新建 Worktree 会话"))
                            .font(.ui(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color.difText)
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(24))
                    .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(project.needsAccess || store.gitMissing)

                Spacer(minLength: 0)
            }

            GlassTextSegmentedPicker(
                options: [
                    (false, project.worktreeOf != nil
                        ? L("Current Worktree", "当前 Worktree")
                        : L("Current Project", "当前项目")),
                    (true, L("Include Linked Worktrees", "包含关联 Worktree")),
                ],
                selection: $includeLinkedWorktrees,
                equalWidth: true,
                fontSize: 10.5,
                horizontalPadding: 7,
                verticalPadding: 3
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            EmptyListState(
                symbol: "bubble.left.and.sparkles",
                title: L("No Agent Threads Yet", "暂无 Agent 会话"),
                detail: L(
                    "Start a thread in this repository or spin up an isolated worktree thread to work in parallel.",
                    "可在当前仓库直接启动会话，或创建隔离 Worktree 并行推进任务。"
                )
            )
            Spacer()
        }
    }

    // MARK: - Grouped Sections

    private func threadSection(
        title: String,
        items: [AgentThreadRecord],
        settled: Bool,
        emptyMessage: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionLabel(text: title)
                .padding(.horizontal, 4)

            if items.isEmpty, let emptyMessage {
                Text(emptyMessage)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            } else {
                ForEach(items) { item in
                    threadRow(item, settled: item.isSettled || settled)
                }
            }
        }
    }

    private var collapsibleSettledSection: some View {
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
                    SectionLabel(text: L("Settled (\(settledThreads.count))", "已沉淀 (\(settledThreads.count))"))
                    Spacer()
                }
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showSettledSection {
                ForEach(settledThreads) { item in
                    threadRow(item, settled: true)
                }
            }
        }
    }

    private func threadRow(_ item: AgentThreadRecord, settled: Bool) -> some View {
        let isSelected = store.agentWorkspace.selectedThreadID == item.id && store.agentPaneVisible
        let isHovering = hoveredThreadID == item.id
        let isWaiting = item.latestTurnStatus == .waitingApproval

        return HStack(spacing: 7) {
            Button {
                store.agentWorkspace.selectedThreadID = item.id
                store.agentWorkspace.onSelectThread?(item.id)
                store.openAgentWorkspace(autoCollapseListIfNeeded: false)
            } label: {
                HStack(spacing: 7) {
                    if item.isRunning {
                        AlmaWorkingDotGrid()
                    } else if isWaiting {
                        Image(systemName: "hand.raised.fill")
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.orange)
                    } else if item.hasUnread {
                        Circle()
                            .fill(Color.difAccent)
                            .frame(width: 7, height: 7)
                    } else if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.ui(size: 10))
                            .foregroundStyle(Color.difAccent)
                    } else {
                        Image(systemName: settled ? "checkmark.circle.fill" : "bubble.left")
                            .font(.ui(size: 10.5))
                            .foregroundStyle(settled ? Color.difAdded : Color.difText3)
                    }

                    VStack(alignment: .leading, spacing: 2.5) {
                        Text(item.title)
                            .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(settled && !isSelected ? Color.difText2 : Color.difText)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        HStack(spacing: 5) {
                            if let wt = item.worktreePath, !wt.isEmpty {
                                HStack(spacing: 2.5) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.ui(size: 8.5))
                                    Text((wt as NSString).lastPathComponent)
                                        .font(.code(9.5))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.difSelection.opacity(0.45)))
                            }

                            if !item.turns.isEmpty {
                                Text(L("\(item.turns.count)t", "\(item.turns.count)轮"))
                                    .font(.code(9.5))
                                    .foregroundStyle(Color.difText3)
                            }

                            Text(item.updatedAt.formatted(.relative(presentation: .named)))
                                .font(.ui(size: 10))
                                .foregroundStyle(Color.difText3)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovering || isSelected || settled {
                Button {
                    store.agentWorkspace.onSetThreadSettled?(item.id, !settled)
                } label: {
                    Image(systemName: settled ? "arrow.uturn.backward.circle" : "checkmark.circle")
                        .font(.ui(size: 12))
                        .foregroundStyle(settled ? Color.difText2 : Color.difAdded)
                }
                .buttonStyle(.plain)
                .help(settled ? L("Reopen as Active", "重新标记为待处理") : L("Settle Thread", "标记为已沉淀"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.difSelection.opacity(0.7) : (isHovering ? Color.difHover : Color.difWindow.opacity(0.42)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? Color.difAccent.opacity(0.35) : Color.difHairline.opacity(0.5), lineWidth: 0.75)
        )
        .onHover { hovering in
            hoveredThreadID = hovering ? item.id : (hoveredThreadID == item.id ? nil : hoveredThreadID)
        }
        .contextMenu {
            Button {
                store.agentWorkspace.onPinThread?(item.id, !item.isPinned)
            } label: {
                Label(
                    item.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"),
                    systemImage: item.isPinned ? "pin.slash" : "pin"
                )
            }

            Button {
                store.agentWorkspace.onSetThreadSettled?(item.id, !settled)
            } label: {
                Label(
                    settled ? L("Reopen as Active", "重新标记为待处理") : L("Mark Settled", "标记为已沉淀"),
                    systemImage: settled ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }

            Button {
                store.agentWorkspace.onForkThread?(item.id)
                store.openAgentWorkspace(autoCollapseListIfNeeded: false)
            } label: {
                Label(L("Fork Thread", "分支会话"), systemImage: "arrow.branch")
            }

            Button {
                store.agentWorkspace.onArchiveThread?(item.id, !item.isArchived)
            } label: {
                Label(
                    item.isArchived ? L("Unarchive", "取消归档") : L("Archive Thread", "归档会话"),
                    systemImage: "archivebox"
                )
            }

            Divider()

            Button(role: .destructive) {
                store.agentWorkspace.onDeleteThread?(item.id)
            } label: {
                Label(L("Delete Thread", "删除会话"), systemImage: "trash")
            }
        }
    }
}
