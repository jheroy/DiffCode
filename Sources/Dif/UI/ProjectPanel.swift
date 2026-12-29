import SwiftUI

/// Middle column: a project's local changes, AI change groups, commit log, or repository files.
struct ProjectPanel: View {
    @Bindable var project: Project
    @Namespace private var tabNamespace

    var body: some View {
        ZStack {
            switch project.tab {
            case .changes:
                if project.turnChanges != nil {
                    TurnChangesList(project: project)
                        .transition(.opacity)
                } else if project.comparison != nil {
                    ComparisonList(project: project)
                        .transition(.opacity)
                } else {
                    ChangesList(project: project)
                        .transition(.opacity)
                }
            case .groups:
                AIGroupPanel(project: project)
                    .transition(.opacity)
            case .log:
                LogPanel(project: project)
                    .transition(.opacity)
            case .files:
                ProjectFilesTabPanel(project: project)
                    .transition(.opacity)
            }
        }
        .environment(\.projectTabNamespace, tabNamespace)
        .animation(.spring(duration: 0.28, bounce: 0.14), value: project.tab)
    }
}

/// Middle-column panel for `ProjectTab.files`: repository file tree inside a glass island card.
struct ProjectFilesTabPanel: View {
    @Bindable var project: Project

    var body: some View {
        VStack(spacing: 0) {
            ProjectTabsHeader(project: project)
            FileTreePanel(project: project)
                .id(project.id)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .islandCard(background: .difPanel)
    }
}

/// Top tab bar (`Changes` / `Groups` / `Log` / `Files`) + toolbar buttons + hairline, rendered inside the top island card.
struct ProjectTabsHeader: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store
    @Environment(\.projectTabNamespace) private var sharedTabNamespace
    @Namespace private var localTabNamespace

    private var tabNamespace: Namespace.ID { sharedTabNamespace ?? localTabNamespace }

    var body: some View {
        VStack(spacing: 0) {
            tabs
            Rectangle().fill(Color.difHairline).frame(height: 1)
        }
    }

    /// The top row, level with the window's title bar: the two tabs, then the list's own buttons.
    /// The project's name and branch are in the sidebar; they are not repeated here.
    ///
    /// The column can be narrow, and with the sidebar hidden the traffic lights take part of it: rather than
    /// run under them, the row sheds the buttons that have a shortcut elsewhere, least needed first.
    private var tabs: some View {
        ViewThatFits(in: .horizontal) {
            tabRow(buttons: .all)
            tabRow(buttons: .refresh)
            tabRow(buttons: .none)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // With the sidebar hidden this row is under the window's traffic lights.
        .padding(.leading, store.sidebarVisible || store.isFullScreen ? 8 : 78)
        .padding(.trailing, 8)
        .frame(height: store.titlebarHeight)
        .clipped()
        .transaction { $0.animation = nil }
        .background(WindowDragArea())
    }

    private enum RowButtons { case all, refresh, none }

    private func tabRow(buttons: RowButtons) -> some View {
        var tabOptions: [GlassSegmentedControl<ProjectTab, AnyView>.Option] = [
            .init(.changes, help: "\(L("Changes", "变更")) (⌘0)") { isSelected, isHovering in
                AnyView(tabLabel(
                    title: L("Changes", "变更"),
                    count: project.turnChanges?.changes.count
                        ?? (project.comparison != nil ? project.compareChanges.count : project.changes.count),
                    isSelected: isSelected,
                    isHovering: isHovering
                ))
            }
        ]
        if !AppEnvironment.isAppStore {
            tabOptions.append(.init(.groups, help: "\(L("Groups", "分组")) (⌘8)") { isSelected, isHovering in
                AnyView(tabLabel(
                    title: L("Groups", "分组"),
                    count: project.groupsTabBadgeCount,
                    isSelected: isSelected,
                    isHovering: isHovering
                ))
            })
        }
        tabOptions.append(.init(.log, help: "\(L("Log", "历史")) (⌘9)") { isSelected, isHovering in
            AnyView(tabLabel(
                title: L("Log", "历史"),
                count: nil,
                isSelected: isSelected,
                isHovering: isHovering
            ))
        })
        tabOptions.append(.init(.files, help: "\(L("Files", "文件")) (⌘7)") { isSelected, isHovering in
            AnyView(tabLabel(
                title: L("Files", "文件"),
                count: nil,
                isSelected: isSelected,
                isHovering: isHovering
            ))
        })

        return HStack(spacing: 4) {
            GlassSegmentedControl(
                options: tabOptions,
                selection: project.tab,
                equalWidth: false,
                externalNamespace: tabNamespace,
                onSelect: { store.setTab($0) }
            )
            .frame(maxHeight: .infinity)
            .titlebarClickGuard(horizontalOutset: 4)
            Spacer(minLength: 0)
            if buttons != .none {
                GlassGroup(spacing: 4) {
                    HStack(spacing: 4) {
                        if buttons == .all, project.tab == .changes, project.turnChanges == nil, project.comparison == nil {
                            let targets = store.selectedChanges(in: project).filter(AppStore.canRollback)
                            IconButton(symbol: "arrow.uturn.backward", help: L("Rollback… (⌥⌘Z)", "回滚… (⌥⌘Z)"), size: 11.5) {
                                store.rollback(targets, in: project)
                            }
                            .disabled(targets.isEmpty)
                            .opacity(targets.isEmpty ? 0.35 : 1)
                        }
                        // The spinner takes the button's place, so nothing shifts while a refresh runs.
                        ZStack {
                            IconButton(symbol: "arrow.clockwise", help: L("Refresh", "刷新"), size: 11.5) { store.refreshCurrent() }
                                .opacity(project.isRefreshing ? 0 : 1)
                            if project.isRefreshing {
                                ProgressView().controlSize(.small).scaleEffect(0.6).allowsHitTesting(false)
                            }
                        }
                        if buttons == .all, project.tab == .changes {
                            IconButton(symbol: "tray.full", help: L("Stashes…", "Stash 列表…"), size: 11.5) { store.showStashes() }
                        }
                        if buttons == .all, (project.tab == .changes || project.tab == .log || (project.tab == .groups && project.activeAIGroupSession != nil)) {
                            IconButton(symbol: store.settings.flatList ? "list.bullet" : "list.bullet.indent",
                                       help: L("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), size: 12) {
                                store.settings.flatList.toggle()
                                store.settings.save()
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                .titlebarClickGuard(horizontalOutset: 4)
            }
        }
    }

    private func tabLabel(title: String, count: Int?, isSelected: Bool, isHovering: Bool) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
            if let count, count > 0 {
                Text("\(count)")
                    .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(isSelected ? Color.difAccent : Color.difText3)
            }
        }
        .foregroundStyle(isSelected ? Color.difText : (isHovering ? Color.difText : Color.difText2))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

// MARK: - Local changes

struct ChangesList: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var settings = store.settings
        let _ = project.symlinkVersion
        let changesFilter = settings.compiledFileFilter(for: .changes, projectURL: project.url)
        let rows = ChangeTree.rows(changes: project.changes, flat: store.settings.flatList, collapsed: project.collapsed,
                                   filter: project.filter, splitUnversioned: true, fileFilter: changesFilter,
                                   expandedSymlinks: project.expandedSymlinks, symlinkChildren: project.symlinkChildren,
                                   showHidden: store.settings.showHiddenFiles)
        let totalVisibleCount = store.visibleChanges(in: project).count
        let ticks = inclusion(for: rows)
        GeometryReader { proxy in
            let showsCommit = !project.changes.isEmpty || project.amend
            let availableHeight = max(0, proxy.size.height - store.titlebarHeight - 1 - IslandStyle.gap)
            let ceiling = CommitPanel.heightCeiling(columnHeight: availableHeight)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    ProjectTabsHeader(project: project)
                    if let operation = project.status.operation {
                        OperationBanner(project: project, operation: operation)
                    }
                    if !project.changes.isEmpty || !project.filter.isEmpty || changesFilter.hasSelectedLists {
                        HStack(spacing: 4) {
                            FilterField(text: $project.filter, placeholder: L("Filter files", "筛选文件"), trailingPadding: 0)
                            FileFilterPickerButton(scope: .changes, style: .changesBar, projectURL: project.url)
                                .padding(.trailing, 8)
                                .padding(.top, 8)
                                .padding(.bottom, 2)
                        }
                        ActiveFileFilterStrip(
                            scope: .changes,
                            projectURL: project.url,
                            visibleCount: totalVisibleCount,
                            totalCount: project.changes.count
                        )
                    }
                    if let message = project.errorMessage, project.changes.isEmpty {
                        EmptyListState(symbol: "exclamationmark.triangle", title: L("Could not read repository", "无法读取仓库"), detail: message)
                    } else if project.changes.isEmpty {
                        if project.hasLoaded {
                            EmptyListState(symbol: "checkmark.seal", title: L("Working tree clean", "工作区很干净"),
                                           detail: L("Nothing to compare. Press ⌘9 to browse history.", "没有改动。按 ⌘9 查看提交历史。"))
                        } else {
                            Spacer()
                        }
                    } else if rows.isEmpty {
                        EmptyListState(symbol: "line.3.horizontal.decrease.circle", title: L("No files match", "没有匹配的文件"), detail: "")
                    } else {
                        KeyboardList(rows: rows,
                                     selection: Binding(get: { project.selectedChangeID }, set: { id in
                                         project.selectedChangeID = id
                                         handleChangeRowSelection(id, in: rows, project: project, store: store, allowSymlinkBrowsing: true) {
                                             store.changeSelectionChanged(project)
                                         }
                                     }),
                                     multiSelection: $project.selectedChangeIDs,
                                     focusToken: store.listFocusToken,
                                     onKey: { event, row in handleKey(event, row, rows) },
                                     onClick: { row in
                                         if row.symlinkDirectoryPath != nil {
                                             toggle(row)
                                         }
                                     },
                                     onDoubleClick: { row in
                                         if row.symlinkDirectoryPath != nil {
                                             // Already toggled by the preceding single click (`clickCount == 1`).
                                             return
                                         }
                                         if case .linkedFile(_, let path, _) = row.kind {
                                             store.openFile(in: project, path: path, line: nil, preserveChangesSelectionIfUnchanged: true)
                                             store.focusViewer()
                                         } else if row.file != nil {
                                             store.changeSelectionChanged(project)
                                             store.focusViewer()
                                         } else {
                                             toggle(row)
                                         }
                                     },
                                     menu: { row in rowMenu(row) },
                                     dragURLs: { row in
                                         changeTreeDragURLs(for: row, in: project) {
                                             project.existingURLs(store.editTargets(for: row, in: project))
                                         }
                                     }) { row, _, _ in
                            ChangeRowView(row: row, showDirectory: store.settings.flatList, inclusion: ticks[row.id],
                                          allowsSymlinkExpansion: true,
                                          onToggleInclusion: { toggleInclusion(row) }) { toggle(row) }
                        }
                        .id(project.id)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .islandCard(background: .difPanel)

                if showsCommit {
                    HorizontalResizeHandle(height: $settings.commitBoxHeight,
                                           range: Settings.commitBoxRange.lowerBound...ceiling,
                                           islandGap: true) { settings.save() }
                    CommitPanel(project: project, columnHeight: availableHeight)
                        .islandCard(background: .difPanel)
                }
            }
        }
    }

    private func toggle(_ row: ChangeRow) {
        if toggleSymlinkChangeRow(row, in: project) { return }
        guard row.file == nil else { return }
        if project.collapsed.contains(row.id) { project.collapsed.remove(row.id) } else { project.collapsed.insert(row.id) }
    }

    /// Each row's tick: a file's own, or for a folder or group whether all, some or none of the files under it go in.
    private func inclusion(for rows: [ChangeRow]) -> [String: Inclusion] {
        let visible = store.visibleChanges(in: project)
        var result: [String: Inclusion] = [:]
        for row in rows {
            switch row.kind {
            case .linkedDirectory, .linkedFile:
                continue
            case .file(let file):
                result[row.id] = project.inclusion(file)
            case .group, .directory:
                let ticks = ChangeTree.files(for: [row.id], in: visible).map(project.inclusion)
                result[row.id] = ticks.allSatisfy { $0 == .off } ? .off : (ticks.allSatisfy { $0 == .on } ? .on : .mixed)
            }
        }
        return result
    }

    private func toggleInclusion(_ row: ChangeRow) {
        let files = ChangeTree.files(for: [row.id], in: store.visibleChanges(in: project))
        guard !files.isEmpty else { return }
        // A partly ticked file or folder becomes wholly ticked, as a mixed checkbox does.
        project.setIncluded(!files.allSatisfy { project.inclusion($0) == .on }, files)
    }

    private func handleKey(_ event: NSEvent, _ row: ChangeRow?, _ rows: [ChangeRow]) -> Bool {
        if handleSymlinkChangeTreeKey(event, row: row, rows: rows, project: project, store: store,
                                      selectedID: &project.selectedChangeID, toggle: toggle) {
            return true
        }
        switch event.keyCode {
        case 123: // ← collapse, or move to the parent row
            guard let row else { return true }
            if row.file == nil, row.isExpanded, row.isExpandable {
                project.collapsed.insert(row.id)
            } else if let index = rows.firstIndex(where: { $0.id == row.id }),
                      let parent = rows[..<index].last(where: { $0.depth < row.depth }) {
                project.selectedChangeID = parent.id
            }
            return true
        case 124: // → expand
            if let row, row.file == nil, !row.isExpanded, row.isExpandable {
                project.collapsed.remove(row.id)
            }
            return true
        case 36, 76: // ↩
            if let row, row.file == nil {
                toggle(row)
            } else {
                store.changeSelectionChanged(project)
                store.focusViewer()
            }
            return true
        case 53:
            if !project.filter.isEmpty { project.filter = ""; return true }
            return false
        case 51, 117: // ⌫ and ⌦: new files go to the Trash
            store.deleteInContext()
            return true
        case 49: // Space ticks or unticks the selection for the commit, as in the IDE
            store.toggleIncludedSelection(in: project)
            return true
        default:
            return false
        }
    }

    /// "Rollback…" and "Delete…" for whatever the menu applies to: the selection if the row is in it, else the row.
    private func addEditItems(_ row: ChangeRow, to menu: NSMenu) {
        let targets = store.editTargets(for: row, in: project)
        let rollback = targets.filter(AppStore.canRollback)
        let delete = targets.filter(AppStore.canDelete)
        if !rollback.isEmpty {
            menu.addItem(ClosureMenuItem(rollback.count == 1 ? L("Rollback…", "回滚…")
                                                             : L("Rollback \(rollback.count) Files…", "回滚 \(rollback.count) 个文件…")) {
                store.rollback(rollback, in: project)
            })
        }
        if !delete.isEmpty {
            menu.addItem(ClosureMenuItem(delete.count == 1 ? L("Delete…", "删除…")
                                                           : L("Delete \(delete.count) Files…", "删除 \(delete.count) 个文件…")) {
                store.delete(delete, in: project)
            })
        }
        if !rollback.isEmpty || !delete.isEmpty { menu.addItem(.separator()) }
    }

    /// Built on the right-click (see `KeyboardList.menu`), rather than a SwiftUI menu kept on every row.
    private func rowMenu(_ row: ChangeRow) -> NSMenu {
        let menu = NSMenu()
        if let file = row.file, file.kind == .conflicted {
            menu.addItem(ClosureMenuItem(L("3-Way Merge…", "三方合并解决…")) {
                store.openThreeWayMerge(in: project, focusing: file.path)
            })
            menu.addItem(ClosureMenuItem(L("Show Conflict Diff", "查看冲突差异")) {
                project.selectedChangeID = row.id
                store.changeSelectionChanged(project)
                store.focusViewer()
            })
            menu.addItem(ClosureMenuItem(L("Mark as Resolved", "标记为已解决")) { store.markResolved(file.path, in: project) })
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(L("Keep HEAD’s Version", "保留 HEAD 的版本")) { store.takeSide(.ours, path: file.path, in: project) })
            menu.addItem(ClosureMenuItem(L("Take Incoming Version", "采用传入的版本")) { store.takeSide(.theirs, path: file.path, in: project) })
            menu.addItem(.separator())
            store.addAIGroupingBlacklistMenuItem(for: file.path, in: project, to: menu)
            store.addGitignoreMenuItem(
                for: store.gitignoreTargets(for: row, in: project, allowMultiSelection: true),
                in: project,
                to: menu
            )
            store.addOpenWithDefaultAppMenuItem(for: project.url.appendingPathComponent(file.path), to: menu)
            store.addRenameFileMenuItem(for: file.path, in: project, to: menu)
            menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
                NSWorkspace.shared.activateFileViewerSelecting([project.url.appendingPathComponent(file.path)])
            })
            store.addCopyPathMenuItems(forProjectPath: file.path, in: project, to: menu)
            return menu
        }
        if let linkedMenu = linkedChangeRowMenu(row, in: project, store: store, toggle: { toggle(row) }) {
            return linkedMenu
        }
        if let file = row.file {
            if file.symlink?.isDirectory == true {
                menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
                if AppEnvironment.hasTerminal {
                    let dirURL = project.url.appendingPathComponent(file.path)
                    menu.addItem(ClosureMenuItem(L("Open Terminal Here", "在这里打开终端")) { store.terminals.open(in: project, directory: dirURL) })
                }
            } else {
                menu.addItem(ClosureMenuItem(L("Show Diff", "查看差异")) {
                    project.selectedChangeID = row.id
                    store.changeSelectionChanged(project)
                    store.focusViewer()
                })
            }
            if file.kind != .untracked, file.kind != .added {
                menu.addItem(ClosureMenuItem(L("Show History", "查看历史")) { store.showHistory(path: file.path, in: project) })
            }
            menu.addItem(.separator())
            addEditItems(row, to: menu)
            store.addAIGroupingBlacklistMenuItem(for: file.path, in: project, to: menu)
            store.addGitignoreMenuItem(
                for: store.gitignoreTargets(for: row, in: project, allowMultiSelection: true),
                in: project,
                to: menu
            )
            store.addOpenWithDefaultAppMenuItem(for: project.url.appendingPathComponent(file.path), to: menu)
            store.addRenameFileMenuItem(for: file.path, in: project, to: menu)
            menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
                NSWorkspace.shared.activateFileViewerSelecting([project.url.appendingPathComponent(file.path)])
            })
            store.addCopyPathMenuItems(forProjectPath: file.path, in: project, to: menu)
        } else {
            addEditItems(row, to: menu)
            if store.addGitignoreMenuItem(
                for: store.gitignoreTargets(for: row, in: project, allowMultiSelection: true),
                in: project,
                to: menu
            ) {
                menu.addItem(.separator())
            }
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
            menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { project.collapsed.removeAll() })
        }
        return menu
    }
}

