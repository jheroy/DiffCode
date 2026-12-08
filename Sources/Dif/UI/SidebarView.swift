import SwiftUI
import UniformTypeIdentifiers

enum SidebarThreadDragPayload {
    static let prefix = "diffcode-threads:"

    static func encode(_ threadIDs: [UUID]) -> String {
        prefix + threadIDs.map(\.uuidString).joined(separator: ",")
    }

    static func decode(_ raw: String) -> [UUID]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let body = trimmed.dropFirst(prefix.count)
        let ids = body.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
        return ids.isEmpty ? nil : ids
    }

    @MainActor
    static func extractThreadIDs(from providers: [NSItemProvider]) async -> [UUID] {
        var collected: [UUID] = []
        var seen: Set<UUID> = []
        for provider in providers {
            let text: String? = await withCheckedContinuation { continuation in
                if provider.canLoadObject(ofClass: NSString.self) {
                    _ = provider.loadObject(ofClass: NSString.self) { item, _ in
                        continuation.resume(returning: item as? String)
                    }
                } else {
                    continuation.resume(returning: nil)
                }
            }
            if let text, let ids = decode(text) {
                for id in ids where seen.insert(id).inserted {
                    collected.append(id)
                }
            }
        }
        return collected
    }
}

/// Left column: the projects (with nested active Agent threads in Direct edition), and in Direct edition
/// a resizable bottom island for settled threads above the sidebar footer.
struct SidebarView: View {
    @Environment(AppStore.self) private var store
    /// The projects' height when a drag of the divider under them began.
    @State private var dragStart: CGFloat?
    @State private var topChromeHeight: CGFloat = 60
    @State private var footerHeight: CGFloat = 35
    @State private var unlinkedGroupCollapsed = false
    @State private var unlinkedDropTargeted = false

