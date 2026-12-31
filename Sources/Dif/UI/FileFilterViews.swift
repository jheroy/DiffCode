import SwiftUI

// MARK: - Multi-Select Filter List Picker

/// Reusable multi-select picker button for combining one or more configured `FileFilterList`s
/// within a specific `FileFilterScope` (Changes, AI Grouping, Find in Files, References).
struct FileFilterPickerButton: View {
    enum Style {
        /// Compact capsule icon/count button sitting inline beside `FilterField` in the Changes / Compare bar.
        case changesBar
        /// Pill button used inside Find in Files and Symbol References popups.
        case popupPill
        /// Full-width or compact selector inside the AI Grouping panel.
        case aiGroupCard(compact: Bool)
        /// Settings row selector (jumps straight to the Filters tab or opens manager sheet).
        case settingsRow
    }

    var scope: FileFilterScope
    var style: Style
    /// Optional project URL scoping filter selections independently per project.
    var projectURL: URL? = nil
    /// Optional custom handler when the user clicks "Manage Filter Lists…"; if nil, opens a modal sheet directly.
    var onManage: (() -> Void)? = nil

    @Environment(AppStore.self) private var store
    @State private var showPopover = false
    @State private var showManagerSheet = false

    private var selectedLists: [FileFilterList] {
        store.settings.selectedFileFilterLists(for: scope, projectURL: projectURL)
    }

    private var matchingGroup: FileFilterGroup? {
        store.settings.matchingFileFilterGroup(for: scope, projectURL: projectURL)
    }