/// Over the Changes list while git is in the middle of a merge or rebase: how many files are still in conflict, and
/// the way out either side (Continue, or Abort back to the start).
private struct OperationBanner: View {
    let project: Project
    let operation: RepoOperation
    @Environment(AppStore.self) private var store

    var body: some View {
        let conflicts = project.status.conflictCount
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: conflicts > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.ui(size: 12, weight: .semibold))
                .foregroundStyle(conflicts > 0 ? Color.orange : Color.difAdded)
            VStack(alignment: .leading, spacing: 2) {
                Text(operation.title)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Text(detail(conflicts))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if conflicts > 0 {
                BannerButton(title: L("Merge…", "解决冲突…"), prominent: true) { store.openThreeWayMerge(in: project) }
                    .help(L("Open 3-way merge tool for all conflicted files", "打开三方合并工具解决所有冲突文件"))
            }
            if operation != .merge {
                BannerButton(title: L("Continue", "继续"), prominent: conflicts == 0) { store.continueOperation(in: project) }
                    .disabled(conflicts > 0 || project.activity != nil)
                    .opacity(conflicts > 0 ? 0.45 : 1)
                BannerButton(title: L("Skip", "跳过"), prominent: false) { store.skipOperation(in: project) }
                    .disabled(project.activity != nil)
                    .help(L("Leave out the commit it stopped at, and go on", "略过停下的这个提交，继续后面的"))
            }
            BannerButton(title: L("Abort", "中止"), prominent: false) { store.abortOperation(in: project) }
                .disabled(project.activity != nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill((conflicts > 0 ? Color.orange : Color.difAdded).opacity(0.13)))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    private func detail(_ conflicts: Int) -> String {
        if conflicts > 0 {
            return conflicts == 1 ? L("1 file in conflict · open it to pick a side", "1 个文件有冲突 · 打开它选择保留哪一边")
                                  : L("\(conflicts) files in conflict · open each to pick a side", "\(conflicts) 个文件有冲突 · 逐个打开选择保留哪一边")
        }
        return operation == .merge ? L("All resolved · commit to finish the merge", "冲突已全部解决 · 提交即可完成合并")
                                   : L("All resolved · continue", "冲突已全部解决 · 可以继续")
    }
}

struct BannerButton: View {
    var title: String
    var prominent: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : Color.difText)
                .padding(.horizontal, 10)
                .frame(height: UI.s(22))
                .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .difHelp(title)
    }
}

/// A filter the list is under, with ✕ to drop it: the branch the Log lists, or the file whose history it lists.
struct FilterChip: View {
    var symbol: String
    var text: String
    var help: String
    var clearHelp: String
    var onClear: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.ui(size: 9.5, weight: .semibold))
            Text(text).font(.ui(size: 11.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Button(action: onClear) {
                Image(systemName: "xmark").font(.ui(size: 8, weight: .bold)).padding(3).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(clearHelp)
        }
        .foregroundStyle(Color.difAccent)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .liquidGlassControl(.accent, in: Capsule())
        .help(help)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 4)
    }
}

// MARK: - Shared Change Tree Keyboard Helpers

private func toggleChangeTreeFolder(_ row: ChangeRow, in collapsed: inout Set<String>) {
    guard row.file == nil else { return }
    if collapsed.contains(row.id) {
        collapsed.remove(row.id)
    } else {
        collapsed.insert(row.id)
    }
}

@MainActor
private func toggleSymlinkChangeRow(_ row: ChangeRow, in project: Project) -> Bool {
    guard let symlinkPath = row.symlinkDirectoryPath else { return false }
    if project.expandedSymlinks.contains(row.id) {
        project.expandedSymlinks.remove(row.id)
    } else {
        project.expandedSymlinks.insert(row.id)
        project.loadSymlinkChildrenIfNeeded(symlinkPath)
    }
    return true
}

@MainActor
private func handleChangeRowSelection(
    _ id: String?,
    in rows: [ChangeRow],
    project: Project,
    store: AppStore,
    allowSymlinkBrowsing: Bool,
    onSelectFile: () -> Void
) {
    guard let id, let picked = rows.first(where: { $0.id == id }) else { return }
    switch picked.kind {
    case .linkedFile(_, let path, _):
        store.openFile(in: project, path: path, line: nil, preserveChangesSelectionIfUnchanged: true)
    case .linkedDirectory:
        break
    case .file(let change) where allowSymlinkBrowsing && change.symlink?.isDirectory == true:
        break
    case .file:
        onSelectFile()
    case .group, .directory:
        break
    }
}

