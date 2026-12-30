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
    @State private var projectsScrollGate = AlmaScrollInteractionGate(settleDelayMs: 140)

    var body: some View {
        let rows = store.projectRows
        let lookup = AppEnvironment.isAppStore
            ? (byID: [UUID: Project](), byPath: [String: Project]())
            : Self.projectLookup(for: store.projects)
        let activeByProject = AppEnvironment.isAppStore
            ? [UUID: [SidebarThreadSummary]]()
            : Self.activeThreadSummariesByProjectID(
                threads: store.agentWorkspace.sidebarActiveThreads,
                byID: lookup.byID,
                byPath: lookup.byPath
            )
        let unlinkedActive = AppEnvironment.isAppStore
            ? [SidebarThreadSummary]()
            : Self.unlinkedActiveThreadSummaries(
                threads: store.agentWorkspace.sidebarActiveThreads,
                byID: lookup.byID,
                byPath: lookup.byPath
            )
        let draftsByProject = AppEnvironment.isAppStore
            ? [UUID: [AgentDraftThread]]()
            : Self.draftsByProjectID(
                projects: store.projects,
                drafts: store.agentWorkspace.visibleDraftThreads,
                byID: lookup.byID,
                byPath: lookup.byPath
            )
        let unlinkedDrafts = AppEnvironment.isAppStore
            ? [AgentDraftThread]()
            : Self.unlinkedDrafts(
                projects: store.projects,
                drafts: store.agentWorkspace.visibleDraftThreads,
                byID: lookup.byID,
                byPath: lookup.byPath
            )
        let collapsedForkParentIDs = AppEnvironment.isAppStore
            ? Set<UUID>()
            : store.agentWorkspace.collapsedSidebarForkParentIDs
        let expandedStowedGroupKeys = AppEnvironment.isAppStore
            ? Set<String>()
            : store.agentWorkspace.expandedSidebarStowedGroupKeys
        let normalByProject: [UUID: [SidebarThreadSummary]] = AppEnvironment.isAppStore
            ? [:]
            : activeByProject.mapValues { $0.filter { !$0.isStowed } }
        let stowedByProject: [UUID: [SidebarThreadSummary]] = AppEnvironment.isAppStore
            ? [:]
            : activeByProject.mapValues { $0.filter(\.isStowed) }
        let unlinkedNormal = AppEnvironment.isAppStore ? [] : unlinkedActive.filter { !$0.isStowed }
        let unlinkedStowed = AppEnvironment.isAppStore ? [] : unlinkedActive.filter(\.isStowed)
        let activeStowedGroupKeys: Set<String> = AppEnvironment.isAppStore ? [] : {
            var keys = Set<String>()
            for (pid, list) in stowedByProject where !list.isEmpty {
                keys.insert(Self.stowedGroupKey(forProjectID: pid))
            }
            if !unlinkedStowed.isEmpty {
                keys.insert(Self.unlinkedStowedGroupKey)
            }
            return keys
        }()
        let forkNodesByProject: [UUID: [SidebarForkTreeNode]] = AppEnvironment.isAppStore
            ? [:]
            : Dictionary(uniqueKeysWithValues: normalByProject.map { (pid, list) in
                (pid, SidebarForkTree.buildNodes(from: list, collapsedParentIDs: collapsedForkParentIDs))
            })
        let stowedForkNodesByProject: [UUID: [SidebarForkTreeNode]] = AppEnvironment.isAppStore
            ? [:]
            : Dictionary(uniqueKeysWithValues: stowedByProject.map { (pid, list) in
                (pid, SidebarForkTree.buildNodes(from: list, collapsedParentIDs: collapsedForkParentIDs))
            })
        let unlinkedForkNodes: [SidebarForkTreeNode] = AppEnvironment.isAppStore
            ? []
            : SidebarForkTree.buildNodes(from: unlinkedNormal, collapsedParentIDs: collapsedForkParentIDs)
        let unlinkedStowedForkNodes: [SidebarForkTreeNode] = AppEnvironment.isAppStore
            ? []
            : SidebarForkTree.buildNodes(from: unlinkedStowed, collapsedParentIDs: collapsedForkParentIDs)
        let expandedSubagentRowCount: Int = AppEnvironment.isAppStore ? 0 : {
            let expandedIDs = store.agentWorkspace.expandedSidebarSubagentParentIDs
            guard !expandedIDs.isEmpty else { return 0 }
            let childrenByParent = store.agentWorkspace.sidebarChildThreadsByParentID
            let collapsedNestedIDs = store.agentWorkspace.collapsedNestedChildParentIDs
            func countVisibleDescendants(of parentID: UUID, visited: inout Set<UUID>) -> Int {
                guard let children = childrenByParent[parentID], !children.isEmpty else { return 0 }
                var sum = children.count
                for child in children {
                    if let cid = child.threadID,
                       !collapsedNestedIDs.contains(cid),
                       visited.insert(cid).inserted {
                        sum += countVisibleDescendants(of: cid, visited: &visited)
                    }
                }
                return sum
            }
            var total = 0
            for row in rows {
                let project = store.projects[row.index]
                guard !store.collapsedProjects.contains(project.url.path) else { continue }
                for node in forkNodesByProject[project.id] ?? [] where expandedIDs.contains(node.thread.id) {
                    var visited: Set<UUID> = [node.thread.id]
                    total += countVisibleDescendants(of: node.thread.id, visited: &visited)
                }
                let stowedKey = Self.stowedGroupKey(forProjectID: project.id)
                if expandedStowedGroupKeys.contains(stowedKey) {
                    for node in stowedForkNodesByProject[project.id] ?? [] where expandedIDs.contains(node.thread.id) {
                        var visited: Set<UUID> = [node.thread.id]
                        total += countVisibleDescendants(of: node.thread.id, visited: &visited)
                    }
                }
            }
            if !unlinkedGroupCollapsed {
                for node in unlinkedForkNodes where expandedIDs.contains(node.thread.id) {
                    var visited: Set<UUID> = [node.thread.id]
                    total += countVisibleDescendants(of: node.thread.id, visited: &visited)
                }
                if expandedStowedGroupKeys.contains(Self.unlinkedStowedGroupKey) {
                    for node in unlinkedStowedForkNodes where expandedIDs.contains(node.thread.id) {
                        var visited: Set<UUID> = [node.thread.id]
                        total += countVisibleDescendants(of: node.thread.id, visited: &visited)
                    }
                }
            }
            return total
        }()
        let activeThreadCount: Int = AppEnvironment.isAppStore ? 0 : {
            var total = 0
            for row in rows {
                let project = store.projects[row.index]
                guard !store.collapsedProjects.contains(project.url.path) else { continue }
                total += (forkNodesByProject[project.id]?.count ?? 0) + (draftsByProject[project.id]?.count ?? 0)
                let stowedNodes = stowedForkNodesByProject[project.id] ?? []
                if !stowedNodes.isEmpty {
                    total += 1
                    if expandedStowedGroupKeys.contains(Self.stowedGroupKey(forProjectID: project.id)) {
                        total += stowedNodes.count
                    }
                }
            }
            if !unlinkedGroupCollapsed {
                total += unlinkedForkNodes.count + unlinkedDrafts.count
                if !unlinkedStowedForkNodes.isEmpty {
                    total += 1
                    if expandedStowedGroupKeys.contains(Self.unlinkedStowedGroupKey) {
                        total += unlinkedStowedForkNodes.count
                    }
                }
            }
            return total
        }()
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
                    activeThreadCount: activeThreadCount,
                    expandedSubagentRowCount: expandedSubagentRowCount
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
                            stowedByProject: stowedByProject,
                            forkNodesByProject: forkNodesByProject,
                            stowedForkNodesByProject: stowedForkNodesByProject,
                            draftsByProject: draftsByProject,
                            unlinkedActiveThreads: unlinkedActive,
                            unlinkedStowedThreads: unlinkedStowed,
                            unlinkedForkNodes: unlinkedForkNodes,
                            unlinkedStowedForkNodes: unlinkedStowedForkNodes,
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
                        stowedByProject: stowedByProject,
                        forkNodesByProject: forkNodesByProject,
                        stowedForkNodesByProject: stowedForkNodesByProject,
                        draftsByProject: draftsByProject,
                        unlinkedActiveThreads: unlinkedActive,
                        unlinkedStowedThreads: unlinkedStowed,
                        unlinkedForkNodes: unlinkedForkNodes,
                        unlinkedStowedForkNodes: unlinkedStowedForkNodes,
                        unlinkedDrafts: unlinkedDrafts
                    )
                        .frame(maxHeight: .infinity)
                    sidebarFooter
                }
                .islandCard(background: .difSidebar)
            }
        }
        .onChange(of: activeStowedGroupKeys) { _, newKeys in
            store.agentWorkspace.pruneSidebarStowedGroups(keeping: newKeys)
        }
        .task {
            await SidebarRelativeTimeClock.shared.runWhileMounted()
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

    static let unlinkedStowedGroupKey = "unlinked"

    static func stowedGroupKey(forProjectID projectID: UUID) -> String {
        "project:\(projectID.uuidString)"
    }

    private enum SidebarPrimaryRowItem: Identifiable {
        case project(
            id: UUID,
            project: Project,
            row: ProjectTree.Row,
            hasChildren: Bool,
            nested: Bool,
            parent: Project?,
            hasChildWorktrees: Bool,
            hasFollowingSiblingWorktree: Bool,
            directSessionCount: Int,
            collapsedSessionState: SidebarCollapsedSessionBadgeState
        )
        case draft(
            project: Project?,
            draft: AgentDraftThread,
            depth: Int,
            isWorktreeOwner: Bool,
            continuingTrunkDepth: Int?
        )
        case activeThread(
            project: Project?,
            thread: SidebarThreadSummary,
            depth: Int,
            isWorktreeOwner: Bool,
            continuingTrunkDepth: Int?,
            isSubagentExpanded: Bool,
            hasExpandedSubagentChildren: Bool,
            forkNode: SidebarForkTreeNode,
            isForkFamilyHighlighted: Bool
        )
        case childThread(
            project: Project?,
            parentThreadID: UUID,
            child: SidebarChildThreadItem,
            depth: Int,
            isWorktreeOwner: Bool,
            continuingTrunkDepth: Int?,
            parentForkDepth: Int,
            continuingForkTrunkDepths: [Int],
            isForkFamilyHighlighted: Bool,
            hasFollowingSiblingChild: Bool,
            nestingLevel: Int,
            continuingSubagentTrunkLevels: [Int],
            hasExpandedGrandchildren: Bool,
            isGrandchildrenExpanded: Bool
        )
        case stowedGroupHeader(
            groupKey: String,
            threadIDs: [UUID],
            count: Int,
            isExpanded: Bool,
            collapsedSessionState: SidebarCollapsedSessionBadgeState,
            hasSelectedThread: Bool,
            depth: Int,
            isWorktreeOwner: Bool,
            continuingTrunkDepth: Int?
        )
        case unlinkedHeader(count: Int, collapsedSessionState: SidebarCollapsedSessionBadgeState)

        var id: String {
            switch self {
            case .project(let id, _, _, _, _, _, _, _, _, _):
                return "proj:\(id.uuidString)"
            case .draft(_, let draft, _, _, _):
                return "draft:\(draft.id.uuidString)"
            case .activeThread(_, let thread, _, _, _, _, _, _, _):
                return "thread:\(thread.id.uuidString)"
            case .childThread(_, let parentThreadID, let child, _, _, _, _, _, _, _, _, _, _, _):
                return "child:\(parentThreadID.uuidString):\(child.id)"
            case .stowedGroupHeader(let groupKey, _, _, _, _, _, _, _, _):
                return "stowed:\(groupKey)"
            case .unlinkedHeader:
                return "unlinked-header"
            }
        }
    }

    private func buildPrimaryFlatItems(
        rows: [ProjectTree.Row],
        activeByProject: [UUID: [SidebarThreadSummary]],
        stowedByProject: [UUID: [SidebarThreadSummary]],
        forkNodesByProject: [UUID: [SidebarForkTreeNode]],
        stowedForkNodesByProject: [UUID: [SidebarForkTreeNode]],
        draftsByProject: [UUID: [AgentDraftThread]],
        unlinkedActiveThreads: [SidebarThreadSummary],
        unlinkedStowedThreads: [SidebarThreadSummary],
        unlinkedForkNodes: [SidebarForkTreeNode],
        unlinkedStowedForkNodes: [SidebarForkTreeNode],
        unlinkedDrafts: [AgentDraftThread],
        childThreadsByParent: [UUID: [SidebarChildThreadItem]],
        expandedSubagentParentIDs: Set<UUID>,
        collapsedNestedChildParentIDs: Set<UUID>,
        expandedStowedGroupKeys: Set<String>,
        selectedThreadID: UUID?
    ) -> [SidebarPrimaryRowItem] {
        let rowItems = rows.map { ProjectRowItem(project: store.projects[$0.index], row: $0) }
        let nested = !rowItems.isEmpty
        let count = rowItems.count

        // Precompute worktree trunk continuity in a single O(P) reverse pass instead of O(P^2) scanning.
        var hasChildWorktreesFlags = [Bool](repeating: false, count: count)
        var hasFollowingSiblingFlags = [Bool](repeating: false, count: count)
        var seenWorktreeParents: Set<UUID> = []
        for idx in stride(from: count - 1, through: 0, by: -1) {
            let proj = rowItems[idx].project
            if let parentID = proj.worktreeOf {
                hasFollowingSiblingFlags[idx] = seenWorktreeParents.contains(parentID)
                seenWorktreeParents.insert(parentID)
            } else {
                hasChildWorktreesFlags[idx] = seenWorktreeParents.contains(proj.id)
            }
        }

        var flat: [SidebarPrimaryRowItem] = []
        flat.reserveCapacity(count + unlinkedActiveThreads.count + unlinkedDrafts.count + 8)

        func appendForkTreeGroup(
            _ nodes: [SidebarForkTreeNode],
            project: Project?,
            depth: Int,
            isWorktreeOwner: Bool,
            continuingTrunkDepth: Int?
        ) {
            let highlightedFamilyRootID: UUID? = {
                guard let selectedThreadID else { return nil }
                if let direct = nodes.first(where: { $0.thread.id == selectedThreadID }) {
                    return direct.forkFamilyRootID
                }
                func subtreeContainsSelected(parentID: UUID, visited: inout Set<UUID>) -> Bool {
                    guard let children = childThreadsByParent[parentID] else { return false }
                    for child in children {
                        if child.threadID == selectedThreadID {
                            return true
                        }
                        if let cid = child.threadID,
                           visited.insert(cid).inserted,
                           subtreeContainsSelected(parentID: cid, visited: &visited) {
                            return true
                        }
                    }
                    return false
                }
                for node in nodes {
                    var visited: Set<UUID> = [node.thread.id]
                    if subtreeContainsSelected(parentID: node.thread.id, visited: &visited) {
                        return node.forkFamilyRootID
                    }
                }
                return nil
            }()

            for node in nodes {
                let thread = node.thread
                let children = childThreadsByParent[thread.id] ?? []
                let isExpanded = expandedSubagentParentIDs.contains(thread.id)
                let hasExpandedChildren = isExpanded && !children.isEmpty
                let isFamilyHighlighted = highlightedFamilyRootID != nil
                    && highlightedFamilyRootID == node.forkFamilyRootID
                    && (node.forkDepth > 0 || node.forkDescendantCount > 0)

                flat.append(.activeThread(
                    project: project,
                    thread: thread,
                    depth: depth,
                    isWorktreeOwner: isWorktreeOwner,
                    continuingTrunkDepth: continuingTrunkDepth,
                    isSubagentExpanded: isExpanded,
                    hasExpandedSubagentChildren: hasExpandedChildren,
                    forkNode: node,
                    isForkFamilyHighlighted: isFamilyHighlighted
                ))
                if hasExpandedChildren {
                    var childForkTrunks = node.continuingForkTrunkDepths
                    if (node.forkDepth > 0 && node.hasFollowingSiblingFork)
                        || (node.forkDepth >= SidebarTreeGeometry.maxVisualForkDepth && node.hasVisibleForkChildren) {
                        let parentTrunk = max(0, SidebarTreeGeometry.clampedForkDepth(node.forkDepth) - 1)
                        if !childForkTrunks.contains(parentTrunk) {
                            childForkTrunks.append(parentTrunk)
                        }
                    }
                    if node.hasVisibleForkChildren && node.forkDepth < SidebarTreeGeometry.maxVisualForkDepth {
                        let ownTrunk = SidebarTreeGeometry.clampedForkDepth(node.forkDepth)
                        if !childForkTrunks.contains(ownTrunk) {
                            childForkTrunks.append(ownTrunk)
                        }
                    }
                    func appendChildSubtree(
                        parentThreadID: UUID,
                        children: [SidebarChildThreadItem],
                        nestingLevel: Int,
                        continuingSubagentLevels: [Int],
                        visitedParents: inout Set<UUID>
                    ) {
                        let clampedLevel = min(max(0, nestingLevel), SidebarTreeGeometry.maxVisualSubagentDepth)
                        for (childIdx, child) in children.enumerated() {
                            let hasFollowingSibling = childIdx < children.count - 1
                            let grandchildren: [SidebarChildThreadItem] = {
                                guard let cid = child.threadID, !visitedParents.contains(cid) else { return [] }
                                return childThreadsByParent[cid] ?? []
                            }()
                            let isGrandExpanded = !grandchildren.isEmpty
                                && child.threadID.map { !collapsedNestedChildParentIDs.contains($0) } == true
                            let opensNewTrunk = isGrandExpanded && nestingLevel < SidebarTreeGeometry.maxVisualSubagentDepth
                            let connectsBelow = hasFollowingSibling
                                || (isGrandExpanded && nestingLevel >= SidebarTreeGeometry.maxVisualSubagentDepth)
                            flat.append(.childThread(
                                project: project,
                                parentThreadID: parentThreadID,
                                child: child,
                                depth: depth,
                                isWorktreeOwner: isWorktreeOwner,
                                continuingTrunkDepth: continuingTrunkDepth,
                                parentForkDepth: node.forkDepth,
                                continuingForkTrunkDepths: childForkTrunks,
                                isForkFamilyHighlighted: isFamilyHighlighted,
                                hasFollowingSiblingChild: connectsBelow,
                                nestingLevel: clampedLevel,
                                continuingSubagentTrunkLevels: continuingSubagentLevels,
                                hasExpandedGrandchildren: opensNewTrunk,
                                isGrandchildrenExpanded: isGrandExpanded
                            ))
                            if isGrandExpanded, let cid = child.threadID, visitedParents.insert(cid).inserted {
                                var nextContinuing = continuingSubagentLevels
                                if hasFollowingSibling
                                    && nestingLevel < SidebarTreeGeometry.maxVisualSubagentDepth
                                    && !nextContinuing.contains(clampedLevel) {
                                    nextContinuing.append(clampedLevel)
                                }
                                appendChildSubtree(
                                    parentThreadID: cid,
                                    children: grandchildren,
                                    nestingLevel: nestingLevel + 1,
                                    continuingSubagentLevels: nextContinuing,
                                    visitedParents: &visitedParents
                                )
                            }
                        }
                    }

                    var visitedChildParents: Set<UUID> = [thread.id]
                    appendChildSubtree(
                        parentThreadID: thread.id,
                        children: children,
                        nestingLevel: 0,
                        continuingSubagentLevels: [],
                        visitedParents: &visitedChildParents
                    )
                }
            }
        }

        func appendStowedGroup(
            groupKey: String,
            threads stowedThreads: [SidebarThreadSummary],
            forkNodes stowedForkNodes: [SidebarForkTreeNode],
            project: Project?,
            depth: Int,
            isWorktreeOwner: Bool,
            continuingTrunkDepth: Int?
        ) {
            guard !stowedThreads.isEmpty else { return }
            let isStowedExpanded = expandedStowedGroupKeys.contains(groupKey)
            let stowedState: SidebarCollapsedSessionBadgeState = isStowedExpanded
                ? .idle
                : SidebarCollapsedSessionBadgeState.resolve(
                    threads: stowedThreads,
                    childThreadsByParent: childThreadsByParent
                )
            let hasSelectedInStowed = !isStowedExpanded && Self.threadGroupContainsSelected(
                threads: stowedThreads,
                childThreadsByParent: childThreadsByParent,
                selectedThreadID: selectedThreadID
            )
            flat.append(.stowedGroupHeader(
                groupKey: groupKey,
                threadIDs: stowedThreads.map(\.id),
                count: stowedThreads.count,
                isExpanded: isStowedExpanded,
                collapsedSessionState: stowedState,
                hasSelectedThread: hasSelectedInStowed,
                depth: depth,
                isWorktreeOwner: isWorktreeOwner,
                continuingTrunkDepth: continuingTrunkDepth
            ))
            if isStowedExpanded {
                appendForkTreeGroup(
                    stowedForkNodes,
                    project: project,
                    depth: depth,
                    isWorktreeOwner: isWorktreeOwner,
                    continuingTrunkDepth: continuingTrunkDepth
                )
            }
        }

        for idx in 0..<count {
            let item = rowItems[idx]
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
            let hasChildWorktrees = project.worktreeOf == nil && hasChildWorktreesFlags[idx]
            let hasFollowingSameParentWorktree = project.worktreeOf != nil && hasFollowingSiblingFlags[idx]
            let continuingTrunkOwnerDepth: Int? = {
                if project.worktreeOf == nil {
                    return hasChildWorktrees ? row.depth : nil
                }
                return hasFollowingSameParentWorktree ? max(0, row.depth - 1) : nil
            }()

            let collapsedSessionState: SidebarCollapsedSessionBadgeState = (isCollapsed && totalDirectSessions > 0)
                ? SidebarCollapsedSessionBadgeState.resolve(
                    threads: projectThreads,
                    childThreadsByParent: childThreadsByParent
                )
                : .idle

            flat.append(.project(
                id: project.id,
                project: project,
                row: row,
                hasChildren: hasCollapsible,
                nested: nested,
                parent: row.parent.map { store.projects[$0] },
                hasChildWorktrees: hasChildWorktrees,
                hasFollowingSiblingWorktree: hasFollowingSameParentWorktree,
                directSessionCount: totalDirectSessions,
                collapsedSessionState: collapsedSessionState
            ))

            if !isCollapsed {
                let isWorktreeOwner = project.worktreeOf != nil
                for draft in projectDrafts {
                    flat.append(.draft(
                        project: project,
                        draft: draft,
                        depth: row.depth,
                        isWorktreeOwner: isWorktreeOwner,
                        continuingTrunkDepth: continuingTrunkOwnerDepth
                    ))
                }
                appendForkTreeGroup(
                    AppEnvironment.isAppStore ? [] : (forkNodesByProject[project.id] ?? []),
                    project: project,
                    depth: row.depth,
                    isWorktreeOwner: isWorktreeOwner,
                    continuingTrunkDepth: continuingTrunkOwnerDepth
                )
                if !AppEnvironment.isAppStore {
                    appendStowedGroup(
                        groupKey: Self.stowedGroupKey(forProjectID: project.id),
                        threads: stowedByProject[project.id] ?? [],
                        forkNodes: stowedForkNodesByProject[project.id] ?? [],
                        project: project,
                        depth: row.depth,
                        isWorktreeOwner: isWorktreeOwner,
                        continuingTrunkDepth: continuingTrunkOwnerDepth
                    )
                }
            }
        }

        if !AppEnvironment.isAppStore && (!unlinkedDrafts.isEmpty || !unlinkedActiveThreads.isEmpty) {
            let unlinkedCount = unlinkedDrafts.count + unlinkedActiveThreads.count
            let unlinkedCollapsedState: SidebarCollapsedSessionBadgeState = (unlinkedGroupCollapsed && unlinkedCount > 0)
                ? SidebarCollapsedSessionBadgeState.resolve(
                    threads: unlinkedActiveThreads,
                    childThreadsByParent: childThreadsByParent
                )
                : .idle
            flat.append(.unlinkedHeader(count: unlinkedCount, collapsedSessionState: unlinkedCollapsedState))
            if !unlinkedGroupCollapsed {
                for draft in unlinkedDrafts {
                    flat.append(.draft(
                        project: nil,
                        draft: draft,
                        depth: 0,
                        isWorktreeOwner: false,
                        continuingTrunkDepth: nil
                    ))
                }
                appendForkTreeGroup(
                    unlinkedForkNodes,
                    project: nil,
                    depth: 0,
                    isWorktreeOwner: false,
                    continuingTrunkDepth: nil
                )
                appendStowedGroup(
                    groupKey: Self.unlinkedStowedGroupKey,
                    threads: unlinkedStowedThreads,
                    forkNodes: unlinkedStowedForkNodes,
                    project: nil,
                    depth: 0,
                    isWorktreeOwner: false,
                    continuingTrunkDepth: nil
                )
            }
        }

        return flat
    }

    private static func threadGroupContainsSelected(
        threads: [SidebarThreadSummary],
        childThreadsByParent: [UUID: [SidebarChildThreadItem]],
        selectedThreadID: UUID?
    ) -> Bool {
        guard let selectedThreadID else { return false }
        var visited = Set<UUID>()
        func visitChildren(of parentID: UUID) -> Bool {
            guard let children = childThreadsByParent[parentID] else { return false }
            for child in children {
                if child.threadID == selectedThreadID { return true }
                if let cid = child.threadID, visited.insert(cid).inserted, visitChildren(of: cid) {
                    return true
                }
            }
            return false
        }
        for thread in threads {
            if thread.id == selectedThreadID { return true }
            if visited.insert(thread.id).inserted, visitChildren(of: thread.id) {
                return true
            }
        }
        return false
    }

    private func projects(
        rows: [ProjectTree.Row],
        activeByProject: [UUID: [SidebarThreadSummary]],
        stowedByProject: [UUID: [SidebarThreadSummary]],
        forkNodesByProject: [UUID: [SidebarForkTreeNode]],
        stowedForkNodesByProject: [UUID: [SidebarForkTreeNode]],
        draftsByProject: [UUID: [AgentDraftThread]],
        unlinkedActiveThreads: [SidebarThreadSummary],
        unlinkedStowedThreads: [SidebarThreadSummary],
        unlinkedForkNodes: [SidebarForkTreeNode],
        unlinkedStowedForkNodes: [SidebarForkTreeNode],
        unlinkedDrafts: [AgentDraftThread]
    ) -> some View {
        let flatItems = buildPrimaryFlatItems(
            rows: rows,
            activeByProject: activeByProject,
            stowedByProject: stowedByProject,
            forkNodesByProject: forkNodesByProject,
            stowedForkNodesByProject: stowedForkNodesByProject,
            draftsByProject: draftsByProject,
            unlinkedActiveThreads: unlinkedActiveThreads,
            unlinkedStowedThreads: unlinkedStowedThreads,
            unlinkedForkNodes: unlinkedForkNodes,
            unlinkedStowedForkNodes: unlinkedStowedForkNodes,
            unlinkedDrafts: unlinkedDrafts,
            childThreadsByParent: AppEnvironment.isAppStore ? [:] : store.agentWorkspace.sidebarChildThreadsByParentID,
            expandedSubagentParentIDs: AppEnvironment.isAppStore ? [] : store.agentWorkspace.expandedSidebarSubagentParentIDs,
            collapsedNestedChildParentIDs: AppEnvironment.isAppStore ? [] : store.agentWorkspace.collapsedNestedChildParentIDs,
            expandedStowedGroupKeys: AppEnvironment.isAppStore ? [] : store.agentWorkspace.expandedSidebarStowedGroupKeys,
            selectedThreadID: store.agentWorkspace.activeDraftID == nil ? store.agentWorkspace.selectedThreadID : nil
        )
        return ScrollView {
            LazyVStack(spacing: Self.rowSpacing) {
                ForEach(flatItems) { item in
                    switch item {
                    case .project(
                        _,
                        let project,
                        let row,
                        let hasChildren,
                        let nested,
                        let parent,
                        let hasChildWorktrees,
                        let hasFollowingSiblingWorktree,
                        let directSessionCount,
                        let collapsedSessionState
                    ):
                        ProjectRow(
                            project: project,
                            isSelected: project.id == store.selectedProjectID,
                            depth: row.depth,
                            hasChildren: hasChildren,
                            nested: nested,
                            parent: parent,
                            hasChildWorktrees: hasChildWorktrees,
                            hasFollowingSiblingWorktree: hasFollowingSiblingWorktree,
                            directSessionCount: directSessionCount,
                            collapsedSessionState: collapsedSessionState
                        )
                        .frame(height: Self.rowHeight)

                    case .draft(let project, let draft, let depth, let isWorktreeOwner, let continuingTrunkDepth):
                        SidebarDraftThreadRow(
                            project: project,
                            draft: draft,
                            depth: depth,
                            isWorktreeOwner: isWorktreeOwner,
                            continuingWorktreeTrunkOwnerDepth: continuingTrunkDepth,
                            isSelected: store.agentWorkspace.activeDraftID == draft.id
                        )
                        .frame(height: Self.threadRowHeight)

                    case .activeThread(
                        let project,
                        let thread,
                        let depth,
                        let isWorktreeOwner,
                        let continuingTrunkDepth,
                        let isSubagentExpanded,
                        let hasExpandedSubagentChildren,
                        let forkNode,
                        let isForkFamilyHighlighted
                    ):
                        SidebarActiveThreadRow(
                            project: project,
                            thread: thread,
                            depth: depth,
                            isWorktreeOwner: isWorktreeOwner,
                            continuingWorktreeTrunkOwnerDepth: continuingTrunkDepth,
                            isSubagentExpanded: isSubagentExpanded,
                            hasExpandedSubagentChildren: hasExpandedSubagentChildren,
                            forkNode: forkNode,
                            isForkFamilyHighlighted: isForkFamilyHighlighted,
                            isSelected: store.agentWorkspace.selectedThreadID == thread.id
                                && store.agentWorkspace.activeDraftID == nil
                        )
                        .frame(height: Self.threadRowHeight)

                    case .childThread(
                        let project,
                        let parentThreadID,
                        let child,
                        let depth,
                        let isWorktreeOwner,
                        let continuingTrunkDepth,
                        let parentForkDepth,
                        let continuingForkTrunkDepths,
                        let isForkFamilyHighlighted,
                        let hasFollowingSiblingChild,
                        let nestingLevel,
                        let continuingSubagentTrunkLevels,
                        let hasExpandedGrandchildren,
                        let isGrandchildrenExpanded
                    ):
                        SidebarSubagentChildRow(
                            project: project,
                            parentThreadID: parentThreadID,
                            child: child,
                            depth: depth,
                            isWorktreeOwner: isWorktreeOwner,
                            continuingWorktreeTrunkOwnerDepth: continuingTrunkDepth,
                            parentForkDepth: parentForkDepth,
                            continuingForkTrunkDepths: continuingForkTrunkDepths,
                            isForkFamilyHighlighted: isForkFamilyHighlighted,
                            hasFollowingSiblingChild: hasFollowingSiblingChild,
                            nestingLevel: nestingLevel,
                            continuingSubagentTrunkLevels: continuingSubagentTrunkLevels,
                            hasExpandedGrandchildren: hasExpandedGrandchildren,
                            isGrandchildrenExpanded: isGrandchildrenExpanded,
                            isSelected: child.threadID != nil
                                && ((child.isSideChat
                                    && store.agentWorkspace.activeSideChatThreadID == child.threadID
                                    && !store.agentWorkspace.isSideChatMinimizedToOrb
                                    && !store.agentWorkspace.hasClosedActiveSession)
                                    || (!child.isSideChat && store.agentWorkspace.selectedThreadID == child.threadID))
                                && store.agentWorkspace.activeDraftID == nil
                        )
                        .frame(height: Self.childThreadRowHeight)

                    case .stowedGroupHeader(
                        let groupKey,
                        let threadIDs,
                        let count,
                        let isExpanded,
                        let collapsedSessionState,
                        let hasSelectedThread,
                        let depth,
                        let isWorktreeOwner,
                        let continuingTrunkDepth
                    ):
                        SidebarStowedGroupHeaderRow(
                            groupKey: groupKey,
                            threadIDs: threadIDs,
                            count: count,
                            isExpanded: isExpanded,
                            collapsedSessionState: collapsedSessionState,
                            hasSelectedThread: hasSelectedThread,
                            depth: depth,
                            isWorktreeOwner: isWorktreeOwner,
                            continuingWorktreeTrunkOwnerDepth: continuingTrunkDepth
                        )
                        .frame(height: Self.threadRowHeight)

                    case .unlinkedHeader(let count, let collapsedSessionState):
                        unlinkedGroupHeader(count: count, collapsedSessionState: collapsedSessionState)
                            .frame(height: UI.s(30))
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, Self.bottomPadding)
            .background(SidebarScrollGateBridge(gate: projectsScrollGate))
        }
        .environment(\.almaScrollInteractionGate, projectsScrollGate)
    }

    private func unlinkedGroupHeader(
        count: Int,
        collapsedSessionState: SidebarCollapsedSessionBadgeState
    ) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.18)) {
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

                    if unlinkedGroupCollapsed && count > 0 {
                        SidebarCollapsedSessionBadgeView(
                            count: count,
                            state: collapsedSessionState,
                            isSelected: false
                        )
                    } else {
                        Text("\(count)")
                            .font(.ui(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.difText3)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difText.opacity(0.08)))
                    }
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
    static var childThreadRowHeight: CGFloat { UI.s(24) }
    static let rowSpacing: CGFloat = 2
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
        activeThreadCount: Int = 0,
        expandedSubagentRowCount: Int = 0
    ) -> CGFloat {
        let step = rowHeight + rowSpacing
        let threadStep = threadRowHeight + rowSpacing
        let childStep = childThreadRowHeight + rowSpacing
        let all = CGFloat(max(1, count)) * step
            + CGFloat(max(0, activeThreadCount)) * threadStep
            + CGFloat(max(0, expandedSubagentRowCount)) * childStep
            - rowSpacing + bottomPadding
        if let chosen {
            return CGFloat(clampedChoice(CGFloat(chosen), room: room, dividerHeight: dividerHeight))
        }
        if activeThreadCount > 0 || expandedSubagentRowCount > 0 {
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
            .filter { !$0.isSettled && !$0.isArchived && !$0.isNestedChildThread }
            .sorted(by: ThreadSortOrder.standard)

        var grouped: [UUID: [AgentThreadRecord]] = [:]
        for thread in active {
            guard let owner = owningProject(for: thread, byID: byID, byPath: byPath) else { continue }
            grouped[owner.id, default: []].append(thread)
        }
        return grouped
    }

    static func activeThreadSummariesByProjectID(
        threads: [SidebarThreadSummary],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> [UUID: [SidebarThreadSummary]] {
        var grouped: [UUID: [SidebarThreadSummary]] = [:]
        for thread in threads where !thread.isSettled && !thread.isArchived && (!thread.isNestedChildThread || thread.isPromotedOrphanChild) {
            guard let owner = owningProject(for: thread, byID: byID, byPath: byPath) else { continue }
            grouped[owner.id, default: []].append(thread)
        }
        return grouped
    }

    static func activeThreadSummariesByProjectID(projects: [Project], threads: [SidebarThreadSummary]) -> [UUID: [SidebarThreadSummary]] {
        let (byID, byPath) = projectLookup(for: projects)
        return activeThreadSummariesByProjectID(threads: threads, byID: byID, byPath: byPath)
    }

    static func unlinkedActiveThreads(projects: [Project], threads: [AgentThreadRecord]) -> [AgentThreadRecord] {
        let (byID, byPath) = projectLookup(for: projects)
        return threads
            .filter { !$0.isSettled && !$0.isArchived && !$0.isNestedChildThread }
            .filter { owningProject(for: $0, byID: byID, byPath: byPath) == nil }
            .sorted(by: ThreadSortOrder.standard)
    }

    static func unlinkedActiveThreadSummaries(
        threads: [SidebarThreadSummary],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> [SidebarThreadSummary] {
        threads.filter { thread in
            !thread.isSettled && !thread.isArchived && (!thread.isNestedChildThread || thread.isPromotedOrphanChild)
                && owningProject(for: thread, byID: byID, byPath: byPath) == nil
        }
    }

    static func unlinkedActiveThreadSummaries(projects: [Project], threads: [SidebarThreadSummary]) -> [SidebarThreadSummary] {
        let (byID, byPath) = projectLookup(for: projects)
        return unlinkedActiveThreadSummaries(threads: threads, byID: byID, byPath: byPath)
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

    static func draftsByProjectID(
        projects: [Project],
        drafts: [AgentDraftThread],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> [UUID: [AgentDraftThread]] {
        var grouped: [UUID: [AgentDraftThread]] = [:]
        for draft in drafts where draft.hasUserContent {
            if let owner = owningDraftProject(for: draft, projects: projects, byID: byID, byPath: byPath) {
                grouped[owner.id, default: []].append(draft)
            }
        }
        return grouped
    }

    static func draftsByProjectID(projects: [Project], drafts: [AgentDraftThread]) -> [UUID: [AgentDraftThread]] {
        let (byID, byPath) = projectLookup(for: projects)
        return draftsByProjectID(projects: projects, drafts: drafts, byID: byID, byPath: byPath)
    }

    static func unlinkedDrafts(
        projects: [Project],
        drafts: [AgentDraftThread],
        byID: [UUID: Project],
        byPath: [String: Project]
    ) -> [AgentDraftThread] {
        drafts.filter { draft in
            guard draft.hasUserContent else { return false }
            return owningDraftProject(for: draft, projects: projects, byID: byID, byPath: byPath) == nil
        }
    }

    static func unlinkedDrafts(projects: [Project], drafts: [AgentDraftThread]) -> [AgentDraftThread] {
        let (byID, byPath) = projectLookup(for: projects)
        return unlinkedDrafts(projects: projects, drafts: drafts, byID: byID, byPath: byPath)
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

    static func rootOwningProject(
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

    static func copySessionMetadata(threadID: UUID, store: AppStore) {
        if let onCopy = store.agentWorkspace.onCopySessionMetadata {
            onCopy(threadID)
            return
        }
        if let record = store.agentWorkspace.thread(forID: threadID) {
            AgentSnapshotClipboard.copySessionMetadata(record)
            store.showToast(L("Copied Session Metadata", "已复制会话元数据"))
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
    @Environment(\.almaScrollInteractionGate) private var scrollGate
    @State private var hovering = false
    @State private var anchorBox = BranchLabelAnchorBox()

    var body: some View {
        let open = store.popup == .gitGraph && store.gitGraph.projectID == project.id
        let lit = hovering || open
        Button {
            let rect = anchorBox.windowRect() ?? store.branchLabelFrame(for: project.id) ?? .zero
            store.toggleGitGraph(for: project, anchor: CGPoint(x: rect.minX, y: rect.maxY + 4))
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
        .onHover { isHovering in
            if isHovering && scrollGate?.isScrollActive == true { return }
            if hovering != isHovering { hovering = isHovering }
        }
        .help(help)
        .background(
            BranchLabelAnchorView(box: anchorBox, projectID: project.id, store: store)
        )
    }

    private var help: String {
        let tracking = project.status.upstream.map { L("Tracking \($0)", "跟踪 \($0)") }
        let action = L("Branches and commit graph (⌥⌘B)", "分支与提交树 (⌥⌘B)")
        return [tracking, action].compactMap { $0 }.joined(separator: "\n")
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
    var collapsedSessionState: SidebarCollapsedSessionBadgeState = .idle
    @Environment(AppStore.self) private var store
    @Environment(\.almaScrollInteractionGate) private var scrollGate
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
                        withAnimation(.snappy(duration: 0.18)) {
                            store.toggleCollapsed(project)
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                            .animation(.snappy(duration: 0.18), value: collapsed)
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
                SidebarCollapsedSessionBadgeView(
                    count: directSessionCount,
                    state: collapsedSessionState,
                    isSelected: isSelected
                )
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
                .onHover { isHovering in
                    if isHovering && scrollGate?.isScrollActive == true { return }
                    if hoveringChangesBadge != isHovering { hoveringChangesBadge = isHovering }
                }
                .help(L("Open Changes (\(changes))", "打开变更页面 (\(changes))"))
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
        .onHover { isHovering in
            if isHovering && scrollGate?.isScrollActive == true { return }
            if hovering != isHovering { hovering = isHovering }
        }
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
        .help(projectHelpText(collapsed: collapsed, changes: changes))
        .onDemandContextMenu {
            buildContextMenu(collapsed: collapsed, hasChildren: hasChildren)
        }
    }

    private func projectHelpText(collapsed: Bool, changes: Int) -> String {
        var text = collapsed && changes > project.changes.count
            ? project.url.path + "\n" + L("\(changes - project.changes.count) changes folded away under it",
                                          "折叠起来的项目里有 \(changes - project.changes.count) 处改动")
            : (project.worktreeOf != nil ? L("Work tree", "工作树") + " · " + project.url.path : project.url.path)
        if store.settings.autoFetchEnabled && store.isAutoFetchDisabled(for: project) {
            text += "\n" + L("Auto-fetch disabled for this project", "已关闭此项目的自动拉取")
        }
        return text
    }

    private func buildContextMenu(collapsed: Bool, hasChildren: Bool) -> NSMenu {
        let menu = NSMenu()
        if !project.needsAccess, !store.gitMissing {
            if !AppEnvironment.isAppStore {
                menu.addItem(SidebarMenuBuilder.item(L("New Thread Here", "在此新建会话")) {
                    store.createAgentThread(in: project, createNewWorktree: false)
                })
                menu.addItem(SidebarMenuBuilder.item(L("New Worktree & Thread", "新建 Worktree 并启动会话")) {
                    store.createAgentThread(in: project, createNewWorktree: true)
                })
                menu.addItem(.separator())
            }
            menu.addItem(SidebarMenuBuilder.item(L("New Branch…", "新建分支…")) { store.newBranch(in: project) })
            menu.addItem(SidebarMenuBuilder.item(L("New Tag…", "新建标签…")) { store.newTag(in: project) })
            menu.addItem(SidebarMenuBuilder.item(L("New Worktree…", "新建工作树…")) { store.presentNewWorktree(for: project) })
            menu.addItem(SidebarMenuBuilder.item(L("New Worktree & Move Changes…", "新建工作树并移动未提交改动…")) {
                store.presentNewWorktree(for: project, moveUncommittedChanges: true)
            })
            menu.addItem(.separator())
        }
        menu.addItem(SidebarMenuBuilder.item(L("Reveal in Finder", "在 Finder 中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([project.url])
        })
        let containingParentURL: URL? = store.projects
            .filter { $0.id != project.id && ProjectPathResolver.relativePath(of: project.url, inside: $0.url) != nil }
            .max { $0.url.standardizedFileURL.path.count < $1.url.standardizedFileURL.path.count }?
            .url
        let resolvedProjectPaths = ProjectPathResolver.resolve(fileURL: project.url, repoURL: containingParentURL)
        if let relativePath = resolvedProjectPaths.relativePath {
            menu.addItem(SidebarMenuBuilder.item(L("Copy Relative Path", "复制相对工程路径")) {
                store.copyPathString(relativePath)
            })
        }
        menu.addItem(SidebarMenuBuilder.item(L("Copy Absolute Path", "复制绝对路径")) {
            store.copyPathString(resolvedProjectPaths.absolutePath)
        })
        menu.addItem(SidebarMenuBuilder.item(L("Refresh", "刷新")) { store.refreshAndDiscover(project) })
        if !project.needsAccess, !store.gitMissing {
            let isDisabled = store.isAutoFetchDisabled(for: project)
            if store.settings.autoFetchEnabled {
                menu.addItem(SidebarMenuBuilder.item(
                    isDisabled
                        ? L("Enable Auto-Fetch for This Project", "开启此项目的自动拉取")
                        : L("Disable Auto-Fetch for This Project", "关闭此项目的自动拉取")
                ) {
                    store.setAutoFetchDisabled(!isDisabled, for: project)
                })
            } else if isDisabled {
                menu.addItem(SidebarMenuBuilder.item(
                    L("Enable Auto-Fetch for This Project (Follow Global)", "恢复此项目自动拉取（跟随全局）")
                ) {
                    store.setAutoFetchDisabled(false, for: project)
                })
            } else {
                let globalOff = SidebarMenuBuilder.item(L("Auto-Fetch (Disabled Globally)", "自动拉取（全局已关闭）")) {}
                globalOff.isEnabled = false
                menu.addItem(globalOff)
            }
        }
        if project.worktreeOf == nil {
            menu.addItem(.separator())
            menu.addItem(SidebarMenuBuilder.item(L("Change Project Icon…", "修改项目图标…")) {
                let repoPath = project.url.path
                Task { @MainActor in
                    if let png = await EntityIconUtils.pickCustomIconPNGData(
                        title: L("Choose Icon for \(project.name)", "为 \(project.name) 选择项目图标")
                    ) {
                        store.settings.setProjectCustomIconData(png, forRepoPath: repoPath)
                    }
                }
            })
            if store.settings.projectCustomIconData(forRepoPath: project.url.path) != nil {
                menu.addItem(SidebarMenuBuilder.item(L("Reset Default Icon", "恢复默认图标")) {
                    store.settings.setProjectCustomIconData(nil, forRepoPath: project.url.path)
                })
            }
        }
        menu.addItem(.separator())
        if hasChildren {
            menu.addItem(SidebarMenuBuilder.item(collapsed ? L("Expand", "展开") : L("Collapse", "折叠")) {
                withAnimation(.snappy(duration: 0.18)) {
                    store.toggleCollapsed(project)
                }
            })
        }
        if !project.isDerived {
            let moveUp = SidebarMenuBuilder.item(L("Move Up", "上移")) { store.move(project, by: -1) }
            moveUp.isEnabled = store.canMove(project, by: -1)
            menu.addItem(moveUp)
            let moveDown = SidebarMenuBuilder.item(L("Move Down", "下移")) { store.move(project, by: 1) }
            moveDown.isEnabled = store.canMove(project, by: 1)
            menu.addItem(moveDown)
            menu.addItem(.separator())
        }
        if project.worktreeOf != nil, !project.needsAccess, !store.gitMissing {
            menu.addItem(SidebarMenuBuilder.item(L("Merge into Original Branch…", "合并提交到原分支…")) {
                store.mergeWorktreeIntoBaseBranch(project)
            })
            menu.addItem(SidebarMenuBuilder.item(L("Delete Worktree…", "删除工作树（移除磁盘目录）…")) {
                store.confirmDeleteWorktree(project)
            })
        }
        if !project.isDerived {
            menu.addItem(SidebarMenuBuilder.item(L("Remove from \(appName)", "从 \(appName) 中移除")) {
                store.requestRemoveProject(project)
            })
        }
        return menu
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
    @Environment(\.almaScrollInteractionGate) private var scrollGate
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
        .onHover { isHovering in
            if isHovering && scrollGate?.isScrollActive == true { return }
            if hovering != isHovering { hovering = isHovering }
        }
        .help(L("New Agent Thread", "新建 Agent 会话"))
    }
}

private struct RowActionButton: View {
    var symbol: String
    var count: Int = 0
    var help: String
    var highlighted = false
    var action: () -> Void
    @Environment(\.almaScrollInteractionGate) private var scrollGate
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
        .onHover { isHovering in
            if isHovering && scrollGate?.isScrollActive == true { return }
            if hovering != isHovering { hovering = isHovering }
        }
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

/// Sidebar tree node projecting fork lineage within a single project/unlinked active thread group.
struct SidebarForkTreeNode: Equatable, Sendable {
    let thread: SidebarThreadSummary
    /// Nesting level within the fork tree (`0` = root, `1` = direct fork, `2+` = nested fork).
    let forkDepth: Int
    /// Root thread ID of the fork family containing this thread.
    let forkFamilyRootID: UUID
    /// Total count of active forked descendants under this thread in the same group.
    let forkDescendantCount: Int
    /// True when this node has active fork children and is currently expanded.
    let hasVisibleForkChildren: Bool
    /// True when this node has active fork children and is currently collapsed.
    let isForkCollapsed: Bool
    /// True when this fork node has another sibling fork following it under the same parent.
    let hasFollowingSiblingFork: Bool
    /// Clamped ancestor fork trunk depths that must continue vertically past this row.
    let continuingForkTrunkDepths: [Int]
    /// True when `thread.forkedFromThreadID != nil` but its source thread is not present in this group.
    let isDetachedFork: Bool
}

enum SidebarForkTree {
    /// Builds an ordered flat list of fork tree nodes for one sidebar group (project/worktree/unlinked).
    /// Forks stay expanded by default and collapse only when their parent ID is in `collapsedParentIDs`.
    static func buildNodes(
        from threads: [SidebarThreadSummary],
        collapsedParentIDs: Set<UUID> = []
    ) -> [SidebarForkTreeNode] {
        guard !threads.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })

        // Resolve valid in-group fork parent with cycle protection.
        // Walk only already-accepted edges in `parentByChildID` so solely the back-edge closing
        // a cycle is rejected, preserving valid descendants hanging off nodes in the cycle.
        var parentByChildID: [UUID: UUID] = [:]
        for thread in threads {
            guard let candidateParent = thread.forkedFromThreadID,
                  candidateParent != thread.id,
                  byID[candidateParent] != nil else {
                continue
            }
            var cursor: UUID? = candidateParent
            var visited: Set<UUID> = [thread.id]
            var formsCycle = false
            while let current = cursor {
                if !visited.insert(current).inserted {
                    formsCycle = true
                    break
                }
                cursor = parentByChildID[current]
            }
            if !formsCycle {
                parentByChildID[thread.id] = candidateParent
            }
        }

        var childrenByParent: [UUID: [SidebarThreadSummary]] = [:]
        var roots: [SidebarThreadSummary] = []
        roots.reserveCapacity(threads.count)
        for thread in threads {
            if let parentID = parentByChildID[thread.id] {
                childrenByParent[parentID, default: []].append(thread)
            } else {
                roots.append(thread)
            }
        }

        struct SubtreeMetrics {
            var earliestPin: ThreadSortOrder.PinKey?
            var maxUpdatedAt: Date
            var descendantCount: Int
        }
        var metricsCache: [UUID: SubtreeMetrics] = [:]
        func metrics(for thread: SidebarThreadSummary) -> SubtreeMetrics {
            if let cached = metricsCache[thread.id] { return cached }
            var result = SubtreeMetrics(
                earliestPin: thread.pinSortKey,
                maxUpdatedAt: thread.updatedAt,
                descendantCount: 0
            )
            for child in childrenByParent[thread.id] ?? [] {
                let cm = metrics(for: child)
                if let childPin = cm.earliestPin, result.earliestPin.map({ childPin < $0 }) ?? true {
                    result.earliestPin = childPin
                }
                if cm.maxUpdatedAt > result.maxUpdatedAt { result.maxUpdatedAt = cm.maxUpdatedAt }
                result.descendantCount += 1 + cm.descendantCount
            }
            metricsCache[thread.id] = result
            return result
        }

        roots.sort { lhs, rhs in
            let lm = metrics(for: lhs)
            let rm = metrics(for: rhs)
            return ThreadSortOrder.areInOrder(lhsPin: lm.earliestPin, rhsPin: rm.earliestPin) {
                if lm.maxUpdatedAt != rm.maxUpdatedAt { return lm.maxUpdatedAt > rm.maxUpdatedAt }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }

        for (parentID, rawChildren) in childrenByParent {
            childrenByParent[parentID] = rawChildren.sorted { lhs, rhs in
                let lm = metrics(for: lhs)
                let rm = metrics(for: rhs)
                return ThreadSortOrder.areInOrder(lhsPin: lm.earliestPin, rhsPin: rm.earliestPin) {
                    if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id.uuidString < rhs.id.uuidString
                }
            }
        }

        var output: [SidebarForkTreeNode] = []
        output.reserveCapacity(threads.count)

        func emit(
            _ thread: SidebarThreadSummary,
            forkDepth: Int,
            familyRootID: UUID,
            hasFollowingSiblingFork: Bool,
            continuingForkTrunkDepths: [Int]
        ) {
            let directChildren = childrenByParent[thread.id] ?? []
            let totalDescendants = metrics(for: thread).descendantCount
            let isCollapsed = !directChildren.isEmpty && collapsedParentIDs.contains(thread.id)
            let hasVisibleChildren = !directChildren.isEmpty && !isCollapsed
            let isDetachedFork = forkDepth == 0 && thread.forkedFromThreadID != nil

            output.append(SidebarForkTreeNode(
                thread: thread,
                forkDepth: forkDepth,
                forkFamilyRootID: familyRootID,
                forkDescendantCount: totalDescendants,
                hasVisibleForkChildren: hasVisibleChildren,
                isForkCollapsed: isCollapsed,
                hasFollowingSiblingFork: hasFollowingSiblingFork,
                continuingForkTrunkDepths: continuingForkTrunkDepths,
                isDetachedFork: isDetachedFork
            ))

            guard hasVisibleChildren else { return }
            var childContinuing = continuingForkTrunkDepths
            if forkDepth > 0 && hasFollowingSiblingFork {
                let parentTrunk = max(0, min(forkDepth, SidebarTreeGeometry.maxVisualForkDepth) - 1)
                if !childContinuing.contains(parentTrunk) {
                    childContinuing.append(parentTrunk)
                }
            }
            for (idx, child) in directChildren.enumerated() {
                emit(
                    child,
                    forkDepth: forkDepth + 1,
                    familyRootID: familyRootID,
                    hasFollowingSiblingFork: idx < directChildren.count - 1,
                    continuingForkTrunkDepths: childContinuing
                )
            }
        }

        for root in roots {
            emit(
                root,
                forkDepth: 0,
                familyRootID: root.id,
                hasFollowingSiblingFork: false,
                continuingForkTrunkDepths: []
            )
        }
        return output
    }
}

/// Shared horizontal geometry aligning parent projects, linked worktree connectors, and indented session rows.
@MainActor
enum SidebarTreeGeometry {
    nonisolated static let maxVisualForkDepth = 2

    nonisolated static func clampedForkDepth(_ depth: Int) -> Int {
        min(max(0, depth), maxVisualForkDepth)
    }

    static func trunkX(ownerDepth: Int) -> CGFloat {
        CGFloat(ownerDepth) * UI.s(12) + UI.s(12)
    }

    static func worktreeLeading(ownerDepth: Int, nested: Bool) -> CGFloat {
        CGFloat(ownerDepth) * UI.s(12) + (nested ? UI.s(22) : UI.s(20))
    }

    static func avatarStemAnchorX(ownerDepth: Int, nested: Bool) -> CGFloat {
        CGFloat(ownerDepth) * UI.s(12) + (nested ? UI.s(30) : UI.s(20))
    }

    static func sessionIndent(ownerDepth: Int, isWorktreeOwner: Bool, forkDepth: Int = 0) -> CGFloat {
        let base: CGFloat = isWorktreeOwner
            ? CGFloat(max(0, ownerDepth - 1)) * UI.s(12) + UI.s(40)
            : CGFloat(ownerDepth) * UI.s(12) + UI.s(24)
        return base + CGFloat(clampedForkDepth(forkDepth)) * UI.s(18)
    }

    static func forkTrunkX(ownerDepth: Int, isWorktreeOwner: Bool, parentForkDepth: Int) -> CGFloat {
        sessionIndent(ownerDepth: ownerDepth, isWorktreeOwner: isWorktreeOwner, forkDepth: parentForkDepth) + UI.s(11)
    }

    static let maxVisualSubagentDepth = 2

    static func subagentTrunkX(
        ownerDepth: Int,
        isWorktreeOwner: Bool,
        forkDepth: Int = 0,
        nestingLevel: Int = 0
    ) -> CGFloat {
        let clamped = min(max(0, nestingLevel), maxVisualSubagentDepth)
        if clamped == 0 {
            return sessionIndent(ownerDepth: ownerDepth, isWorktreeOwner: isWorktreeOwner, forkDepth: forkDepth) + UI.s(11)
        }
        return subagentChildIndent(
            ownerDepth: ownerDepth,
            isWorktreeOwner: isWorktreeOwner,
            forkDepth: forkDepth,
            nestingLevel: clamped - 1
        ) + UI.s(9)
    }

    static func subagentChildIndent(
        ownerDepth: Int,
        isWorktreeOwner: Bool,
        forkDepth: Int = 0,
        nestingLevel: Int = 0
    ) -> CGFloat {
        let clamped = min(max(0, nestingLevel), maxVisualSubagentDepth)
        return sessionIndent(ownerDepth: ownerDepth, isWorktreeOwner: isWorktreeOwner, forkDepth: forkDepth)
            + UI.s(20)
            + CGFloat(clamped) * UI.s(18)
    }

    static let connectorLineWidth: CGFloat = 0.8
}

private let sidebarWorktreeConnectorOpacity: Double = 0.36

@MainActor
private func strokeSidebarWorktreeConnector(_ path: Path, in context: inout GraphicsContext) {
    context.stroke(
        path,
        with: .color(Color.difText3.opacity(sidebarWorktreeConnectorOpacity)),
        style: StrokeStyle(
            lineWidth: SidebarTreeGeometry.connectorLineWidth,
            lineCap: .butt,
            lineJoin: .round
        )
    )
}

/// Exits every parent project row uniformly from straight beneath its disclosure arrow down along `trunkX`.
struct SidebarParentWorktreeStartLine: View {
    let ownerDepth: Int
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: ownerDepth)
            var p = Path()
            p.move(to: CGPoint(x: trunkX, y: UI.s(28)))
            p.addLine(to: CGPoint(x: trunkX, y: size.height))
            strokeSidebarWorktreeConnector(p, in: &context)
        }
        // Extend Canvas bounds into the inter-row gap because Canvas clips drawing outside its own frame.
        .padding(.bottom, -halfGap)
        .allowsHitTesting(false)
    }
}

/// Connects a linked worktree row onto its parent project's vertical trunk (`├─` or `└─`).
struct SidebarWorktreeBranchLine: View {
    let ownerDepth: Int
    let nested: Bool
    let connectsBelow: Bool
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: ownerDepth)
            let endX = SidebarTreeGeometry.worktreeLeading(ownerDepth: ownerDepth, nested: nested)
            let midY = size.height * 0.5
            var p = Path()
            if connectsBelow {
                p.move(to: CGPoint(x: trunkX, y: 0))
                p.addLine(to: CGPoint(x: trunkX, y: size.height))
                p.move(to: CGPoint(x: trunkX, y: midY))
                p.addLine(to: CGPoint(x: endX, y: midY))
            } else {
                p.move(to: CGPoint(x: trunkX, y: 0))
                p.addArc(
                    tangent1End: CGPoint(x: trunkX, y: midY),
                    tangent2End: CGPoint(x: endX, y: midY),
                    radius: UI.s(4)
                )
                p.addLine(to: CGPoint(x: endX, y: midY))
            }
            strokeSidebarWorktreeConnector(p, in: &context)
        }
        .padding(.vertical, -halfGap)
        .allowsHitTesting(false)
    }
}

/// Continues the parent project's worktree vertical trunk cleanly past intermediate session rows.
struct SidebarWorktreeTrunkPassThroughLine: View {
    let ownerDepth: Int
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            let trunkX = SidebarTreeGeometry.trunkX(ownerDepth: ownerDepth)
            var p = Path()
            p.move(to: CGPoint(x: trunkX, y: 0))
            p.addLine(to: CGPoint(x: trunkX, y: size.height))
            strokeSidebarWorktreeConnector(p, in: &context)
        }
        .padding(.vertical, -halfGap)
        .allowsHitTesting(false)
    }
}

/// Exits an expanded parent session row straight beneath its status indicator into the subagent child tree.
struct SidebarParentSubagentStartLine: View {
    let trunkX: CGFloat
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            var p = Path()
            p.move(to: CGPoint(x: trunkX, y: UI.s(20)))
            p.addLine(to: CGPoint(x: trunkX, y: size.height))
            strokeSidebarWorktreeConnector(p, in: &context)
        }
        .padding(.bottom, -halfGap)
        .allowsHitTesting(false)
    }
}

/// Connects a nested subagent or CLI-spawned child session row onto its parent session's vertical trunk (`├─` or `└─`).
struct SidebarSubagentBranchLine: View {
    let trunkX: CGFloat
    let childLeading: CGFloat
    let connectsBelow: Bool
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            let midY = size.height * 0.5
            var p = Path()
            if connectsBelow {
                p.move(to: CGPoint(x: trunkX, y: 0))
                p.addLine(to: CGPoint(x: trunkX, y: size.height))
                p.move(to: CGPoint(x: trunkX, y: midY))
                p.addLine(to: CGPoint(x: childLeading, y: midY))
            } else {
                let radius = min(UI.s(4), max(0, (childLeading - trunkX) * 0.5))
                p.move(to: CGPoint(x: trunkX, y: 0))
                p.addArc(
                    tangent1End: CGPoint(x: trunkX, y: midY),
                    tangent2End: CGPoint(x: childLeading, y: midY),
                    radius: radius
                )
                p.addLine(to: CGPoint(x: childLeading, y: midY))
            }
            strokeSidebarWorktreeConnector(p, in: &context)
        }
        .padding(.vertical, -halfGap)
        .allowsHitTesting(false)
    }
}