    var body: some View {
        let rows = store.projectRows
        let activeByProject = AppEnvironment.isAppStore
            ? [UUID: [SidebarThreadSummary]]()
            : Self.activeThreadSummariesByProjectID(projects: store.projects, threads: store.agentWorkspace.sidebarActiveThreads)
        let unlinkedActive = AppEnvironment.isAppStore
            ? [SidebarThreadSummary]()
            : Self.unlinkedActiveThreadSummaries(projects: store.projects, threads: store.agentWorkspace.sidebarActiveThreads)
        let draftsByProject = AppEnvironment.isAppStore
            ? [UUID: [AgentDraftThread]]()
            : Self.draftsByProjectID(projects: store.projects, drafts: store.agentWorkspace.visibleDraftThreads)
        let unlinkedDrafts = AppEnvironment.isAppStore
            ? [AgentDraftThread]()
            : Self.unlinkedDrafts(projects: store.projects, drafts: store.agentWorkspace.visibleDraftThreads)
        let activeThreadCount = rows.reduce(0) {
            let pid = store.projects[$1.index].id
            return $0 + (activeByProject[pid]?.count ?? 0) + (draftsByProject[pid]?.count ?? 0)
        } + unlinkedActive.count + unlinkedDrafts.count
        let showSettledIsland = !AppEnvironment.isAppStore
            && (!store.projects.isEmpty || !unlinkedActive.isEmpty || !unlinkedDrafts.isEmpty || !store.agentWorkspace.sidebarSettledThreads.isEmpty)
            && !store.gitMissing
            && !(store.currentProject?.needsAccess ?? false)

        GeometryReader { proxy in
            if showSettledIsland {
                let room = max(0, proxy.size.height - topChromeHeight - footerHeight)
                // Projects + nested active threads take the room they need up to a balanced cap;
                // once the divider has been dragged, respect that height while leaving room for the settled island.
                let height = Self.projectsHeight(
                    count: rows.count + ((unlinkedActive.isEmpty && unlinkedDrafts.isEmpty) ? 0 : 1),
                    available: proxy.size.height,
                    chosen: store.settings.projectsHeight,
                    room: room,
                    dividerHeight: IslandStyle.gap,
                    activeThreadCount: activeThreadCount
                )
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        projectsHeader
                            .background(heightReader { value in
                                if abs(topChromeHeight - value) > 0.5 { topChromeHeight = value }
                            })
                        projects(
                            rows: rows,
                            activeByProject: activeByProject,
                            draftsByProject: draftsByProject,
                            unlinkedActiveThreads: unlinkedActive,
                            unlinkedDrafts: unlinkedDrafts
                        )
                            .frame(height: height)
                    }
                    .islandCard(background: .difSidebar)

                    DividerGrip(axis: .rows, islandGap: true, onDrag: { translation in
                        guard let translation else {
                            dragStart = nil
                            store.settings.save()
                            return
                        }
                        let start = dragStart ?? height
                        if dragStart == nil { dragStart = height }
                        store.settings.projectsHeight = Self.clampedChoice(start + translation, room: room, dividerHeight: IslandStyle.gap)
                    }, onDoubleClick: {
                        // Back to the height that follows the number of projects and active threads.
                        store.settings.projectsHeight = nil
                        store.settings.save()
                    })

                    VStack(spacing: 0) {
                        SidebarSettledThreadsPanel()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        sidebarFooter
                            .background(heightReader { value in
                                if abs(footerHeight - value) > 0.5 { footerHeight = value }
                            })
                    }
                    .islandCard(background: .difSidebar)
                }
            } else {
                VStack(spacing: 0) {
                    projectsHeader
                    projects(
                        rows: rows,
                        activeByProject: activeByProject,
                        draftsByProject: draftsByProject,
                        unlinkedActiveThreads: unlinkedActive,
                        unlinkedDrafts: unlinkedDrafts
                    )
                        .frame(maxHeight: .infinity)
                    sidebarFooter
                }
                .islandCard(background: .difSidebar)
            }
        }
    }

    private var projectsHeader: some View {
        VStack(spacing: 0) {
            // Clear space for the traffic lights (offset by the outer island frame padding); still draggable.
            WindowDragArea().frame(height: store.isFullScreen ? 10 : max(26, store.titlebarHeight - IslandStyle.outerPadding))

            HStack {
                SectionLabel(text: L("Projects", "项目"))
                Spacer()
                IconButton(
                    symbol: "plus",
                    help: AppEnvironment.isAppStore ? L("Add Project (⌘N)", "添加项目 (⌘N)") : L("Add Project", "添加项目"),
                    size: 12
                ) { store.presentAddProject() }
                    .titlebarClickGuard(horizontalOutset: 4)
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.bottom, 4)
        }
    }

    private var sidebarFooter: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.5)
            SidebarFooter()
        }
    }

    private func heightReader(_ onChange: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { geo in
            Color.clear.onChange(of: geo.size.height, initial: true) { _, value in
                onChange(value)
            }
        }
    }

    private func projects(
        rows: [ProjectTree.Row],
        activeByProject: [UUID: [SidebarThreadSummary]],
        draftsByProject: [UUID: [AgentDraftThread]],
        unlinkedActiveThreads: [SidebarThreadSummary],
        unlinkedDrafts: [AgentDraftThread]
    ) -> some View {
        ScrollView {
            // Use eager VStack rather than LazyVStack so nested active-thread rows always re-render
            // immediately when a thread's generated title or state mutates.
            VStack(spacing: Self.rowSpacing) {
                let rowItems = rows.map { ProjectRowItem(project: store.projects[$0.index], row: $0) }
                // Every project/worktree shows an expand/collapse arrow so tree stems stay visually uniform.
                let nested = !rowItems.isEmpty
                ForEach(Array(rowItems.enumerated()), id: \.element.id) { idx, item in
                    let (project, row) = (item.project, item.row)
                    let isCollapsed = store.collapsedProjects.contains(project.url.path)
                    let hasCollapsible = Self.rowHasCollapsibleContent(
                        item: item,
                        allRows: rows,
                        projects: store.projects,
                        activeByProject: activeByProject,
                        draftsByProject: draftsByProject
                    )
                    let projectDrafts = AppEnvironment.isAppStore ? [] : (draftsByProject[project.id] ?? [])
                    let projectThreads = AppEnvironment.isAppStore ? [] : (activeByProject[project.id] ?? [])
                    let totalDirectSessions = projectDrafts.count + projectThreads.count
                    let hasChildWorktrees = project.worktreeOf == nil && rowItems.dropFirst(idx + 1).contains { next in
                        next.project.worktreeOf == project.id
                    }
                    let hasFollowingSameParentWorktree = project.worktreeOf != nil && rowItems.dropFirst(idx + 1).contains { next in
                        next.project.worktreeOf == project.worktreeOf
                    }
                    let continuingTrunkOwnerDepth: Int? = {
                        if project.worktreeOf == nil {
                            return hasChildWorktrees ? row.depth : nil
                        }
                        return hasFollowingSameParentWorktree ? max(0, row.depth - 1) : nil
                    }()

                    ProjectRow(
                        project: project,
                        isSelected: project.id == store.selectedProjectID,
                        depth: row.depth,
                        hasChildren: hasCollapsible,
                        nested: nested,
                        parent: row.parent.map { store.projects[$0] },
                        hasChildWorktrees: hasChildWorktrees,
                        hasFollowingSiblingWorktree: hasFollowingSameParentWorktree,
                        directSessionCount: totalDirectSessions
                    )
                    .frame(height: Self.rowHeight)
                    .transition(.opacity.combined(with: .move(edge: .top)))

                    if !projectDrafts.isEmpty || !projectThreads.isEmpty {
                        AlmaCollapsibleContent(isExpanded: !isCollapsed) {
                            VStack(spacing: Self.rowSpacing) {
                                ForEach(projectDrafts) { draft in
                                    SidebarDraftThreadRow(
                                        project: project,
                                        draft: draft,
                                        depth: row.depth,
                                        isWorktreeOwner: project.worktreeOf != nil,
                                        continuingWorktreeTrunkOwnerDepth: continuingTrunkOwnerDepth,
                                        isSelected: store.agentWorkspace.activeDraftID == draft.id
                                    )
                                    .frame(height: Self.threadRowHeight)
                                }

                                ForEach(projectThreads) { thread in
                                    SidebarActiveThreadRow(
                                        project: project,
                                        thread: thread,
                                        depth: row.depth,
                                        isWorktreeOwner: project.worktreeOf != nil,
                                        continuingWorktreeTrunkOwnerDepth: continuingTrunkOwnerDepth,
                                        isSelected: store.agentWorkspace.selectedThreadID == thread.id
                                            && store.agentWorkspace.activeDraftID == nil
                                    )
                                    .frame(height: Self.threadRowHeight)
                                }
                            }
                        }
                    }
                }

                if !AppEnvironment.isAppStore && (!unlinkedDrafts.isEmpty || !unlinkedActiveThreads.isEmpty) {
                    unlinkedGroupHeader(count: unlinkedDrafts.count + unlinkedActiveThreads.count)
                        .frame(height: UI.s(30))

                    AlmaCollapsibleContent(isExpanded: !unlinkedGroupCollapsed) {
                        VStack(spacing: Self.rowSpacing) {
                            ForEach(unlinkedDrafts) { draft in
                                SidebarDraftThreadRow(
                                    project: nil,
                                    draft: draft,
                                    depth: 0,
                                    isSelected: store.agentWorkspace.activeDraftID == draft.id
                                )
                                .frame(height: Self.threadRowHeight)
                            }

                            ForEach(unlinkedActiveThreads) { thread in
                                SidebarActiveThreadRow(
                                    project: nil,
                                    thread: thread,
                                    depth: 0,
                                    isSelected: store.agentWorkspace.selectedThreadID == thread.id
                                        && store.agentWorkspace.activeDraftID == nil
                                )
                                .frame(height: Self.threadRowHeight)
                            }
                        }
                    }
                }
            }
            .animation(.almaDisclosureSpring, value: store.collapsedProjects)
            .animation(.almaDisclosureSpring, value: rows.map(\.index))
            .padding(.horizontal, 8)
            .padding(.bottom, Self.bottomPadding)
        }
    }

    private func unlinkedGroupHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.almaDisclosureSpring) {
                    unlinkedGroupCollapsed.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.ui(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .rotationEffect(.degrees(unlinkedGroupCollapsed ? 0 : 90))
                        .frame(width: UI.s(12))

                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(16))

                    Text(L("No Project", "无项目会话"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text("\(count)")
                        .font(.ui(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.difText.opacity(0.08)))
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                store.openNewNoProjectAgentDraft(
                    selectProjectInMainWindow: store.settings.agentLayoutMode != .detachedWindow
                )
            } label: {
                Image(systemName: "plus")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(20), height: UI.s(20))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .difHelp(L("New General Chat (No Project)", "无项目新建自由对话"))
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(unlinkedDropTargeted ? Color.difAccent.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(unlinkedDropTargeted ? Color.difAccent : Color.clear, lineWidth: 1.5)
        )
        .onDrop(of: [UTType.utf8PlainText], isTargeted: $unlinkedDropTargeted) { providers in
            guard !AppEnvironment.isAppStore else { return false }
            Task { @MainActor in
                let ids = await SidebarThreadDragPayload.extractThreadIDs(from: providers)
                guard !ids.isEmpty else { return }
                store.rebindThreads(ids, toProjectID: nil)
            }
            return true
        }
    }

    private static func rowHasCollapsibleContent(
        item: ProjectRowItem,
        allRows: [ProjectTree.Row],
        projects: [Project],
        activeByProject: [UUID: [SidebarThreadSummary]],
        draftsByProject: [UUID: [AgentDraftThread]]
    ) -> Bool {
        if !(activeByProject[item.project.id]?.isEmpty ?? true) || !(draftsByProject[item.project.id]?.isEmpty ?? true) {
            return true
        }
        return allRows.contains { candidate in
            candidate.parent == item.row.index && projects[candidate.index].worktreeOf == nil
        }
    }

    static var rowHeight: CGFloat { UI.s(40) }
    static var threadRowHeight: CGFloat { UI.s(26) }
    fileprivate static let rowSpacing: CGFloat = 2
    private static let bottomPadding: CGFloat = 6

    /// Minimum height reserved for the bottom sidebar island (settled threads header + list/caption).
    static var treeMinimum: CGFloat { UI.s(72) }

    /// The least the column can be shown in: the title bar's strip, the heading, the row and a half a dragged
    /// divider keeps, the divider, the bottom island's bar and the footer. The terminals never take more than leaves this.
    static func minimumHeight(titlebar: CGFloat) -> CGFloat {
        let heading = UI.s(24) + 4
        return titlebar + heading + ((rowHeight + rowSpacing) * 1.5).rounded() + IslandStyle.gap + treeMinimum + 1 + UI.s(34)
    }

    /// What a drag of the divider may ask for: a row and a half at least, and room left for the bottom island.
    static func clampedChoice(_ height: CGFloat, room: CGFloat, dividerHeight: CGFloat = 1) -> Double {
        let step = rowHeight + rowSpacing
        return Double(max(step * 1.5, min(height, room - dividerHeight - treeMinimum)).rounded())
    }

    /// Every project (and visible nested active thread) when they fit; otherwise a cut that leaves room for the
    /// bottom island. A height the user dragged to (`chosen`) is kept as it is, even where it leaves room below the
    /// projects: that room takes folders dropped to add them.
    static func projectsHeight(
        count: Int,
        available: CGFloat,
        chosen: Double? = nil,
        room: CGFloat = .infinity,
        dividerHeight: CGFloat = 1,
        activeThreadCount: Int = 0
    ) -> CGFloat {
        let step = rowHeight + rowSpacing
        let threadStep = threadRowHeight + rowSpacing
        let all = CGFloat(max(1, count)) * step + CGFloat(max(0, activeThreadCount)) * threadStep - rowSpacing + bottomPadding
        if let chosen {
            return CGFloat(clampedChoice(CGFloat(chosen), room: room, dividerHeight: dividerHeight))
        }
        if activeThreadCount > 0 {
            let cap = max(step * 2.5, available * 0.62)
            return max(0, min(room - dividerHeight - treeMinimum, min(all, cap)))
        }
        let limit = max(step * 2.5, min(step * 6.5, available * 0.34))
        return max(0, min(room - dividerHeight - treeMinimum, all <= limit ? all : ((limit / step - 0.5).rounded(.down) + 0.5) * step))
    }

    // MARK: - Active Thread Ownership Resolution

    static func canonicalPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return CanonicalPathCache.resolve(trimmed)
    }

    static func projectLookup(for projects: [Project]) -> (byID: [UUID: Project], byPath: [String: Project]) {
        let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byPath: [String: Project] = [:]
        for project in projects {
            guard let path = canonicalPath(project.url.path) else { continue }
            if let existing = byPath[path] {
                if existing.worktreeOf != nil && project.worktreeOf == nil {
                    byPath[path] = project
                }
            } else {
                byPath[path] = project
            }
        }
        return (byID, byPath)
    }

    private static func owningProject(
        projectID: UUID?,
        worktreePath: String?,
        repoRootPath: String?,
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        let wtMatch = canonicalPath(worktreePath).flatMap { byPath[$0] }
        if let pid = projectID, let idMatch = byID[pid] {
            // Prefer an exact worktreePath project match when worktreePath resolves to a distinct project/worktree,
            // unless idMatch itself is a nested child/worktree inside wtMatch.
            if let wtMatch, wtMatch.id != idMatch.id {
                let idIsChildOfWt = idMatch.worktreeOf == wtMatch.id || idMatch.url.path.hasPrefix(wtMatch.url.path + "/")
                if !idIsChildOfWt {
                    return wtMatch
                }
            }
            return idMatch
        }
        if let wtMatch {
            return wtMatch
        }
        if let repoPath = canonicalPath(repoRootPath), let repoMatch = byPath[repoPath] {
            return repoMatch
        }
        return nil
    }

    static func owningProject(
        for thread: AgentThreadRecord,
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        owningProject(
            projectID: thread.projectID,
            worktreePath: thread.worktreePath,
            repoRootPath: thread.repoRootPath,
            byID: byID,
            byPath: byPath
        )
    }

    static func owningProject(
        for thread: SidebarThreadSummary,
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        owningProject(
            projectID: thread.projectID,
            worktreePath: thread.worktreePath,
            repoRootPath: thread.repoRootPath,
            byID: byID,
            byPath: byPath
        )
    }

    /// Assigns each active (unsettled, non-archived, non-child) thread to at most one owning `Project`,
    /// guaranteeing a worktree's thread is never duplicated under both parent and child worktree.
    static func activeThreadsByProjectID(projects: [Project], threads: [AgentThreadRecord]) -> [UUID: [AgentThreadRecord]] {
        let (byID, byPath) = projectLookup(for: projects)
        let active = threads
            .filter { !$0.isSettled && !$0.isArchived && !$0.origin.isChildThread }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                return lhs.updatedAt > rhs.updatedAt
            }

        var grouped: [UUID: [AgentThreadRecord]] = [:]
        for thread in active {
            guard let owner = owningProject(for: thread, byID: byID, byPath: byPath) else { continue }
            grouped[owner.id, default: []].append(thread)
        }
        return grouped
    }

    static func activeThreadSummariesByProjectID(projects: [Project], threads: [SidebarThreadSummary]) -> [UUID: [SidebarThreadSummary]] {
        let (byID, byPath) = projectLookup(for: projects)
        var grouped: [UUID: [SidebarThreadSummary]] = [:]
        for thread in threads where !thread.isSettled && !thread.isArchived && !thread.origin.isChildThread {
            guard let owner = owningProject(for: thread, byID: byID, byPath: byPath) else { continue }
            grouped[owner.id, default: []].append(thread)
        }
        return grouped
    }

    static func unlinkedActiveThreads(projects: [Project], threads: [AgentThreadRecord]) -> [AgentThreadRecord] {
        let (byID, byPath) = projectLookup(for: projects)
        return threads
            .filter { !$0.isSettled && !$0.isArchived && !$0.origin.isChildThread }
            .filter { owningProject(for: $0, byID: byID, byPath: byPath) == nil }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    static func unlinkedActiveThreadSummaries(projects: [Project], threads: [SidebarThreadSummary]) -> [SidebarThreadSummary] {
        let (byID, byPath) = projectLookup(for: projects)
        return threads.filter { thread in
            !thread.isSettled && !thread.isArchived && !thread.origin.isChildThread
                && owningProject(for: thread, byID: byID, byPath: byPath) == nil
        }
    }

    static func owningDraftProject(
        for draft: AgentDraftThread,
        projects: [Project],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        let wtMatch = canonicalPath(draft.worktreePath).flatMap { byPath[$0] }
        if let pid = draft.projectID, let direct = byID[pid] {
            if let wtMatch, wtMatch.id != direct.id {
                let directIsChildOfWt = direct.worktreeOf == wtMatch.id || direct.url.path.hasPrefix(wtMatch.url.path + "/")
                if !directIsChildOfWt {
                    return wtMatch
                }
            }
            return direct
        }
        if let wtMatch { return wtMatch }
        if let repoMatch = canonicalPath(draft.repoRootPath).flatMap({ byPath[$0] }) {
            return repoMatch
        }
        if draft.projectID == nil && draft.repoRootPath == nil && draft.worktreePath != nil {
            return nil
        }
        return projects.first
    }

    static func draftsByProjectID(projects: [Project], drafts: [AgentDraftThread]) -> [UUID: [AgentDraftThread]] {
        let (byID, byPath) = projectLookup(for: projects)
        var grouped: [UUID: [AgentDraftThread]] = [:]
        for draft in drafts where draft.hasUserContent {
            if let owner = owningDraftProject(for: draft, projects: projects, byID: byID, byPath: byPath) {
                grouped[owner.id, default: []].append(draft)
            }
        }
        return grouped
    }

    static func unlinkedDrafts(projects: [Project], drafts: [AgentDraftThread]) -> [AgentDraftThread] {
        let (byID, byPath) = projectLookup(for: projects)
        return drafts.filter { draft in
            guard draft.hasUserContent else { return false }
            return owningDraftProject(for: draft, projects: projects, byID: byID, byPath: byPath) == nil
        }
    }

    struct SettledThreadProjectGroup: Identifiable {
        let id: String
        let project: Project?
        let title: String
        let threads: [AgentThreadRecord]
    }

    struct SettledThreadSummaryProjectGroup: Identifiable {
        let id: String
        let project: Project?
        let title: String
        let threads: [SidebarThreadSummary]
    }

    private static func rootOwningProject(
        owner: Project?,
        repoRootPath: String?,
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        guard let owner else {
            return nil
        }
        if let parentID = owner.worktreeOf, let parent = byID[parentID] {
            return parent
        }
        if let repoPath = canonicalPath(repoRootPath),
           let rootMatch = byPath[repoPath],
           rootMatch.worktreeOf == nil {
            return rootMatch
        }
        return owner
    }

    /// Resolves the root repository `Project` for `thread` (collapsing linked worktrees under their parent repository).
    static func rootOwningProject(
        for thread: AgentThreadRecord,
        projects: [Project],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        rootOwningProject(
            owner: owningProject(for: thread, byID: byID, byPath: byPath),
            repoRootPath: thread.repoRootPath,
            byID: byID,
            byPath: byPath
        )
    }

    static func rootOwningProject(
        for thread: SidebarThreadSummary,
        projects: [Project],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> Project? {
        rootOwningProject(
            owner: owningProject(for: thread, byID: byID, byPath: byPath),
            repoRootPath: thread.repoRootPath,
            byID: byID,
            byPath: byPath
        )
    }

    /// Groups settled threads by their owning root repository project (or fallback directory/other label),
    /// ordering known projects in sidebar order first, followed by unattached thread groups.
    static func groupSettledThreads(
        _ threads: [AgentThreadRecord],
        projects: [Project]
    ) -> [SettledThreadProjectGroup] {
        groupSettledItems(
            threads,
            projects: projects,
            projectID: \.projectID,
            worktreePath: \.worktreePath,
            repoRootPath: \.repoRootPath,
            makeGroup: SettledThreadProjectGroup.init
        )
    }

    static func groupSettledThreadSummaries(
        _ threads: [SidebarThreadSummary],
        projects: [Project]
    ) -> [SettledThreadSummaryProjectGroup] {
        groupSettledItems(
            threads,
            projects: projects,
            projectID: \.projectID,
            worktreePath: \.worktreePath,
            repoRootPath: \.repoRootPath,
            makeGroup: SettledThreadSummaryProjectGroup.init
        )
    }

    private static func groupSettledItems<Item, Group>(
        _ items: [Item],
        projects: [Project],
        projectID: (Item) -> UUID?,
        worktreePath: (Item) -> String?,
        repoRootPath: (Item) -> String?,
        makeGroup: (String, Project?, String, [Item]) -> Group
    ) -> [Group] {
        let (byID, byPath) = projectLookup(for: projects)
        var bucketsByKey: [String: [Item]] = [:]
        var projectByKey: [String: Project] = [:]
        var titleByKey: [String: String] = [:]
        var orderedUnattachedKeys: [String] = []

        for item in items {
            let owner = owningProject(
                projectID: projectID(item),
                worktreePath: worktreePath(item),
                repoRootPath: repoRootPath(item),
                byID: byID,
                byPath: byPath
            )
            if let rootProject = rootOwningProject(owner: owner, repoRootPath: repoRootPath(item), byID: byID, byPath: byPath) {
                let key = "project:\(rootProject.id.uuidString)"
                projectByKey[key] = rootProject
                titleByKey[key] = rootProject.name
                bucketsByKey[key, default: []].append(item)
            } else {
                let fallbackPath = canonicalPath(repoRootPath(item)) ?? canonicalPath(worktreePath(item))
                let key: String
                let title: String
                if let fallbackPath, !fallbackPath.isEmpty {
                    key = "path:\(fallbackPath)"
                    title = (fallbackPath as NSString).lastPathComponent
                } else {
                    key = "other"
                    title = L("Other Threads", "其他会话")
                }
                if titleByKey[key] == nil {
                    orderedUnattachedKeys.append(key)
                    titleByKey[key] = title
                }
                bucketsByKey[key, default: []].append(item)
            }
        }

        var groups: [Group] = []
        var emittedKeys: Set<String> = []
        for project in projects where project.worktreeOf == nil {
            let key = "project:\(project.id.uuidString)"
            if let list = bucketsByKey[key], !list.isEmpty {
                groups.append(makeGroup(key, project, project.name, list))
                emittedKeys.insert(key)
            }
        }
        for key in projectByKey.keys.sorted() where !emittedKeys.contains(key) {
            if let list = bucketsByKey[key], !list.isEmpty, let proj = projectByKey[key] {
                groups.append(makeGroup(key, proj, proj.name, list))
                emittedKeys.insert(key)
            }
        }
        for key in orderedUnattachedKeys where !emittedKeys.contains(key) {
            if let list = bucketsByKey[key], !list.isEmpty {
                groups.append(makeGroup(
                    key,
                    nil,
                    titleByKey[key] ?? L("Other Threads", "其他会话"),
                    list
                ))
            }
        }
        return groups
    }

    static func openThread(_ threadID: UUID, in project: Project?, store: AppStore) {
        _ = project
        if let onSelect = store.agentWorkspace.onSelectThread {
            onSelect(threadID)
        } else {
            store.selectAgentThreadFromUI(threadID)
        }
        store.lastFocusedContentSurface = .agent
        if !store.agentPaneVisible || store.settings.agentLayoutMode == .detachedWindow {
            store.openAgentWorkspace(autoCollapseListIfNeeded: true)
        }
    }

    static func openDraft(_ draftID: UUID, store: AppStore) {
        if let onSelect = store.agentWorkspace.onSelectDraft {
            onSelect(draftID)
        } else {
            store.selectAgentDraftFromUI(draftID)
        }
        store.lastFocusedContentSurface = .agent
        if !store.agentPaneVisible || store.settings.agentLayoutMode == .detachedWindow {
            store.openAgentWorkspace(autoCollapseListIfNeeded: true)
        }
    }
}

/// The branch under a project's name. A click opens that project's branches and commit graph just below it.
private struct BranchLabel: View {
    let project: Project
    @Environment(AppStore.self) private var store
    @State private var hovering = false
    @State private var frame: CGRect = .zero

    var body: some View {
        let open = store.popup == .gitGraph && store.gitGraph.projectID == project.id
        let lit = hovering || open
        Button {
            store.toggleGitGraph(for: project, anchor: CGPoint(x: frame.minX, y: frame.maxY + 4))
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.branch").font(.ui(size: 9, weight: .semibold))
                Text(project.branchLabel).font(.ui(size: 11)).lineLimit(1).truncationMode(.middle)
                if let activity = project.activity {
                    // A checkout, fetch, pull or push at work.
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: UI.s(10), height: UI.s(10))
                        .help(activity)
                }
                if let operation = project.status.operation {
                    Text(operation.title).font(.ui(size: 10.5, weight: .medium)).foregroundStyle(Color.orange).lineLimit(1).fixedSize()
                }
                // Always laid out, so nothing moves when it appears.
                Image(systemName: "chevron.down").font(.ui(size: 7, weight: .bold)).opacity(lit ? 1 : 0)
            }
            .foregroundStyle(lit ? Color.difText : Color.difText2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(lit ? Color.difText.opacity(0.10) : Color.clear))
            .overlay(Capsule().strokeBorder(lit ? Color.difText.opacity(0.14) : Color.clear, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // The text stays in line with the project name; only the highlight reaches past it.
        .padding(.horizontal, -4)
        .onHover { hovering = $0 }
        .help(help)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { remember(proxy.frame(in: .global)) }
                .onChange(of: proxy.frame(in: .global)) { _, value in remember(value) }
        })
    }

    private var help: String {
        let tracking = project.status.upstream.map { L("Tracking \($0)", "跟踪 \($0)") }
        let action = L("Branches and commit graph (⌥⌘B)", "分支与提交树 (⌥⌘B)")
        return [tracking, action].compactMap { $0 }.joined(separator: "\n")
    }

    private func remember(_ value: CGRect) {
        frame = value
        store.branchLabelFrames[project.id] = value
    }
}