@MainActor
private func changeTreeDragURLs(for row: ChangeRow, in project: Project, fallback: () -> [URL]) -> [URL] {
    switch row.kind {
    case .linkedDirectory(_, let path, _), .linkedFile(_, let path, _):
        let url = project.url.appendingPathComponent(path)
        return WorkingTree.stamp(url) != nil ? [url] : []
    default:
        return fallback()
    }
}

@MainActor
private func handleSymlinkChangeTreeKey(
    _ event: NSEvent,
    row: ChangeRow?,
    rows: [ChangeRow],
    project: Project,
    store: AppStore,
    selectedID: inout String?,
    toggle: (ChangeRow) -> Void
) -> Bool {
    guard let row else { return false }
    switch event.keyCode {
    case 123 where row.symlinkDirectoryPath != nil && row.isExpanded:
        project.expandedSymlinks.remove(row.id)
        return true
    case 124:
        guard let symlinkPath = row.symlinkDirectoryPath else { return false }
        if !row.isExpanded {
            project.expandedSymlinks.insert(row.id)
            project.loadSymlinkChildrenIfNeeded(symlinkPath)
        } else if let index = rows.firstIndex(where: { $0.id == row.id }), index + 1 < rows.count {
            selectedID = rows[index + 1].id
        }
        return true
    case 36, 76:
        if row.symlinkDirectoryPath != nil {
            toggle(row)
            return true
        }
        if case .linkedFile(_, let path, _) = row.kind {
            store.openFile(in: project, path: path, line: nil, preserveChangesSelectionIfUnchanged: true)
            store.focusViewer()
            return true
        }
        return false
    default:
        return false
    }
}

@MainActor
private func linkedChangeRowMenu(_ row: ChangeRow, in project: Project, store: AppStore, toggle: @escaping () -> Void) -> NSMenu? {
    let menu = NSMenu()
    switch row.kind {
    case .linkedDirectory(_, let path, _):
        let dirURL = project.url.appendingPathComponent(path)
        menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开"), handler: toggle))
        if AppEnvironment.hasTerminal {
            menu.addItem(ClosureMenuItem(L("Open Terminal Here", "在这里打开终端")) { store.terminals.open(in: project, directory: dirURL) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([dirURL])
        })
        store.addCopyPathMenuItems(forProjectPath: path, in: project, to: menu)
        return menu
    case .linkedFile(_, let path, _):
        let fileURL = project.url.appendingPathComponent(path)
        menu.addItem(ClosureMenuItem(L("Open", "打开")) {
            store.openFile(in: project, path: path, line: nil, preserveChangesSelectionIfUnchanged: true)
            store.focusViewer()
        })
        store.addOpenWithDefaultAppMenuItem(for: fileURL, to: menu)
        if AppEnvironment.hasTerminal {
            menu.addItem(ClosureMenuItem(L("Insert Path into Terminal", "把路径插入终端")) { store.terminals.insert(path: path, in: project) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        })
        store.addCopyPathMenuItems(forProjectPath: path, in: project, to: menu)
        return menu
    default:
        return nil
    }
}

private func handleChangeTreeKey(
    _ event: NSEvent,
    row: ChangeRow?,
    rows: [ChangeRow],
    collapsed: inout Set<String>,
    selectedID: inout String?,
    filter: inout String,
    onOpenSelected: () -> Void
) -> Bool {
    switch event.keyCode {
    case 123: // ← collapse, or move to the parent row
        guard let row else { return true }
        if row.file == nil, row.isExpanded {
            collapsed.insert(row.id)
        } else if let index = rows.firstIndex(where: { $0.id == row.id }),
                  let parent = rows[..<index].last(where: { $0.depth < row.depth }) {
            selectedID = parent.id
        }
        return true
    case 124: // → expand
        if let row, row.file == nil, !row.isExpanded {
            collapsed.remove(row.id)
        }
        return true
    case 36, 76: // ↩
        if let row, row.file == nil {
            toggleChangeTreeFolder(row, in: &collapsed)
        } else {
            onOpenSelected()
        }
        return true
    case 53: // Esc
        if !filter.isEmpty {
            filter = ""
            return true
        }
        return false
    default:
        return false
    }
}

// MARK: - Turn Changes

/// The Changes tab while temporarily inspecting an Agent turn or session's changed files.
/// Clicking ✕ returns to the local working-tree changes (or any active comparison).
struct TurnChangesList: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let scope = project.turnChanges
        let changes = scope?.changes ?? []
        let rows = ChangeTree.rows(
            changes: changes,
            flat: store.settings.flatList,
            collapsed: project.turnChangesCollapsed,
            filter: project.turnChangesFilter,
            splitUnversioned: false
        )
        VStack(spacing: 0) {
            ProjectTabsHeader(project: project)
            if let scope {
                TurnChangesBanner(scope: scope, hasComparison: project.comparison != nil) {
                    store.endTurnChanges(in: project)
                }
            }
            if !changes.isEmpty || !project.turnChangesFilter.isEmpty {
                FilterField(text: $project.turnChangesFilter, placeholder: L("Filter files", "筛选文件"))
            }
            if changes.isEmpty {
                EmptyListState(symbol: "equal.circle", title: L("No changed files", "没有变更文件"), detail: "")
            } else if rows.isEmpty {
                EmptyListState(symbol: "line.3.horizontal.decrease.circle", title: L("No files match", "没有匹配的文件"), detail: "")
            } else {
                KeyboardList(
                    rows: rows,
                    selection: Binding(
                        get: { project.turnChangesSelectedID },
                        set: { id in
                            project.turnChangesSelectedID = id
                            store.turnChangesSelectionChanged(project)
                        }
                    ),
                    focusToken: store.listFocusToken,
                    onKey: { event, row in
                        handleChangeTreeKey(
                            event,
                            row: row,
                            rows: rows,
                            collapsed: &project.turnChangesCollapsed,
                            selectedID: &project.turnChangesSelectedID,
                            filter: &project.turnChangesFilter
                        ) {
                            store.turnChangesSelectionChanged(project)
                            store.focusViewer()
                        }
                    },
                    onDoubleClick: { row in
                        if row.file != nil {
                            store.turnChangesSelectionChanged(project)
                            store.focusViewer()
                        } else {
                            toggleChangeTreeFolder(row, in: &project.turnChangesCollapsed)
                        }
                    },
                    menu: { row in menu(row) },
                    dragURLs: { row in
                        guard let file = row.file else { return [] }
                        if let turnFile = project.turnChanges?.turnFile(forPath: file.path),
                           let toOID = turnFile.toTreeOID, !toOID.isEmpty {
                            return []
                        }
                        return project.existingURLs([file])
                    }
                ) { row, _, _ in
                    ChangeRowView(row: row, showDirectory: store.settings.flatList) {
                        toggleChangeTreeFolder(row, in: &project.turnChangesCollapsed)
                    }
                }
                .id(project.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .islandCard(background: .difPanel)
    }

    private func menu(_ row: ChangeRow) -> NSMenu? {
        let menu = NSMenu()
        guard let file = row.file else {
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) {
                toggleChangeTreeFolder(row, in: &project.turnChangesCollapsed)
            })
            menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { project.turnChangesCollapsed.removeAll() })
            return menu
        }
        menu.addItem(ClosureMenuItem(L("Show Diff", "查看差异")) {
            project.turnChangesSelectedID = row.id
            store.turnChangesSelectionChanged(project)
            store.focusViewer()
        })
        if file.kind != .untracked {
            menu.addItem(ClosureMenuItem(L("Show History", "查看历史")) { store.showHistory(path: file.path, in: project) })
        }
        menu.addItem(.separator())
        let fileURL = project.url.appendingPathComponent(file.path)
        store.addOpenWithDefaultAppMenuItem(for: fileURL, to: menu)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            })
        }
        store.addCopyPathMenuItems(forProjectPath: file.path, in: project, to: menu)
        return menu
    }
}

private struct TurnChangesBanner: View {
    var scope: TurnChangesScope
    var hasComparison: Bool
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "doc.badge.gearshape")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.difAccent)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(scope.title)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let subtitle = scope.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.ui(size: 9, weight: .bold))
                    .foregroundStyle(Color.difText2)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(hasComparison
                ? L("Close preview · back to comparison", "关闭预览 · 回到比较")
                : L("Close preview · back to local changes", "关闭预览 · 回到本地变更"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difSelection))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }
}

// MARK: - Comparison