@MainActor
private func strokeSidebarForkConnector(_ path: Path, highlighted: Bool, in context: inout GraphicsContext) {
    context.stroke(
        path,
        with: .color(Color.difAccent.opacity(highlighted ? 0.72 : 0.36)),
        style: StrokeStyle(
            lineWidth: highlighted ? 1.1 : 0.9,
            lineCap: .butt,
            lineJoin: .round
        )
    )
}

/// Exits a source session row straight beneath its status icon into its forked child rows.
struct SidebarParentForkStartLine: View {
    let trunkX: CGFloat
    let highlighted: Bool
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            var p = Path()
            p.move(to: CGPoint(x: trunkX, y: UI.s(20)))
            p.addLine(to: CGPoint(x: trunkX, y: size.height))
            strokeSidebarForkConnector(p, highlighted: highlighted, in: &context)
        }
        .padding(.bottom, -halfGap)
        .allowsHitTesting(false)
    }
}

/// Continues an ancestor fork trunk vertically past intermediate subagent or nested fork rows.
struct SidebarForkTrunkPassThroughLine: View {
    let trunkX: CGFloat
    let highlighted: Bool
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            var p = Path()
            p.move(to: CGPoint(x: trunkX, y: 0))
            p.addLine(to: CGPoint(x: trunkX, y: size.height))
            strokeSidebarForkConnector(p, highlighted: highlighted, in: &context)
        }
        .padding(.vertical, -halfGap)
        .allowsHitTesting(false)
    }
}