private func terminalStatusHelp(waiting: Bool, completionStatus: TerminalCompletionStatus?) -> String {
    switch (waiting, completionStatus) {
    case (true, .failed):
        return L("A terminal here wants attention; background command failed", "这里有终端在等你；后台命令执行失败")
    case (true, .succeeded):
        return L("A terminal here wants attention; background command finished", "这里有终端在等你；后台命令已完成")
    case (true, nil):
        return L("A terminal here wants attention", "这里有终端在等你")
    case (false, .failed):
        return L("Background terminal command failed", "后台终端命令执行失败")
    case (false, .succeeded):
        return L("Background terminal command finished", "后台终端命令已完成")
    case (false, nil):
        return L("Has open terminals", "有打开的终端")
    }
}

/// A row of the projects' tree, known by its project whatever its place.
private struct ProjectRowItem: Identifiable {
    let project: Project
    let row: ProjectTree.Row
    var id: UUID { project.id }
}

private struct ProjectRow: View {
    let project: Project
    var isSelected: Bool
    var depth = 0
    var hasChildren = false
    /// Whether any project is inside another: then every row leaves room for the arrow.
    var nested = false
    var parent: Project?
    var hasChildWorktrees = false
    var hasFollowingSiblingWorktree = false
    var directSessionCount = 0
    @Environment(AppStore.self) private var store
    @State private var hovering = false
    @State private var hoveringChangesBadge = false
    @State private var isThreadDropTargeted = false