/// The Changes tab while it compares the working tree with another commit or branch: every file that differs from
/// it, committed since or not. Nothing here rolls back or commits; ✕ goes back to the local changes.
struct ComparisonList: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let _ = project.symlinkVersion
        let isWorkingTreeComparison = project.comparison?.head == nil
        let changesFilter = store.settings.compiledFileFilter(for: .changes, projectURL: project.url)
        let rows = ChangeTree.rows(changes: project.compareChanges, flat: store.settings.flatList, collapsed: project.compareCollapsed,
                                   filter: project.filter, splitUnversioned: true, fileFilter: changesFilter,
                                   expandedSymlinks: isWorkingTreeComparison ? project.expandedSymlinks : [],
                                   symlinkChildren: isWorkingTreeComparison ? project.symlinkChildren : [:],
                                   showHidden: store.settings.showHiddenFiles)
        let afterLists = changesFilter.isActive ? changesFilter.apply(to: project.compareChanges) : project.compareChanges
        let needle = project.filter.trimmingCharacters(in: .whitespaces).lowercased()
        let visibleCompareCount = needle.isEmpty ? afterLists.count : afterLists.filter { $0.path.lowercased().contains(needle) }.count
        VStack(spacing: 0) {
            ProjectTabsHeader(project: project)
            if let comparison = project.comparison {
                if let stash = comparison.stash {
                    StashBanner(entry: stash, project: project)
                } else {
                    ComparisonBanner(
                        comparison: comparison,
                        onReviewWithAI: AppEnvironment.isAppStore ? nil : { preset in
                            store.reviewComparisonChanges(in: project, comparison: comparison, promptPreset: preset)
                        },
                        reviewPromptPresets: store.settings.effectiveReviewPromptPresets,
                        defaultReviewPromptPresetID: store.settings.defaultReviewPromptPresetID,
                        onManageReviewPrompts: {
                            store.openReviewPromptSettings()
                        },
                        isReviewing: project.activeReviewTarget == .comparison,
                        isReviewDisabled: project.activeReviewTarget != .comparison && (project.isLoadingCompare || project.compareChanges.isEmpty),
                        reviewHelp: comparisonReviewHelp,
                        onGroupWithAI: AppEnvironment.isAppStore ? nil : {
                            store.generateComparisonAIGroups(for: project, comparison: comparison)
                        },
                        isGroupDisabled: project.isLoadingCompare || project.compareChanges.isEmpty,
                        groupingThread: AppEnvironment.isAppStore ? nil : store.groupingThread(in: project),
                        onOpenThread: { threadID in
                            store.openAgentThreadInPanel(threadID)
                        }
                    ) {
                        store.endComparison()
                    }
                }
            }
            if !project.compareChanges.isEmpty || !project.filter.isEmpty || changesFilter.hasSelectedLists {
                HStack(spacing: 4) {
                    FilterField(text: $project.filter, placeholder: L("Filter files", "筛选文件"), trailingPadding: 0)
                    FileFilterPickerButton(scope: .changes, style: .changesBar, projectURL: project.url)
                        .padding(.trailing, 8)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                }
                ActiveFileFilterStrip(
                    scope: .changes,
                    projectURL: project.url,
                    visibleCount: visibleCompareCount,
                    totalCount: project.compareChanges.count
                )
            }
            if project.compareChanges.isEmpty {
                if project.isLoadingCompare {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                } else if let error = project.compareError {
                    EmptyListState(symbol: "exclamationmark.triangle", title: error, detail: "")
                } else {
                    let title = project.comparison?.title ?? ""
                    EmptyListState(symbol: "equal.circle", title: L("No differences", "没有差异"),
                                   detail: project.comparison?.other.map { other in
                                       L("\(title) and \(other.title) have the same files.", "\(title) 与 \(other.title) 的文件完全相同。")
                                   } ?? L("The working tree is the same as \(title).", "工作区与 \(title) 完全相同。"))
                }
            } else if rows.isEmpty {
                EmptyListState(symbol: "line.3.horizontal.decrease.circle", title: L("No files match", "没有匹配的文件"), detail: "")
            } else {
                KeyboardList(rows: rows,
                             selection: Binding(get: { project.compareSelectedID }, set: { id in
                                 project.compareSelectedID = id
                                 handleChangeRowSelection(
                                     id,
                                     in: rows,
                                     project: project,
                                     store: store,
                                     allowSymlinkBrowsing: project.comparison?.head == nil
                                 ) {
                                     store.compareSelectionChanged(project)
                                 }
                             }),
                             focusToken: store.listFocusToken,
                             onKey: { event, row in handleKey(event, row, rows) },
                             onClick: { row in
                                 if project.comparison?.head == nil, row.symlinkDirectoryPath != nil {
                                     toggle(row)
                                 }
                             },
                             onDoubleClick: { row in
                                 if project.comparison?.head == nil, row.symlinkDirectoryPath != nil {
                                     // Already toggled by the preceding single click (`clickCount == 1`).
                                     return
                                 }
                                 if case .linkedFile(_, let path, _) = row.kind {
                                     store.openFile(in: project, path: path, line: nil, preserveChangesSelectionIfUnchanged: true)
                                     store.focusViewer()
                                 } else if row.file != nil {
                                     store.compareSelectionChanged(project)
                                     store.focusViewer()
                                 } else {
                                     toggle(row)
                                 }
                             },
                             menu: { row in menu(row) },
                             dragURLs: { row in
                                 // Only a comparison with the working tree has its files on disk.
                                 guard project.comparison?.head == nil else { return [] }
                                 return changeTreeDragURLs(for: row, in: project) {
                                     project.existingURLs(row.file.map { [$0] } ?? [])
                                 }
                             }) { row, _, _ in
                    ChangeRowView(row: row, showDirectory: store.settings.flatList,
                                  allowsSymlinkExpansion: isWorkingTreeComparison) { toggle(row) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .islandCard(background: .difPanel)
    }

    private var comparisonReviewHelp: String {
        let agentDesc = store.aiReviewAgentDescription()
        if project.activeReviewTarget == .comparison {
            return L("Generating code review report with \(agentDesc)… Click to open the review conversation",
                     "正在使用 \(agentDesc) 生成代码审查报告… 点击打开审查会话")
        }
        return L("Review compared changes with \(agentDesc) and open Markdown report",
                 "使用 \(agentDesc) 审查当前对比变更并生成打开 Markdown 报告")
    }

    private func toggle(_ row: ChangeRow) {
        if project.comparison?.head == nil, toggleSymlinkChangeRow(row, in: project) {
            return
        }
        toggleChangeTreeFolder(row, in: &project.compareCollapsed)
    }

    private func handleKey(_ event: NSEvent, _ row: ChangeRow?, _ rows: [ChangeRow]) -> Bool {
        if project.comparison?.head == nil,
           handleSymlinkChangeTreeKey(event, row: row, rows: rows, project: project, store: store,
                                      selectedID: &project.compareSelectedID, toggle: toggle) {
            return true
        }
        return handleChangeTreeKey(
            event,
            row: row,
            rows: rows,
            collapsed: &project.compareCollapsed,
            selectedID: &project.compareSelectedID,
            filter: &project.filter
        ) {
            store.compareSelectionChanged(project)
            store.focusViewer()
        }
    }

    private func menu(_ row: ChangeRow) -> NSMenu? {
        let menu = NSMenu()
        let isWorkingTreeComparison = project.comparison?.head == nil
        if let linkedMenu = linkedChangeRowMenu(row, in: project, store: store, toggle: { toggle(row) }) {
            return linkedMenu
        }
        guard let file = row.file else {
            if isWorkingTreeComparison,
               store.addGitignoreMenuItem(
                   for: store.gitignoreTargets(for: row, in: project, allowMultiSelection: false),
                   in: project,
                   to: menu
               ) {
                menu.addItem(.separator())
            }
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
            menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { project.compareCollapsed.removeAll() })
            return menu
        }
        if isWorkingTreeComparison, file.symlink?.isDirectory == true {
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
            if AppEnvironment.hasTerminal {
                let dirURL = project.url.appendingPathComponent(file.path)
                menu.addItem(ClosureMenuItem(L("Open Terminal Here", "在这里打开终端")) { store.terminals.open(in: project, directory: dirURL) })
            }
        } else {
            menu.addItem(ClosureMenuItem(L("Show Diff", "查看差异")) {
                project.compareSelectedID = row.id
                store.compareSelectionChanged(project)
                store.focusViewer()
            })
        }
        if file.kind != .untracked {
            menu.addItem(ClosureMenuItem(L("Show History", "查看历史")) { store.showHistory(path: file.path, in: project) })
        }
        menu.addItem(.separator())
        store.addAIGroupingBlacklistMenuItem(for: file.path, in: project, to: menu)
        if isWorkingTreeComparison {
            store.addGitignoreMenuItem(
                for: store.gitignoreTargets(for: row, in: project, allowMultiSelection: false),
                in: project,
                to: menu
            )
        }
        store.addOpenWithDefaultAppMenuItem(for: project.url.appendingPathComponent(file.path), to: menu)
        store.addRenameFileMenuItem(for: file.path, in: project, to: menu)
        menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([project.url.appendingPathComponent(file.path)])
        })
        store.addCopyPathMenuItems(forProjectPath: file.path, in: project, to: menu)
        return menu
    }
}

/// What the Changes tab compares with, over its list.
private struct ComparisonBanner: View {
    var comparison: Comparison
    var onReviewWithAI: ((AIReviewPromptPreset?) -> Void)? = nil
    var reviewPromptPresets: [AIReviewPromptPreset] = []
    var defaultReviewPromptPresetID: UUID? = nil
    var onManageReviewPrompts: (() -> Void)? = nil
    var isReviewing: Bool = false
    var isReviewDisabled: Bool = false
    var reviewHelp: String = ""
    var onGroupWithAI: (() -> Void)? = nil
    var isGroupDisabled: Bool = false
    var groupingThread: AgentThreadRecord? = nil
    var onOpenThread: ((UUID) -> Void)? = nil
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.ui(size: 10.5, weight: .semibold))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(comparison.other.map { other in
                    L("\(String(comparison.base.prefix(7))) → \(String(other.hash.prefix(7))), what the later commits changed",
                      "\(String(comparison.base.prefix(7))) → \(String(other.hash.prefix(7)))，其间提交的全部改动")
                } ?? L("\(String(comparison.base.prefix(7))) → working tree, commits included",
                       "\(String(comparison.base.prefix(7))) → 工作区，含其间的提交"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let onReviewWithAI {
                AIReviewPillButton(
                    isReviewing: isReviewing,
                    isDisabled: isReviewDisabled,
                    compactIconOnly: false,
                    help: reviewHelp,
                    promptPresets: reviewPromptPresets,
                    defaultPromptPresetID: defaultReviewPromptPresetID,
                    onSelectPreset: { preset in
                        onReviewWithAI(preset)
                    },
                    onManagePrompts: onManageReviewPrompts,
                    action: {
                        onReviewWithAI(nil)
                    }
                )
            }
            if let onGroupWithAI {
                Button(action: onGroupWithAI) {
                    Image(systemName: "sparkles")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(isGroupDisabled ? Color.difText3.opacity(0.45) : Color.difAccent)
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isGroupDisabled)
                .help(L("Group compared changes with AI", "使用 AI 对当前比较结果分组"))
                if let groupingThread {
                    AgentStreamPillButton(
                        isRunning: groupingThread.isRunning,
                        hasError: groupingThread.latestTurnStatus?.isFailed == true,
                        compactIconOnly: true,
                        help: L("Open AI grouping conversation in Agent panel",
                                "在 Agent 面板中打开 AI 分组会话")
                    ) {
                        onOpenThread?(groupingThread.id)
                    }
                }
            }
            Button(action: onClose) {
                Image(systemName: "xmark").font(.ui(size: 9, weight: .bold)).foregroundStyle(Color.difText2)
                    .padding(4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Stop comparing · back to the local changes", "退出比较 · 回到本地变更"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difSelection))
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .help(comparison.other.map { "\(comparison.base)\n\($0.hash)" } ?? comparison.base)
    }

    private var headline: String {
        if let other = comparison.other {
            return L("Comparing \(comparison.title) with \(other.title)", "比较 \(comparison.title) 与 \(other.title)")
        }
        return comparison.forkPoint ? L("Since forking from \(comparison.title)", "自从与 \(comparison.title) 分叉以来")
                                    : L("Compared with \(comparison.title)", "与 \(comparison.title) 比较")
    }
}

/// Over the list while it shows what a stash holds: the stash, and what to do with it.
private struct StashBanner: View {
    var entry: StashEntry
    var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "tray.full")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text([entry.name, entry.branch.map { L("on \($0)", "在 \($0) 上") }, entry.date.formatted(.relative(presentation: .named))]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !AppEnvironment.isAppStore {
                    let isReviewing = project.activeReviewTarget == .comparison
                    let reviewDisabled = !isReviewing && (project.isLoadingCompare || project.compareChanges.isEmpty)
                    let agentDesc = store.aiReviewAgentDescription()
                    AIReviewPillButton(
                        isReviewing: isReviewing,
                        isDisabled: reviewDisabled,
                        compactIconOnly: false,
                        help: isReviewing
                            ? L("Generating code review report with \(agentDesc)… Click to open the review conversation",
                                "正在使用 \(agentDesc) 生成代码审查报告… 点击打开审查会话")
                            : L("Review stash changes with \(agentDesc) and open Markdown report",
                                "使用 \(agentDesc) 审查此 Stash 变更并生成打开 Markdown 报告"),
                        promptPresets: store.settings.effectiveReviewPromptPresets,
                        defaultPromptPresetID: store.settings.defaultReviewPromptPresetID,
                        onSelectPreset: { preset in
                            store.reviewChanges(in: project, promptPreset: preset)
                        },
                        onManagePrompts: {
                            store.openReviewPromptSettings()
                        }
                    ) {
                        store.reviewChanges(in: project)
                    }
                }
                if !AppEnvironment.isAppStore {
                    let groupDisabled = project.isLoadingCompare || project.compareChanges.isEmpty
                    Button {
                        store.generateComparisonAIGroups(for: project)
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.ui(size: 10.5, weight: .semibold))
                            .foregroundStyle(groupDisabled ? Color.difText3.opacity(0.45) : Color.difAccent)
                            .padding(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(groupDisabled)
                    .help(L("Group stash changes with AI", "使用 AI 对此 Stash 变更分组"))
                    if let groupThread = store.groupingThread(in: project) {
                        AgentStreamPillButton(
                            isRunning: groupThread.isRunning,
                            hasError: groupThread.latestTurnStatus?.isFailed == true,
                            compactIconOnly: true,
                            help: L("Open AI grouping conversation in Agent panel",
                                    "在 Agent 面板中打开 AI 分组会话")
                        ) {
                            store.openAgentThreadInPanel(groupThread.id)
                        }
                    }
                }
                Button { store.endComparison(in: project) } label: {
                    Image(systemName: "xmark").font(.ui(size: 9, weight: .bold)).foregroundStyle(Color.difText2)
                        .padding(4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Close · back to the local changes", "关闭 · 回到本地变更"))
            }
            HStack(spacing: 6) {
                BannerButton(title: L("Apply", "应用"), prominent: true) { store.applyStash(entry, drop: false, in: project) }
                    .help(L("Bring its changes back; it stays in the list", "恢复它的改动；它仍留在列表里"))
                BannerButton(title: L("Pop", "弹出"), prominent: false) { store.applyStash(entry, drop: true, in: project) }
                    .help(L("Bring its changes back, then drop it", "恢复它的改动，然后从列表删除"))
                Spacer(minLength: 4)
                BannerButton(title: L("Drop…", "删除…"), prominent: false) { store.dropStash(entry, in: project) }
                    .help(L("Delete it from the list without applying it", "不应用，直接从列表删除"))
            }
            .disabled(project.activity != nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difSelection))
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .help("\(entry.name) \(entry.hash)")
    }
}

struct FilterField: View {
    @Binding var text: String
    var placeholder: String
    /// Smaller when buttons follow the field on the same line.
    var trailingPadding: CGFloat = 8

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.ui(size: 11, weight: .medium))
                .foregroundStyle(Color.difText3)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.ui(size: 12))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.ui(size: 11)).foregroundStyle(Color.difText3)
                }
                .buttonStyle(.plain)
                .difHelp(L("Clear filter", "清空筛选"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: UI.s(26))
        .glassRecessed(in: Capsule())
        .padding(.leading, 8)
        .padding(.trailing, trailingPadding)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }
}