/// Connects a forked session row onto its source session's vertical fork trunk (`├─` or `└─`).
struct SidebarForkBranchLine: View {
    let trunkX: CGFloat
    let childLeading: CGFloat
    let connectsBelow: Bool
    let highlighted: Bool
    let halfGap: CGFloat

    var body: some View {
        Canvas { context, size in
            let midY = size.height * 0.5
            let armEnd = max(trunkX + 2, childLeading)
            let radius = min(UI.s(3.5), max(1, (armEnd - trunkX) * 0.45))
            var p = Path()
            if connectsBelow {
                p.move(to: CGPoint(x: trunkX, y: 0))
                p.addLine(to: CGPoint(x: trunkX, y: size.height))
                p.move(to: CGPoint(x: trunkX, y: midY))
                p.addLine(to: CGPoint(x: armEnd, y: midY))
            } else {
                p.move(to: CGPoint(x: trunkX, y: 0))
                p.addArc(
                    tangent1End: CGPoint(x: trunkX, y: midY),
                    tangent2End: CGPoint(x: armEnd, y: midY),
                    radius: radius
                )
                p.addLine(to: CGPoint(x: armEnd, y: midY))
            }
            strokeSidebarForkConnector(p, highlighted: highlighted, in: &context)
        }
        .padding(.vertical, -halfGap)
        .allowsHitTesting(false)
    }
}