    private var rootProjectForIcon: Project {
        var cursor = project
        var guardSteps = 0
        while let parentID = cursor.worktreeOf,
              let owner = store.project(parentID),
              guardSteps < 8 {
            cursor = owner
            guardSteps += 1
        }
        return cursor
    }

    /// Under its parent a repository goes by its path from there ("services/core"); a work tree by its folder's
    /// name, wherever that folder is.
    private var title: String {
        guard let parent, project.worktreeOf == nil, project.url.path.hasPrefix(parent.url.path + "/") else { return project.name }
        return String(project.url.path.dropFirst(parent.url.path.count + 1))
    }

    var body: some View {
        let isWorktree = project.worktreeOf != nil
        let collapsed = store.collapsedProjects.contains(project.url.path)
        let changes = project.changes.count + store.hiddenChanges(under: project)
        let iconOwner = rootProjectForIcon
        let sharedIconData = store.settings.projectCustomIconData(forRepoPath: iconOwner.url.path)
        let ownerDepth = max(0, depth - 1)
        let leadingOffset: CGFloat = isWorktree
            ? SidebarTreeGeometry.worktreeLeading(ownerDepth: ownerDepth, nested: nested)
            : (depth > 0 ? CGFloat(depth) * UI.s(12) : 0)

        ZStack(alignment: .leading) {
            if isWorktree {
                SidebarWorktreeBranchLine(
                    ownerDepth: ownerDepth,
                    nested: nested,
                    connectsBelow: hasFollowingSiblingWorktree,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }

            HStack(spacing: 8) {
                if nested {
                    Button {
                        withAnimation(.almaDisclosureSpring) {
                            store.toggleCollapsed(project)
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                            .animation(.almaDisclosureSpring, value: collapsed)
                            .foregroundStyle((hasChildren || hasChildWorktrees) ? Color.difText3 : Color.difText3.opacity(0.45))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(collapsed ? L("Expand", "展开") : L("Collapse", "折叠"))
                    .frame(width: isWorktree ? UI.s(9) : UI.s(12))
                    .padding(.leading, isWorktree ? 0 : -2)
                    .padding(.trailing, -4)
                }

                ProjectAvatar(
                    name: iconOwner.name,
                    size: isWorktree ? 19 : 24,
                    customIconData: sharedIconData
                )
                .overlay(alignment: .bottomTrailing) {
                    if isWorktree {
                        Circle()
                            .fill(Color.difSidebar)
                            .frame(width: UI.s(9), height: UI.s(9))
                            .overlay(
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.ui(size: 5.5, weight: .bold))
                                    .foregroundStyle(Color.difText2)
                            )
                            .offset(x: 2, y: 2)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.ui(size: 13, weight: .bold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                BranchLabel(project: project)
            }
            Spacer(minLength: 4)
            if hovering, !project.needsAccess, !store.gitMissing, !AppEnvironment.isAppStore {
                RowNewAgentSessionMenu(project: project)
            }
            let remoteVisibility = SidebarRowRemoteVisibility.resolve(
                hovering: hovering,
                needsAccess: project.needsAccess,
                gitMissing: store.gitMissing,
                behind: project.status.behind,
                ahead: project.status.ahead,
                hasActivity: project.activity != nil
            )
            if remoteVisibility.isVisible {
                RowRemoteActions(project: project, visibility: remoteVisibility)
            }
            let hasTerminals = store.terminals.hasSessions(project)
            let completionStatus = store.terminals.completionStatus(for: project)
            if hasTerminals || completionStatus != nil {
                // A terminal is open here; orange once it rings for attention (an agent waiting on you).
                // Background command completion shows a green or red dot at the top-right corner.
                let waiting = store.terminals.needsAttention(project)
                Image(systemName: waiting ? "terminal.fill" : "terminal")
                    .font(.ui(size: 10, weight: .medium))
                    .foregroundStyle(waiting ? Color.orange : Color.difText3)
                    .frame(width: 14, height: 14)
                    .overlay(alignment: .topTrailing) {
                        if let completionStatus {
                            Circle()
                                .fill(completionStatus == .failed ? Color.red : Color.green)
                                .frame(width: 5.5, height: 5.5)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.difSidebar.opacity(0.9), lineWidth: 0.75)
                                )
                                .offset(x: 1, y: -1)
                                .allowsHitTesting(false)
                        }
                    }
                    .help(terminalStatusHelp(waiting: waiting, completionStatus: completionStatus))
            }
            if collapsed && directSessionCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "bubble.left.fill")
                        .font(.ui(size: 8.5))
                    Text("\(directSessionCount)")
                        .font(.ui(size: 10, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(isSelected ? Color.white : Color.difAccent)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(isSelected ? Color.white.opacity(0.20) : Color.difAccent.opacity(0.14)))
                .overlay(Capsule().strokeBorder(isSelected ? Color.white.opacity(0.28) : Color.difAccent.opacity(0.26), lineWidth: 0.5))
                .help(L("\(directSessionCount) collapsed sessions", "已折叠 \(directSessionCount) 个会话"))
            }
            if project.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.ui(size: 11))
                    .foregroundStyle(.orange)
                    .help(project.errorMessage ?? "")
            } else if changes > 0 {
                let badgeFG: Color = isSelected ? .white : (hoveringChangesBadge ? .difAccent : .difText2)
                let badgeFill: Color = isSelected
                    ? Color.difAccent.opacity(hoveringChangesBadge ? 1.0 : 0.85)
                    : (hoveringChangesBadge ? Color.difAccent.opacity(0.16) : Color.difText.opacity(0.08))
                let badgeStroke: Color = isSelected
                    ? Color.white.opacity(hoveringChangesBadge ? 0.42 : 0.24)
                    : (hoveringChangesBadge ? Color.difAccent.opacity(0.32) : Color.difText.opacity(0.10))
                Button {
                    store.openChanges(for: project)
                } label: {
                    Text("\(changes)")
                        .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(badgeFG)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(badgeFill))
                        .overlay(Capsule().strokeBorder(badgeStroke, lineWidth: 0.5))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hoveringChangesBadge = $0 }
                .difHelp(L("Open Changes (\(changes))", "打开变更页面 (\(changes))"))
            }
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    isThreadDropTargeted
                        ? Color.difAccent.opacity(0.14)
                        : (isSelected ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isThreadDropTargeted
                        ? Color.difAccent
                        : (isSelected ? Color.difAccent.opacity(0.32) : (hovering ? Color.difText.opacity(0.08) : Color.clear)),
                    lineWidth: isThreadDropTargeted ? 1.5 : 0.75
                )
        )
        .padding(.leading, leadingOffset)
        if !isWorktree, hasChildWorktrees {
            SidebarParentWorktreeStartLine(
                ownerDepth: depth,
                halfGap: SidebarView.rowSpacing * 0.5
            )
        }
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture { store.select(project) }
        .onHover { hovering = $0 }
        .onDrop(of: [UTType.utf8PlainText], isTargeted: $isThreadDropTargeted) { providers in
            guard !AppEnvironment.isAppStore else { return false }
            let targetID = project.id
            Task { @MainActor in
                let ids = await SidebarThreadDragPayload.extractThreadIDs(from: providers)
                guard !ids.isEmpty else { return }
                store.rebindThreads(ids, toProjectID: targetID)
            }
            return true
        }
        .help(collapsed && changes > project.changes.count
              ? project.url.path + "\n" + L("\(changes - project.changes.count) changes folded away under it",
                                             "折叠起来的项目里有 \(changes - project.changes.count) 处改动")
              : (project.worktreeOf != nil ? L("Work tree", "工作树") + " · " + project.url.path : project.url.path))
        .contextMenu {
            if !project.needsAccess, !store.gitMissing {
                if !AppEnvironment.isAppStore {
                    Button(L("New Thread Here", "在此新建会话")) {
                        store.createAgentThread(in: project, createNewWorktree: false)
                    }
                    Button(L("New Worktree & Thread", "新建 Worktree 并启动会话")) {
                        store.createAgentThread(in: project, createNewWorktree: true)
                    }
                    Divider()
                }
                Button(L("New Branch…", "新建分支…")) { store.newBranch(in: project) }
                Button(L("New Tag…", "新建标签…")) { store.newTag(in: project) }
                Button(L("New Worktree…", "新建工作树…")) { store.presentNewWorktree(for: project) }
                Divider()
            }
            Button(L("Reveal in Finder", "在 Finder 中显示")) { NSWorkspace.shared.activateFileViewerSelecting([project.url]) }
            let containingParentURL: URL? = store.projects
                .filter { $0.id != project.id && ProjectPathResolver.relativePath(of: project.url, inside: $0.url) != nil }
                .max { $0.url.standardizedFileURL.path.count < $1.url.standardizedFileURL.path.count }?
                .url
            let resolvedProjectPaths = ProjectPathResolver.resolve(fileURL: project.url, repoURL: containingParentURL)
            if let relativePath = resolvedProjectPaths.relativePath {
                Button(L("Copy Relative Path", "复制相对工程路径")) {
                    store.copyPathString(relativePath)
                }
            }
            Button(L("Copy Absolute Path", "复制绝对路径")) {
                store.copyPathString(resolvedProjectPaths.absolutePath)
            }
            Button(L("Refresh", "刷新")) { store.refreshAndDiscover(project) }
            if project.worktreeOf == nil {
                Divider()
                Button(L("Change Project Icon…", "修改项目图标…")) {
                    let repoPath = project.url.path
                    Task { @MainActor in
                        if let png = await EntityIconUtils.pickCustomIconPNGData(
                            title: L("Choose Icon for \(project.name)", "为 \(project.name) 选择项目图标")
                        ) {
                            store.settings.setProjectCustomIconData(png, forRepoPath: repoPath)
                        }
                    }
                }
                if store.settings.projectCustomIconData(forRepoPath: project.url.path) != nil {
                    Button(L("Reset Default Icon", "恢复默认图标")) {
                        store.settings.setProjectCustomIconData(nil, forRepoPath: project.url.path)
                    }
                }
            }
            Divider()
            if hasChildren {
                Button(collapsed ? L("Expand", "展开") : L("Collapse", "折叠")) {
                    withAnimation(.almaDisclosureSpring) {
                        store.toggleCollapsed(project)
                    }
                }
            }
            // A work tree git lists follows git: nothing to order or to remove here.
            if !project.isDerived {
                Button(L("Move Up", "上移")) { store.move(project, by: -1) }.disabled(!store.canMove(project, by: -1))
                Button(L("Move Down", "下移")) { store.move(project, by: 1) }.disabled(!store.canMove(project, by: 1))
                Divider()
            }
            if project.worktreeOf != nil, !project.needsAccess, !store.gitMissing {
                Button(L("Merge into Original Branch…", "合并提交到原分支…")) {
                    store.mergeWorktreeIntoBaseBranch(project)
                }
                Button(L("Delete Worktree…", "删除工作树（移除磁盘目录）…"), role: .destructive) {
                    store.confirmDeleteWorktree(project)
                }
            }
            if !project.isDerived {
                Button(L("Remove from \(appName)", "从 \(appName) 中移除"), role: .destructive) { store.requestRemoveProject(project) }
            }
        }
    }
}