    private var tooltipText: String {
        if selectedLists.isEmpty {
            return L("Filter by configured filter lists or shortcut groups (multi-select)", "按筛选名单或快捷组合过滤（支持勾选多个组合）")
        }
        let names = selectedLists.map { list in
            let prefix = list.mode == .exclude ? L("Exclude", "排除") : L("Include", "仅含")
            return "[\(prefix)] \(list.displayName)"
        }.joined(separator: "、")
        if let group = matchingGroup {
            return L("Active shortcut group “\(group.displayName)”: \(names)", "当前快捷组合「\(group.displayName)」：\(names)")
        }
        return L("Active filter lists: \(names)", "当前生效名单：\(names)")
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            buttonLabel
        }
        .buttonStyle(.plain)
        .help(tooltipText)
        .popover(isPresented: $showPopover, arrowEdge: popoverEdge) {
            FileFilterPickerPopover(
                scope: scope,
                projectURL: projectURL,
                onManage: {
                    showPopover = false
                    if let onManage {
                        onManage()
                    } else {
                        showManagerSheet = true
                    }
                }
            )
            .nativePopoverContent()
        }
        .sheet(isPresented: $showManagerSheet) {
            FileFilterListsManagerSheet(settings: store.settings, isPresented: $showManagerSheet)
        }
    }

    private var popoverEdge: Edge {
        switch style {
        case .changesBar, .aiGroupCard:
            return .trailing
        case .popupPill, .settingsRow:
            return .bottom
        }
    }

    @ViewBuilder
    private var buttonLabel: some View {
        let count = selectedLists.count
        let isActive = count > 0
        switch style {
        case .changesBar:
            HStack(spacing: 4) {
                Image(systemName: isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.ui(size: 11.5, weight: .semibold))
                if isActive {
                    Text("\(count)")
                        .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(isActive ? Color.difAccent : Color.difText2)
            .padding(.horizontal, isActive ? 8 : 7)
            .frame(height: UI.s(26))
            .liquidGlassControl(isActive ? .accent : .neutral, in: Capsule())
            .fixedSize()

        case .popupPill:
            HStack(spacing: 4.5) {
                Image(systemName: isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(.ui(size: 10.5, weight: .semibold))
                Text(popupPillTitle)
                    .font(.ui(size: 11, weight: isActive ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.ui(size: 8, weight: .bold))
                    .opacity(0.65)
            }
            .foregroundStyle(isActive ? Color.difAccent : Color.difText2)
            .padding(.horizontal, 9)
            .frame(height: UI.s(24))
            .frame(maxWidth: UI.s(180))
            .liquidGlassControl(isActive ? .accent : .neutral, in: Capsule())
            .fixedSize(horizontal: true, vertical: false)

        case .aiGroupCard(let compact):
            HStack(spacing: 5) {
                Image(systemName: isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(.ui(size: compact ? 10 : 10.5, weight: .semibold))
                    .foregroundStyle(isActive ? Color.difAccent : Color.difText3)
                Text(aiGroupButtonTitle)
                    .font(.ui(size: compact ? 10.5 : 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? Color.difText : Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if isActive {
                    Text("\(count)")
                        .font(.ui(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                }
                Image(systemName: "chevron.down")
                    .font(.ui(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 9)
            .frame(height: UI.s(compact ? 24 : 26))
            .frame(maxWidth: .infinity)
            .glassRecessed(in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? Color.difAccent.opacity(0.45) : Color.clear, lineWidth: 1)
            )

        case .settingsRow:
            HStack(spacing: 6) {
                Image(systemName: isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(isActive ? Color.difAccent : Color.difText3)
                Text(aiGroupButtonTitle)
                    .font(.ui(size: 11.5, weight: isActive ? .medium : .regular))
                    .foregroundStyle(isActive ? Color.difText : Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.ui(size: 9, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 10)
            .frame(width: UI.s(240), height: UI.s(26))
            .glassRecessed(in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? Color.difAccent.opacity(0.45) : Color.difHairline, lineWidth: 1)
            )
        }
    }

    private var popupPillTitle: String {
        if selectedLists.isEmpty {
            return L("Filter Lists", "筛选名单")
        }
        if let group = matchingGroup {
            return group.displayName
        }
        if selectedLists.count == 1 {
            return selectedLists[0].displayName
        }
        return L("\(selectedLists.count) lists", "已选 \(selectedLists.count) 个名单")
    }

    private var aiGroupButtonTitle: String {
        if selectedLists.isEmpty {
            return L("All files (no filter list)", "全部文件（未选名单）")
        }
        if let group = matchingGroup {
            return "\(group.displayName) (\(selectedLists.count))"
        }
        return selectedLists.map(\.displayName).joined(separator: " + ")
    }
}

/// Multi-select popover letting the user pick a shortcut group or toggle any combination
/// of configured `FileFilterList`s for a scope.
private struct FileFilterPickerPopover: View {
    var scope: FileFilterScope
    var projectURL: URL? = nil
    var onManage: () -> Void
    @Environment(AppStore.self) private var store
    @State private var isCreatingGroup = false
    @State private var newGroupName = ""

    var body: some View {
        let lists = store.settings.fileFilterLists
        let groups = store.settings.fileFilterGroups
        let selectedOrderedIDs = store.settings.selectedFileFilterListIDs(for: scope, projectURL: projectURL)
        let selectedIDs = Set(selectedOrderedIDs)
        let matchingGroupID = store.settings.matchingFileFilterGroup(for: scope, projectURL: projectURL)?.id
        let canQuickSaveGroup = selectedOrderedIDs.count >= 2 && matchingGroupID == nil

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Filter Lists", "筛选名单"))
                    .font(.ui(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                if !selectedIDs.isEmpty {
                    Text("\(selectedIDs.count)")
                        .font(.ui(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                }
                Spacer()
                if canQuickSaveGroup && !isCreatingGroup {
                    Button {
                        newGroupName = ""
                        isCreatingGroup = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.ui(size: 9.5, weight: .semibold))
                            Text(L("Save Group", "存为组合"))
                                .font(.ui(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(Color.difAccent)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Save the currently checked lists as a named shortcut group", "将当前勾选的名单打包存为一个快捷组合"))
                }
                if !selectedIDs.isEmpty {
                    Button {
                        isCreatingGroup = false
                        store.settings.clearSelectedFileFilterLists(for: scope, projectURL: projectURL)
                    } label: {
                        Text(L("Clear", "清空"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difRemoved)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Uncheck all filter lists in this view", "取消勾选当前场景的全部名单"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 3)

            Text(L("Pick a shortcut group or combine multiple lists (Include lists first, then Exclude lists).",
                   "可直接选快捷组合，或勾选多个名单组合生效（先匹配「仅包含」，再排除「排除」）。"))
                .font(.ui(size: 10.5))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            if isCreatingGroup && canQuickSaveGroup {
                HStack(spacing: 6) {
                    TextField(L("Shortcut group name…", "输入快捷组合名称…"), text: $newGroupName)
                        .textFieldStyle(.roundedBorder)
                        .font(.ui(size: 11.5))
                        .onSubmit {
                            saveQuickGroup(listIDs: selectedOrderedIDs)
                        }
                    Button {
                        saveQuickGroup(listIDs: selectedOrderedIDs)
                    } label: {
                        Text(L("Save", "保存"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                    }
                    .buttonStyle(.plain)
                    Button {
                        isCreatingGroup = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.ui(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.difText3)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if lists.isEmpty && groups.isEmpty {
                VStack(spacing: 8) {
                    Text(L("No filter lists configured", "暂无筛选名单"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                    Button {
                        _ = store.settings.restoreSampleFileFilterList()
                    } label: {
                        Text(L("Restore Sample List", "恢复示例名单"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if !groups.isEmpty {
                            Text(L("Shortcut Groups", "快捷组合"))
                                .font(.ui(size: 10, weight: .semibold))
                                .foregroundStyle(Color.difText3)
                                .padding(.horizontal, 6)
                                .padding(.top, 2)
                                .padding(.bottom, 2)

                            ForEach(groups) { group in
                                let resolved = group.resolvedLists(from: lists)
                                let isActive = store.settings.isFileFilterGroupActive(group.id, for: scope, projectURL: projectURL)
                                let isEmptyGroup = resolved.isEmpty
                                let memberNames = resolved.map(\.displayName).joined(separator: "、")
                                Button {
                                    isCreatingGroup = false
                                    store.settings.applyFileFilterGroup(group.id, for: scope, projectURL: projectURL)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: isActive ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                                            .font(.ui(size: 12, weight: .semibold))
                                            .foregroundStyle(isActive ? Color.difAccent : (isEmptyGroup ? Color.difText3 : Color.difText2))
                                            .frame(width: UI.s(14))

                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(group.displayName)
                                                .font(.ui(size: 11.5, weight: isActive ? .semibold : .medium))
                                                .foregroundStyle(isEmptyGroup ? Color.difText3 : Color.difText)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Text(isEmptyGroup
                                                 ? L("No lists in group", "暂未包含名单")
                                                 : memberNames)
                                                .font(.ui(size: 10))
                                                .foregroundStyle(Color.difText3)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }

                                        Spacer(minLength: 6)

                                        Text(L("\(resolved.count) list(s)", "\(resolved.count) 个名单"))
                                            .font(.ui(size: 9.5, weight: .semibold, design: .rounded))
                                            .foregroundStyle(isActive ? Color.difAccent : Color.difText3)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(isActive ? Color.difAccent.opacity(0.14) : Color.difChip))
                                            .fixedSize()
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isActive ? Color.difSelection : Color.difChip.opacity(0.45))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(isActive ? Color.difAccent.opacity(0.4) : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isEmptyGroup)
                                .help(isEmptyGroup
                                      ? L("This shortcut group has no lists yet. Edit it in Manage Filter Lists.", "该组合暂未包含名单，请在管理界面中添加。")
                                      : L("Click to apply this shortcut group: \(memberNames)", "点击一键选用该组合：\(memberNames)"))
                            }

                            if !lists.isEmpty {
                                Rectangle()
                                    .fill(Color.difHairline)
                                    .frame(height: 1)
                                    .padding(.vertical, 4)

                                Text(L("Filter Lists", "筛选名单"))
                                    .font(.ui(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                                    .padding(.horizontal, 6)
                                    .padding(.bottom, 2)
                            } else {
                                Rectangle()
                                    .fill(Color.difHairline)
                                    .frame(height: 1)
                                    .padding(.vertical, 4)

                                VStack(spacing: 8) {
                                    Text(L("No filter lists configured", "暂无筛选名单"))
                                        .font(.ui(size: 11.5))
                                        .foregroundStyle(Color.difText3)
                                    Button {
                                        _ = store.settings.restoreSampleFileFilterList()
                                    } label: {
                                        Text(L("Restore Sample List", "恢复示例名单"))
                                            .font(.ui(size: 11, weight: .medium))
                                            .foregroundStyle(Color.difAccent)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                            }
                        }

                        ForEach(lists) { list in
                            let isSelected = selectedIDs.contains(list.id)
                            let validation = list.validateRules()
                            let ruleCount = validation.validRuleCount
                            let hasErrors = !validation.invalidRuleLines.isEmpty
                            Button {
                                store.settings.toggleFileFilterList(list.id, for: scope, projectURL: projectURL)
                            } label: {
                                HStack(spacing: 8) {
                                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                        .fill(isSelected ? Color.difAccent : Color.clear)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                                .strokeBorder(isSelected ? Color.clear : Color.difText3.opacity(0.85), lineWidth: 1.2)
                                        )
                                        .overlay {
                                            if isSelected {
                                                Image(systemName: "checkmark")
                                                    .font(.ui(size: 8, weight: .heavy))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .frame(width: UI.s(13), height: UI.s(13))

                                    VStack(alignment: .leading, spacing: 1.5) {
                                        HStack(spacing: 5) {
                                            Text(list.displayName)
                                                .font(.ui(size: 11.5, weight: isSelected ? .semibold : .medium))
                                                .foregroundStyle(Color.difText)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            if hasErrors {
                                                Image(systemName: "exclamationmark.triangle.fill")
                                                    .font(.ui(size: 9.5))
                                                    .foregroundStyle(Color.orange)
                                                    .help(L("Contains invalid regular expression(s)", "包含无效的正则表达式"))
                                            }
                                        }
                                        Text(ruleCount == 0
                                             ? L("Empty (no active rules)", "暂无有效规则")
                                             : L("\(ruleCount) regex rule(s)", "\(ruleCount) 条正则规则"))
                                            .font(.ui(size: 10))
                                            .foregroundStyle(Color.difText3)
                                    }

                                    Spacer(minLength: 6)

                                    FileFilterModeBadge(mode: list.mode)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? Color.difSelection : Color.difChip.opacity(0.45))
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: UI.s(280))
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            Button(action: onManage) {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.ui(size: 11, weight: .medium))
                    Text(L("Manage Filter Lists…", "管理筛选名单…"))
                        .font(.ui(size: 11.5, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .opacity(0.6)
                }
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 12)
                .padding(.vertical, 8.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: UI.s(310))
        .onChange(of: canQuickSaveGroup) { _, canSave in
            if !canSave {
                isCreatingGroup = false
            }
        }
    }

    private func saveQuickGroup(listIDs: [UUID]) {
        _ = store.settings.addFileFilterGroup(name: newGroupName, listIDs: listIDs)
        newGroupName = ""
        isCreatingGroup = false
    }
}

/// Compact pill displaying whether a `FileFilterList` excludes or includes matching files.
struct FileFilterModeBadge: View {
    var mode: FileFilterList.Mode

    var body: some View {
        let tint: Color = mode == .exclude ? .difRemoved : .difAccent
        HStack(spacing: 3) {
            Image(systemName: mode.symbol)
                .font(.ui(size: 8.5, weight: .semibold))
            Text(mode.title)
                .font(.ui(size: 9.5, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.13)))
        .fixedSize()
    }
}

// MARK: - Active Filter Strip (Changes / Comparison / AI Grouping)

/// Compact horizontal strip showing currently active filter lists as removable pills,
/// optionally accompanied by a visible/total file count indicator.
struct ActiveFileFilterStrip: View {
    var scope: FileFilterScope
    var projectURL: URL? = nil
    var visibleCount: Int? = nil
    var totalCount: Int? = nil
    var horizontalPadding: CGFloat = 8

    @Environment(AppStore.self) private var store

    var body: some View {
        let lists = store.settings.selectedFileFilterLists(for: scope, projectURL: projectURL)
        if !lists.isEmpty {
            HStack(spacing: 5) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(lists) { list in
                            let tint: Color = list.mode == .exclude ? .difRemoved : .difAccent
                            HStack(spacing: 3.5) {
                                Image(systemName: list.mode.symbol)
                                    .font(.ui(size: 8.5, weight: .semibold))
                                    .foregroundStyle(tint)
                                Text(list.displayName)
                                    .font(.ui(size: 10.5, weight: .medium))
                                    .foregroundStyle(Color.difText)
                                    .lineLimit(1)
                                Button {
                                    store.settings.toggleFileFilterList(list.id, for: scope, projectURL: projectURL)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.ui(size: 7.5, weight: .bold))
                                        .foregroundStyle(Color.difText3)
                                        .padding(2)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(L("Disable \(list.displayName)", "取消勾选「\(list.displayName)」"))
                            }
                            .padding(.leading, 6.5)
                            .padding(.trailing, 4.5)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule().fill(tint.opacity(0.11))
                            )
                            .overlay(
                                Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.75)
                            )
                        }
                    }
                }
                if let visibleCount, let totalCount, visibleCount != totalCount {
                    Text("\(visibleCount)/\(totalCount)")
                        .font(.ui(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.difText3)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.difChip))
                        .fixedSize()
                        .help(L("Showing \(visibleCount) of \(totalCount) files", "当前显示 \(visibleCount) / \(totalCount) 个文件"))
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 4)
            .padding(.bottom, 2)
        }
    }
}

// MARK: - Filter Lists Manager (Settings Tab & Modal Sheet)

/// Standalone modal sheet wrapper around `FileFilterListsManagerView` so users can edit lists
/// directly from any filter popover without closing Find in Files or References popups.
struct FileFilterListsManagerSheet: View {
    @Bindable var settings: Settings
    @Binding var isPresented: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Manage Filter Lists", "筛选名单管理"))
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                Button {
                    isPresented = false
                } label: {
                    Text(L("Done", "完成"))
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(Color.difSelection))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(44))

            Rectangle().fill(Color.difHairline).frame(height: 1)

            FileFilterListsManagerView(settings: settings)
                .padding(16)
        }
        .frame(width: UI.s(700), height: UI.s(510))
        .background(Color.difPanel)
    }
}

/// Full-featured editor for managing multiple named regex-based exclude/include file filter lists
/// as well as named shortcut groups bundling multiple lists together.
struct FileFilterListsManagerView: View {
    private enum SidebarSelection: Equatable, Hashable {
        case list(UUID)
        case group(UUID)
    }

    private struct PendingListDeletion: Identifiable {
        let id: UUID
        let listName: String
        let affectedGroupNames: [String]
    }

    @Bindable var settings: Settings
    @State private var selection: SidebarSelection?
    @State private var testPathInput: String = ""
    @State private var pendingListDeletion: PendingListDeletion?

    private var lists: [FileFilterList] {
        settings.fileFilterLists
    }

    private var groups: [FileFilterGroup] {
        settings.fileFilterGroups
    }

    private var activeSelection: SidebarSelection? {
        if let selection {
            switch selection {
            case .list(let id) where lists.contains(where: { $0.id == id }):
                return selection
            case .group(let id) where groups.contains(where: { $0.id == id }):
                return selection
            default:
                break
            }
        }
        if let firstList = lists.first { return .list(firstList.id) }
        if let firstGroup = groups.first { return .group(firstGroup.id) }
        return nil
    }

    private var hasSampleList: Bool {
        lists.contains { $0.id == FileFilterList.sampleExcludeTestsID || $0.isSample }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            sidebarColumn
                .frame(width: UI.s(210))

            Rectangle()
                .fill(Color.difHairline)
                .frame(width: 1)

            editorColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if selection == nil {
                selection = activeSelection
            }
        }
        .onChange(of: lists.map(\.id)) { _, _ in
            reconcileSelection()
        }
        .onChange(of: groups.map(\.id)) { _, _ in
            reconcileSelection()
        }
        .alert(
            L("List Used in Shortcut Groups", "该名单包含在快捷组合中"),
            isPresented: Binding(
                get: { pendingListDeletion != nil },
                set: { if !$0 { pendingListDeletion = nil } }
            ),
            presenting: pendingListDeletion
        ) { pending in
            Button(L("Delete List Only", "仅删除名单（从组合中移出）")) {
                settings.deleteFileFilterList(id: pending.id, groupPolicy: .removeFromGroups)
                pendingListDeletion = nil
                reconcileSelection()
            }
            Button(L("Delete List & Groups", "删除名单及所属组合"), role: .destructive) {
                settings.deleteFileFilterList(id: pending.id, groupPolicy: .deleteAffectedGroups)
                pendingListDeletion = nil
                reconcileSelection()
            }
            Button(L("Cancel", "取消"), role: .cancel) {
                pendingListDeletion = nil
            }
        } message: { pending in
            let names = pending.affectedGroupNames.joined(separator: "、")
            if pending.affectedGroupNames.count == 1 {
                Text(L("“\(pending.listName)” is included in shortcut group “\(names)”. Delete only this list (removing it from the group), or delete the group as well?",
                       "「\(pending.listName)」包含在快捷组合「\(names)」中。请选择仅删除该名单（并将其从组合中移出），还是连同所属组合一起删除？"))
            } else {
                Text(L("“\(pending.listName)” is included in \(pending.affectedGroupNames.count) shortcut groups (\(names)). Delete only this list (removing it from these groups), or delete these groups as well?",
                       "「\(pending.listName)」包含在以下 \(pending.affectedGroupNames.count) 个快捷组合中（\(names)）。请选择仅删除该名单（并将其从这些组合中移出），还是连同这些组合一起删除？"))
            }
        }
    }

    private func reconcileSelection() {
        selection = activeSelection
    }

    private var sidebarColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Section 1: Individual Filter Lists
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("Lists", "筛选名单"))
                            .font(.ui(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        Text("\(lists.count)")
                            .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.difText3)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                        Spacer()
                        Button {
                            let created = settings.addFileFilterList()
                            selection = .list(created.id)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus")
                                    .font(.ui(size: 10, weight: .bold))
                                Text(L("New", "新增"))
                                    .font(.ui(size: 11, weight: .medium))
                            }
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3.5)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Create a new filter list", "新建一个筛选名单"))
                    }

                    if lists.isEmpty {
                        VStack(spacing: 8) {
                            Text(L("No filter lists yet", "暂无筛选名单"))
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText3)
                            Button {
                                let restored = settings.restoreSampleFileFilterList()
                                selection = .list(restored.id)
                            } label: {
                                Text(L("Add Sample (Exclude Tests)", "添加示例（排除测试文件）"))
                                    .font(.ui(size: 11, weight: .medium))
                                    .foregroundStyle(Color.difAccent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(lists) { list in
                                let isSelected = activeSelection == .list(list.id)
                                let validation = list.validateRules()
                                let ruleCount = validation.validRuleCount
                                let hasErrors = !validation.invalidRuleLines.isEmpty
                                Button {
                                    selection = .list(list.id)
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: list.mode.symbol)
                                            .font(.ui(size: 11, weight: .semibold))
                                            .foregroundStyle(list.mode == .exclude ? Color.difRemoved : Color.difAccent)
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(list.displayName)
                                                .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                                                .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            HStack(spacing: 4) {
                                                Text(list.mode.title)
                                                    .font(.ui(size: 9.5, weight: .medium))
                                                    .foregroundStyle(list.mode == .exclude ? Color.difRemoved : Color.difAccent)
                                                Text("·")
                                                    .font(.ui(size: 9.5))
                                                    .foregroundStyle(Color.difText3)
                                                Text(L("\(ruleCount) rule(s)", "\(ruleCount) 条"))
                                                    .font(.ui(size: 9.5))
                                                    .foregroundStyle(Color.difText3)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        if hasErrors {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .font(.ui(size: 10))
                                                .foregroundStyle(Color.orange)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(isSelected ? Color.difSelection : Color.difChip.opacity(0.45))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(isSelected ? Color.difAccent.opacity(0.5) : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !hasSampleList {
                            Button {
                                let restored = settings.restoreSampleFileFilterList()
                                selection = .list(restored.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.ui(size: 10, weight: .semibold))
                                    Text(L("Restore Sample List", "恢复示例名单"))
                                        .font(.ui(size: 11, weight: .medium))
                                }
                                .foregroundStyle(Color.difText2)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Restore the built-in sample list that filters out test files", "恢复内置的「排除测试文件」示例名单"))
                        }
                    }
                }

                Rectangle()
                    .fill(Color.difHairline)
                    .frame(height: 1)

                // Section 2: Named Shortcut Groups
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("Shortcut Groups", "快捷组合"))
                            .font(.ui(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        Text("\(groups.count)")
                            .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.difText3)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                        Spacer()
                        Button {
                            let created = settings.addFileFilterGroup()
                            selection = .group(created.id)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus")
                                    .font(.ui(size: 10, weight: .bold))
                                Text(L("New", "新增"))
                                    .font(.ui(size: 11, weight: .medium))
                            }
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3.5)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSelection))
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Bundle multiple filter lists into a named shortcut group", "将多个筛选名单打包成一个快捷组合"))
                    }

                    if groups.isEmpty {
                        Text(L("Bundle frequently used lists for one-click selection.", "把常用的几个名单打包成组，筛选时一键选用。"))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 4)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(groups) { group in
                                let isSelected = activeSelection == .group(group.id)
                                let memberCount = group.resolvedListIDs(from: lists).count
                                Button {
                                    selection = .group(group.id)
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "square.stack.3d.up")
                                            .font(.ui(size: 11, weight: .semibold))
                                            .foregroundStyle(isSelected ? Color.difAccent : Color.difText2)
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(group.displayName)
                                                .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                                                .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Text(L("\(memberCount) list(s)", "\(memberCount) 个名单"))
                                                .font(.ui(size: 9.5))
                                                .foregroundStyle(Color.difText3)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(isSelected ? Color.difSelection : Color.difChip.opacity(0.45))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(isSelected ? Color.difAccent.opacity(0.5) : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 1)
        }
    }

    @ViewBuilder
    private var editorColumn: some View {
        switch activeSelection {
        case .list(let listID):
            if let current = lists.first(where: { $0.id == listID }) {
                listEditor(current: current)
            } else {
                emptyEditorPlaceholder
            }
        case .group(let groupID):
            if let current = groups.first(where: { $0.id == groupID }) {
                groupEditor(current: current)
            } else {
                emptyEditorPlaceholder
            }
        case nil:
            emptyEditorPlaceholder
        }
    }

    private var emptyEditorPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.ui(size: 26, weight: .light))
                .foregroundStyle(Color.difText3)
            Text(L("Select or create a filter list or shortcut group to edit.", "请选择或新建一个筛选名单或快捷组合进行编辑。"))
                .font(.ui(size: 12))
                .foregroundStyle(Color.difText3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func listEditor(current: FileFilterList) -> some View {
        let listID = current.id
        let validation = current.validateRules()
        let errors = validation.invalidRuleLines
        let validCount = validation.validRuleCount
        let defaultSample = FileFilterList.sampleExcludeTests(isChinese: Localization.isChinese)
        let isDefaultSampleRule = current.isSample
            && current.name == defaultSample.name
            && current.patternsText == defaultSample.patternsText
            && current.mode == defaultSample.mode

        return VStack(alignment: .leading, spacing: 10) {
            // Name + Reset (sample) + Delete
            HStack(spacing: 8) {
                TextField(
                    L("List name", "名单名称"),
                    text: Binding(
                        get: { settings.fileFilterLists.first(where: { $0.id == listID })?.name ?? current.name },
                        set: { newValue in
                            settings.mutateFileFilterList(id: listID) { $0.name = newValue }
                        }
                    )
                )
                .id(listID)
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12.5))

                if current.isSample {
                    Button {
                        let restored = settings.restoreSampleFileFilterList()
                        selection = .list(restored.id)
                    } label: {
                        Text(L("Reset Sample", "恢复示例"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(isDefaultSampleRule ? Color.difText3 : Color.difAccent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                    }
                    .buttonStyle(.plain)
                    .disabled(isDefaultSampleRule)
                    .difHelp(L("Restore the sample regex rule for filtering test files", "将示例名单恢复为默认过滤测试文件的正则"))
                }

                Button {
                    let affected = settings.fileFilterGroups(containing: listID)
                    if affected.isEmpty {
                        settings.deleteFileFilterList(id: listID)
                        reconcileSelection()
                    } else {
                        pendingListDeletion = PendingListDeletion(
                            id: listID,
                            listName: current.displayName,
                            affectedGroupNames: affected.map(\.displayName)
                        )
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difRemoved)
                        .frame(width: UI.s(26), height: UI.s(24))
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difRemoved.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .difHelp(L("Delete this filter list", "删除此筛选名单"))
            }

            // Mode selector (Exclude vs Include Only)
            HStack(spacing: 8) {
                Text(L("Mode", "作用方式"))
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                GlassTextSegmentedPicker(
                    options: [
                        (FileFilterList.Mode.exclude, L("Exclude (Hide matches)", "排除（隐藏匹配）")),
                        (FileFilterList.Mode.include, L("Include Only (Keep matches)", "仅包含（只显示匹配）")),
                    ],
                    selection: Binding(
                        get: { settings.fileFilterLists.first(where: { $0.id == listID })?.mode ?? current.mode },
                        set: { newMode in
                            settings.mutateFileFilterList(id: listID) { $0.mode = newMode }
                        }
                    ),
                    equalWidth: false,
                    fontSize: 11.5,
                    horizontalPadding: 10,
                    verticalPadding: 4
                )
                Spacer(minLength: 0)
            }

            // Regex rules editor
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(L("Regex rules (one per line)", "正则表达式规则（每行一条）"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                    Spacer()
                    if errors.isEmpty {
                        Text(L("\(validCount) valid", "\(validCount) 条有效"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText3)
                    } else {
                        Label(
                            L("\(errors.count) syntax error(s)", "\(errors.count) 条正则语法错误"),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difRemoved)
                    }
                }

                TextEditor(
                    text: Binding(
                        get: { settings.fileFilterLists.first(where: { $0.id == listID })?.patternsText ?? current.patternsText },
                        set: { newValue in
                            settings.mutateFileFilterList(id: listID) { $0.patternsText = newValue }
                        }
                    )
                )
                .id(listID)
                .font(.ui(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: UI.s(140), maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(errors.isEmpty ? Color.difHairline : Color.difRemoved.opacity(0.6), lineWidth: 1)
                )
                .clearSharedWindowUndoOnDisappear()

                if let firstError = errors.first {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difRemoved)
                        Text(L("Line \(firstError.lineNumber): \(firstError.message)",
                               "第 \(firstError.lineNumber) 行正则无效：\(firstError.message)"))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difRemoved)
                            .lineLimit(2)
                    }
                }

                Text(L("Matched case-insensitively against repository-relative paths (e.g. gamecore/net/msgchat_test.go). Empty lines and lines starting with # are ignored. Multiple lists can be checked together across Changes, AI Grouping, Find, and References.",
                       "按仓库相对路径忽略大小写匹配（例如 gamecore/net/msgchat_test.go）；空行和 # 开头的注释行会自动忽略。在变更列表、AI 分组、查找和引用中均可勾选多个名单组合使用。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Live path test bar
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                TextField(L("Test a path, e.g. gamecore/net/msgchat_test.go", "输入路径测试匹配效果，如 gamecore/net/msgchat_test.go"), text: $testPathInput)
                    .textFieldStyle(.plain)
                    .font(.ui(size: 11.5, design: .monospaced))
                if !testPathInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let matched = validCount > 0 ? current.matchesAnyRule(path: testPathInput) : false
                    let resultText: String = {
                        if validCount == 0 {
                            return L("No active rules → Kept", "无有效规则 → 全部保留")
                        }
                        if matched {
                            return current.mode == .exclude
                                ? L("Matched → Excluded", "命中 → 排除")
                                : L("Matched → Included", "命中 → 保留")
                        } else {
                            return current.mode == .exclude
                                ? L("Not matched → Kept", "未命中 → 保留")
                                : L("Not matched → Hidden", "未命中 → 隐藏")
                        }
                    }()
                    let resultTint: Color = {
                        if validCount == 0 {
                            return .difText2
                        }
                        if matched {
                            return current.mode == .exclude ? .difRemoved : .difAdded
                        } else {
                            return current.mode == .exclude ? .difAdded : .difRemoved
                        }
                    }()
                    Text(resultText)
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(resultTint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(resultTint.opacity(0.13)))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .frame(height: UI.s(26))
            .glassRecessed(in: Capsule())
        }
    }

    private func groupEditor(current: FileFilterGroup) -> some View {
        let groupID = current.id
        let memberIDs = Set(current.resolvedListIDs(from: lists))
        let resolvedLists = current.resolvedLists(from: lists)

        return VStack(alignment: .leading, spacing: 10) {
            // Group name + Delete group
            HStack(spacing: 8) {
                TextField(
                    L("Shortcut group name", "快捷组合名称"),
                    text: Binding(
                        get: { settings.fileFilterGroups.first(where: { $0.id == groupID })?.name ?? current.name },
                        set: { newValue in
                            settings.mutateFileFilterGroup(id: groupID) { $0.name = newValue }
                        }
                    )
                )
                .id(groupID)
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12.5))

                Button {
                    settings.deleteFileFilterGroup(id: groupID)
                    reconcileSelection()
                } label: {
                    Image(systemName: "trash")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difRemoved)
                        .frame(width: UI.s(26), height: UI.s(24))
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difRemoved.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .difHelp(L("Delete this shortcut group (individual filter lists are kept)", "删除此快捷组合（不会删除其中的单个名单）"))
            }

            HStack(spacing: 6) {
                Text(L("Included filter lists", "组合包含的名单"))
                    .font(.ui(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                Text(L("\(memberIDs.count) of \(lists.count) selected", "已选 \(memberIDs.count) / \(lists.count)"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difChip))
                Spacer()
            }

            if lists.isEmpty {
                VStack(spacing: 8) {
                    Text(L("Create filter lists first, then check them here to bundle into this shortcut group.",
                           "请先新建筛选名单，再在此勾选要打包进该组合的名单。"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip.opacity(0.45)))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(lists) { list in
                            let isIncluded = memberIDs.contains(list.id)
                            let validation = list.validateRules()
                            let ruleCount = validation.validRuleCount
                            let hasErrors = !validation.invalidRuleLines.isEmpty
                            Button {
                                settings.toggleList(list.id, inFileFilterGroupID: groupID)
                            } label: {
                                HStack(spacing: 8) {
                                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                        .fill(isIncluded ? Color.difAccent : Color.clear)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                                .strokeBorder(isIncluded ? Color.clear : Color.difText3.opacity(0.85), lineWidth: 1.2)
                                        )
                                        .overlay {
                                            if isIncluded {
                                                Image(systemName: "checkmark")
                                                    .font(.ui(size: 8, weight: .heavy))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .frame(width: UI.s(13), height: UI.s(13))

                                    VStack(alignment: .leading, spacing: 1.5) {
                                        HStack(spacing: 5) {
                                            Text(list.displayName)
                                                .font(.ui(size: 12, weight: isIncluded ? .semibold : .medium))
                                                .foregroundStyle(Color.difText)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            if hasErrors {
                                                Image(systemName: "exclamationmark.triangle.fill")
                                                    .font(.ui(size: 9.5))
                                                    .foregroundStyle(Color.orange)
                                                    .help(L("Contains invalid regular expression(s)", "包含无效的正则表达式"))
                                            }
                                        }
                                        Text(ruleCount == 0
                                             ? L("Empty (no active rules)", "暂无有效规则")
                                             : L("\(ruleCount) regex rule(s)", "\(ruleCount) 条正则规则"))
                                            .font(.ui(size: 10))
                                            .foregroundStyle(Color.difText3)
                                    }

                                    Spacer(minLength: 6)

                                    FileFilterModeBadge(mode: list.mode)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isIncluded ? Color.difSelection : Color.difChip.opacity(0.45))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(isIncluded ? Color.difAccent.opacity(0.4) : Color.clear, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: UI.s(140), maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip.opacity(0.35)))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 1)
                )
            }

            Text(L("Selecting this shortcut group in any filter menu applies all checked lists at once (Include lists first, then Exclude lists).",
                   "在任意筛选菜单中点击该快捷组合即可一键勾选上述全部名单（先匹配「仅包含」，再排除「排除」）。"))
                .font(.ui(size: 10.5))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)

            // Live combined group path test bar
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                TextField(L("Test a path against this group…", "输入路径测试整个组合的筛选效果…"), text: $testPathInput)
                    .textFieldStyle(.plain)
                    .font(.ui(size: 11.5, design: .monospaced))
                if !testPathInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let compiledGroup = CompiledFileFilter(lists: resolvedLists)
                    let kept = compiledGroup.isActive ? compiledGroup.matches(path: testPathInput) : true
                    let resultText: String = {
                        if !compiledGroup.isActive {
                            return L("No active rules → Kept", "无有效规则 → 全部保留")
                        }
                        return kept
                            ? L("Group result → Kept", "组合生效 → 保留")
                            : L("Group result → Filtered out", "组合生效 → 隐藏")
                    }()
                    let resultTint: Color = {
                        if !compiledGroup.isActive { return .difText2 }
                        return kept ? .difAdded : .difRemoved
                    }()
                    Text(resultText)
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(resultTint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(resultTint.opacity(0.13)))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .frame(height: UI.s(26))
            .glassRecessed(in: Capsule())
        }
    }
}