private struct SidebarRowIconButton: View {
    let symbol: String
    var size: CGFloat = 11
    var tint: Color = .difText2
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.ui(size: size, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: UI.s(18), height: UI.s(18))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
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
    @Environment(\.almaScrollInteractionGate) private var scrollGate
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
                SidebarRowIconButton(
                    symbol: "xmark",
                    size: 10,
                    tint: .difText3,
                    help: L("Discard Draft", "丢弃草稿")
                ) {
                    store.agentWorkspace.onDiscardDraft?(draft.id)
                }
                .padding(.trailing, 6)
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
        .sidebarRowHover(key: draft.id, scrollGate: scrollGate) { isHovering in
            if hovering != isHovering { hovering = isHovering }
        }
        .help(draft.sidebarPreviewTitle)
        .onDemandContextMenu {
            let menu = NSMenu()
            menu.addItem(SidebarMenuBuilder.item(L("Open Draft", "打开草稿")) {
                SidebarView.openDraft(draft.id, store: store)
            })
            menu.addItem(.separator())
            menu.addItem(SidebarMenuBuilder.item(L("Discard Draft", "丢弃草稿")) {
                store.agentWorkspace.onDiscardDraft?(draft.id)
            })
            return menu
        }
    }
}

private struct SidebarActiveThreadRow: View {
    let project: Project?
    let thread: SidebarThreadSummary
    var depth: Int
    var isWorktreeOwner: Bool = false
    var continuingWorktreeTrunkOwnerDepth: Int? = nil
    var isSubagentExpanded: Bool = false
    var hasExpandedSubagentChildren: Bool = false
    var forkNode: SidebarForkTreeNode? = nil
    var isForkFamilyHighlighted: Bool = false
    var isSelected: Bool

    @Environment(AppStore.self) private var store
    @Environment(\.almaScrollInteractionGate) private var scrollGate
    @State private var hovering = false

    private var isWaiting: Bool {
        thread.latestTurnStatus == .waitingApproval
    }

    private var rowTooltip: String {
        var lines: [String] = [thread.title]
        if thread.isShared {
            lines.append(
                SessionShareLifecycleGuard.sidebarShareTooltip(
                    visitorCount: thread.shareVisitorCount,
                    pendingApprovalCount: thread.sharePendingApprovalCount
                )
            )
        }
        if let sourceTitle = thread.forkSourceTitle {
            lines.append(L("Forked from: \(sourceTitle)", "分叉自：\(sourceTitle)"))
        } else if thread.forkedFromThreadID != nil {
            lines.append(L("Forked session", "分叉会话"))
        }
        if thread.isRunning, let hint = thread.runStatusHint, !hint.isEmpty {
            lines.append(hint)
        }
        if thread.isMuted {
            lines.append(L("Do Not Disturb enabled (errors & confirmations still alert)", "已开启免打扰（报错与需要确认时仍会提醒）"))
        }
        if thread.dailyResetKeepFirstTurnEnabled {
            lines.append(L("Daily 00:00 reset enabled (keeps first turn)", "已开启每日 00:00 重置（仅保留首轮）"))
        }
        return lines.joined(separator: "\n")
    }