struct ChangeRowView: View {
    var row: ChangeRow
    var showDirectory: Bool
    /// The commit tick; nil where there is nothing to commit (a commit's own file list).
    var inclusion: Inclusion? = nil
    /// Only lists wired to `expandedSymlinks` render a disclosure chevron on symlink directory rows.
    var allowsSymlinkExpansion: Bool = false
    var onToggleInclusion: () -> Void = {}
    /// Optional 0-based hunk indices belonging to the active AI group for this file row (shown as jump badges when > 1).
    var groupHunks: [Int]? = nil
    var activeGroupHunk: Int? = nil
    var onSelectGroupHunk: ((Int) -> Void)? = nil
    var onToggle: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Spacer().frame(width: CGFloat(row.depth) * 12 + 6)
            switch row.kind {
            case .group(let title, let count):
                chevron
                tick
                Text(title).font(.ui(size: 12, weight: .semibold)).foregroundStyle(Color.difText)
                Text(count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件"))
                    .font(.ui(size: 11)).foregroundStyle(Color.difText3)
                Spacer(minLength: 0)
            case .directory(let name, let count):
                chevron
                tick
                FolderIcon(size: 11)
                Text(name).font(.ui(size: 12.5)).foregroundStyle(Color.difText2).lineLimit(1).truncationMode(.head)
                Text("\(count)").font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
                Spacer(minLength: 0)
            case .linkedDirectory(let name, _, let symlink):
                chevron
                FolderIcon(size: 11, isSymlink: symlink != nil, isBroken: symlink?.isBroken == true)
                Text(name).font(.ui(size: 12.5)).foregroundStyle(Color.difText2).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
            case .linkedFile(let name, let path, let symlink):
                Spacer().frame(width: UI.s(12))
                FileIcon(path: path, size: 11.5, isSymlink: symlink != nil, isBroken: symlink?.isBroken == true)
                Text(name)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(symlink?.isBroken == true ? Color.status(.untracked) : Color.difText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: 4)
            case .file(let change) where change.symlink?.isDirectory == true:
                if allowsSymlinkExpansion {
                    chevron
                } else {
                    Spacer().frame(width: UI.s(12))
                }
                tick
                FolderIcon(size: 11, isSymlink: true, isBroken: false)
                Text(change.name)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if showDirectory, !change.directory.isEmpty {
                    Text(change.directory).font(.ui(size: 11)).foregroundStyle(Color.difText3).lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: 4)
                Text(change.kind.letter)
                    .font(.ui(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.difText3)
                    .frame(width: UI.s(14))
            case .file(let change):
                Spacer().frame(width: UI.s(12))
                tick
                FileIcon(path: change.path, isSymlink: change.symlink != nil, isBroken: change.symlink?.isBroken == true)
                Text(change.name)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.status(change.kind))
                    .strikethrough(change.kind == .deleted, color: Color.status(.deleted).opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if showDirectory, !change.directory.isEmpty {
                    Text(change.directory).font(.ui(size: 11)).foregroundStyle(Color.difText3).lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: 4)
                if let hunks = groupHunks, hunks.count > 1, let onSelectGroupHunk {
                    GroupHunkBadges(
                        hunks: hunks,
                        activeHunk: activeGroupHunk,
                        fileName: change.name,
                        onSelect: onSelectGroupHunk
                    )
                }
                StatBadge(additions: change.additions, deletions: change.deletions, size: 10.5)
                Text(change.kind.letter)
                    .font(.ui(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.status(change.kind))
                    .frame(width: UI.s(14))
            }
        }
        .padding(.trailing, 14)
        .help(helpText)
    }

    private var helpText: String {
        switch row.kind {
        case .file(let change):
            if let old = change.oldPath { return "\(old) → \(change.path)" }
            return SymlinkSupport.tooltip(path: change.path, symlink: change.symlink)
        case .linkedDirectory(_, let path, let symlink), .linkedFile(_, let path, let symlink):
            return SymlinkSupport.tooltip(path: path, symlink: symlink)
        case .group, .directory:
            return ""
        }
    }

    @ViewBuilder
    private var tick: some View {
        if let inclusion {
            CommitCheckbox(state: inclusion, action: onToggleInclusion)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.ui(size: 8.5, weight: .bold))
            .foregroundStyle(Color.difText3)
            .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
            .frame(width: UI.s(12), height: UI.s(16))
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)
    }
}

/// Compact inline `#1` `#2` hunk jump badges shown on multi-hunk files in the Groups tab's changes list.
private struct GroupHunkBadges: View {
    var hunks: [Int]
    var activeHunk: Int?
    var fileName: String
    var onSelect: (Int) -> Void

    private static let maxInline = 3