/// Visibility and commit badge counts for a sidebar row's Pull / Push actions.
struct SidebarRowRemoteVisibility: Equatable, Sendable {
    let showPull: Bool
    let showPush: Bool
    let showActivity: Bool
    let pullCount: Int
    let pushCount: Int

    var isVisible: Bool {
        showActivity || showPull || showPush
    }

    static func badgeText(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : "\(count)"
    }

    static func resolve(
        hovering: Bool,
        needsAccess: Bool,
        gitMissing: Bool,
        behind: Int,
        ahead: Int,
        hasActivity: Bool
    ) -> SidebarRowRemoteVisibility {
        guard !needsAccess, !gitMissing else {
            return SidebarRowRemoteVisibility(
                showPull: false,
                showPush: false,
                showActivity: false,
                pullCount: 0,
                pushCount: 0
            )
        }
        let pullCount = max(0, behind)
        let pushCount = max(0, ahead)
        guard hovering || pullCount > 0 || pushCount > 0 else {
            return SidebarRowRemoteVisibility(
                showPull: false,
                showPush: false,
                showActivity: false,
                pullCount: 0,
                pushCount: 0
            )
        }
        if hasActivity {
            return SidebarRowRemoteVisibility(
                showPull: false,
                showPush: false,
                showActivity: true,
                pullCount: pullCount,
                pushCount: pushCount
            )
        }
        return SidebarRowRemoteVisibility(
            showPull: hovering || pullCount > 0,
            showPush: hovering || pushCount > 0,
            showActivity: false,
            pullCount: pullCount,
            pushCount: pushCount
        )
    }
}

/// Compact Pull / Push buttons shown in a project or work tree sidebar row:
/// hidden when idle, always visible with counts when behind/ahead, and fully shown on hover.
private struct RowRemoteActions: View {
    let project: Project
    let visibility: SidebarRowRemoteVisibility
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 6) {
            if visibility.showActivity, let activity = project.activity {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.65)
                    .frame(width: UI.s(46), height: UI.s(20))
                    .help(activity)
            } else {
                if visibility.showPull {
                    RowActionButton(
                        symbol: "arrow.down",
                        count: visibility.pullCount,
                        help: pullHelp,
                        highlighted: visibility.pullCount > 0
                    ) {
                        store.pull(in: project)
                    }
                } else {
                    Color.clear.frame(width: UI.s(20), height: UI.s(20))
                }
                if visibility.showPush {
                    RowActionButton(
                        symbol: "arrow.up",
                        count: visibility.pushCount,
                        help: pushHelp,
                        highlighted: visibility.pushCount > 0
                    ) {
                        store.push(in: project)
                    }
                } else {
                    Color.clear.frame(width: UI.s(20), height: UI.s(20))
                }
            }
        }
        .fixedSize()
    }

    private var pullHelp: String {
        let behind = project.status.behind
        if let upstream = project.status.upstream {
            return behind > 0
                ? L("Pull \(behind) \(behind == 1 ? "commit" : "commits") from \(upstream)", "从 \(upstream) 拉取 \(behind) 个提交")
                : L("Pull from \(upstream)", "从 \(upstream) 拉取")
        }
        return behind > 0 ? L("Pull (\(behind) behind)", "拉取（落后 \(behind) 个提交）") : L("Pull", "拉取")
    }

    private var pushHelp: String {
        let ahead = project.status.ahead
        if let upstream = project.status.upstream {
            return ahead > 0
                ? L("Push \(ahead) \(ahead == 1 ? "commit" : "commits") to \(upstream)", "推送 \(ahead) 个提交到 \(upstream)")
                : L("Push to \(upstream)", "推送到 \(upstream)")
        }
        return ahead > 0 ? L("Push (\(ahead) ahead)", "推送（领先 \(ahead) 个提交）") : L("Push", "推送")
    }
}

/// Compact `+` button shown on hover in a project/worktree row to start a new Agent thread directly.
private struct RowNewAgentSessionMenu: View {
    let project: Project
    @Environment(AppStore.self) private var store
    @State private var hovering = false

    var body: some View {
        Button {
            store.createAgentThread(in: project, createNewWorktree: false)
        } label: {
            Image(systemName: "plus")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(hovering ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(20), height: UI.s(20))
                .liquidGlassControl(hovering ? .accent : .hover, in: Circle(), isVisible: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L("New Agent Thread", "新建 Agent 会话"))
    }
}

private struct RowActionButton: View {
    var symbol: String
    var count: Int = 0
    var help: String
    var highlighted = false
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(highlighted ? Color.difAccent : (hovering ? Color.difText : Color.difText2))
                .frame(width: UI.s(20), height: UI.s(20))
                .liquidGlassControl(highlighted ? .accent : .hover, in: Circle(), isVisible: hovering || highlighted)
                .overlay(alignment: .topTrailing) {
                    if let badge = SidebarRowRemoteVisibility.badgeText(for: count) {
                        Text(badge)
                            .font(.ui(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .padding(.horizontal, count > 9 ? 3.5 : 3)
                            .frame(minWidth: UI.s(12), minHeight: UI.s(12))
                            .background(Capsule().fill(Color.difAccent))
                            .overlay(Capsule().strokeBorder(Color.difSidebar.opacity(0.95), lineWidth: 1))
                            .offset(x: 4, y: -4)
                            .allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A custom image icon or coloured monogram so projects are recognisable at a glance.
struct ProjectAvatar: View {
    var name: String
    var size: CGFloat = 24
    var customIconData: Data? = nil

    private static let gradients: [(UInt32, UInt32)] = [
        (0x5B8DEF, 0x3A5FD9), (0x34C8A0, 0x1E9E84), (0xF2994A, 0xE5683B), (0xB57BEE, 0x8B55D6),
        (0xEF6F8E, 0xD9456E), (0x4FC3E8, 0x2D95D1), (0xE6B93D, 0xD9952A), (0x7ED06F, 0x4DAE4E),
    ]

    var body: some View {
        if let customIconData,
           let nsImage = EntityIconUtils.menuSizedNSImage(
               from: customIconData,
               pointSize: size,
               cornerRadiusFraction: 0.28,
               trimTransparentMargins: true
           ) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: UI.s(size), height: UI.s(size))
                .clipShape(RoundedRectangle(cornerRadius: UI.s(size) * 0.28, style: .continuous))
        } else {
            // A stable hash: `hashValue` is reseeded on every launch, which would reshuffle the colours.
            let seed = name.utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }
            let pair = Self.gradients[abs(seed) % Self.gradients.count]
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: [Color(NSColor(hex: pair.0)), Color(NSColor(hex: pair.1))],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: UI.s(size), height: UI.s(size))
                .overlay(
                    Text(String(name.first ?? "?").uppercased())
                        .font(.ui(size: size * 0.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                )
        }
    }
}

private struct SidebarFooter: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 2) {
            // The whole point of Dif is being light; keep the number honest and visible.
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill").font(.ui(size: 9))
                Text(String(format: "%.0f MB", store.memoryMB)).font(.ui(size: 11, weight: .medium, design: .rounded))
            }
            .foregroundStyle(Color.difText3)
            .help(L("Memory used by \(appName) right now", "\(appName) 当前占用的内存"))
            Spacer()
            IconButton(symbol: "keyboard", help: L("Keymap Reference (⌘/)", "快捷键一览 (⌘/)"), size: 12) { store.present(.keymap) }
            IconButton(symbol: "gearshape", help: L("Settings (⌘,)", "设置 (⌘,)"), size: 12) { store.present(.settings) }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: UI.s(34))
    }
}

// MARK: - Worktree Tree Connectors & Nested Session Rows

/// Shared horizontal geometry aligning parent projects, linked worktree connectors, and indented session rows.
@MainActor
enum SidebarTreeGeometry {
    static func trunkX(ownerDepth: Int) -> CGFloat {
        CGFloat(ownerDepth) * UI.s(12) + UI.s(12)
    }

    static func worktreeLeading(ownerDepth: Int, nested: Bool) -> CGFloat {
        CGFloat(ownerDepth) * UI.s(12) + (nested ? UI.s(22) : UI.s(20))
    }

    static func avatarStemAnchorX(ownerDepth: Int, nested: Bool) -> CGFloat {
        CGFloat(ownerDepth) * UI.s(12) + (nested ? UI.s(30) : UI.s(20))
    }

    static func sessionIndent(ownerDepth: Int, isWorktreeOwner: Bool) -> CGFloat {
        if isWorktreeOwner {
            return CGFloat(max(0, ownerDepth - 1)) * UI.s(12) + UI.s(40)
        }
        return CGFloat(ownerDepth) * UI.s(12) + UI.s(24)
    }
}

private let sidebarWorktreeConnectorOpacity: Double = 0.36

/// Exits every parent project row uniformly from straight beneath its disclosure arrow down along `trunkX`.
private struct SidebarParentWorktreeStartLine: View {
    let ownerDepth: Int
    let halfGap: CGFloat