    private static func runningDotTint(for level: AgentRunStallLevel) -> Color? {
        switch level {
        case .healthy, .waitingForSubagent, .waitingForCommand:
            return nil
        case .silent:
            return .orange
        case .suspectedStall, .cancelTimeout:
            return Color(nsColor: .systemRed).opacity(0.9)
        }
    }

    var body: some View {
        let current = thread
        let hasUnsentDraft = store.agentWorkspace.sidebarThreadIDsWithUnsentDraft.contains(current.id)
        let forkDepth = forkNode?.forkDepth ?? 0
        let indent = SidebarTreeGeometry.sessionIndent(
            ownerDepth: depth,
            isWorktreeOwner: isWorktreeOwner,
            forkDepth: forkDepth
        )
        let ownTrunkX = SidebarTreeGeometry.subagentTrunkX(
            ownerDepth: depth,
            isWorktreeOwner: isWorktreeOwner,
            forkDepth: forkDepth
        )
        let hasVisibleForkChildren = forkNode?.hasVisibleForkChildren ?? false
        let forkDescendantCount = forkNode?.forkDescendantCount ?? 0
        let isForkCollapsed = forkNode?.isForkCollapsed ?? false
        let continuingForkDepths = forkNode?.continuingForkTrunkDepths ?? []
        let parentVisualForkDepth: Int? = forkDepth > 0
            ? max(0, SidebarTreeGeometry.clampedForkDepth(forkDepth) - 1)
            : nil
        let passThroughForkDepths = continuingForkDepths.filter { $0 != parentVisualForkDepth }

        ZStack(alignment: .leading) {
            if let trunkDepth = continuingWorktreeTrunkOwnerDepth {
                SidebarWorktreeTrunkPassThroughLine(
                    ownerDepth: trunkDepth,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }
            ForEach(passThroughForkDepths, id: \.self) { ancestorForkDepth in
                SidebarForkTrunkPassThroughLine(
                    trunkX: SidebarTreeGeometry.forkTrunkX(
                        ownerDepth: depth,
                        isWorktreeOwner: isWorktreeOwner,
                        parentForkDepth: ancestorForkDepth
                    ),
                    highlighted: isForkFamilyHighlighted,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }
            if let parentVisualForkDepth {
                let branchTrunkX = SidebarTreeGeometry.forkTrunkX(
                    ownerDepth: depth,
                    isWorktreeOwner: isWorktreeOwner,
                    parentForkDepth: parentVisualForkDepth
                )
                SidebarForkBranchLine(
                    trunkX: branchTrunkX,
                    childLeading: indent,
                    connectsBelow: (forkNode?.hasFollowingSiblingFork ?? false)
                        || (forkDepth >= SidebarTreeGeometry.maxVisualForkDepth && hasVisibleForkChildren)
                        || continuingForkDepths.contains(parentVisualForkDepth),
                    highlighted: isForkFamilyHighlighted,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }
            if hasVisibleForkChildren && forkDepth < SidebarTreeGeometry.maxVisualForkDepth {
                SidebarParentForkStartLine(
                    trunkX: ownTrunkX,
                    highlighted: isForkFamilyHighlighted,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            } else if hasExpandedSubagentChildren {
                SidebarParentSubagentStartLine(
                    trunkX: ownTrunkX,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }

            let leadingStatus = resolvedLeadingStatus(hasUnsentDraft: hasUnsentDraft)
            HStack(spacing: 4) {
                HStack(spacing: 5.5) {
                    statusIndicator(for: leadingStatus)
                        .frame(width: UI.s(14), height: UI.s(14))
                        .fixedSize()
                        .layoutPriority(2)

                    if current.forkedFromThreadID != nil {
                        Image(systemName: "arrow.branch")
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(isForkFamilyHighlighted ? Color.difAccent : Color.difAccent.opacity(0.75))
                            .fixedSize()
                            .layoutPriority(2)
                    }

                    Text(current.title)
                        .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    if current.isRunning && hasUnsentDraft {
                        Image(systemName: "square.and.pencil")
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.orange)
                            .fixedSize()
                            .layoutPriority(2)
                            .help(L("Has unsent draft input", "有未发送的草稿内容"))
                    }

                    if current.isPinned && leadingStatus.overridesPinIcon {
                        Image(systemName: "pin.fill")
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .fixedSize()
                            .layoutPriority(2)
                            .help(L("Pinned Thread", "已置顶会话"))
                    }
                }
                .padding(.vertical, 4)
                .padding(.leading, 8)
                .frame(maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { openThread() }
                .layoutPriority(1)

                if current.isMuted {
                    Image(systemName: "bell.slash.fill")
                        .font(.ui(size: 8.5, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .fixedSize()
                        .layoutPriority(2)
                        .help(L("Do Not Disturb On — completion alerts muted; errors & confirmations still alert", "已开启免打扰 — 关闭完成提醒，报错与需要确认时仍会提醒"))
                }

                if current.dailyResetKeepFirstTurnEnabled {
                    Image(systemName: "clock.arrow.2.circlepath")
                        .font(.ui(size: 8.5, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .fixedSize()
                        .layoutPriority(2)
                        .help(L("Daily 00:00 reset enabled (keeps first turn)", "已开启每日 00:00 重置（仅保留首轮）"))
                }

                if current.isShared {
                    SidebarSharedSessionBadge(
                        visitorCount: current.shareVisitorCount,
                        pendingApprovalCount: current.sharePendingApprovalCount
                    ) {
                        openThread()
                        store.agentWorkspace.requestedSharePopoverThreadID = current.id
                    }
                    .fixedSize()
                    .layoutPriority(2)
                }

                if current.subagentCount > 0 {
                    subagentCountPill(current: current)
                        .fixedSize()
                        .layoutPriority(2)
                }

                if forkDescendantCount > 0 {
                    forkCountPill(
                        threadID: current.id,
                        count: forkDescendantCount,
                        isCollapsed: isForkCollapsed
                    )
                    .fixedSize()
                    .layoutPriority(2)
                }

                Color.clear
                    .frame(minWidth: 2, maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { openThread() }
                    .layoutPriority(0)

                if hovering {
                    HStack(spacing: 1) {
                        SidebarRowIconButton(
                            symbol: current.isPinned ? "pin.fill" : "pin",
                            size: 10.5,
                            tint: current.isPinned ? .difAccent : .difText2,
                            help: current.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话")
                        ) {
                            store.agentWorkspace.onPinThread?(current.id, !current.isPinned)
                        }
                        SidebarRowIconButton(
                            symbol: "doc.on.doc",
                            size: 10.5,
                            tint: .difText2,
                            help: L("Copy Session", "复制会话")
                        ) {
                            copySessionMetadata(threadID: current.id)
                        }
                        SidebarRowIconButton(
                            symbol: "checkmark.circle",
                            size: 11.5,
                            tint: .difAdded,
                            help: L("Settle Thread", "标记为已收尾")
                        ) {
                            store.agentWorkspace.onSetThreadSettled?(current.id, true)
                        }
                        SidebarRowIconButton(
                            symbol: "trash",
                            size: 10.5,
                            tint: .difRemoved.opacity(0.88),
                            help: L("Delete Thread", "删除会话")
                        ) {
                            store.agentWorkspace.onDeleteThread?(current.id)
                        }
                    }
                    .padding(.trailing, 5)
                    .fixedSize()
                    .layoutPriority(2)
                } else {
                    SidebarRelativeTimeText(date: current.updatedAt, bucket: current.updatedAtBucket)
                        .font(.ui(size: 9.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .padding(.vertical, 4)
                        .padding(.trailing, 8)
                        .fixedSize()
                        .contentShape(Rectangle())
                        .onTapGesture { openThread() }
                        .layoutPriority(2)
                }
            }
            .frame(maxHeight: .infinity)
            .sidebarThreadRowChrome(
                cornerRadius: 8,
                isSelected: isSelected,
                isHovering: hovering,
                isShared: current.isShared,
                hasPendingShareApproval: current.sharePendingApprovalCount > 0
            )
            .padding(.leading, indent)
        }
        .sidebarRowHover(key: current.id, scrollGate: scrollGate) { isHovering in
            if hovering != isHovering { hovering = isHovering }
        }
        .onDrag {
            NSItemProvider(object: SidebarThreadDragPayload.encode([current.id]) as NSString)
        }
        .help(rowTooltip)
        .onDemandContextMenu {
            buildContextMenu(current: current)
        }
    }

    private func forkCountPill(threadID: UUID, count: Int, isCollapsed: Bool) -> some View {
        let tint: Color = isForkFamilyHighlighted || !isCollapsed ? .difAccent : .difText3
        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                store.agentWorkspace.toggleSidebarForkExpansion(for: threadID)
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "arrow.branch")
                    .font(.ui(size: 8, weight: .semibold))
                Text("\(count)")
                    .font(.code(9))
                Image(systemName: "chevron.right")
                    .font(.ui(size: 6, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(tint.opacity(isCollapsed ? 0.12 : 0.17))
            )
            .overlay(
                Capsule().strokeBorder(tint.opacity(isCollapsed ? 0 : 0.28), lineWidth: 0.6)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(
            isCollapsed
                ? L("Expand \(count) forked session(s)", "展开 \(count) 个分叉会话")
                : L("Collapse \(count) forked session(s)", "收起 \(count) 个分叉会话")
        )
    }

    private func subagentCountPill(current: SidebarThreadSummary) -> some View {
        let liveCount = current.activeSubagentCount
        let hasUnreadChild = !isSubagentExpanded
            && (store.agentWorkspace.sidebarChildThreadsByParentID[current.id]?.contains(where: { !$0.isActive && $0.showsUnreadIndicator }) == true)
        let tint: Color = liveCount > 0 ? .indigo : ((isSubagentExpanded || hasUnreadChild) ? .difAccent : .difText3)
        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                store.agentWorkspace.toggleSidebarSubagentExpansion(for: current.id)
            }
            store.agentWorkspace.requestHydrationIfNeeded(for: current.id, includeParent: false)
        } label: {
            HStack(spacing: 2.5) {
                if hasUnreadChild && liveCount == 0 {
                    Circle()
                        .fill(Color.difAccent)
                        .frame(width: 4.5, height: 4.5)
                } else {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.ui(size: 8.5, weight: .semibold))
                }
                Text("\(current.subagentCount)")
                    .font(.code(9))
                Image(systemName: "chevron.right")
                    .font(.ui(size: 6.5, weight: .bold))
                    .rotationEffect(.degrees(isSubagentExpanded ? 90 : 0))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(tint.opacity(isSubagentExpanded ? 0.20 : 0.14))
            )
            .overlay(
                Capsule().strokeBorder(tint.opacity(isSubagentExpanded ? 0.34 : 0), lineWidth: 0.6)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(
            isSubagentExpanded
                ? L("Collapse \(current.subagentCount) child session(s)", "收起 \(current.subagentCount) 个子会话")
                : L("Expand \(current.subagentCount) child session(s)", "展开 \(current.subagentCount) 个子会话")
        )
    }

    private func copySessionMetadata(threadID: UUID) {
        SidebarView.copySessionMetadata(threadID: threadID, store: store)
    }

    private func buildContextMenu(current: SidebarThreadSummary) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(SidebarMenuBuilder.item(L("Open in Agent", "在 Agent 中打开")) {
            openThread()
        })
        menu.addItem(SidebarMenuBuilder.item(L("Copy Session ID", "复制会话 ID")) {
            AgentSnapshotClipboard.copySessionID(current.id)
            store.showToast(L("Copied Session ID", "已复制会话 ID"))
        })
        menu.addItem(SidebarMenuBuilder.item(L("Copy Session", "复制会话")) {
            copySessionMetadata(threadID: current.id)
        })
        menu.addItem(.separator())
        menu.addItem(SidebarMenuBuilder.item(L("Mark Settled", "标记为已收尾")) {
            store.agentWorkspace.onSetThreadSettled?(thread.id, true)
        })
        menu.addItem(SidebarMenuBuilder.item(thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话")) {
            store.agentWorkspace.onPinThread?(thread.id, !thread.isPinned)
        })
        menu.addItem(SidebarMenuBuilder.item(thread.isStowed ? L("Unstow Thread", "取消收起") : L("Stow Thread", "收起会话")) {
            store.agentWorkspace.onStowThread?(thread.id, !thread.isStowed)
        })
        menu.addItem(SidebarMenuBuilder.item(thread.isMuted ? L("Disable Do Not Disturb", "关闭免打扰") : L("Enable Do Not Disturb", "开启免打扰")) {
            store.agentWorkspace.onMuteThread?(thread.id, !thread.isMuted)
        })
        menu.addItem(SidebarMenuBuilder.item(
            thread.dailyResetKeepFirstTurnEnabled
                ? L("Disable Daily 00:00 Reset (Keep 1st Turn)", "关闭每日 00:00 重置（仅保留首轮）")
                : L("Enable Daily 00:00 Reset (Keep 1st Turn)", "开启每日 00:00 重置（仅保留首轮）")
        ) {
            store.agentWorkspace.onSetThreadDailyResetKeepFirstTurn?(thread.id, !thread.dailyResetKeepFirstTurnEnabled)
        })
        if current.persistedTurnCount > 1 {
            menu.addItem(SidebarMenuBuilder.item(L("Reset to First Turn Now…", "立即重置为仅保留首轮…")) {
                store.agentWorkspace.onResetThreadToFirstTurn?(thread.id)
            })
        }
        if AgentWorkspaceViewModel.supportsForking(origin: current.origin),
           store.agentWorkspace.onForkThread != nil {
            menu.addItem(SidebarMenuBuilder.item(L("Fork Thread", "分叉会话")) {
                store.agentWorkspace.onForkThread?(current.id)
                store.openAgentWorkspace(recordJumpOrigin: true)
            })
        }
        menu.addItem(SidebarMenuBuilder.item(thread.isArchived ? L("Unarchive", "取消归档") : L("Archive Thread", "归档会话")) {
            store.agentWorkspace.onArchiveThread?(thread.id, !thread.isArchived)
        })
        menu.addItem(.separator())
        menu.addItem(SidebarMenuBuilder.item(L("Delete Thread", "删除会话")) {
            store.agentWorkspace.onDeleteThread?(thread.id)
        })
        return menu
    }

    private enum LeadingStatus {
        case pendingInput(AgentThreadPendingInputKind)
        case running
        case unsentDraft
        case waiting
        case unread
        case pinned
        case review
        case grouping
        case idle

        var overridesPinIcon: Bool {
            switch self {
            case .pendingInput, .running, .unsentDraft, .waiting, .unread: true
            case .pinned, .review, .grouping, .idle: false
            }
        }
    }

    private func resolvedLeadingStatus(hasUnsentDraft: Bool) -> LeadingStatus {
        let current = thread
        if let pendingInput = current.pendingInputKind { return .pendingInput(pendingInput) }
        if current.isRunning { return .running }
        if hasUnsentDraft { return .unsentDraft }
        if isWaiting { return .waiting }
        if current.showsUnreadIndicator { return .unread }
        if current.isPinned { return .pinned }
        if current.origin == .review { return .review }
        if current.origin == .grouping { return .grouping }
        return .idle
    }

    @ViewBuilder
    private func statusIndicator(for status: LeadingStatus) -> some View {
        switch status {
        case .pendingInput(let pendingInput):
            AlmaPendingInputStatusIcon(kind: pendingInput, size: 11)
        case .running:
            AlmaWorkingDotGrid(
                phase: thread.dotIndicatorPhase,
                tint: Self.runningDotTint(for: thread.runStallLevel)
            )
        case .unsentDraft:
            Image(systemName: "square.and.pencil")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.orange)
        case .waiting:
            Image(systemName: "hand.raised.fill")
                .font(.ui(size: 10))
                .foregroundStyle(Color.orange)
        case .unread:
            Circle()
                .fill(Color.difAccent)
                .frame(width: 6.5, height: 6.5)
        case .pinned:
            Image(systemName: "pin.fill")
                .font(.ui(size: 9.5))
                .foregroundStyle(Color.difAccent)
        case .review:
            Image(systemName: "doc.text.magnifyingglass")
                .font(.ui(size: 10, weight: .semibold))
                .foregroundStyle(Color.difAccent)
        case .grouping:
            Image(systemName: "rectangle.3.group")
                .font(.ui(size: 10, weight: .semibold))
                .foregroundStyle(Color.difAccent)
        case .idle:
            Image(systemName: "bubble.left")
                .font(.ui(size: 10))
                .foregroundStyle(Color.difText3)
        }
    }

    private func openThread() {
        SidebarView.openThread(thread.id, in: project, store: store)
    }
}

private struct SidebarSubagentChildRow: View {
    let project: Project?
    let parentThreadID: UUID
    let child: SidebarChildThreadItem
    var depth: Int
    var isWorktreeOwner: Bool = false
    var continuingWorktreeTrunkOwnerDepth: Int? = nil
    var parentForkDepth: Int = 0
    var continuingForkTrunkDepths: [Int] = []
    var isForkFamilyHighlighted: Bool = false
    var hasFollowingSiblingChild: Bool = false
    var nestingLevel: Int = 0
    var continuingSubagentTrunkLevels: [Int] = []
    var hasExpandedGrandchildren: Bool = false
    var isGrandchildrenExpanded: Bool = false
    var isSelected: Bool

    @Environment(AppStore.self) private var store
    @Environment(\.almaScrollInteractionGate) private var scrollGate
    @State private var hovering = false

    var body: some View {
        let trunkX = SidebarTreeGeometry.subagentTrunkX(
            ownerDepth: depth,
            isWorktreeOwner: isWorktreeOwner,
            forkDepth: parentForkDepth,
            nestingLevel: nestingLevel
        )
        let childIndent = SidebarTreeGeometry.subagentChildIndent(
            ownerDepth: depth,
            isWorktreeOwner: isWorktreeOwner,
            forkDepth: parentForkDepth,
            nestingLevel: nestingLevel
        )
        let isActive = child.isActive

        ZStack(alignment: .leading) {
            if let trunkDepth = continuingWorktreeTrunkOwnerDepth {
                SidebarWorktreeTrunkPassThroughLine(
                    ownerDepth: trunkDepth,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }
            ForEach(continuingForkTrunkDepths, id: \.self) { ancestorForkDepth in
                SidebarForkTrunkPassThroughLine(
                    trunkX: SidebarTreeGeometry.forkTrunkX(
                        ownerDepth: depth,
                        isWorktreeOwner: isWorktreeOwner,
                        parentForkDepth: ancestorForkDepth
                    ),
                    highlighted: isForkFamilyHighlighted,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }
            ForEach(continuingSubagentTrunkLevels, id: \.self) { ancestorLevel in
                let passX = SidebarTreeGeometry.subagentTrunkX(
                    ownerDepth: depth,
                    isWorktreeOwner: isWorktreeOwner,
                    forkDepth: parentForkDepth,
                    nestingLevel: ancestorLevel
                )
                Canvas { context, size in
                    var p = Path()
                    p.move(to: CGPoint(x: passX, y: 0))
                    p.addLine(to: CGPoint(x: passX, y: size.height))
                    strokeSidebarWorktreeConnector(p, in: &context)
                }
                .padding(.vertical, -(SidebarView.rowSpacing * 0.5))
                .allowsHitTesting(false)
            }

            SidebarSubagentBranchLine(
                trunkX: trunkX,
                childLeading: childIndent,
                connectsBelow: hasFollowingSiblingChild,
                halfGap: SidebarView.rowSpacing * 0.5
            )

            if hasExpandedGrandchildren {
                let nextTrunkX = SidebarTreeGeometry.subagentTrunkX(
                    ownerDepth: depth,
                    isWorktreeOwner: isWorktreeOwner,
                    forkDepth: parentForkDepth,
                    nestingLevel: nestingLevel + 1
                )
                Canvas { context, size in
                    var p = Path()
                    p.move(to: CGPoint(x: nextTrunkX, y: size.height * 0.72))
                    p.addLine(to: CGPoint(x: nextTrunkX, y: size.height))
                    strokeSidebarWorktreeConnector(p, in: &context)
                }
                .padding(.bottom, -(SidebarView.rowSpacing * 0.5))
                .allowsHitTesting(false)
            }

            HStack(spacing: 5) {
                HStack(spacing: 5.5) {
                    statusIndicator
                        .frame(width: UI.s(13), height: UI.s(13))
                        .fixedSize()
                        .layoutPriority(2)

                    if child.isSideChat {
                        Text(L("Side", "旁聊"))
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.indigo)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.indigo.opacity(0.14)))
                            .fixedSize()
                            .layoutPriority(2)
                    } else if child.isReviewChild {
                        Text(L("Review", "审查"))
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                            .fixedSize()
                            .layoutPriority(2)
                    } else if child.isCLISpawnedChild, let providerRaw = child.providerRawValue, !providerRaw.isEmpty {
                        Text(providerRaw)
                            .font(.code(8.5, weight: .semibold))
                            .foregroundStyle(Color.teal)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.teal.opacity(0.14)))
                            .fixedSize()
                            .layoutPriority(2)
                    }

                    Text(child.title)
                        .font(.ui(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle((isSelected || isActive) ? Color.difText : Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    Spacer(minLength: 4)

                    if child.isShared, let childThreadID = child.threadID {
                        SidebarSharedSessionBadge(
                            visitorCount: child.shareVisitorCount,
                            pendingApprovalCount: child.sharePendingApprovalCount
                        ) {
                            openChild()
                            store.agentWorkspace.requestedSharePopoverThreadID = childThreadID
                        }
                        .fixedSize()
                        .layoutPriority(2)
                    }

                    if child.childCount > 0, let childThreadID = child.threadID {
                        let pillTint: Color = child.activeChildCount > 0 ? .indigo : (isGrandchildrenExpanded ? .difAccent : .difText3)
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                store.agentWorkspace.toggleNestedChildExpansion(for: childThreadID)
                            }
                            store.agentWorkspace.requestHydrationIfNeeded(for: childThreadID, includeParent: false)
                        } label: {
                            HStack(spacing: 2) {
                                Text("\(child.childCount)")
                                    .font(.code(8.5))
                                Image(systemName: "chevron.right")
                                    .font(.ui(size: 6, weight: .bold))
                                    .rotationEffect(.degrees(isGrandchildrenExpanded ? 90 : 0))
                            }
                            .foregroundStyle(pillTint)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(pillTint.opacity(isGrandchildrenExpanded ? 0.18 : 0.12)))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .layoutPriority(2)
                        .help(
                            isGrandchildrenExpanded
                                ? L("Collapse \(child.childCount) nested child session(s)", "收起 \(child.childCount) 个下级子会话")
                                : L("Expand \(child.childCount) nested child session(s)", "展开 \(child.childCount) 个下级子会话")
                        )
                    }

                    if !hovering {
                        SidebarRelativeTimeText(date: child.updatedAt, bucket: child.updatedAtBucket)
                            .font(.ui(size: 9))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .fixedSize()
                            .layoutPriority(2)
                    }
                }
                .padding(.vertical, 3)
                .padding(.leading, 7)
                .padding(.trailing, hovering ? 2 : 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { openChild() }

                if hovering, let childThreadID = child.threadID {
                    HStack(spacing: 1) {
                        SidebarRowIconButton(
                            symbol: "doc.on.doc",
                            size: 10,
                            tint: .difText2,
                            help: L("Copy Session", "复制会话")
                        ) {
                            SidebarView.copySessionMetadata(threadID: childThreadID, store: store)
                        }
                        SidebarRowIconButton(
                            symbol: "trash",
                            size: 10,
                            tint: .difRemoved.opacity(0.88),
                            help: L("Delete Thread", "删除会话")
                        ) {
                            store.agentWorkspace.onDeleteThread?(childThreadID)
                        }
                    }
                    .padding(.trailing, 4)
                    .fixedSize()
                    .layoutPriority(2)
                }
            }
            .frame(maxHeight: .infinity)
            .sidebarThreadRowChrome(
                cornerRadius: 7,
                isSelected: isSelected,
                isHovering: hovering,
                isShared: child.isShared,
                hasPendingShareApproval: child.sharePendingApprovalCount > 0
            )
            .padding(.leading, childIndent)
        }
        .sidebarRowHover(key: child.id, scrollGate: scrollGate) { isHovering in
            if hovering != isHovering { hovering = isHovering }
        }
        .help(tooltipText)
        .onDemandContextMenu {
            buildContextMenu()
        }
    }

    private var tooltipText: String {
        var lines: [String] = []
        if let role = child.role, !role.isEmpty, role != child.title {
            lines.append("\(role) · \(child.title)")
        } else {
            lines.append(child.title)
        }
        if child.isShared {
            lines.append(
                SessionShareLifecycleGuard.sidebarShareTooltip(
                    visitorCount: child.shareVisitorCount,
                    pendingApprovalCount: child.sharePendingApprovalCount
                )
            )
        }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if let pending = child.pendingInputKind {
            AlmaPendingInputStatusIcon(kind: pending, size: 10.5)
        } else if child.status.isActive {
            if child.isSideChat {
                AlmaWorkingDotGrid(phase: child.dotIndicatorPhase, size: 11, tint: .indigo)
            } else if child.isReviewChild {
                AlmaWorkingDotGrid(phase: child.dotIndicatorPhase, size: 11, tint: .difAccent)
            } else if child.isCLISpawnedChild {
                AlmaWorkingDotGrid(phase: child.dotIndicatorPhase, size: 11, tint: .teal)
            } else {
                AlmaSubagentStatusIcon(
                    status: child.status,
                    liveActivity: child.status == .waiting ? .waiting : .starting,
                    size: 11
                )
            }
        } else if child.showsUnreadIndicator {
            Circle()
                .fill(Color.difAccent)
                .frame(width: 6, height: 6)
        } else if child.isSideChat, child.status != .failed, child.status != .cancelled {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.indigo.opacity(0.85))
        } else if child.isReviewChild, child.status != .failed, child.status != .cancelled {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.difAccent.opacity(0.9))
        } else {
            AlmaSubagentStatusIcon(status: child.status, size: 10.5)
        }
    }

    private func openChild() {
        switch child.kind {
        case .thread(let summary):
            if child.isSideChat {
                store.openAgentThreadInPanel(summary.id, autoCollapseListIfNeeded: true, recordJumpOrigin: true)
            } else {
                SidebarView.openThread(summary.id, in: project, store: store)
            }
        case .legacySubagent(let parentID, let subagentID, _, _):
            SidebarView.openThread(parentID, in: project, store: store)
            store.agentWorkspace.openLegacySubagentPreview(parentThreadID: parentID, subagentID: subagentID)
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(SidebarMenuBuilder.item(L("Open in Agent", "在 Agent 中打开")) {
            openChild()
        })
        if let childThreadID = child.threadID {
            menu.addItem(SidebarMenuBuilder.item(L("Copy Session ID", "复制会话 ID")) {
                AgentSnapshotClipboard.copySessionID(childThreadID)
                store.showToast(L("Copied Session ID", "已复制会话 ID"))
            })
            menu.addItem(SidebarMenuBuilder.item(L("Copy Session", "复制会话")) {
                SidebarView.copySessionMetadata(threadID: childThreadID, store: store)
            })
            menu.addItem(.separator())
            menu.addItem(SidebarMenuBuilder.item(L("Delete Thread", "删除会话")) {
                store.agentWorkspace.onDeleteThread?(childThreadID)
            })
        }
        return menu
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
    @State private var collapsedGroupKeys: Set<String> = []
    @State private var selectedSettledThreadIDs: Set<UUID> = []
    @State private var settledSelectionAnchorID: UUID? = nil
    @State private var settledScrollGate = AlmaScrollInteractionGate(settleDelayMs: 140)

    private enum SettledListItem: Identifiable {
        case groupHeader(group: SidebarView.SettledThreadSummaryProjectGroup, isCollapsed: Bool)
        case thread(thread: SidebarThreadSummary, fallbackGroupProject: Project?, isIndented: Bool)

        var id: String {
            switch self {
            case .groupHeader(let group, _):
                return "grp:\(group.id)"
            case .thread(let thread, _, _):
                return "thd:\(thread.id.uuidString)"
            }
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
        let items = allSettled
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
                    help: L("Search All Threads (⇧⌘F)", "搜索所有会话 (⇧⌘F)"),
                    isActive: store.popup == .quickOpen && store.quickOpen.scope == .threads,
                    size: 11
                ) {
                    store.showQuickOpen(.threads)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.top, 8)
            .padding(.bottom, 4)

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
                let flatSettledItems: [SettledListItem] = {
                    if let groups {
                        var list: [SettledListItem] = []
                        list.reserveCapacity(groups.count + items.count)
                        for group in groups {
                            let isCollapsed = collapsedGroupKeys.contains(group.id)
                            list.append(.groupHeader(group: group, isCollapsed: isCollapsed))
                            if !isCollapsed {
                                for thread in group.threads {
                                    list.append(.thread(thread: thread, fallbackGroupProject: group.project, isIndented: true))
                                }
                            }
                        }
                        return list
                    }
                    return items.map { .thread(thread: $0, fallbackGroupProject: nil, isIndented: false) }
                }()
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(flatSettledItems) { entry in
                            switch entry {
                            case .groupHeader(let group, let isCollapsed):
                                settledGroupHeader(group, isCollapsed: isCollapsed)
                            case .thread(let item, let fallbackGroupProject, let isIndented):
                                let owner = SidebarView.owningProject(for: item, byID: byID, byPath: byPath)
                                let rootProject = SidebarView.rootOwningProject(
                                    owner: owner,
                                    repoRootPath: item.repoRootPath,
                                    byID: byID,
                                    byPath: byPath
                                ) ?? fallbackGroupProject
                                let contextTargets = SettledThreadMultiSelection.targetIDsForContextMenu(
                                    rowID: item.id,
                                    selectedIDs: selectedSettledThreadIDs,
                                    orderedIDs: orderedIDs
                                )
                                SidebarSettledThreadRow(
                                    thread: item,
                                    ownerProject: owner,
                                    iconProject: rootProject,
                                    subtitleSpec: subtitleSpec(for: item, owner: owner, omitRootProjectName: isIndented),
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
                                .padding(.leading, isIndented ? 10 : 0)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(SidebarScrollGateBridge(gate: settledScrollGate))
                }
                .environment(\.almaScrollInteractionGate, settledScrollGate)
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
            withAnimation(.snappy(duration: 0.18)) {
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
                    .animation(.snappy(duration: 0.18), value: isCollapsed)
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
        .help(isCollapsed ? L("Expand settled threads in \(group.title)", "展开 \(group.title) 的已收尾会话") : L("Collapse settled threads in \(group.title)", "折叠 \(group.title) 的已收尾会话"))
    }

    private func subtitleSpec(for thread: SidebarThreadSummary, owner: Project?, omitRootProjectName: Bool) -> SidebarSettledSubtitleSpec {
        var staticParts: [String] = []
        var includeRelativeTime = false
        if let owner {
            let rootName = owner.worktreeOf.flatMap { store.project($0)?.name }
            if omitRootProjectName {
                if rootName != nil, owner.name != rootName {
                    staticParts.append(owner.name)
                }
            } else if let rootName, rootName != owner.name {
                staticParts.append("\(rootName)/\(owner.name)")
            } else {
                staticParts.append(owner.name)
            }
            let branch = owner.branchLabel
            if !branch.isEmpty {
                staticParts.append(branch)
            }
        } else if !omitRootProjectName, let wt = thread.worktreePath, !wt.isEmpty {
            staticParts.append((wt as NSString).lastPathComponent)
        } else if !omitRootProjectName, let repo = thread.repoRootPath, !repo.isEmpty {
            staticParts.append((repo as NSString).lastPathComponent)
        } else {
            includeRelativeTime = true
        }
        if staticParts.isEmpty && !thread.isArchived {
            includeRelativeTime = true
        }
        return SidebarSettledSubtitleSpec(
            staticParts: staticParts,
            includeRelativeTime: includeRelativeTime,
            includeArchivedSuffix: thread.isArchived
        )
    }
}

private struct SidebarSettledSubtitleSpec {
    let staticParts: [String]
    let includeRelativeTime: Bool
    let includeArchivedSuffix: Bool

    var hasContent: Bool {
        !staticParts.isEmpty || includeRelativeTime || includeArchivedSuffix
    }

    var staticSummary: String {
        var parts = staticParts
        if includeArchivedSuffix {
            parts.append(L("Archived", "已归档"))
        }
        return parts.joined(separator: " · ")
    }
}

private struct SidebarSettledSubtitleText: View {
    let spec: SidebarSettledSubtitleSpec
    let updatedAt: Date
    let updatedAtBucket: Int

    var body: some View {
        Text(renderedText)
            .font(.ui(size: 10))
            .foregroundStyle(Color.difText3)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private var renderedText: String {
        var parts = spec.staticParts
        if spec.includeRelativeTime {
            parts.append(
                SidebarView.relativeTimeLabel(
                    for: updatedAt,
                    bucket: updatedAtBucket,
                    now: SidebarRelativeTimeClock.shared.now
                )
            )
        }
        if spec.includeArchivedSuffix {
            parts.append(L("Archived", "已归档"))
        }
        return parts.joined(separator: " · ")
    }
}

private struct SidebarSettledThreadRow: View {
    let thread: SidebarThreadSummary
    let ownerProject: Project?
    let iconProject: Project?
    let subtitleSpec: SidebarSettledSubtitleSpec
    var isSelected: Bool
    var isMultiSelected: Bool = false
    var contextMenuTargetIDs: [UUID] = []
    var onRowClick: (() -> Void)? = nil
    var onClearMultiSelection: (() -> Void)? = nil

    @Environment(AppStore.self) private var store
    @Environment(\.almaScrollInteractionGate) private var scrollGate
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

        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Group {
                    if let pendingInput = thread.pendingInputKind {
                        AlmaPendingInputStatusIcon(kind: pendingInput, size: 11)
                    } else if thread.isRunning {
                        let tint: Color? = switch thread.runStallLevel {
                        case .healthy, .waitingForSubagent, .waitingForCommand: nil
                        case .silent: .orange
                        case .suspectedStall, .cancelTimeout: Color(nsColor: .systemRed).opacity(0.9)
                        }
                        AlmaWorkingDotGrid(phase: thread.dotIndicatorPhase, tint: tint)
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
                .fixedSize()
                .layoutPriority(2)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if thread.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.ui(size: 8.5, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .fixedSize()
                        }
                        Text(thread.title)
                            .font(.ui(size: 12, weight: isHighlighted ? .semibold : .medium))
                            .foregroundStyle(isHighlighted ? Color.difText : Color.difText2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if subtitleSpec.hasContent {
                        SidebarSettledSubtitleText(
                            spec: subtitleSpec,
                            updatedAt: thread.updatedAt,
                            updatedAtBucket: thread.updatedAtBucket
                        )
                    }
                }
                .layoutPriority(1)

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
            .help({
                var lines: [String] = [thread.title]
                if thread.isShared {
                    lines.append(
                        SessionShareLifecycleGuard.sidebarShareTooltip(
                            visitorCount: thread.shareVisitorCount,
                            pendingApprovalCount: thread.sharePendingApprovalCount
                        )
                    )
                }
                let staticSubtitle = subtitleSpec.staticSummary
                if !staticSubtitle.isEmpty { lines.append(staticSubtitle) }
                if thread.isRunning, let hint = thread.runStatusHint, !hint.isEmpty { lines.append(hint) }
                return lines.joined(separator: "\n")
            }())

            if thread.isShared {
                SidebarSharedSessionBadge(
                    visitorCount: thread.shareVisitorCount,
                    pendingApprovalCount: thread.sharePendingApprovalCount
                ) {
                    onClearMultiSelection?()
                    openThread()
                    store.agentWorkspace.requestedSharePopoverThreadID = thread.id
                }
                .fixedSize()
                .layoutPriority(2)
            }

            if !isBatchContext && hovering {
                HStack(spacing: 1) {
                    SidebarRowIconButton(
                        symbol: thread.isPinned ? "pin.fill" : "pin",
                        size: 10.5,
                        tint: thread.isPinned ? .difAccent : .difText2,
                        help: thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话")
                    ) {
                        store.agentWorkspace.onPinThread?(thread.id, !thread.isPinned)
                    }
                    SidebarRowIconButton(
                        symbol: "doc.on.doc",
                        size: 10.5,
                        tint: .difText2,
                        help: L("Copy Session", "复制会话")
                    ) {
                        SidebarView.copySessionMetadata(threadID: thread.id, store: store)
                    }
                    SidebarRowIconButton(
                        symbol: "arrow.uturn.backward.circle",
                        size: 11.5,
                        tint: .difText2,
                        help: L("Reopen as Active", "重新标记为待处理")
                    ) {
                        store.agentWorkspace.onSetThreadSettled?(thread.id, false)
                    }
                    SidebarRowIconButton(
                        symbol: "trash",
                        size: 10.5,
                        tint: .difRemoved.opacity(0.88),
                        help: L("Delete Thread", "删除会话")
                    ) {
                        store.agentWorkspace.onDeleteThread?(thread.id)
                    }
                }
                .fixedSize()
                .layoutPriority(2)
            } else if hovering || isSelected {
                SidebarRowIconButton(
                    symbol: "arrow.uturn.backward.circle",
                    size: 11.5,
                    tint: .difText2,
                    help: L("Reopen as Active", "重新标记为待处理")
                ) {
                    store.agentWorkspace.onSetThreadSettled?(thread.id, false)
                }
                .fixedSize()
                .layoutPriority(2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .sidebarThreadRowChrome(
            cornerRadius: 8,
            isSelected: isSelected,
            isMultiSelected: isMultiSelected,
            isHovering: hovering,
            isShared: thread.isShared,
            hasPendingShareApproval: thread.sharePendingApprovalCount > 0
        )
        .sidebarRowHover(key: thread.id, scrollGate: scrollGate) { isHovering in
            if hovering != isHovering { hovering = isHovering }
        }
        .onDrag {
            NSItemProvider(object: SidebarThreadDragPayload.encode(effectiveTargets) as NSString)
        }
        .onDemandContextMenu {
            buildContextMenu(effectiveTargets: effectiveTargets, isBatchContext: isBatchContext)
        }
    }

    private func buildContextMenu(effectiveTargets: [UUID], isBatchContext: Bool) -> NSMenu {
        let menu = NSMenu()
        if isBatchContext {
            menu.addItem(SidebarMenuBuilder.item(L("Reopen \(effectiveTargets.count) Threads", "重新标记 \(effectiveTargets.count) 个会话为待处理")) {
                for id in effectiveTargets {
                    store.agentWorkspace.onSetThreadSettled?(id, false)
                }
                onClearMultiSelection?()
            })
            menu.addItem(SidebarMenuBuilder.item(L("Clear Selection", "取消多选")) {
                onClearMultiSelection?()
            })
            menu.addItem(.separator())
            menu.addItem(SidebarMenuBuilder.item(L("Delete \(effectiveTargets.count) Threads…", "删除选中的 \(effectiveTargets.count) 个会话…")) {
                store.agentWorkspace.onDeleteThreads?(effectiveTargets)
            })
        } else {
            menu.addItem(SidebarMenuBuilder.item(L("Open in Agent", "在 Agent 中打开")) {
                openThread()
            })
            menu.addItem(SidebarMenuBuilder.item(L("Copy Session ID", "复制会话 ID")) {
                AgentSnapshotClipboard.copySessionID(thread.id)
                store.showToast(L("Copied Session ID", "已复制会话 ID"))
            })
            menu.addItem(SidebarMenuBuilder.item(L("Copy Session", "复制会话")) {
                SidebarView.copySessionMetadata(threadID: thread.id, store: store)
            })
            menu.addItem(SidebarMenuBuilder.item(L("Reopen as Active", "重新标记为待处理")) {
                store.agentWorkspace.onSetThreadSettled?(thread.id, false)
            })
            menu.addItem(SidebarMenuBuilder.item(thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话")) {
                store.agentWorkspace.onPinThread?(thread.id, !thread.isPinned)
            })
            menu.addItem(.separator())
            menu.addItem(SidebarMenuBuilder.item(L("Delete Thread…", "删除会话…")) {
                store.agentWorkspace.onDeleteThread?(thread.id)
            })
        }
        return menu
    }

    private func openThread() {
        SidebarView.openThread(thread.id, in: ownerProject, store: store)
    }
}

// MARK: - Sidebar Performance & Hover Tracking Helpers

private struct SidebarRowHoverModifier<Key: Hashable>: ViewModifier {
    let key: Key
    let scrollGate: AlmaScrollInteractionGate?
    let onHoverChanged: @MainActor (Bool) -> Void

    func body(content: Content) -> some View {
        content.background(
            SidebarRowHoverTracker(
                rowKey: AnyHashable(key),
                scrollGate: scrollGate,
                onHoverChanged: onHoverChanged
            )
        )
    }
}

private extension View {
    func sidebarRowHover<Key: Hashable>(
        key: Key,
        scrollGate: AlmaScrollInteractionGate?,
        onHoverChanged: @escaping @MainActor (Bool) -> Void
    ) -> some View {
        modifier(SidebarRowHoverModifier(key: key, scrollGate: scrollGate, onHoverChanged: onHoverChanged))
    }
}

private struct SidebarRowHoverTracker: NSViewRepresentable {
    let rowKey: AnyHashable
    let scrollGate: AlmaScrollInteractionGate?
    let onHoverChanged: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> HoverTrackingNSView {
        let view = HoverTrackingNSView()
        view.rowKey = rowKey
        view.scrollGate = scrollGate
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: HoverTrackingNSView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
        nsView.scrollGate = scrollGate
        let keyChanged = nsView.rowKey != rowKey
        if keyChanged {
            nsView.rowKey = rowKey
            nsView.resetForRowChange()
        }
        nsView.scheduleHoverEvaluation(includeDelayedPass: keyChanged)
    }

    final class HoverTrackingNSView: NSView, AlmaScrollGatedCursorTarget {
        var rowKey: AnyHashable = AnyHashable(0)

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            // On macOS 14+/26+, NSView.clipsToBounds defaults to false, causing `visibleRect` and
            // `.inVisibleRect` tracking areas to expand to the full enclosing NSScrollView viewport.
            clipsToBounds = true
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            clipsToBounds = true
        }
        weak var scrollGate: AlmaScrollInteractionGate? {
            didSet {
                if oldValue !== scrollGate {
                    oldValue?.unregisterCursorTarget(self)
                    scrollGate?.registerCursorTarget(self)
                }
            }
        }
        var onHoverChanged: (@MainActor (Bool) -> Void)?

        private var trackingArea: NSTrackingArea?
        private var lastReportedHovering = false
        private var asyncEvalGeneration: UInt64 = 0
        private var delayedEvalGeneration: UInt64 = 0
        private nonisolated(unsafe) var delayedEvalWorkItem: DispatchWorkItem?
        private var lastFrameInWindow: CGRect = .null
        private weak var observedWindow: NSWindow?
        private nonisolated(unsafe) var windowObservers: [NSObjectProtocol] = []

        private struct ObserverCleanupBox: @unchecked Sendable {
            let observers: [NSObjectProtocol]
            func cleanup() {
                for observer in observers {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }

        deinit {
            delayedEvalWorkItem?.cancel()
            delayedEvalWorkItem = nil
            let box = ObserverCleanupBox(observers: windowObservers)
            if Thread.isMainThread {
                box.cleanup()
            } else {
                DispatchQueue.main.async {
                    box.cleanup()
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
                trackingArea = nil
            }
            guard bounds.width > 0, bounds.height > 0 else {
                scheduleHoverEvaluation(includeDelayedPass: false)
                return
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
            scheduleHoverEvaluation(includeDelayedPass: false)
        }

        override func layout() {
            super.layout()
            let currentFrameInWindow = convert(bounds, to: nil)
            let frameChanged = lastFrameInWindow.isNull || abs(lastFrameInWindow.minY - currentFrameInWindow.minY) > 0.5
                || abs(lastFrameInWindow.minX - currentFrameInWindow.minX) > 0.5
                || abs(lastFrameInWindow.width - currentFrameInWindow.width) > 0.5
                || abs(lastFrameInWindow.height - currentFrameInWindow.height) > 0.5
            lastFrameInWindow = currentFrameInWindow
            scheduleHoverEvaluation(includeDelayedPass: frameChanged)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachWindowObserversIfNeeded()
            scrollGate?.registerCursorTarget(self)
            scheduleHoverEvaluation(includeDelayedPass: true)
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            evaluateHoverState(windowPointOverride: event.locationInWindow)
        }

        override func mouseMoved(with event: NSEvent) {
            super.mouseMoved(with: event)
            evaluateHoverState(windowPointOverride: event.locationInWindow)
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            evaluateHoverState(windowPointOverride: event.locationInWindow, forceFalse: true)
        }

        func scrollGateDidSettleCursorRefresh() {
            evaluateHoverState(windowPointOverride: nil)
        }

        func resetForRowChange() {
            lastReportedHovering = false
            lastFrameInWindow = .null
        }

        func scheduleHoverEvaluation(includeDelayedPass: Bool) {
            asyncEvalGeneration &+= 1
            let immediateGen = asyncEvalGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.asyncEvalGeneration == immediateGen else { return }
                self.evaluateHoverState(windowPointOverride: nil)
            }
            if includeDelayedPass {
                delayedEvalGeneration &+= 1
                let delayedGen = delayedEvalGeneration
                delayedEvalWorkItem?.cancel()
                let workItem = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.delayedEvalGeneration == delayedGen else { return }
                        self.evaluateHoverState(windowPointOverride: nil)
                    }
                }
                delayedEvalWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(45), execute: workItem)
            }
        }

        private func attachWindowObserversIfNeeded() {
            guard observedWindow !== window else { return }
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            observedWindow = window
            guard let window else { return }
            let nc = NotificationCenter.default
            windowObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleHoverEvaluation(includeDelayedPass: false)
                }
            })
            windowObservers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.evaluateHoverState(windowPointOverride: nil)
                }
            })
            windowObservers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleHoverEvaluation(includeDelayedPass: false)
                }
            })
            windowObservers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.evaluateHoverState(windowPointOverride: nil)
                }
            })
        }

        private func evaluateHoverState(windowPointOverride: NSPoint?, forceFalse: Bool = false) {
            let isScrolling = scrollGate?.isScrollActive == true || AlmaScrollInteractionGate.isAnyTimelineScrolling
            let nextHovering: Bool
            if forceFalse || isScrolling {
                nextHovering = false
            } else if let window,
                      window.isVisible,
                      window.isKeyWindow,
                      NSApp.isActive,
                      !isHiddenOrHasHiddenAncestor {
                let hitRect = bounds.intersection(visibleRect)
                if !hitRect.isEmpty {
                    let windowPoint = windowPointOverride ?? window.mouseLocationOutsideOfEventStream
                    let localPoint = convert(windowPoint, from: nil)
                    nextHovering = hitRect.contains(localPoint)
                } else {
                    nextHovering = false
                }
            } else {
                nextHovering = false
            }

            if lastReportedHovering != nextHovering {
                lastReportedHovering = nextHovering
                onHoverChanged?(nextHovering)
            }
        }
    }
}

@MainActor
private final class BranchLabelAnchorBox {
    weak var view: NSView?

    func windowRect() -> CGRect? {
        guard let view, let window = view.window else { return nil }
        let rectInWindow = view.convert(view.bounds, to: nil)
        let contentHeight = window.contentView?.bounds.height ?? window.frame.height
        let topY = contentHeight - rectInWindow.maxY
        return CGRect(x: rectInWindow.minX, y: topY, width: rectInWindow.width, height: rectInWindow.height)
    }
}

private struct BranchLabelAnchorView: NSViewRepresentable {
    let box: BranchLabelAnchorBox
    let projectID: UUID
    let store: AppStore

    func makeNSView(context: Context) -> AnchorNSView {
        let view = AnchorNSView()
        box.view = view
        let capturedBox = box
        store.branchLabelFrameProviders[projectID] = { capturedBox.windowRect() }
        return view
    }

    func updateNSView(_ nsView: AnchorNSView, context: Context) {
        box.view = nsView
        let capturedBox = box
        store.branchLabelFrameProviders[projectID] = { capturedBox.windowRect() }
    }

    final class AnchorNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct SidebarScrollGateBridge: NSViewRepresentable {
    let gate: AlmaScrollInteractionGate

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView()
        view.gate = gate
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        nsView.gate = gate
        nsView.attachToEnclosingScrollViewIfNeeded()
    }

    final class BridgeNSView: NSView {
        weak var gate: AlmaScrollInteractionGate?
        private weak var observedScrollView: NSScrollView?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        private struct ObserverCleanupBox: @unchecked Sendable {
            let observers: [NSObjectProtocol]
            func cleanup() {
                for o in observers { NotificationCenter.default.removeObserver(o) }
            }
        }

        deinit {
            let box = ObserverCleanupBox(observers: observers)
            if Thread.isMainThread {
                box.cleanup()
            } else {
                DispatchQueue.main.async {
                    box.cleanup()
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachToEnclosingScrollViewIfNeeded()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachToEnclosingScrollViewIfNeeded()
        }

        func attachToEnclosingScrollViewIfNeeded() {
            guard let scrollView = enclosingScrollView else { return }
            guard observedScrollView !== scrollView else { return }
            for o in observers { NotificationCenter.default.removeObserver(o) }
            observers.removeAll()
            observedScrollView = scrollView
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.gate?.beginContinuousScroll(token: "sidebar-live")
                }
            })
            observers.append(nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.gate?.endContinuousScroll(token: "sidebar-live")
                }
            })
            scrollView.contentView.postsBoundsChangedNotifications = true
            observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.gate?.noteScrollImpulse()
                }
            })
        }
    }
}