    var body: some View {
        let inline = hunks.count <= Self.maxInline ? hunks : Array(hunks.prefix(2))
        let overflowCount = hunks.count - inline.count
        HStack(spacing: 3) {
            ForEach(inline, id: \.self) { hunkIdx in
                let isActive = activeHunk == hunkIdx
                Text("#\(hunkIdx + 1)")
                    .font(.ui(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isActive ? Color.white : Color.difText2)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(isActive ? Color.difAccent : Color.difChip)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { onSelect(hunkIdx) }
                    .help(L("Jump to hunk #\(hunkIdx + 1) in \(fileName)",
                            "跳转到 \(fileName) 的第 \(hunkIdx + 1) 处变更"))
            }
            if overflowCount > 0 {
                let overflowActive = activeHunk.map { !inline.contains($0) } ?? false
                Menu {
                    ForEach(hunks, id: \.self) { hunkIdx in
                        AlignedMenuPlainChoiceRow(
                            title: "#\(hunkIdx + 1)",
                            isSelected: activeHunk == hunkIdx
                        ) {
                            onSelect(hunkIdx)
                        }
                    }
                } label: {
                    Text("+\(overflowCount)")
                        .font(.ui(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(overflowActive ? Color.white : Color.difText3)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .fill(overflowActive ? Color.difAccent : Color.difChip)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .difHelp(L("All \(hunks.count) hunks in \(fileName)",
                           "\(fileName) 的全部 \(hunks.count) 处变更"))
            }
        }
        .fixedSize()
    }
}

struct EmptyListState: View {
    var symbol: String
    var title: String
    var detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.ui(size: 28, weight: .light)).foregroundStyle(Color.difText3)
            Text(title).font(.ui(size: 13, weight: .medium)).foregroundStyle(Color.difText2)
            if !detail.isEmpty {
                Text(detail).font(.ui(size: 11.5)).foregroundStyle(Color.difText3).multilineTextAlignment(.center).lineLimit(4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Log

/// Pure layout math for `CommitDetail` height fitting and drag clamping inside `LogPanel`.
enum CommitDetailLayout {
    static let minHeight: Double = 120
    /// `KeyboardList` adds `.padding(.vertical, 4)` (8 pt) around rows; 2 pt extra prevents unnecessary scrollbar flicker.
    static let listPadding: Double = 10
    static let defaultChromeHeight: Double = 72

    static func minCommitListHeight(commitRowHeight: Double) -> Double {
        max(140, max(0, commitRowHeight) * 3.5 + 8)
    }

    static func maxHeight(availableHeight: Double, minCommitListHeight: Double, dividerHeight: Double = 1) -> Double {
        max(0, availableHeight - max(0, minCommitListHeight) - max(0, dividerHeight))
    }

    static func clampedHeight(_ height: Double, minHeight: Double = Self.minHeight, maxHeight: Double) -> Double {
        let safeMax = max(0, maxHeight)
        let safeMin = min(max(0, minHeight), safeMax)
        return min(safeMax, max(safeMin, height))
    }

    static func fittedHeight(
        rowCount: Int,
        rowHeight: Double,
        chromeHeight: Double,
        listPadding: Double = Self.listPadding,
        minHeight: Double = Self.minHeight,
        maxHeight: Double
    ) -> Double {
        let count = max(0, rowCount)
        let rowsHeight = count > 0 ? Double(count) * max(0, rowHeight) + max(0, listPadding) : 0
        let ideal = max(0, chromeHeight) + rowsHeight
        return clampedHeight(ideal, minHeight: minHeight, maxHeight: maxHeight)
    }
}

struct LogPanel: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store
    @State private var manualFilesHeight: Double?
    @State private var dragStartHeight: Double?
    @State private var topChromeHeight: Double = 75
    @State private var chromeHeight: Double = CommitDetailLayout.defaultChromeHeight
    @State private var filesFocusToken = 0
    @State private var searchWork: DispatchWorkItem?
    @State private var showAuthorPopover = false

    private var authorFilterHelp: String {
        if project.logAuthors.isEmpty {
            return L("Filter by authors (supports multi-select)", "按作者筛选（支持搜索并多选）")
        }
        return L("Filtered by \(project.logAuthors.count) authors: ", "已筛选 \(project.logAuthors.count) 位作者：")
            + project.logAuthors.map(\.displayName).joined(separator: ", ")
    }

    var body: some View {
        GeometryReader { proxy in
            let graphView = store.settings.logGraphView
            let availableHeight = max(0, Double(proxy.size.height) - topChromeHeight)
            let minCommitListHeight = CommitDetailLayout.minCommitListHeight(commitRowHeight: Double(UI.s(graphView ? 26 : 44)))
            let maxHeight = CommitDetailLayout.maxHeight(
                availableHeight: availableHeight,
                minCommitListHeight: minCommitListHeight,
                dividerHeight: Double(IslandStyle.gap)
            )
            let rows = ChangeTree.rows(changes: project.commitFiles, flat: store.settings.flatList,
                                       collapsed: project.commitCollapsed, filter: "", splitUnversioned: false)
            let autoHeight = CommitDetailLayout.fittedHeight(
                rowCount: rows.count,
                rowHeight: Double(UI.s(24)),
                chromeHeight: chromeHeight,
                maxHeight: maxHeight
            )
            let detailHeight = manualFilesHeight.map {
                CommitDetailLayout.clampedHeight($0, minHeight: CommitDetailLayout.minHeight, maxHeight: maxHeight)
            } ?? autoHeight

            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        ProjectTabsHeader(project: project)
                        LogTabBar(project: project)
                        HStack(spacing: 4) {
                            FilterField(text: Binding(get: { project.logQuery }, set: { value in
                                project.logQuery = value
                                scheduleSearch()
                            }), placeholder: project.logAuthors.isEmpty
                                ? L("Search message, author or hash", "搜索提交信息、作者或哈希")
                                : L("Search message or hash", "搜索提交信息或哈希"),
                            trailingPadding: 0)
                            AuthorFilterButton(selectedCount: project.logAuthors.count, help: authorFilterHelp) {
                                showAuthorPopover.toggle()
                            }
                            .padding(.top, 6)
                            .popover(isPresented: $showAuthorPopover, arrowEdge: .bottom) {
                                LogAuthorFilterPopover(project: project) {
                                    showAuthorPopover = false
                                }
                            }
                            IconButton(symbol: "arrow.triangle.branch", help: L("Show all branches", "显示所有分支"),
                                       isActive: project.logAllBranches, size: 11.5) {
                                project.needsLogSelectionRestore = false
                                project.logAllBranches.toggle()
                                if project.logAllBranches { project.logRef = nil }
                                store.schedulePersistLogState(for: project)
                                project.loadLog(reset: true)
                            }
                            .padding(.top, 6)
                            IconButton(
                                symbol: "point.3.connected.trianglepath.dotted",
                                help: graphView
                                    ? L("Switch to Commit List View", "切换到提交列表视图")
                                    : L("Switch to Commit Graph View", "切换到合并图视图"),
                                isActive: graphView,
                                size: 11.5
                            ) {
                                store.settings.logGraphView.toggle()
                                store.settings.save()
                            }
                            .padding(.top, 6)
                            .padding(.trailing, 6)
                        }
                        if !project.logAuthors.isEmpty {
                            LogAuthorChipsBar(authors: project.logAuthors,
                                              onOpenPicker: { showAuthorPopover = true },
                                              onRemove: { project.removeLogAuthor($0) },
                                              onClearAll: { project.clearLogAuthors() })
                        }
                        if let label = project.logRefLabel {
                            // The Log lists a branch picked in the Git graph; ✕ goes back to the current branch.
                            FilterChip(symbol: "arrow.triangle.branch", text: label, help: label,
                                       clearHelp: L("Back to the current branch", "回到当前分支")) {
                                project.needsLogSelectionRestore = false
                                project.logRef = nil
                                store.schedulePersistLogState(for: project)
                                project.loadLog(reset: true)
                            }
                        }
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear.onChange(of: geo.size.height, initial: true) { _, height in
                                let measured = Double(height)
                                if abs(topChromeHeight - measured) > 0.5 {
                                    topChromeHeight = measured
                                }
                            }
                        }
                    )
                    if project.commits.isEmpty {
                        if project.isLoadingLog {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        } else if let history = project.history {
                            let hasFilter = !project.logQuery.trimmingCharacters(in: .whitespaces).isEmpty || !project.logAuthors.isEmpty
                            EmptyListState(symbol: "clock", title: history.lines == nil ? L("No commits changed this file", "没有提交改动过这个文件")
                                                                                         : L("No commits changed these lines", "没有提交改动过这些行"),
                                           detail: hasFilter ? L("Nothing matches the filter.", "没有符合筛选条件的提交。") : "")
                        } else {
                            let hasFilter = !project.logQuery.trimmingCharacters(in: .whitespaces).isEmpty || !project.logAuthors.isEmpty
                            EmptyListState(symbol: "clock", title: L("No commits", "没有提交"),
                                           detail: hasFilter ? L("Nothing matches the filter.", "没有符合筛选条件的提交。") : "")
                        }
                    } else if graphView {
                        let graph = project.logGraph()
                        commitList(
                            rows: graph.rows,
                            rowHeight: 26,
                            listID: "\(project.activeLogTabID.uuidString)-graph",
                            commitForRow: \.commit
                        ) { row in
                            LogGraphRowView(row: row, lanes: graph.laneCount, columnWidth: proxy.size.width)
                        }
                    } else {
                        commitList(
                            rows: project.commits,
                            rowHeight: 44,
                            listID: "\(project.activeLogTabID.uuidString)-list",
                            commitForRow: { $0 }
                        ) { commit in
                            CommitRowView(commit: commit)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .islandCard(background: .difPanel)

                if !project.commits.isEmpty, !project.selectedCommits.isEmpty {
                    DividerGrip(
                        axis: .rows,
                        islandGap: true,
                        onDrag: { translation in
                            guard let translation else {
                                dragStartHeight = nil
                                return
                            }
                            let start = dragStartHeight ?? detailHeight
                            if dragStartHeight == nil { dragStartHeight = detailHeight }
                            manualFilesHeight = CommitDetailLayout.clampedHeight(
                                start - Double(translation),
                                minHeight: CommitDetailLayout.minHeight,
                                maxHeight: maxHeight
                            )
                        },
                        onDoubleClick: {
                            withAnimation(.snappy(duration: 0.2)) {
                                manualFilesHeight = nil
                            }
                        }
                    )
                    CommitDetail(
                        project: project,
                        focusToken: filesFocusToken,
                        rows: rows,
                        onChromeHeightChange: { height in
                            if abs(chromeHeight - height) > 0.5 {
                                chromeHeight = height
                            }
                        }
                    )
                    .frame(height: detailHeight)
                    .islandCard(background: .difPanel)
                    .animation(dragStartHeight == nil ? .snappy(duration: 0.2) : nil, value: rows.count)
                    .animation(dragStartHeight == nil ? .snappy(duration: 0.2) : nil, value: chromeHeight)
                }
            }
        }
        .onChange(of: project.id) { _, _ in
            searchWork?.cancel()
            searchWork = nil
            manualFilesHeight = nil
            showAuthorPopover = false
            syncLogOnEntry()
        }
        .onChange(of: project.activeLogTabID) { _, _ in
            searchWork?.cancel()
            searchWork = nil
            manualFilesHeight = nil
            showAuthorPopover = false
        }
        .onChange(of: project.commitSelectionIDs) { _, _ in
            withAnimation(.snappy(duration: 0.2)) {
                manualFilesHeight = nil
            }
            store.commitSelectionChanged(
                project,
                revealViewer: false,
                syncViewer: !project.suppressPassiveLogViewerSync && !store.suppressPassiveViewerSync
            )
        }
        .onChange(of: project.selectedCommitFileID) { _, _ in
            if !project.suppressPassiveLogViewerSync && !store.suppressPassiveViewerSync {
                store.commitFileSelectionChanged(project, revealViewer: false)
            }
        }
        .onAppear {
            syncLogOnEntry()
        }
    }

    private func syncLogOnEntry() {
        let preserveMainContent = store.hasDisplayedMainWindowContent
        if preserveMainContent {
            project.suppressPassiveLogViewerSync = true
            store.suppressPassiveViewerSync = true
        }
        // A load already running (one asked for by the Git graph) is not replaced by a plain one,
        // unless the cached log was explicitly marked stale after a Git operation.
        if project.needsLogLoad {
            store.loadActiveLogTab(for: project, syncViewerOnLoad: !preserveMainContent)
        } else if (!project.hasLoadedCommitSelection || project.commitFiles.isEmpty) && !project.selectedCommits.isEmpty {
            store.commitSelectionChanged(project, revealViewer: false, syncViewer: !preserveMainContent)
        }
    }

    @ViewBuilder
    private func commitList<Row: Identifiable, Content: View>(
        rows: [Row],
        rowHeight: CGFloat,
        listID: String,
        commitForRow: @escaping (Row) -> Commit,
        @ViewBuilder content: @escaping (Row) -> Content
    ) -> some View where Row.ID == String {
        KeyboardList(
            rows: rows,
            selection: Binding(get: { project.selectedCommitID }, set: { id in
                project.selectedCommitID = id
                store.pickedInLog(project, commitChanged: true)
            }),
            multiSelection: Binding(get: { project.selectedCommitIDs }, set: { ids in
                project.selectedCommitIDs = ids
                store.pickedInLog(project, commitChanged: true)
            }),
            focusToken: store.listFocusToken,
            rowHeight: rowHeight,
            onKey: { event, _ in
                if event.keyCode == 124 || event.keyCode == 36 { filesFocusToken += 1; return true }
                return false
            },
            onDoubleClick: { _ in filesFocusToken += 1 },
            onLastRowAppear: { if project.hasMoreCommits { project.loadLog(reset: false) } },
            revealToken: project.logRevealToken,
            revealOnAppear: true,
            menu: { row in store.logCommitMenu(commitForRow(row), in: project) }
        ) { row, _, _ in
            content(row)
        }
        .id(listID)
    }

    private func scheduleSearch() {
        searchWork?.cancel()
        let targetTabID = project.activeLogTabID
        let work = DispatchWorkItem {
            guard project.activeLogTabID == targetTabID else { return }
            project.needsLogSelectionRestore = false
            store.schedulePersistLogState(for: project)
            project.loadLog(reset: true)
        }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
}

private struct LogTabBar: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store
    @Namespace private var logTabNamespace

    var body: some View {
        let hasHistoryTabs = project.logTabs.contains { project.liveLogTabSnapshot(for: $0.id).history != nil }
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(project.logTabs) { tab in
                                let snapshot = project.liveLogTabSnapshot(for: tab.id)
                                let isActive = tab.id == project.activeLogTabID
                                let canClose = project.logTabs.count > 1 || snapshot.isCustomized
                                LogTabPill(
                                    tab: snapshot,
                                    isActive: isActive,
                                    canClose: canClose,
                                    isSoleTab: project.logTabs.count <= 1,
                                    namespace: logTabNamespace,
                                    onSelect: {
                                        withAnimation(.spring(duration: 0.26, bounce: 0.14)) {
                                            store.selectLogTab(tab.id, in: project)
                                        }
                                    },
                                    onClose: {
                                        withAnimation(.spring(duration: 0.24, bounce: 0.12)) {
                                            store.closeLogTab(tab.id, in: project)
                                        }
                                    }
                                )
                                .id(tab.id)
                                .matchedGeometryEffect(id: tab.id, in: logTabNamespace, isSource: true)
                                .contextMenu {
                                    Button(L("Duplicate Tab", "复制标签")) {
                                        store.duplicateLogTab(tab.id, in: project)
                                    }
                                    if canClose {
                                        Divider()
                                        Button(project.logTabs.count > 1
                                               ? L("Close Tab", "关闭标签")
                                               : L("Reset Tab", "重置标签")) {
                                            store.closeLogTab(tab.id, in: project)
                                        }
                                    }
                                    if project.logTabs.count > 1 {
                                        Button(L("Close Other Tabs", "关闭其他标签")) {
                                            store.closeOtherLogTabs(keeping: tab.id, in: project)
                                        }
                                        if hasHistoryTabs {
                                            Button(L("Close File History Tabs", "关闭全部文件历史标签")) {
                                                store.closeHistoryLogTabs(in: project)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .background {
                            if project.logTabs.contains(where: { $0.id == project.activeLogTabID }) {
                                Capsule()
                                    .fill(Color.clear)
                                    .liquidGlassControl(.neutral, in: Capsule())
                                    .matchedGeometryEffect(id: project.activeLogTabID, in: logTabNamespace, properties: .frame, isSource: false)
                            }
                        }
                        .animation(.spring(duration: 0.26, bounce: 0.14), value: project.activeLogTabID)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                    .onAppear {
                        proxy.scrollTo(project.activeLogTabID)
                    }
                    .onChange(of: project.activeLogTabID) { _, id in
                        withAnimation(.snappy(duration: 0.18)) {
                            proxy.scrollTo(id)
                        }
                    }
                }

                IconButton(symbol: "plus", help: L("New Log Tab", "新建历史标签"), size: 10.5) {
                    store.newLogTab(in: project)
                }
                .padding(.trailing, 4)
            }
            .frame(height: UI.s(30))
            .animation(.spring(duration: 0.26, bounce: 0.14), value: project.activeLogTabID)

            Rectangle().fill(Color.difHairline).frame(height: 1)
        }
    }
}

private struct LogTabPill: View {
    var tab: LogTab
    var isActive: Bool
    var canClose: Bool
    var isSoleTab: Bool
    var namespace: Namespace.ID
    var onSelect: () -> Void
    var onClose: () -> Void

    @State private var hovering = false
    @State private var closeHovering = false

    var body: some View {
        HStack(spacing: 3) {
            Button(action: onSelect) {
                HStack(spacing: 4) {
                    Image(systemName: tab.symbolName)
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(isActive ? Color.difAccent : Color.difText3)
                    Text(tab.displayTitle)
                        .font(.ui(size: 11.5, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive || hovering ? Color.difText : Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: UI.s(155), alignment: .leading)
                }
                .padding(.leading, 9)
                .padding(.trailing, canClose ? 2 : 9)
                .padding(.vertical, 3.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(L("Switch to tab “\(tab.displayTitle)”", "切换到标签页“\(tab.displayTitle)”"))

            if canClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 8, weight: .bold))
                        .foregroundStyle(closeHovering ? Color.difText : Color.difText3)
                        .frame(width: UI.s(15), height: UI.s(15))
                        .background(
                            Circle()
                                .fill(closeHovering ? Color.difHover : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .onHover { closeHovering = $0 }
                .help(isSoleTab ? L("Reset Tab", "重置标签") : L("Close Tab", "关闭标签"))
            }
        }
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .help(tab.tooltip)
    }
}

private struct LogGraphRowView: View {
    var row: GraphRow
    var lanes: Int
    var columnWidth: CGFloat

    var body: some View {
        let commit = row.commit
        let graphWidth = GraphLanes.width(lanes: lanes)
        let maxRefs = columnWidth >= 420 ? 3 : (columnWidth >= 310 ? 2 : 1)
        HStack(spacing: 6) {
            Color.clear.frame(width: graphWidth)
            ForEach(commit.refs.prefix(maxRefs), id: \.self) { ref in
                RefChip(ref: ref)
            }
            if commit.refs.count > maxRefs {
                Text("+\(commit.refs.count - maxRefs)")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
            }
            Text(commit.subject)
                .font(.ui(size: 12.5))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 4)
            if columnWidth >= 380 {
                Text(commit.shortHash)
                    .font(.code(10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .overlay(alignment: .leading) {
            GraphLanes(row: row, inset: 8, model: nil, dotBackground: Palette.panel)
                .frame(width: 8 + graphWidth)
                .clipped()
        }
        .help("\(commit.subject)\n\(commit.author) · \(commit.date.formatted(date: .abbreviated, time: .shortened)) · \(commit.shortHash)")
    }
}

private struct CommitRowView: View {
    var commit: Commit

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                ForEach(commit.refs.prefix(3), id: \.self) { ref in RefChip(ref: ref) }
                Text(commit.subject)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                Text(commit.author).lineLimit(1)
                Text("·")
                Text(Self.relative.localizedString(for: commit.date, relativeTo: Date()))
                Spacer(minLength: 4)
                if commit.isMerge {
                    Image(systemName: "arrow.triangle.merge").font(.ui(size: 9))
                }
                Text(commit.shortHash).font(.code(10.5))
            }
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText3)
        }
        .padding(.horizontal, 14)
    }
}

/// A branch or tag on a commit, as `git log --decorate=full --format=%D` names them:
/// "HEAD -> refs/heads/main", "refs/remotes/origin/main", "tag: refs/tags/v1", "HEAD".
struct RefChip: View {
    var ref: String

    var body: some View {
        let isHead = ref.hasPrefix("HEAD")
        let isTag = ref.hasPrefix("tag: ")
        let isRemote = ref.hasPrefix("refs/remotes/")
        let label = Self.label(ref)
        // Remote branches in a quieter colour than local ones; the checked-out one in green.
        let tint: Color = isTag ? Color(NSColor(hex: 0xD9A520))
            : isHead ? Color.difAdded
            : isRemote ? Color(NSColor(hex: 0x9A7FE0))
            : Color.difAccent
        Text(label)
            .font(.ui(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.32), lineWidth: 0.5))
            .fixedSize()
    }

    static func label(_ ref: String) -> String {
        let name = ref.replacingOccurrences(of: "HEAD -> ", with: "").replacingOccurrences(of: "tag: ", with: "")
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where name.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        return name
    }
}

/// The selected commit's (or commit range's) summary and changed files.
private struct CommitDetail: View {
    @Bindable var project: Project
    var focusToken: Int
    var rows: [ChangeRow]
    var onChromeHeightChange: (Double) -> Void
    @Environment(AppStore.self) private var store

    var body: some View {
        let folderIDs = store.settings.flatList ? [] : project.commitFolderIDs
        let selectedCommits = project.selectedCommits
        VStack(spacing: 0) {
            chrome(folderIDs: folderIDs, selectedCommits: selectedCommits)
            KeyboardList(rows: rows,
                         selection: Binding(get: { project.selectedCommitFileID }, set: { id in
                             project.selectedCommitFileID = id
                             store.pickedInLog(project, commitChanged: false)
                         }),
                         focusToken: focusToken + store.logFilesFocusToken,
                         onKey: { event, row in handleKey(event, row, rows) },
                         onClick: { row in
                             if row.file == nil { toggle(row) }
                         },
                         onDoubleClick: { row in
                             if row.file != nil { store.focusViewer() }
                         },
                         menu: { row in rowMenu(row) }) { row, _, _ in
                ChangeRowView(row: row, showDirectory: store.settings.flatList) { toggle(row) }
            }
        }
    }

    private func chrome(folderIDs: Set<String>, selectedCommits: [Commit]) -> some View {
        VStack(spacing: 0) {
            if selectedCommits.count > 1, let newest = selectedCommits.first, let oldest = selectedCommits.last {
                let fileCount = project.commitFiles.count
                let added = project.commitFiles.reduce(0) { $0 + ($1.additions ?? 0) }
                let deleted = project.commitFiles.reduce(0) { $0 + ($1.deletions ?? 0) }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(L("\(selectedCommits.count) commits · \(fileCount == 1 ? "1 file" : "\(fileCount) files")",
                               "已选 \(selectedCommits.count) 个提交 · \(fileCount) 个文件"))
                            .font(.ui(size: 12, weight: .medium))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        StatBadge(additions: added, deletions: deleted)
                    }
                    HStack(spacing: 6) {
                        if project.commitSelectionIsNonContiguous {
                            Text(project.commitSkippedMergeCount > 0
                                 ? L("Selected commits only (\(project.commitSkippedMergeCount) merge skipped)",
                                     "仅统计所选提交（已忽略 \(project.commitSkippedMergeCount) 个合并提交）")
                                 : L("Selected commits only", "仅统计所选提交（非连续选区）"))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else {
                            Text("\(oldest.shortHash)..\(newest.shortHash)")
                                .font(.code(10.5))
                        }
                        Spacer()
                        Button {
                            if project.commitSelectionIsNonContiguous {
                                let hashes = selectedCommits.reversed().map(\.hash).joined(separator: " ")
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(hashes, forType: .string)
                                store.showToast(L("Copied \(selectedCommits.count) commit hashes",
                                                  "已复制 \(selectedCommits.count) 个提交哈希"))
                            } else {
                                let range = "\(oldest.parents.first ?? Git.emptyTree)..\(newest.hash)"
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(range, forType: .string)
                                store.showToast(L("Copied \(oldest.shortHash)..\(newest.shortHash)",
                                                  "已复制 \(oldest.shortHash)..\(newest.shortHash)"))
                            }
                        } label: {
                            Image(systemName: "doc.on.doc").font(.ui(size: 9))
                        }
                        .buttonStyle(.plain)
                        .help(project.commitSelectionIsNonContiguous
                              ? L("Copy selected commit hashes", "复制所选提交哈希")
                              : L("Copy commit range", "复制提交范围"))
                    }
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                Rectangle().fill(Color.difHairline).frame(height: 1)
            } else if let commit = selectedCommits.first {
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.commitBody.isEmpty ? commit.subject : project.commitBody)
                        .font(.ui(size: 12))
                        .foregroundStyle(Color.difText)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        Text(commit.author)
                        Text(commit.date.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(commit.hash, forType: .string)
                            store.showToast(L("Copied \(commit.shortHash)", "已复制 \(commit.shortHash)"))
                        } label: {
                            HStack(spacing: 3) {
                                Text(commit.shortHash).font(.code(10.5))
                                Image(systemName: "doc.on.doc").font(.ui(size: 9))
                            }
                        }
                        .buttonStyle(.plain)
                        .help(L("Copy full hash", "复制完整哈希"))
                    }
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                Rectangle().fill(Color.difHairline).frame(height: 1)
            }
            if !selectedCommits.isEmpty {
                filesBar(rows: rows, folderIDs: folderIDs, multiCommit: selectedCommits.count > 1)
                Rectangle().fill(Color.difHairline).frame(height: 1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear.onChange(of: geo.size.height, initial: true) { _, height in
                    onChromeHeightChange(Double(height))
                }
            }
        )
    }

    private func filesBar(rows: [ChangeRow], folderIDs: Set<String>, multiCommit: Bool) -> some View {
        let fileCount = project.commitFiles.count
        let hasExpandedFolder = rows.contains { $0.file == nil && $0.isExpanded }
        return HStack(spacing: 4) {
            if multiCommit {
                Text(store.settings.flatList ? L("Flat list", "平铺列表") : L("Directory tree", "目录树"))
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            } else {
                Text(fileCount == 1 ? L("1 file", "1 个文件") : L("\(fileCount) files", "\(fileCount) 个文件"))
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                if fileCount > 0 {
                    let added = project.commitFiles.reduce(0) { $0 + ($1.additions ?? 0) }
                    let deleted = project.commitFiles.reduce(0) { $0 + ($1.deletions ?? 0) }
                    StatBadge(additions: added, deletions: deleted, size: 10.5)
                }
            }
            Spacer(minLength: 4)
            GlassGroup(spacing: 5) {
                HStack(spacing: 6) {
                    if !AppEnvironment.isAppStore {
                        let isReviewingCommits = project.isReviewingCommits
                        let reviewDisabled = !isReviewingCommits && (project.isLoadingCommit || project.selectedCommits.isEmpty || project.commitFiles.isEmpty)
                        let agentDesc = store.aiReviewAgentDescription()
                        let commitCount = project.selectedCommits.count
                        AIReviewPillButton(
                            isReviewing: isReviewingCommits,
                            isDisabled: reviewDisabled,
                            compactIconOnly: false,
                            help: isReviewingCommits
                                ? L("Generating code review report for selected commits with \(agentDesc)… Click to open the review conversation",
                                    "正在使用 \(agentDesc) 生成所选提交的代码审查报告… 点击打开审查会话")
                                : (commitCount <= 1
                                    ? L("Review selected commit with \(agentDesc) and open Markdown report",
                                        "使用 \(agentDesc) 审查当前提交并生成打开 Markdown 报告")
                                    : L("Review \(commitCount) selected commits with \(agentDesc) and open Markdown report",
                                        "使用 \(agentDesc) 审查所选 \(commitCount) 个提交并生成打开 Markdown 报告")),
                            promptPresets: store.settings.effectiveReviewPromptPresets,
                            defaultPromptPresetID: store.settings.defaultReviewPromptPresetID,
                            onSelectPreset: { preset in
                                store.reviewCommits(project.selectedCommits, in: project, promptPreset: preset)
                            },
                            onManagePrompts: {
                                store.openReviewPromptSettings()
                            }
                        ) {
                            store.reviewCommits(project.selectedCommits, in: project)
                        }
                        let groupDisabled = project.isLoadingCommit || project.selectedCommits.isEmpty || project.commitFiles.isEmpty
                        Button {
                            store.generateCommitsAIGroups(for: project, commits: project.selectedCommits)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "sparkles")
                                    .font(.ui(size: 10, weight: .semibold))
                                Text(L("AI Group", "AI 分组"))
                                    .font(.ui(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(groupDisabled ? Color.difText3.opacity(0.45) : Color(NSColor.dyn(0x2563EB, 0x82B6FF)))
                            .padding(.horizontal, 8)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(.neutral, in: Capsule(), interactive: !groupDisabled)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .disabled(groupDisabled)
                        .help(L("Group selected commits with AI", "使用 AI 对所选提交进行分组"))
                        if let groupThread = store.groupingThread(in: project) {
                            AgentStreamPillButton(
                                isRunning: groupThread.isRunning,
                                hasError: groupThread.latestTurnStatus?.isFailed == true,
                                compactIconOnly: false,
                                help: L("Open AI grouping conversation in Agent panel",
                                        "在 Agent 面板中打开 AI 分组会话")
                            ) {
                                store.openAgentThreadInPanel(groupThread.id)
                            }
                        }
                    }
                    if !store.settings.flatList, !folderIDs.isEmpty {
                        IconButton(symbol: hasExpandedFolder ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                                   help: hasExpandedFolder ? L("Collapse all folders", "折叠全部目录") : L("Expand all folders", "展开全部目录"),
                                   size: 11) {
                            if hasExpandedFolder {
                                project.collapseAllCommitFolders()
                            } else {
                                project.expandAllCommitFolders()
                            }
                        }
                    }
                    IconButton(symbol: store.settings.flatList ? "list.bullet" : "list.bullet.indent",
                               help: store.settings.flatList ? L("Group by directory", "按目录分组") : L("Flat list", "平铺列表"),
                               size: 11.5) {
                        store.settings.flatList.toggle()
                        store.settings.save()
                    }
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 2)
    }

    private func handleKey(_ event: NSEvent, _ row: ChangeRow?, _ rows: [ChangeRow]) -> Bool {
        switch event.keyCode {
        case 123: // ← collapse, move to parent row, or return to commit list
            guard let row else { store.focusList(); return true }
            if row.file == nil, row.isExpanded {
                project.commitCollapsed.insert(row.id)
            } else if let index = rows.firstIndex(where: { $0.id == row.id }),
                      let parent = rows[..<index].last(where: { $0.depth < row.depth }) {
                project.suppressPassiveLogViewerSync = false
                store.suppressPassiveViewerSync = false
                project.selectedCommitFileID = parent.id
            } else {
                store.focusList()
            }
            return true
        case 124: // → expand folder, or step into its first child
            guard let row, row.file == nil else { return true }
            if !row.isExpanded {
                project.commitCollapsed.remove(row.id)
            } else if let index = rows.firstIndex(where: { $0.id == row.id }), index + 1 < rows.count {
                project.suppressPassiveLogViewerSync = false
                store.suppressPassiveViewerSync = false
                project.selectedCommitFileID = rows[index + 1].id
            }
            return true
        case 49: // Space toggles folder expand/collapse
            guard let row, row.file == nil else { return false }
            toggle(row)
            return true
        case 36, 76: // ↩
            if let row, row.file == nil {
                toggle(row)
            } else {
                store.pickedInLog(project, commitChanged: false)
                store.focusViewer()
            }
            return true
        case 53: // Esc
            store.focusList()
            return true
        default:
            return false
        }
    }

    private func rowMenu(_ row: ChangeRow) -> NSMenu? {
        if let file = row.file {
            let commits = project.selectedCommits
            guard !commits.isEmpty else { return nil }
            return store.commitFileMenu(file, in: commits, project: project)
        }
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
        menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { project.expandAllCommitFolders() })
        menu.addItem(ClosureMenuItem(L("Collapse All", "全部折叠")) { project.collapseAllCommitFolders() })
        return menu
    }

    private func toggle(_ row: ChangeRow) {
        guard row.file == nil else { return }
        if project.commitCollapsed.contains(row.id) { project.commitCollapsed.remove(row.id) } else { project.commitCollapsed.insert(row.id) }
        store.schedulePersistLogState(for: project)
    }
}

private struct AuthorFilterButton: View {
    var selectedCount: Int
    var help: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        let active = selectedCount > 0
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: active ? "person.2.fill" : "person.2")
                    .font(.ui(size: active ? 11 : 11.5, weight: .medium))
                if active {
                    Text("\(selectedCount)")
                        .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(active ? Color(NSColor.dyn(0x2563EB, 0x82B6FF)) : (hovering ? Color.difText : Color.difText2))
            .padding(.horizontal, active ? 7 : 0)
            .frame(minWidth: UI.s(26))
            .frame(height: UI.s(24))
            .liquidGlassControl(.accent, in: Capsule(), isVisible: active)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(help)
    }
}

private struct WrappingFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        let rows = arrange(subviews: subviews, maxWidth: maxWidth)
        let width = proposal.width ?? rows.map(\.width).max() ?? 0
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height } + max(0, CGFloat(rows.count - 1)) * verticalSpacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(subviews: subviews, maxWidth: bounds.width)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                item.subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(item.size))
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct Row {
        var items: [(subview: LayoutSubview, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let limit = maxWidth > 0 ? maxWidth : .greatestFiniteMagnitude

        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let size = natural.width > limit
                ? subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
                : natural
            let needed = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty, needed > limit {
                rows.append(current)
                current = Row()
            }
            current.items.append((subview, size))
            current.width = current.items.count == 1 ? size.width : current.width + horizontalSpacing + size.width
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

private struct LogAuthorChipsBar: View {
    var authors: [AuthorFilter]
    var onOpenPicker: () -> Void
    var onRemove: (AuthorFilter) -> Void
    var onClearAll: () -> Void

    private var duplicateNames: Set<String> {
        var counts: [String: Int] = [:]
        for author in authors {
            counts[author.displayName, default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    var body: some View {
        let duplicates = duplicateNames
        WrappingFlowLayout(horizontalSpacing: 5, verticalSpacing: 4) {
            ForEach(authors) { author in
                let label = duplicates.contains(author.displayName) && !author.email.isEmpty
                    ? "\(author.displayName) (\(author.email))"
                    : author.displayName
                HStack(spacing: 4) {
                    Button(action: onOpenPicker) {
                        HStack(spacing: 4) {
                            Image(systemName: "person.fill")
                                .font(.ui(size: 9, weight: .semibold))
                            Text(label)
                                .font(.ui(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .buttonStyle(.plain)
                    Button { onRemove(author) } label: {
                        Image(systemName: "xmark")
                            .font(.ui(size: 8, weight: .bold))
                            .padding(2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L("Remove \(label)", "移除 \(label)"))
                }
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .liquidGlassControl(.accent, in: Capsule())
                .help(author.email.isEmpty ? author.displayName : author.gitIdentity)
            }
            if authors.count > 1 {
                Button(action: onClearAll) {
                    Text(L("Clear", "清空"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.difChip))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Clear all selected authors", "清空全部已选作者"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 5)
    }
}

private struct LogAuthorFilterPopover: View {
    @Bindable var project: Project
    var onDismiss: () -> Void

    @State private var query = ""
    @State private var highlightedIndex = 0
    @State private var focusToken = 1
    @State private var hoveredID: String?

    var body: some View {
        let items = AuthorSearch.filter(project.availableLogAuthors, query: query, selected: project.logAuthors)
        let selectedSet = Set(project.logAuthors)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                SearchField(
                    text: $query,
                    placeholder: L("Search authors (space or comma for multiple)…", "搜索作者（空格或逗号可搜多人）…"),
                    font: .systemFont(ofSize: 12 * UI.scale),
                    focusToken: focusToken,
                    onMove: { delta in
                        guard !items.isEmpty else { return }
                        highlightedIndex = max(0, min(items.count - 1, highlightedIndex + delta))
                    },
                    onSubmit: {
                        if items.indices.contains(highlightedIndex) {
                            project.toggleLogAuthor(items[highlightedIndex].author)
                        }
                    },
                    onCancel: {
                        onDismiss()
                    }
                )
                .frame(height: UI.s(20))
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Clear author search", "清空作者搜索"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if project.isLoadingLogAuthors && items.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                Text(project.availableLogAuthors.isEmpty
                     ? L("No authors found", "没有找到作者")
                     : L("No matching authors", "没有匹配的作者"))
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                                let isSelected = selectedSet.contains(item.author)
                                let isHighlighted = offset == highlightedIndex
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                        .font(.ui(size: 12))
                                        .foregroundStyle(isSelected ? Color.difAccent : Color.difText3)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.author.displayName)
                                            .font(.ui(size: 12, weight: isSelected ? .medium : .regular))
                                            .foregroundStyle(Color.difText)
                                            .lineLimit(1)
                                        if !item.email.isEmpty {
                                            Text(item.email)
                                                .font(.ui(size: 10.5))
                                                .foregroundStyle(Color.difText3)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }
                                    Spacer(minLength: 6)
                                    Text("\(item.commitCount)")
                                        .font(.ui(size: 10.5, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.difText3)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(36))
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(isHighlighted ? Color.difSelection
                                              : (hoveredID == item.id ? Color.difHover : Color.clear))
                                )
                                .contentShape(Rectangle())
                                .id(item.id)
                                .onHover { hovering in
                                    hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID)
                                }
                                .onTapGesture {
                                    highlightedIndex = offset
                                    project.toggleLogAuthor(item.author)
                                }
                            }
                        }
                        .padding(5)
                    }
                    .onChange(of: highlightedIndex) { _, newValue in
                        if items.indices.contains(newValue) {
                            proxy.scrollTo(items[newValue].id)
                        }
                    }
                    .onChange(of: items.count) { _, count in
                        highlightedIndex = count == 0 ? 0 : min(highlightedIndex, count - 1)
                    }
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            HStack(spacing: 8) {
                if !trimmedQuery.isEmpty, !items.isEmpty {
                    let unselectedMatches = items.filter { !selectedSet.contains($0.author) }
                    Button(L("Select Shown", "全选匹配")) {
                        project.addLogAuthors(items.map(\.author))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(unselectedMatches.isEmpty)
                    .difHelp(L("Select all matching authors", "全选当前筛选出的所有作者"))
                }

                Button(L("Clear", "清空")) {
                    project.clearLogAuthors()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(project.logAuthors.isEmpty)
                .difHelp(L("Clear selected author filters", "清空已选中的作者筛选"))

                Spacer()

                if !project.logAuthors.isEmpty {
                    Text(L("\(project.logAuthors.count) selected", "已选 \(project.logAuthors.count) 人"))
                        .font(.ui(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.difAccent)
                } else {
                    Text(L("\(project.availableLogAuthors.count) authors", "共 \(project.availableLogAuthors.count) 位作者"))
                        .font(.ui(size: 11, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.difText3)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .frame(width: UI.s(300), height: UI.s(340))
        .onAppear {
            focusToken += 1
            project.loadLogAuthors()
        }
        .onChange(of: query) { _, _ in
            highlightedIndex = 0
        }
    }
}