    var body: some View {
        GeometryReader { geo in
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: ownerDepth)
            let bottomY = geo.size.height + halfGap
            Path { p in
                p.move(to: CGPoint(x: trunkX, y: UI.s(28)))
                p.addLine(to: CGPoint(x: trunkX, y: bottomY))
            }
            .stroke(
                Color.difText3.opacity(sidebarWorktreeConnectorOpacity),
                style: StrokeStyle(lineWidth: 1.15, lineCap: .butt, lineJoin: .round)
            )
        }
        .allowsHitTesting(false)
    }
}

/// Connects a linked worktree row onto its parent project's vertical trunk (`├─` or `└─`).
private struct SidebarWorktreeBranchLine: View {
    let ownerDepth: Int
    let nested: Bool
    let connectsBelow: Bool
    let halfGap: CGFloat

    var body: some View {
        GeometryReader { geo in
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: ownerDepth)
            let endX = SidebarTreeGeometry.worktreeLeading(ownerDepth: ownerDepth, nested: nested)
            let topY = -halfGap
            let midY = geo.size.height * 0.5
            Path { p in
                if connectsBelow {
                    p.move(to: CGPoint(x: trunkX, y: topY))
                    p.addLine(to: CGPoint(x: trunkX, y: geo.size.height + halfGap))
                    p.move(to: CGPoint(x: trunkX, y: midY))
                    p.addLine(to: CGPoint(x: endX, y: midY))
                } else {
                    p.move(to: CGPoint(x: trunkX, y: topY))
                    p.addArc(
                        tangent1End: CGPoint(x: trunkX, y: midY),
                        tangent2End: CGPoint(x: endX, y: midY),
                        radius: UI.s(4)
                    )
                    p.addLine(to: CGPoint(x: endX, y: midY))
                }
            }
            .stroke(
                Color.difText3.opacity(sidebarWorktreeConnectorOpacity),
                style: StrokeStyle(lineWidth: 1.15, lineCap: .butt, lineJoin: .round)
            )
        }
        .allowsHitTesting(false)
    }
}

/// Continues the parent project's worktree vertical trunk cleanly past intermediate session rows.
private struct SidebarWorktreeTrunkPassThroughLine: View {
    let ownerDepth: Int
    let halfGap: CGFloat

    var body: some View {
        GeometryReader { geo in
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: ownerDepth)
            Path { p in
                p.move(to: CGPoint(x: trunkX, y: -halfGap))
                p.addLine(to: CGPoint(x: trunkX, y: geo.size.height + halfGap))
            }
            .stroke(
                Color.difText3.opacity(sidebarWorktreeConnectorOpacity),
                style: StrokeStyle(lineWidth: 1.15, lineCap: .butt)
            )
        }
        .allowsHitTesting(false)
    }
}

private struct SidebarDraftThreadRow: View {
    let project: Project?
    let draft: AgentDraftThread
    var depth: Int
    var isWorktreeOwner: Bool = false
    var continuingWorktreeTrunkOwnerDepth: Int? = nil
    var isSelected: Bool

    @Environment(AppStore.self) private var store
    @State private var hovering = false