@MainActor
private enum SidebarMenuBuilder {
    @MainActor
    private final class ActionTarget: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }
        @MainActor @objc func invoke(_ sender: Any?) {
            handler()
        }
    }

    static func item(_ title: String, action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = ActionTarget(action)
        let menuItem = NSMenuItem(title: title, action: #selector(ActionTarget.invoke(_:)), keyEquivalent: "")
        menuItem.target = target
        menuItem.representedObject = target
        return menuItem
    }
}

private struct OnDemandContextMenuModifier: ViewModifier {
    let menuBuilder: @MainActor () -> NSMenu

    func body(content: Content) -> some View {
        content.overlay(OnDemandContextMenuBridge(menuBuilder: menuBuilder))
    }

    private struct OnDemandContextMenuBridge: NSViewRepresentable {
        let menuBuilder: @MainActor () -> NSMenu

        func makeNSView(context: Context) -> CatcherView {
            let v = CatcherView()
            v.menuBuilder = menuBuilder
            return v
        }

        func updateNSView(_ nsView: CatcherView, context: Context) {
            nsView.menuBuilder = menuBuilder
        }

        final class CatcherView: NSView {
            var menuBuilder: (@MainActor () -> NSMenu)?

            override func hitTest(_ point: NSPoint) -> NSView? {
                guard let event = NSApp.currentEvent else { return nil }
                let wantsMenu = event.type == .rightMouseDown
                    || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
                guard wantsMenu else { return nil }
                return bounds.contains(point) ? self : nil
            }

            override func menu(for event: NSEvent) -> NSMenu? {
                menuBuilder?()
            }
        }
    }
}

private extension View {
    func onDemandContextMenu(_ menuBuilder: @escaping @MainActor () -> NSMenu) -> some View {
        modifier(OnDemandContextMenuModifier(menuBuilder: menuBuilder))
    }
}

/// Lightweight shared clock that ticks every 15 seconds while at least one sidebar is mounted.
/// Only leaf `SidebarRelativeTimeText` views observe `now`, so ticks never trigger full sidebar layout/tree rebuilds.
@MainActor
@Observable
final class SidebarRelativeTimeClock {
    static let shared = SidebarRelativeTimeClock()

    private(set) var now: Date = Date()
    @ObservationIgnored private var activeMounts: Int = 0
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    private init() {}

    func runWhileMounted() async {
        activeMounts += 1
        now = Date()
        startTickerIfNeeded()
        defer {
            activeMounts = max(0, activeMounts - 1)
            if activeMounts == 0 {
                tickTask?.cancel()
                tickTask = nil
            }
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    private func startTickerIfNeeded() {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self, self.activeMounts > 0 else { break }
                self.now = Date()
            }
        }
    }
}

private struct SidebarRelativeTimeText: View {
    let date: Date
    let bucket: Int