    var body: some View {
        let indent = SidebarTreeGeometry.sessionIndent(ownerDepth: depth, isWorktreeOwner: isWorktreeOwner)
        ZStack(alignment: .leading) {
            if let trunkDepth = continuingWorktreeTrunkOwnerDepth {
                SidebarWorktreeTrunkPassThroughLine(
                    ownerDepth: trunkDepth,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }

        HStack(spacing: 6) {
            Button {
                SidebarView.openDraft(draft.id, store: store)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .frame(width: UI.s(14), height: UI.s(14))

                    Text(draft.sidebarPreviewTitle)
                        .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if draft.createNewWorktree && !hovering {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.ui(size: 9.5, weight: .medium))
                            .foregroundStyle(Color.orange.opacity(0.85))
                            .help(L("Will create new worktree on send", "发送时将创建新 Worktree"))
                    }
                }
                .padding(.vertical, 4)
                .padding(.leading, 8)
                .padding(.trailing, hovering ? 2 : 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if hovering {
                Button {
                    store.agentWorkspace.onDiscardDraft?(draft.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .help(L("Discard Draft", "丢弃草稿"))
            }
        }
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.difSelection : (hovering ? Color.difHover : Color.orange.opacity(0.06)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.difAccent.opacity(0.32) : (hovering ? Color.difText.opacity(0.08) : Color.orange.opacity(0.18)),
                    lineWidth: 0.75
                )
        )
        .padding(.leading, indent)
        }
        .onHover { hovering = $0 }
        .help(draft.sidebarPreviewTitle)
        .contextMenu {
            Button {
                SidebarView.openDraft(draft.id, store: store)
            } label: {
                Label(L("Open Draft", "打开草稿"), systemImage: "square.and.pencil")
            }

            Divider()

            Button(role: .destructive) {
                store.agentWorkspace.onDiscardDraft?(draft.id)
            } label: {
                Label(L("Discard Draft", "丢弃草稿"), systemImage: "trash")
            }
        }
    }
}

private struct SidebarActiveThreadRow: View {
    let project: Project?
    let thread: SidebarThreadSummary
    var depth: Int
    var isWorktreeOwner: Bool = false
    var continuingWorktreeTrunkOwnerDepth: Int? = nil
    var isSelected: Bool

    @Environment(AppStore.self) private var store
    @State private var hovering = false

    private var isWaiting: Bool {
        thread.latestTurnStatus == .waitingApproval
    }

    var body: some View {
        let current = thread
        let hasUnsentDraft = store.agentWorkspace.sidebarThreadIDsWithUnsentDraft.contains(current.id)
        let indent = SidebarTreeGeometry.sessionIndent(ownerDepth: depth, isWorktreeOwner: isWorktreeOwner)

        ZStack(alignment: .leading) {
            if let trunkDepth = continuingWorktreeTrunkOwnerDepth {
                SidebarWorktreeTrunkPassThroughLine(
                    ownerDepth: trunkDepth,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                statusIndicator(hasUnsentDraft: hasUnsentDraft)
                    .frame(width: UI.s(14), height: UI.s(14))

                Text(current.title)
                    .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if current.isRunning && hasUnsentDraft {
                    Image(systemName: "square.and.pencil")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .help(L("Has unsent draft input", "有未发送的草稿内容"))
                }

                if current.subagentCount > 0 {
                    let liveCount = current.activeSubagentCount
                    HStack(spacing: 2.5) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.ui(size: 8.5, weight: .semibold))
                        Text("\(current.subagentCount)")
                            .font(.code(9))
                    }
                    .foregroundStyle(liveCount > 0 ? Color.indigo : Color.difText3)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        Capsule().fill((liveCount > 0 ? Color.indigo : Color.difText3).opacity(0.14))
                    )
                    .help(L("\(current.subagentCount) subagent session(s)", "\(current.subagentCount) 个 Subagent 会话"))
                }

                Spacer(minLength: 4)

                if !hovering {
                    Text(current.updatedAt.formatted(.relative(presentation: .named)))
                        .font(.ui(size: 9.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 4)
            .padding(.leading, 8)
            .padding(.trailing, hovering ? 2 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { openThread() }

            if hovering {
                Button {
                    store.agentWorkspace.onSetThreadSettled?(current.id, true)
                } label: {
                    Image(systemName: "checkmark.circle")
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difAdded)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .help(L("Settle Thread", "标记为已收尾"))
            }
        }
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? Color.difAccent.opacity(0.32) : (hovering ? Color.difText.opacity(0.08) : Color.clear), lineWidth: 0.75)
        )
        .padding(.leading, indent)
        }
        .onHover { hovering = $0 }
        .onDrag {
            NSItemProvider(object: SidebarThreadDragPayload.encode([current.id]) as NSString)
        }
        .help(current.title)
        .contextMenu {
            Button {
                openThread()
            } label: {
                Label(L("Open in Agent", "在 Agent 中打开"), systemImage: "bubble.left.and.text.bubble.right")
            }

            Button {
                AgentSnapshotClipboard.copySessionID(current.id)
                store.showToast(L("Copied Session ID", "已复制会话 ID"))
            } label: {
                Label(L("Copy Session ID", "复制会话 ID"), systemImage: "number")
            }

            Button {
                if let record = store.agentWorkspace.thread(forID: current.id) {
                    AgentSnapshotClipboard.copySessionMetadata(record)
                    store.showToast(L("Copied Session Metadata", "已复制会话元数据"))
                }
            } label: {
                Label(L("Copy Session", "复制会话"), systemImage: "doc.on.doc")
            }

            Divider()

            Button {
                store.agentWorkspace.onSetThreadSettled?(thread.id, true)
            } label: {
                Label(L("Mark Settled", "标记为已收尾"), systemImage: "checkmark.circle")
            }

            Button {
                store.agentWorkspace.onPinThread?(thread.id, !thread.isPinned)
            } label: {
                Label(
                    thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"),
                    systemImage: thread.isPinned ? "pin.slash" : "pin"
                )
            }

            Button {
                store.agentWorkspace.onForkThread?(thread.id)
                store.openAgentWorkspace(recordJumpOrigin: true)
            } label: {
                Label(L("Fork Thread", "分支会话"), systemImage: "arrow.branch")
            }

            Button {
                store.agentWorkspace.onArchiveThread?(thread.id, !thread.isArchived)
            } label: {
                Label(
                    thread.isArchived ? L("Unarchive", "取消归档") : L("Archive Thread", "归档会话"),
                    systemImage: "archivebox"
                )
            }

            Divider()

            Button(role: .destructive) {
                store.agentWorkspace.onDeleteThread?(thread.id)
            } label: {
                Label(L("Delete Thread", "删除会话"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func statusIndicator(hasUnsentDraft: Bool) -> some View {
        let current = thread
        if let pendingInput = current.pendingInputKind {
            AlmaPendingInputStatusIcon(kind: pendingInput, size: 11)
        } else if current.isRunning {
            AlmaWorkingDotGrid(phase: current.dotIndicatorPhase)
        } else if hasUnsentDraft {
            Image(systemName: "square.and.pencil")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.orange)
        } else if isWaiting {
            Image(systemName: "hand.raised.fill")
                .font(.ui(size: 10))
                .foregroundStyle(Color.orange)
        } else if current.hasUnread {
            Circle()
                .fill(Color.difAccent)
                .frame(width: 6.5, height: 6.5)
        } else if current.isPinned {
            Image(systemName: "pin.fill")
                .font(.ui(size: 9.5))
                .foregroundStyle(Color.difAccent)
        } else if current.origin == .review {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.ui(size: 10, weight: .semibold))
                .foregroundStyle(Color.difAccent)
        } else if current.origin == .grouping {
            Image(systemName: "rectangle.3.group")
                .font(.ui(size: 10, weight: .semibold))
                .foregroundStyle(Color.difAccent)
        } else {
            Image(systemName: "bubble.left")
                .font(.ui(size: 10))
                .foregroundStyle(Color.difText3)
        }
    }

    private func openThread() {
        SidebarView.openThread(thread.id, in: project, store: store)
    }
}

/// Shared Shift-range and Cmd-toggle multi-selection reducer for settled thread lists.
enum SettledThreadMultiSelection {
    struct ClickOutcome: Equatable {
        var selectedIDs: Set<UUID>
        var anchorID: UUID?
        var shouldOpenClickedThread: Bool
    }

    static func handleClick(
        clickedID: UUID,
        orderedIDs: [UUID],
        currentSelectedIDs: Set<UUID>,
        activeThreadID: UUID?,
        anchorID: UUID?,
        isCommandPressed: Bool,
        isShiftPressed: Bool
    ) -> ClickOutcome {
        if isCommandPressed {
            var next = currentSelectedIDs
            if next.isEmpty, let activeThreadID, orderedIDs.contains(activeThreadID) {
                next.insert(activeThreadID)
            }
            if next.contains(clickedID) {
                next.remove(clickedID)
            } else {
                next.insert(clickedID)
            }
            return ClickOutcome(selectedIDs: next, anchorID: clickedID, shouldOpenClickedThread: false)
        }
        if isShiftPressed {
            let resolvedAnchor: UUID
            if let anchorID, orderedIDs.contains(anchorID) {
                resolvedAnchor = anchorID
            } else if let activeThreadID, orderedIDs.contains(activeThreadID) {
                resolvedAnchor = activeThreadID
            } else {
                resolvedAnchor = clickedID
            }
            let idStrings = orderedIDs.map(\.uuidString)
            let rangeStrings = ListSelection.range(
                in: idStrings,
                from: resolvedAnchor.uuidString,
                to: clickedID.uuidString
            )
            let rangeIDs = Set(orderedIDs.filter { rangeStrings.contains($0.uuidString) })
            return ClickOutcome(selectedIDs: rangeIDs, anchorID: resolvedAnchor, shouldOpenClickedThread: false)
        }
        return ClickOutcome(selectedIDs: [clickedID], anchorID: clickedID, shouldOpenClickedThread: true)
    }

    static func targetIDsForContextMenu(
        rowID: UUID,
        selectedIDs: Set<UUID>,
        orderedIDs: [UUID]
    ) -> [UUID] {
        guard selectedIDs.contains(rowID), selectedIDs.count > 1 else {
            return [rowID]
        }
        let ordered = orderedIDs.filter { selectedIDs.contains($0) }
        return ordered.isEmpty ? [rowID] : ordered
    }

    static func prune(
        selectedIDs: Set<UUID>,
        anchorID: UUID?,
        validIDs: Set<UUID>
    ) -> (selectedIDs: Set<UUID>, anchorID: UUID?) {
        let pruned = selectedIDs.intersection(validIDs)
        let prunedAnchor = anchorID.flatMap { validIDs.contains($0) ? $0 : nil }
        return (pruned, prunedAnchor)
    }
}

private struct SidebarSettledThreadsPanel: View {
    @Environment(AppStore.self) private var store
    @AppStorage("sidebarSettledGroupByProject") private var groupByProject = false
    @State private var showSearch = false
    @State private var searchText = ""
    @State private var collapsedGroupKeys: Set<String> = []
    @State private var selectedSettledThreadIDs: Set<UUID> = []
    @State private var settledSelectionAnchorID: UUID? = nil

    private var filteredThreads: [SidebarThreadSummary] {
        let source = store.agentWorkspace.sidebarSettledThreads
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return source }
        let (byID, byPath) = SidebarView.projectLookup(for: store.projects)
        return source.filter { item in
            if item.title.localizedCaseInsensitiveContains(needle)
                || (item.worktreePath?.localizedCaseInsensitiveContains(needle) ?? false)
                || (item.repoRootPath?.localizedCaseInsensitiveContains(needle) ?? false) {
                return true
            }
            if let owner = SidebarView.owningProject(for: item, byID: byID, byPath: byPath) {
                return owner.name.localizedCaseInsensitiveContains(needle)
                    || owner.branchLabel.localizedCaseInsensitiveContains(needle)
            }
            return false
        }
    }

    private func visibleOrderedIDs(
        items: [SidebarThreadSummary],
        groups: [SidebarView.SettledThreadSummaryProjectGroup]?
    ) -> [UUID] {
        if let groups {
            return groups
                .filter { !collapsedGroupKeys.contains($0.id) }
                .flatMap { $0.threads.map(\.id) }
        }
        return items.map(\.id)
    }

    private func handleRowClick(
        item: SidebarThreadSummary,
        ownerProject: Project?,
        orderedIDs: [UUID]
    ) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let outcome = SettledThreadMultiSelection.handleClick(
            clickedID: item.id,
            orderedIDs: orderedIDs,
            currentSelectedIDs: selectedSettledThreadIDs,
            activeThreadID: store.agentWorkspace.selectedThreadID,
            anchorID: settledSelectionAnchorID,
            isCommandPressed: modifiers.contains(.command),
            isShiftPressed: modifiers.contains(.shift)
        )
        selectedSettledThreadIDs = outcome.selectedIDs
        settledSelectionAnchorID = outcome.anchorID
        if outcome.shouldOpenClickedThread {
            SidebarView.openThread(item.id, in: ownerProject, store: store)
        }
    }

    var body: some View {
        let allSettled = store.agentWorkspace.sidebarSettledThreads
        let items = filteredThreads
        let (byID, byPath) = SidebarView.projectLookup(for: store.projects)
        let groups: [SidebarView.SettledThreadSummaryProjectGroup]? = groupByProject
            ? SidebarView.groupSettledThreadSummaries(items, projects: store.projects)
            : nil
        let orderedIDs = visibleOrderedIDs(items: items, groups: groups)
        let activeMultiCount = selectedSettledThreadIDs.count

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                SectionLabel(text: L("Settled", "已收尾"))

                Text("\(allSettled.count)")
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

                Spacer(minLength: 4)

                IconButton(
                    symbol: "folder",
                    help: groupByProject
                        ? L("Flat List", "平铺显示")
                        : L("Group by Project", "按项目分组"),
                    isActive: groupByProject,
                    size: 11
                ) {
                    withAnimation(.snappy(duration: 0.16)) {
                        groupByProject.toggle()
                    }
                }

                IconButton(
                    symbol: "archivebox",
                    help: store.agentWorkspace.includeArchivedThreads
                        ? L("Hide Archived Threads", "隐藏已归档会话")
                        : L("Show Archived Threads", "显示已归档会话"),
                    isActive: store.agentWorkspace.includeArchivedThreads,
                    size: 11
                ) {
                    store.agentWorkspace.includeArchivedThreads.toggle()
                }

                IconButton(
                    symbol: "magnifyingglass",
                    help: L("Filter Settled Threads", "筛选已收尾会话"),
                    isActive: showSearch || !searchText.isEmpty,
                    size: 11
                ) {
                    withAnimation(.snappy(duration: 0.16)) {
                        if showSearch {
                            searchText = ""
                            showSearch = false
                        } else {
                            showSearch = true
                        }
                    }
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.top, 8)
            .padding(.bottom, 4)

            if showSearch || !searchText.isEmpty {
                FilterField(text: $searchText, placeholder: L("Filter settled", "筛选已收尾"))
            }

            if items.isEmpty {
                VStack(spacing: 4) {
                    Spacer(minLength: 6)
                    Text(allSettled.isEmpty
                        ? L("No settled threads", "暂无已收尾会话")
                        : L("No matching threads", "没有匹配的会话"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                    Spacer(minLength: 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if let groups {
                            ForEach(groups) { group in
                                let isCollapsed = collapsedGroupKeys.contains(group.id)
                                settledGroupHeader(group, isCollapsed: isCollapsed)
                                AlmaCollapsibleContent(isExpanded: !isCollapsed) {
                                    VStack(spacing: 2) {
                                        ForEach(group.threads) { item in
                                            let owner = SidebarView.owningProject(for: item, byID: byID, byPath: byPath)
                                            let rootProject = SidebarView.rootOwningProject(
                                                for: item,
                                                projects: store.projects,
                                                byID: byID,
                                                byPath: byPath
                                            ) ?? group.project
                                            let contextTargets = SettledThreadMultiSelection.targetIDsForContextMenu(
                                                rowID: item.id,
                                                selectedIDs: selectedSettledThreadIDs,
                                                orderedIDs: orderedIDs
                                            )
                                            SidebarSettledThreadRow(
                                                thread: item,
                                                ownerProject: owner,
                                                iconProject: rootProject,
                                                subtitle: subtitle(for: item, owner: owner, omitRootProjectName: true),
                                                isSelected: store.agentWorkspace.selectedThreadID == item.id,
                                                isMultiSelected: selectedSettledThreadIDs.count > 1 && selectedSettledThreadIDs.contains(item.id),
                                                contextMenuTargetIDs: contextTargets,
                                                onRowClick: {
                                                    handleRowClick(item: item, ownerProject: owner, orderedIDs: orderedIDs)
                                                },
                                                onClearMultiSelection: {
                                                    selectedSettledThreadIDs.removeAll()
                                                    settledSelectionAnchorID = nil
                                                }
                                            )
                                            .padding(.leading, 10)
                                        }
                                    }
                                }
                            }
                        } else {
                            ForEach(items) { item in
                                let owner = SidebarView.owningProject(for: item, byID: byID, byPath: byPath)
                                let rootProject = SidebarView.rootOwningProject(
                                    for: item,
                                    projects: store.projects,
                                    byID: byID,
                                    byPath: byPath
                                )
                                let contextTargets = SettledThreadMultiSelection.targetIDsForContextMenu(
                                    rowID: item.id,
                                    selectedIDs: selectedSettledThreadIDs,
                                    orderedIDs: orderedIDs
                                )
                                SidebarSettledThreadRow(
                                    thread: item,
                                    ownerProject: owner,
                                    iconProject: rootProject,
                                    subtitle: subtitle(for: item, owner: owner, omitRootProjectName: false),
                                    isSelected: store.agentWorkspace.selectedThreadID == item.id,
                                    isMultiSelected: selectedSettledThreadIDs.count > 1 && selectedSettledThreadIDs.contains(item.id),
                                    contextMenuTargetIDs: contextTargets,
                                    onRowClick: {
                                        handleRowClick(item: item, ownerProject: owner, orderedIDs: orderedIDs)
                                    },
                                    onClearMultiSelection: {
                                        selectedSettledThreadIDs.removeAll()
                                        settledSelectionAnchorID = nil
                                    }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
            }
        }
        .onChange(of: allSettled.map(\.id)) { _, newIDs in
            let pruned = SettledThreadMultiSelection.prune(
                selectedIDs: selectedSettledThreadIDs,
                anchorID: settledSelectionAnchorID,
                validIDs: Set(newIDs)
            )
            selectedSettledThreadIDs = pruned.selectedIDs
            settledSelectionAnchorID = pruned.anchorID
        }
    }

    private func settledGroupHeader(_ group: SidebarView.SettledThreadSummaryProjectGroup, isCollapsed: Bool) -> some View {
        Button {
            withAnimation(.almaDisclosureSpring) {
                if isCollapsed {
                    collapsedGroupKeys.remove(group.id)
                } else {
                    collapsedGroupKeys.insert(group.id)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.ui(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .animation(.almaDisclosureSpring, value: isCollapsed)
                    .frame(width: UI.s(10))

                if let proj = group.project {
                    ProjectAvatar(
                        name: proj.name,
                        size: 14,
                        customIconData: store.settings.projectCustomIconData(forRepoPath: proj.url.path)
                    )
                } else {
                    ProjectAvatar(name: group.title, size: 14, customIconData: nil)
                }

                Text(group.title)
                    .font(.ui(size: 11, weight: .bold))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text("\(group.threads.count)")
                    .font(.ui(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 0.5)
                    .background(Capsule().fill(Color.difText.opacity(0.06)))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .difHelp(isCollapsed ? L("Expand settled threads in \(group.title)", "展开 \(group.title) 的已收尾会话") : L("Collapse settled threads in \(group.title)", "折叠 \(group.title) 的已收尾会话"))
    }

    private func subtitle(for thread: SidebarThreadSummary, owner: Project?, omitRootProjectName: Bool) -> String {
        var parts: [String] = []
        if let owner {
            let rootName = owner.worktreeOf.flatMap { store.project($0)?.name }
            if omitRootProjectName {
                if rootName != nil, owner.name != rootName {
                    parts.append(owner.name)
                }
            } else if let rootName, rootName != owner.name {
                parts.append("\(rootName)/\(owner.name)")
            } else {
                parts.append(owner.name)
            }
            let branch = owner.branchLabel
            if !branch.isEmpty {
                parts.append(branch)
            }
        } else if !omitRootProjectName, let wt = thread.worktreePath, !wt.isEmpty {
            parts.append((wt as NSString).lastPathComponent)
        } else if !omitRootProjectName, let repo = thread.repoRootPath, !repo.isEmpty {
            parts.append((repo as NSString).lastPathComponent)
        } else {
            parts.append(thread.updatedAt.formatted(.relative(presentation: .named)))
        }
        if thread.isArchived {
            parts.append(L("Archived", "已归档"))
        }
        if parts.isEmpty {
            parts.append(thread.updatedAt.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }
}

private struct SidebarSettledThreadRow: View {
    let thread: SidebarThreadSummary
    let ownerProject: Project?
    let iconProject: Project?
    let subtitle: String
    var isSelected: Bool
    var isMultiSelected: Bool = false
    var contextMenuTargetIDs: [UUID] = []
    var onRowClick: (() -> Void)? = nil
    var onClearMultiSelection: (() -> Void)? = nil

    @Environment(AppStore.self) private var store
    @State private var hovering = false

    private var isHighlighted: Bool {
        isSelected || isMultiSelected
    }

    private var customIconData: Data? {
        if let iconProject,
           let data = store.settings.projectCustomIconData(forRepoPath: iconProject.url.path) {
            return data
        }
        if let ownerProject,
           let data = store.settings.projectCustomIconData(forRepoPath: ownerProject.url.path) {
            return data
        }
        return nil
    }

    private var fallbackProjectName: String? {
        if let iconProject { return iconProject.name }
        if let ownerProject { return ownerProject.name }
        if let repo = thread.repoRootPath, !repo.isEmpty {
            return (repo as NSString).lastPathComponent
        }
        if let wt = thread.worktreePath, !wt.isEmpty {
            return (wt as NSString).lastPathComponent
        }
        return nil
    }

    var body: some View {
        let effectiveTargets = contextMenuTargetIDs.isEmpty ? [thread.id] : contextMenuTargetIDs
        let isBatchContext = effectiveTargets.count > 1

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Group {
                    if let pendingInput = thread.pendingInputKind {
                        AlmaPendingInputStatusIcon(kind: pendingInput, size: 11)
                    } else if thread.isRunning {
                        AlmaWorkingDotGrid(phase: thread.dotIndicatorPhase)
                    } else if let name = fallbackProjectName {
                        ProjectAvatar(
                            name: name,
                            size: 14,
                            customIconData: customIconData
                        )
                    } else {
                        Image(systemName: "folder")
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                    }
                }
                .frame(width: UI.s(15), height: UI.s(15))

                VStack(alignment: .leading, spacing: 1) {
                    Text(thread.title)
                        .font(.ui(size: 12, weight: isHighlighted ? .semibold : .medium))
                        .foregroundStyle(isHighlighted ? Color.difText : Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.ui(size: 10))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if let onRowClick {
                    onRowClick()
                } else {
                    openThread()
                }
            }
            .difHelp(subtitle.isEmpty ? thread.title : "\(thread.title)\n\(subtitle)")

            if hovering || isSelected {
                Button {
                    store.agentWorkspace.onSetThreadSettled?(thread.id, false)
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText2)
                }
                .buttonStyle(.plain)
                .help(L("Reopen as Active", "重新标记为待处理"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isMultiSelected ? Color.difAccent.opacity(0.18) : (isSelected ? Color.difSelection : (hovering ? Color.difHover : Color.clear)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isMultiSelected ? Color.difAccent.opacity(0.55) : (isSelected ? Color.difAccent.opacity(0.32) : (hovering ? Color.difText.opacity(0.08) : Color.clear)),
                    lineWidth: isMultiSelected ? 1.0 : 0.75
                )
        )
        .onHover { hovering = $0 }
        .onDrag {
            NSItemProvider(object: SidebarThreadDragPayload.encode(effectiveTargets) as NSString)
        }
        .contextMenu {
            if isBatchContext {
                Button {
                    for id in effectiveTargets {
                        store.agentWorkspace.onSetThreadSettled?(id, false)
                    }
                    onClearMultiSelection?()
                } label: {
                    Label(
                        L("Reopen \(effectiveTargets.count) Threads", "重新标记 \(effectiveTargets.count) 个会话为待处理"),
                        systemImage: "arrow.uturn.backward.circle"
                    )
                }

                Button {
                    onClearMultiSelection?()
                } label: {
                    Label(L("Clear Selection", "取消多选"), systemImage: "xmark.circle")
                }

                Divider()

                Button(role: .destructive) {
                    store.agentWorkspace.onDeleteThreads?(effectiveTargets)
                } label: {
                    Label(
                        L("Delete \(effectiveTargets.count) Threads…", "删除选中的 \(effectiveTargets.count) 个会话…"),
                        systemImage: "trash"
                    )
                }
            } else {
                Button {
                    openThread()
                } label: {
                    Label(L("Open in Agent", "在 Agent 中打开"), systemImage: "bubble.left.and.text.bubble.right")
                }

                Button {
                    AgentSnapshotClipboard.copySessionID(thread.id)
                    store.showToast(L("Copied Session ID", "已复制会话 ID"))
                } label: {
                    Label(L("Copy Session ID", "复制会话 ID"), systemImage: "number")
                }

                Button {
                    if let record = store.agentWorkspace.thread(forID: thread.id) {
                        AgentSnapshotClipboard.copySessionMetadata(record)
                        store.showToast(L("Copied Session Metadata", "已复制会话元数据"))
                    }
                } label: {
                    Label(L("Copy Session", "复制会话"), systemImage: "doc.on.doc")
                }

                Button {
                    store.agentWorkspace.onSetThreadSettled?(thread.id, false)
                } label: {
                    Label(L("Reopen as Active", "重新标记为待处理"), systemImage: "arrow.uturn.backward.circle")
                }

                Divider()

                Button(role: .destructive) {
                    store.agentWorkspace.onDeleteThread?(thread.id)
                } label: {
                    Label(L("Delete Thread…", "删除会话…"), systemImage: "trash")
                }
            }
        }
    }

    private func openThread() {
        SidebarView.openThread(thread.id, in: ownerProject, store: store)
    }
}

/// Shown when there are no projects yet.
struct WelcomeView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(spacing: 18) {
            // The app's own icon; its tile fills about 80% of the image (Apple's grid), so it shows at about 54 pt.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: UI.s(68), height: UI.s(68))
            VStack(spacing: 6) {
                Text(L("Welcome to \(appName)", "欢迎使用 \(appName)"))
                    .font(.ui(size: 22, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Text(L("A featherweight viewer for Git changes.", "一个极轻量的 Git 变更查看器。"))
                    .font(.ui(size: 13))
                    .foregroundStyle(Color.difText2)
            }
            Button {
                store.presentAddProject()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                    Text(L("Add a Git Repository", "添加 Git 仓库"))
                    KeyCaps(shortcut: "⌘N")
                }
                .font(.ui(size: 13, weight: .medium))
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .foregroundStyle(Color.difText)
                .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Add a Git repository or workspace (⌘N)", "添加 Git 仓库或工作区 (⌘N)"))
            .titlebarClickGuard()
            Text(L("…or drop folders anywhere in this window", "…或者把文件夹拖进这个窗口"))
                .font(.ui(size: 12))
                .foregroundStyle(Color.difText3)
            if FolderAccess.shared.isNeeded {
                // The sandbox asks once per folder chosen; the folder of all the repositories asks once for all of them.
                Text(L("Tip: choose the folder that holds all your repositories. \(appName) finds every one in it, and you grant access only once.",
                       "提示：直接选存放所有仓库的文件夹，\(appName) 会找出其中的每个仓库，只需授权一次。"))
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowDragArea())
    }
}