    var body: some View {
        Text(SidebarView.relativeTimeLabel(for: date, bucket: bucket, now: SidebarRelativeTimeClock.shared.now))
    }
}

extension SidebarView {
    private static let sharedZhRelativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        f.locale = Locale(identifier: "zh_Hans")
        return f
    }()

    private static let sharedEnRelativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        f.locale = Locale(identifier: "en_US")
        return f
    }()

    private struct RelativeTimeCacheKey: Hashable {
        let elapsedMinutes: Int
        let isChinese: Bool
    }

    private static var relativeTimeCache: [RelativeTimeCacheKey: String] = [:]

    private static let maxClampedElapsedSeconds: TimeInterval = 100 * 365 * 24 * 60 * 60

    @MainActor
    static func relativeTimeLabel(for date: Date, bucket: Int = 0, now: Date = Date()) -> String {
        _ = bucket
        let elapsed = now.timeIntervalSince(date)
        guard elapsed.isFinite, elapsed >= 60 else {
            return L("Just now", "刚刚")
        }
        let clampedElapsed = min(elapsed, maxClampedElapsedSeconds)
        let elapsedMinutes = Int(floor(clampedElapsed / 60))
        let isChinese = Localization.isChinese
        let key = RelativeTimeCacheKey(elapsedMinutes: elapsedMinutes, isChinese: isChinese)
        if let cached = relativeTimeCache[key] {
            return cached
        }
        let formatter = isChinese ? sharedZhRelativeFormatter : sharedEnRelativeFormatter
        let formatted = formatter.localizedString(fromTimeInterval: -TimeInterval(elapsedMinutes) * 60)
        if relativeTimeCache.count >= 512 {
            relativeTimeCache.removeAll(keepingCapacity: true)
        }
        relativeTimeCache[key] = formatted
        return formatted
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

private struct SidebarStowedGroupHeaderRow: View {
    let groupKey: String
    let threadIDs: [UUID]
    let count: Int
    let isExpanded: Bool
    let collapsedSessionState: SidebarCollapsedSessionBadgeState
    let hasSelectedThread: Bool
    let depth: Int
    let isWorktreeOwner: Bool
    let continuingWorktreeTrunkOwnerDepth: Int?

    @Environment(AppStore.self) private var store
    @Environment(\.almaScrollInteractionGate) private var scrollGate
    @State private var hovering = false

    var body: some View {
        let indent = SidebarTreeGeometry.sessionIndent(
            ownerDepth: depth,
            isWorktreeOwner: isWorktreeOwner,
            forkDepth: 0
        )

        ZStack(alignment: .leading) {
            if let trunkDepth = continuingWorktreeTrunkOwnerDepth {
                SidebarWorktreeTrunkPassThroughLine(
                    ownerDepth: trunkDepth,
                    halfGap: SidebarView.rowSpacing * 0.5
                )
            }

            HStack(spacing: 5.5) {
                Image(systemName: "chevron.right")
                    .font(.ui(size: 8, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(.snappy(duration: 0.16), value: isExpanded)
                    .frame(width: UI.s(10))

                Image(systemName: "tray")
                    .font(.ui(size: 9.5, weight: .medium))
                    .foregroundStyle(hasSelectedThread ? Color.difAccent : Color.difText3)
                    .frame(width: UI.s(12))

                Text(L("Stowed (\(count))", "已收起 \(count) 个会话"))
                    .font(.ui(size: 11, weight: hasSelectedThread ? .semibold : .medium))
                    .foregroundStyle(hasSelectedThread ? Color.difText : Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if !isExpanded && collapsedSessionState != .idle {
                    SidebarCollapsedSessionBadgeView(
                        count: count,
                        state: collapsedSessionState,
                        isSelected: hasSelectedThread
                    )
                    .fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        hasSelectedThread
                            ? Color.difAccent.opacity(hovering ? 0.16 : 0.11)
                            : (hovering ? Color.difText.opacity(0.06) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        hasSelectedThread ? Color.difAccent.opacity(0.24) : Color.clear,
                        lineWidth: 0.6
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.snappy(duration: 0.18)) {
                    store.agentWorkspace.toggleSidebarStowedGroup(groupKey)
                }
            }
            .padding(.leading, indent)
        }
        .sidebarRowHover(key: "stowed:\(groupKey)", scrollGate: scrollGate) { isHovering in
            if hovering != isHovering { hovering = isHovering }
        }
        .help(
            isExpanded
                ? L("Collapse stowed sessions", "折叠已收起的会话")
                : L("Expand \(count) stowed session(s)", "展开 \(count) 个已收起的会话")
        )
        .onDemandContextMenu {
            let menu = NSMenu()
            menu.addItem(SidebarMenuBuilder.item(
                isExpanded ? L("Collapse Stowed", "折叠已收起分组") : L("Expand Stowed", "展开已收起分组")
            ) {
                withAnimation(.snappy(duration: 0.18)) {
                    store.agentWorkspace.toggleSidebarStowedGroup(groupKey)
                }
            })
            if !threadIDs.isEmpty {
                menu.addItem(.separator())
                menu.addItem(SidebarMenuBuilder.item(
                    L("Unstow All (\(threadIDs.count))", "全部取消收起（\(threadIDs.count)）")
                ) {
                    store.agentWorkspace.expandedSidebarStowedGroupKeys.remove(groupKey)
                    for id in threadIDs {
                        store.agentWorkspace.onStowThread?(id, false)
                    }
                })
            }
            return menu
        }
    }
}

/// Aggregated status shown on a collapsed project's session count badge.
/// Priority: pending question > pending approval > unread failed > running (by stall severity) > unread > idle.
enum SidebarCollapsedSessionBadgeState: Equatable, Sendable {
    case idle
    case unread
    case running(phase: AlmaDotIndicatorPhase, stallLevel: AgentRunStallLevel)
    case failed
    case pendingApproval
    case pendingQuestion

    static func resolve(
        threads: [SidebarThreadSummary],
        childThreadsByParent: [UUID: [SidebarChildThreadItem]]
    ) -> Self {
        var hasPendingQuestion = false
        var hasPendingApproval = false
        var hasUnreadFailed = false
        var hasUnread = false
        var runningCandidate: (phase: AlmaDotIndicatorPhase, stallLevel: AgentRunStallLevel, severity: Int)?
        var visitedThreadIDs = Set<UUID>()

        func considerRunning(phase: AlmaDotIndicatorPhase, stallLevel: AgentRunStallLevel) {
            let severity: Int = switch stallLevel {
            case .suspectedStall, .cancelTimeout: 2
            case .silent: 1
            case .healthy, .waitingForSubagent, .waitingForCommand: 0
            }
            if let existing = runningCandidate {
                if severity > existing.severity {
                    runningCandidate = (phase, stallLevel, severity)
                }
            } else {
                runningCandidate = (phase, stallLevel, severity)
            }
        }

        func visitChildren(of parentID: UUID) {
            guard let children = childThreadsByParent[parentID], !children.isEmpty else { return }
            for child in children {
                let childSummary: SidebarThreadSummary? = if case .thread(let summary) = child.kind {
                    summary
                } else {
                    nil
                }

                if child.pendingInputKind == .question {
                    hasPendingQuestion = true
                } else if child.pendingInputKind == .approval || childSummary?.latestTurnStatus == .waitingApproval {
                    hasPendingApproval = true
                }

                if child.isActive {
                    if let childSummary {
                        considerRunning(phase: childSummary.dotIndicatorPhase, stallLevel: childSummary.runStallLevel)
                    } else {
                        considerRunning(phase: child.dotIndicatorPhase, stallLevel: .healthy)
                    }
                } else {
                    let childIsFailed = child.status == .failed || childSummary?.latestTurnStatus?.isFailed == true
                    if childIsFailed && child.hasUnread {
                        hasUnreadFailed = true
                    } else if child.showsUnreadIndicator {
                        hasUnread = true
                    }
                }

                if let childThreadID = child.threadID, visitedThreadIDs.insert(childThreadID).inserted {
                    visitChildren(of: childThreadID)
                }
            }
        }

        for thread in threads {
            if thread.pendingInputKind == .question {
                hasPendingQuestion = true
            } else if thread.pendingInputKind == .approval || thread.latestTurnStatus == .waitingApproval {
                hasPendingApproval = true
            }

            if thread.isRunning {
                considerRunning(phase: thread.dotIndicatorPhase, stallLevel: thread.runStallLevel)
            } else if thread.latestTurnStatus?.isFailed == true && thread.hasUnread {
                hasUnreadFailed = true
            } else if thread.showsUnreadIndicator {
                hasUnread = true
            }

            if visitedThreadIDs.insert(thread.id).inserted {
                visitChildren(of: thread.id)
            }
        }

        if hasPendingQuestion { return .pendingQuestion }
        if hasPendingApproval { return .pendingApproval }
        if hasUnreadFailed { return .failed }
        if let runningCandidate {
            return .running(phase: runningCandidate.phase, stallLevel: runningCandidate.stallLevel)
        }
        if hasUnread { return .unread }
        return .idle
    }
}

private struct SidebarCollapsedSessionBadgeView: View {
    let count: Int
    let state: SidebarCollapsedSessionBadgeState
    let isSelected: Bool

    private var accentTint: Color? {
        switch state {
        case .idle:
            return nil
        case .unread:
            return .difAccent
        case .pendingQuestion, .pendingApproval:
            return .orange
        case .failed:
            return .difRemoved
        case .running(_, let stallLevel):
            switch stallLevel {
            case .healthy, .waitingForSubagent, .waitingForCommand:
                return .difAccent
            case .silent:
                return .orange
            case .suspectedStall, .cancelTimeout:
                return .difRemoved
            }
        }
    }

    private var helpText: String {
        switch state {
        case .idle:
            return L("\(count) collapsed sessions", "已折叠 \(count) 个会话")
        case .unread:
            return L("\(count) collapsed sessions · newly finished", "已折叠 \(count) 个会话 · 有新完成的会话")
        case .pendingQuestion:
            return L("\(count) collapsed sessions · waiting for answer", "已折叠 \(count) 个会话 · 有会话等待回答")
        case .pendingApproval:
            return L("\(count) collapsed sessions · waiting for approval", "已折叠 \(count) 个会话 · 有会话等待确认")
        case .failed:
            return L("\(count) collapsed sessions · error", "已折叠 \(count) 个会话 · 有会话出错")
        case .running(_, let stallLevel):
            switch stallLevel {
            case .suspectedStall, .cancelTimeout:
                return L("\(count) collapsed sessions · may be stalled", "已折叠 \(count) 个会话 · 有会话疑似卡住")
            case .silent:
                return L("\(count) collapsed sessions · running (waiting)", "已折叠 \(count) 个会话 · 有会话运行中（静默等待）")
            case .healthy, .waitingForSubagent, .waitingForCommand:
                return L("\(count) collapsed sessions · running", "已折叠 \(count) 个会话 · 有会话运行中")
            }
        }
    }

    var body: some View {
        let fg: Color = if let tint = accentTint {
            isSelected ? .white : tint
        } else {
            isSelected ? Color.difText.opacity(0.82) : .difText2
        }
        let fill: Color = if let tint = accentTint {
            tint.opacity(isSelected ? 0.85 : 0.14)
        } else {
            Color.difText.opacity(isSelected ? 0.12 : 0.08)
        }
        let stroke: Color = if let tint = accentTint {
            isSelected ? Color.white.opacity(0.28) : tint.opacity(0.26)
        } else {
            Color.difText.opacity(isSelected ? 0.18 : 0.10)
        }

        HStack(spacing: 3) {
            iconView(tint: fg)
            Text("\(count)")
                .font(.ui(size: 10, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(fill))
        .overlay(Capsule().strokeBorder(stroke, lineWidth: 0.5))
        .help(helpText)
    }

    @ViewBuilder
    private func iconView(tint: Color) -> some View {
        switch state {
        case .idle, .unread:
            Image(systemName: "bubble.left.fill")
                .font(.ui(size: 8.5))
        case .pendingQuestion:
            Image(systemName: "questionmark.bubble.fill")
                .font(.ui(size: 8.5, weight: .semibold))
        case .pendingApproval:
            Image(systemName: "hand.raised.fill")
                .font(.ui(size: 8.5, weight: .semibold))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.ui(size: 8.5, weight: .semibold))
        case .running(let phase, _):
            AlmaWorkingDotGrid(phase: phase, size: 12, tint: tint)
        }
    }
}

/// Compact pill badge displayed on shared thread rows in both main and standalone sidebars,
/// showing the share icon and current participant count.
struct SidebarSharedSessionBadge: View {
    let visitorCount: Int
    var pendingApprovalCount: Int = 0
    let onTap: () -> Void

    var body: some View {
        let hasPending = pendingApprovalCount > 0
        let tint: Color = hasPending ? .orange : .difAdded
        Button(action: onTap) {
            HStack(spacing: 3) {
                if hasPending {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 4.5, height: 4.5)
                }
                Image(systemName: "person.2.wave.2.fill")
                    .font(.ui(size: 8.5, weight: .semibold))
                Text("\(max(0, visitorCount))")
                    .font(.code(9, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(tint.opacity(hasPending ? 0.18 : 0.14)))
            .overlay(Capsule().strokeBorder(tint.opacity(hasPending ? 0.45 : 0.34), lineWidth: 0.65))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(
            SessionShareLifecycleGuard.sidebarShareTooltip(
                visitorCount: visitorCount,
                pendingApprovalCount: pendingApprovalCount
            )
        )
    }
}

extension View {
    /// Unified background and border highlight for sidebar thread rows, including shared-session accenting.
    func sidebarThreadRowChrome(
        cornerRadius: CGFloat,
        isSelected: Bool,
        isMultiSelected: Bool = false,
        isHovering: Bool = false,
        isShared: Bool = false,
        hasPendingShareApproval: Bool = false,
        selectedFillOpacity: Double = 1.0,
        showDefaultSelectionBorder: Bool = true
    ) -> some View {
        let shareTint: Color = hasPendingShareApproval ? .orange : .difAdded
        let fill: Color = if isMultiSelected {
            Color.difAccent.opacity(0.18)
        } else if isSelected {
            selectedFillOpacity < 1.0 ? Color.difSelection.opacity(selectedFillOpacity) : Color.difSelection
        } else if isShared {
            shareTint.opacity(isHovering ? 0.16 : 0.09)
        } else if isHovering {
            Color.difHover
        } else {
            Color.clear
        }
        let stroke: Color = if isMultiSelected {
            Color.difAccent.opacity(0.55)
        } else if isShared {
            shareTint.opacity(isSelected ? 0.58 : (isHovering ? 0.44 : 0.30))
        } else if showDefaultSelectionBorder && isSelected {
            Color.difAccent.opacity(0.32)
        } else if showDefaultSelectionBorder && isHovering {
            Color.difText.opacity(0.08)
        } else {
            Color.clear
        }
        let lineWidth: CGFloat = isMultiSelected ? 1.0 : (isShared ? 0.85 : 0.75)
        return self
            .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(stroke, lineWidth: lineWidth))
    }
}
