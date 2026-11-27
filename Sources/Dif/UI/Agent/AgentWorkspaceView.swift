import AppKit
import CoreImage
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Workspace Project Snapshot

/// Lightweight project or git worktree item surfaced in standalone Agent workspace navigation.
struct WorkspaceProjectItem: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let name: String
    let branch: String
    let path: String
    let isWorktree: Bool
    let parentID: UUID?
    let changesCount: Int

    init(
        id: UUID,
        name: String,
        branch: String,
        path: String,
        isWorktree: Bool = false,
        parentID: UUID? = nil,
        changesCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.branch = branch
        self.path = path
        self.isWorktree = isWorktree
        self.parentID = parentID
        self.changesCount = changesCount
    }
}

/// Target payload for presenting `AlmaRollbackFilesSheet` above layout-mode transitions.
struct RollbackFilesSheetTarget: Identifiable, Equatable, Sendable {
    var id: UUID { turn.id }
    let threadID: UUID
    let turnNumber: Int
    let turn: AgentTurnRecord
    let repoRootPath: String?
}

// MARK: - View Model

/// Decoupled observable state and action bridge for `AgentWorkspaceView` and `AgentStandaloneWindowView`.
@MainActor
@Observable
final class AgentWorkspaceViewModel {
    // Thread & conversation state
    var threads: [AgentThreadRecord] = []
    var selectedThreadID: UUID?
    var includeArchivedThreads: Bool = false
    var layoutMode: AgentWorkspaceLayoutMode = .rightPane
    var activeSideChatThreadID: UUID? = nil

    // Composer & provider controls
    var draftText: String = ""
    var pendingAttachments: [ChatAttachment] = []
    var composerFocusToken: Int = 0
    var connectSheetToken: Int = 0
    var schedulesSheetToken: Int = 0
    var pendingRollbackTurnTarget: RollbackFilesSheetTarget? = nil
    var activeImagePreview: AgentImageLightboxTarget? = nil
    var availableProviders: [ProviderHealthStatus] = []
    var providerInstances: [ProviderInstanceConfig] = []
    var availableModels: [ProviderModelDescriptor] = []
    var availablePersonas: [AgentPersonaDefinition] = []
    var selectedPersonaID: String? = nil
    var selectedModelSelection: ModelSelection = ModelSelection()
    var selectedRuntimeMode: RuntimeMode = .approvalRequired
    var selectedInteractionMode: InteractionMode = .default

    // Workspace & projects context
    var projectsSnapshot: [WorkspaceProjectItem] = []
    var activeProjectID: UUID? = nil
    var activeRepoRootPath: String?
    var activeWorktreePath: String?
    var activeBranchName: String?
    var workspaceFiles: [String] = []

    // Auxiliary Connect, Schedules, Skills & TCC state
    var isConnectRunning: Bool = false
    var connectQRInfo: ConnectPairingQRInfo?
    var connectEndpoints: [ConnectEndpointInfo] = []
    var pairedDevices: [ConnectedClientDevice] = []
    var relayConfig: RelayConfiguration = RelayConfiguration()
    var directNotifyConfigs: [DirectNotifyConfig] = DirectNotifyChannel.allCases.map {
        DirectNotifyConfig(channel: $0)
    }
    var scheduledTasks: [ScheduledTaskRecord] = []
    var discoveredSkills: [SkillDefinition] = []
    var tccPermissions: MacTCCPermissionStatus = MacTCCPermissionStatus()

    // Callbacks wired by host (`AppStore` or standalone preview)
    var onOpenLink: ((URL) -> OpenURLAction.Result)?
    var onClosePanel: (() -> Void)?
    var onChangeLayoutMode: ((AgentWorkspaceLayoutMode) -> Void)?
    var onSelectThread: ((UUID) -> Void)?
    var onCreateThread: ((AgentThreadOrigin) -> Void)?
    var onCreateWorktreeAndThread: ((UUID?) -> Void)?
    var onCreateThreadInProject: ((UUID, Bool) -> Void)?
    var onSelectProject: ((UUID) -> Void)?
    var onForkThread: ((UUID) -> Void)?
    var onRenameThread: ((UUID, String) -> Void)?
    var onRegenerateThreadTitle: ((UUID) -> Void)?
    var onPinThread: ((UUID, Bool) -> Void)?
    var onArchiveThread: ((UUID, Bool) -> Void)?
    var onDeleteThread: ((UUID) -> Void)?
    var onSetThreadSettled: ((UUID, Bool) -> Void)?
    var onSetThreadPersona: ((UUID?, String?) -> Void)?
    var onSendMessage: ((UUID, String, [ChatAttachment], MessageDispatchMode) -> Void)?
    var onInterruptRun: ((UUID) -> Void)?
    var onUpdateModelSelection: ((UUID?, ModelSelection) -> Void)?
    var onUpdateRuntimeMode: ((UUID?, RuntimeMode) -> Void)?
    var onUpdateInteractionMode: ((UUID?, InteractionMode) -> Void)?
    var onResolveRuntimeRequest: ((UUID, String, RuntimeRequestResolution) -> Void)?
    var onRollbackCheckpoint: ((UUID, UUID, Bool) -> Void)?
    var onRewindThread: ((UUID, UUID) -> Void)?
    var onRollbackTurnFiles: ((UUID, UUID, Bool) -> Void)?
    var onOpenTurnChangedFileDiff: ((TurnChangedFile) -> Void)?
    var onOpenSideChat: ((UUID, String) -> Void)?
    var onBringBackSideChat: ((UUID) -> Void)?

    // Queue management
    var onEditQueuedMessage: ((UUID, UUID, String) -> Void)?
    var onPromoteQueuedMessageToSteer: ((UUID, UUID) -> Void)?
    var onRemoveQueuedMessage: ((UUID, UUID) -> Void)?
    var onReorderQueuedMessage: ((UUID, UUID, Int) -> Void)?

    // Provider, settings, attachment & workspace hooks
    var onOpenSettingsTab: ((String) -> Void)?
    var onSaveProviderInstance: ((ProviderInstanceConfig) -> Void)?
    var onRemoveProviderInstance: ((String) -> Void)?
    var onProbeProviderHealth: ((ProviderInstanceConfig) -> Void)?
    var onRefreshProviders: (() -> Void)?
    var onCaptureScreenshot: (() -> Void)?
    var onAttachFiles: (() -> Void)?
    var onRefreshWorkspaceFiles: (() -> Void)?

    // Connect & notify hooks
    var onToggleConnectServer: ((Bool) -> Void)?
    var onGeneratePairingQR: (() -> Void)?
    var onApproveDevice: ((String, Bool) -> Void)?
    var onRevokeDevice: ((String) -> Void)?
    var onUpdateRelayConfig: ((RelayConfiguration) -> Void)?
    var onSaveDirectNotifyConfig: ((DirectNotifyConfig) -> Void)?
    var onTestDirectNotify: ((DirectNotifyConfig) -> Void)?

    // Schedules, Skills & TCC hooks
    var onStartTask: ((ScheduledTaskRecord) -> Void)?
    var onSaveScheduledTask: ((ScheduledTaskRecord) -> Void)?
    var onToggleScheduledTask: ((UUID, Bool) -> Void)?
    var onDeleteScheduledTask: ((UUID) -> Void)?
    var onToggleSkillEnabled: ((String, Bool) -> Void)?
    var onReloadSkills: (() -> Void)?
    var onRefreshTCCPermissions: (() -> Void)?
    var onOpenTCCSettings: ((String) -> Void)?

    init() {}

    var visibleThreads: [AgentThreadRecord] {
        let filtered = threads.filter { thread in
            if thread.origin == .sideChat && thread.id != selectedThreadID {
                return false
            }
            return includeArchivedThreads || !thread.isArchived
        }
        return filtered.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var unsettledThreads: [AgentThreadRecord] {
        visibleThreads.filter { $0.origin != .sideChat && !$0.isSettled }
    }

    var settledThreads: [AgentThreadRecord] {
        visibleThreads.filter { $0.origin != .sideChat && $0.isSettled }
    }

    /// Returns visible main threads scoped to a DiffCode project/worktree, optionally including linked worktrees under the same repo root.
    func threads(
        forProjectID projectID: UUID,
        projectPath: String,
        repoRootPath: String?,
        includeLinkedWorktrees: Bool
    ) -> [AgentThreadRecord] {
        let canonicalProject = Self.canonicalPath(projectPath)
        let canonicalRepoRoot = repoRootPath.map(Self.canonicalPath) ?? canonicalProject
        return visibleThreads.filter { thread in
            guard thread.origin != .sideChat else { return false }
            if thread.projectID == projectID { return true }
            if let wt = thread.worktreePath, Self.canonicalPath(wt) == canonicalProject {
                return true
            }
            if includeLinkedWorktrees {
                if let repo = thread.repoRootPath, Self.canonicalPath(repo) == canonicalRepoRoot {
                    return true
                }
                if let wt = thread.worktreePath, Self.canonicalPath(wt) == canonicalRepoRoot {
                    return true
                }
            }
            return false
        }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    var selectedThread: AgentThreadRecord? {
        if let selectedThreadID, let match = threads.first(where: { $0.id == selectedThreadID }) {
            return match
        }
        return visibleThreads.first
    }

    var activeSideChatThread: AgentThreadRecord? {
        guard let activeSideChatThreadID else { return nil }
        return threads.first(where: { $0.id == activeSideChatThreadID })
    }

    var activeThreadAggregatedChangedFiles: [TurnChangedFile] {
        aggregatedChangedFiles(for: selectedThread)
    }

    func aggregatedChangedFiles(for thread: AgentThreadRecord?) -> [TurnChangedFile] {
        guard let turns = thread?.turns else { return [] }
        return TurnChangedFile.mergeOrdered(turns.flatMap(\.changedFiles))
    }

    func presentImagePreview(_ attachments: [ChatAttachment], selectedID: UUID) {
        let images = attachments.filter { $0.kind == .image }
        guard !images.isEmpty else { return }
        let idx = images.firstIndex(where: { $0.id == selectedID }) ?? 0
        activeImagePreview = AgentImageLightboxTarget(attachments: images, initialIndex: idx)
    }

    var activeRepoOrWorktreeRoot: String? {
        selectedThread?.worktreePath ?? selectedThread?.repoRootPath ?? activeWorktreePath ?? activeRepoRootPath
    }

    var activePersona: AgentPersonaDefinition? {
        let targetID = selectedThread?.personaID ?? selectedPersonaID
        if let targetID, let match = availablePersonas.first(where: { $0.id == targetID }) {
            return match
        }
        return availablePersonas.first(where: { $0.isDefault })
    }

    var activeModelDescriptor: ProviderModelDescriptor? {
        let selection = selectedThread?.modelSelection ?? selectedModelSelection
        if let modelID = selection.modelID,
           let exact = availableModels.first(where: { $0.id == modelID && $0.provider == selection.provider }) {
            return exact
        }
        return availableModels.first(where: { $0.provider == selection.provider && $0.isDefault })
            ?? availableModels.first(where: { $0.provider == selection.provider })
    }
}

// MARK: - Model & Reasoning Display Helpers

enum AgentModelDisplayHelpers {
    private static let effortSuffixPattern = #"\s*\((?:low|medium|med|high|xhigh|very[ _-]?high|max|minimal)\)\s*$"#

    /// Strips fallback effort suffixes such as `(Low)`, `(Medium)`, `(High)`, or `(XHigh)` from model display names.
    static func cleanBaseModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: effortSuffixPattern, options: [.caseInsensitive]) else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let stripped = regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
        let result = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? trimmed : result
    }

    /// Collapses variant descriptors sharing the same base model name so the model menu stays strictly base-model only.
    static func baseModels(
        from rawModels: [ProviderModelDescriptor],
        selectedModelID: String?
    ) -> [ProviderModelDescriptor] {
        var order: [String] = []
        var grouped: [String: [ProviderModelDescriptor]] = [:]
        for model in rawModels {
            let key = cleanBaseModelName(model.name).lowercased()
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(model)
        }

        return order.compactMap { key in
            guard let variants = grouped[key], let first = variants.first else { return nil }
            let preferred = variants.first(where: { $0.id == selectedModelID })
                ?? variants.first(where: \.isDefault)
                ?? first
            var mergedEfforts: [String] = []
            var seenEfforts: Set<String> = []
            for variant in variants {
                for effort in variant.supportedReasoningEfforts {
                    let norm = effort.lowercased()
                    if seenEfforts.insert(norm).inserted {
                        mergedEfforts.append(effort)
                    }
                }
            }
            return ProviderModelDescriptor(
                id: preferred.id,
                name: cleanBaseModelName(preferred.name),
                provider: preferred.provider,
                isDefault: variants.contains(where: \.isDefault),
                supportedReasoningEfforts: mergedEfforts.isEmpty ? preferred.supportedReasoningEfforts : mergedEfforts,
                defaultReasoningEffort: preferred.defaultReasoningEffort,
                options: preferred.options,
                contextWindow: preferred.contextWindow ?? variants.compactMap(\.contextWindow).first
            )
        }
    }

    /// Finds the reasoning/thinking option exposed by a model descriptor, if any.
    static func thinkingOption(in descriptor: ProviderModelDescriptor?) -> ProviderOptionDescriptor? {
        descriptor?.options.first(where: {
            let key = $0.id.lowercased()
            let cat = ($0.category ?? "").lowercased()
            return key.contains("thought") || key.contains("reason") || cat.contains("thought") || cat.contains("reason")
        })
    }

    /// Builds a `ModelSelection` for `targetModel` while preserving the user's chosen `reasoningEffort` when supported.
    static func selectionPreservingEffort(
        for targetModel: ProviderModelDescriptor,
        provider: T3ProviderKind,
        previous: ModelSelection,
        previousDescriptor: ProviderModelDescriptor?
    ) -> ModelSelection {
        let prevThoughtOption = thinkingOption(in: previousDescriptor)
        let previousEffort: String? = {
            if let direct = previous.reasoningEffort, !direct.isEmpty {
                return direct
            }
            if let optID = prevThoughtOption?.id,
               let val = previous.options.first(where: { $0.optionID == optID })?.value,
               !val.isEmpty {
                return val
            }
            return nil
        }()

        let nextThoughtOption = thinkingOption(in: targetModel)
        let supported: [String] = {
            if let choices = nextThoughtOption?.choices, !choices.isEmpty {
                return choices.map(\.value)
            }
            return targetModel.supportedReasoningEfforts
        }()

        let chosenEffort: String? = {
            if let previousEffort {
                if supported.isEmpty {
                    return previousEffort
                }
                if let matched = supported.first(where: { $0.caseInsensitiveCompare(previousEffort) == .orderedSame }) {
                    return matched
                }
            }
            return targetModel.defaultReasoningEffort ?? previousEffort
        }()

        let isSameProvider = (provider == previous.provider)
        var updatedOptions = isSameProvider
            ? previous.options.filter { opt in
                let key = opt.optionID.lowercased()
                return !key.contains("thought") && !key.contains("reason")
            }
            : []
        if let optionID = nextThoughtOption?.id, let chosenEffort, !chosenEffort.isEmpty {
            updatedOptions.append(ProviderOptionSelection(optionID: optionID, value: chosenEffort))
        }

        return ModelSelection(
            provider: provider,
            instanceID: isSameProvider ? previous.instanceID : nil,
            modelID: targetModel.id,
            reasoningEffort: chosenEffort,
            options: updatedOptions
        )
    }

    /// Maps raw effort strings (`low`, `medium`, `high`, `xhigh`) to localized user-friendly labels.
    static func friendlyReasoningLabel(_ value: String, fallback: String? = nil) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none":
            return L("Off", "关闭")
        case "minimal", "min":
            return L("Minimal", "极简")
        case "low":
            return L("Low", "低")
        case "medium", "med":
            return L("Medium", "中")
        case "high":
            return L("High", "高")
        case "xhigh", "max", "very_high", "very-high":
            return L("Max", "极高")
        default:
            if let fallback, !fallback.isEmpty {
                return fallback
            }
            return value.capitalized
        }
    }
}

// MARK: - Main Workspace View

/// Persistent, compact Alma-inspired workspace pane for multi-turn agent threads, approvals, skills, schedules, side chat, and mobile connect.
struct AgentWorkspaceView: View {
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var showConnectSheet = false
    @State private var showSchedulesSkillsSheet = false
    @State private var schedulesInitialTab: SchedulesAndSkillsSheet.Tab = .schedules
    @State private var showChangedFilesPopover = false
    @State private var isSideChatCollapsed = false

    private var thread: AgentThreadRecord? { viewModel.selectedThread }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 680
            let hasSideChat = viewModel.activeSideChatThread != nil

            VStack(spacing: 0) {
                threadHeaderBar
                Rectangle().fill(Color.difHairline).frame(height: 1)

                if hasSideChat && isWide {
                    HStack(spacing: 0) {
                        mainConversationColumn
                        Rectangle().fill(Color.difHairline).frame(width: 1)
                        if let sideThread = viewModel.activeSideChatThread {
                            AgentSideChatDrawer(
                                viewModel: viewModel,
                                sideThread: sideThread,
                                isCompact: false,
                                isCollapsed: $isSideChatCollapsed
                            )
                            .frame(width: min(380, max(280, geo.size.width * 0.40)))
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        mainConversationColumn
                        if let sideThread = viewModel.activeSideChatThread {
                            Rectangle().fill(Color.difHairline).frame(height: 1)
                            AgentSideChatDrawer(
                                viewModel: viewModel,
                                sideThread: sideThread,
                                isCompact: true,
                                isCollapsed: $isSideChatCollapsed
                            )
                            .frame(height: isSideChatCollapsed ? 38 : min(320, max(210, geo.size.height * 0.45)))
                        }
                    }
                }
            }
        }
        .background(Color.difWindow)
        .sheet(isPresented: $showConnectSheet) {
            ConnectPairingSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showSchedulesSkillsSheet) {
            SchedulesAndSkillsSheet(viewModel: viewModel, initialTab: schedulesInitialTab)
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

    private var mainConversationColumn: some View {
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

    // MARK: - Header & Thread Switcher

    private var threadHeaderBar: some View {
        let changedFiles = viewModel.activeThreadAggregatedChangedFiles
        return HStack(spacing: 5) {
            AgentThreadSwitcherMenu(viewModel: viewModel, currentThread: thread)

            if let branchLabel = activeContextPillLabel {
                HStack(spacing: 3.5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.ui(size: 9, weight: .semibold))
                    Text(branchLabel)
                        .font(.code(9.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 6)
                .frame(height: UI.s(22))
                .frame(maxWidth: 96)
                .background(Capsule().fill(Color.difChip))
                .help(viewModel.activeRepoOrWorktreeRoot ?? branchLabel)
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

            Spacer(minLength: 4)

            if let thread {
                Button {
                    viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
                } label: {
                    Image(systemName: thread.isSettled ? "checkmark.circle.fill" : "tray.and.arrow.down")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(thread.isSettled ? Color.difAdded : Color.difText2)
                        .frame(width: UI.s(22), height: UI.s(22))
                        .liquidGlassControl(thread.isSettled ? .accent : .neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(
                    thread.isSettled
                        ? L("Reopen Thread (Mark Active)", "重新标记为待处理")
                        : L("Settle Thread (Done for Now)", "标记为已沉淀")
                )

                AgentThreadActionsMenu(viewModel: viewModel, thread: thread)
            }

            Button {
                viewModel.onCreateThread?(.chat)
            } label: {
                Image(systemName: "plus")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("New Thread", "新建会话"))

            Button {
                if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                    onOpenSettingsTab("agent")
                } else {
                    schedulesInitialTab = .schedules
                    showSchedulesSkillsSheet = true
                }
            } label: {
                Image(systemName: "calendar.badge.clock")
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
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
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "qrcode")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(viewModel.isConnectRunning ? Color.difAccent : Color.difText2)
                    if viewModel.isConnectRunning {
                        Circle()
                            .fill(Color.difAdded)
                            .frame(width: 5, height: 5)
                            .offset(x: 2, y: -2)
                    }
                }
                .frame(width: UI.s(22), height: UI.s(22))
                .liquidGlassControl(viewModel.isConnectRunning ? .accent : .neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("T3 Connect Pairing & Notifications", "T3 Connect 配对与通知"))

            AgentLayoutModeSwitcher(
                currentMode: viewModel.layoutMode,
                onSelect: { mode in
                    viewModel.layoutMode = mode
                    viewModel.onChangeLayoutMode?(mode)
                }
            )

            if let onClose = viewModel.onClosePanel {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(20), height: UI.s(20))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Close Agent Pane", "关闭 Agent 面板"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private var activeContextPillLabel: String? {
        if let branch = viewModel.activeBranchName, !branch.isEmpty {
            return branch
        }
        if let path = thread?.worktreePath ?? viewModel.activeWorktreePath, !path.isEmpty {
            return (path as NSString).lastPathComponent
        }
        return nil
    }
}

// MARK: - Shared Header & Navigation Controls

/// Grouped thread switcher menu separating Pinned, Active (Unsettled), and Settled threads.
struct AgentThreadSwitcherMenu: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let currentThread: AgentThreadRecord?

    var body: some View {
        let pinned = viewModel.visibleThreads.filter(\.isPinned)
        let active = viewModel.unsettledThreads.filter { !$0.isPinned }
        let settled = viewModel.settledThreads.filter { !$0.isPinned }

        return Menu {
            if !pinned.isEmpty {
                Section(L("Pinned", "已置顶")) {
                    ForEach(pinned) { item in
                        threadMenuRow(item)
                    }
                }
            }

            if !active.isEmpty {
                Section(L("Active", "待处理")) {
                    ForEach(active) { item in
                        threadMenuRow(item)
                    }
                }
            }

            if !settled.isEmpty {
                Section(L("Settled", "已沉淀")) {
                    ForEach(settled) { item in
                        threadMenuRow(item)
                    }
                }
            }

            if !viewModel.visibleThreads.isEmpty {
                Divider()
            }

            Button {
                viewModel.includeArchivedThreads.toggle()
            } label: {
                Label(
                    viewModel.includeArchivedThreads
                        ? L("Hide Archived", "隐藏已归档")
                        : L("Show Archived", "显示已归档"),
                    systemImage: "archivebox"
                )
            }

            Divider()

            Button {
                viewModel.onCreateThread?(.chat)
            } label: {
                Label(L("New Thread", "新建会话"), systemImage: "plus")
            }
        } label: {
            HStack(spacing: 5) {
                if currentThread?.isRunning == true {
                    AlmaWorkingDotGrid()
                } else if currentThread?.hasUnread == true {
                    Circle()
                        .fill(Color.difAccent)
                        .frame(width: 6.5, height: 6.5)
                } else {
                    Image(systemName: currentThread?.isSettled == true ? "checkmark.circle.fill" : "sparkles")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(currentThread?.isSettled == true ? Color.difAdded : Color.difAccent)
                }

                Text(currentThread?.title ?? L("New Agent Thread", "新建 Agent 会话"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "chevron.down")
                    .font(.ui(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 8)
            .frame(height: UI.s(24))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .frame(minWidth: 72)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func threadMenuRow(_ item: AgentThreadRecord) -> some View {
        Button {
            viewModel.selectedThreadID = item.id
            viewModel.onSelectThread?(item.id)
        } label: {
            HStack {
                if item.isPinned { Image(systemName: "pin.fill") }
                Text(item.title)
                if item.isRunning { Text("●") }
                if item.id == currentThread?.id { Image(systemName: "checkmark") }
            }
        }
    }
}

/// Thread actions dropdown menu shared by pane and standalone headers.
struct AgentThreadActionsMenu: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord

    @State private var showRenamePopover = false
    @State private var renameDraft = ""
    @FocusState private var renameFieldFocused: Bool

    var body: some View {
        Menu {
            Button {
                renameDraft = thread.title
                DispatchQueue.main.async {
                    showRenamePopover = true
                }
            } label: {
                Label(L("Rename Thread…", "重命名会话…"), systemImage: "pencil")
            }

            Button {
                viewModel.onRegenerateThreadTitle?(thread.id)
            } label: {
                Label(L("Regenerate Title (AI)", "AI 重新生成标题"), systemImage: "wand.and.stars")
            }

            Divider()

            Button {
                viewModel.onSetThreadSettled?(thread.id, !thread.isSettled)
            } label: {
                Label(
                    thread.isSettled ? L("Reopen as Active", "重新标记为待处理") : L("Mark Settled", "标记为已沉淀"),
                    systemImage: thread.isSettled ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }

            Button {
                viewModel.onPinThread?(thread.id, !thread.isPinned)
            } label: {
                Label(
                    thread.isPinned ? L("Unpin Thread", "取消置顶") : L("Pin Thread", "置顶会话"),
                    systemImage: thread.isPinned ? "pin.slash" : "pin"
                )
            }

            Button {
                viewModel.onForkThread?(thread.id)
            } label: {
                Label(L("Fork Thread", "分支会话"), systemImage: "arrow.branch")
            }

            Button {
                viewModel.onArchiveThread?(thread.id, !thread.isArchived)
            } label: {
                Label(
                    thread.isArchived ? L("Unarchive", "取消归档") : L("Archive Thread", "归档会话"),
                    systemImage: "archivebox"
                )
            }

            Divider()

            Button(role: .destructive) {
                viewModel.onDeleteThread?(thread.id)
            } label: {
                Label(L("Delete Thread", "删除会话"), systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.ui(size: 12, weight: .medium))
                .foregroundStyle(Color.difText2)
                .frame(width: UI.s(22), height: UI.s(22))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("Thread Actions", "会话操作"))
        .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
            renameThreadPopover
        }
    }

    private var renameThreadPopover: some View {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(L("Rename Thread", "重命名会话"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                Button {
                    showRenamePopover = false
                    viewModel.onRegenerateThreadTitle?(thread.id)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "wand.and.stars")
                            .font(.ui(size: 10))
                        Text(L("AI Title", "AI 生成"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.difSelection.opacity(0.55)))
                }
                .buttonStyle(.plain)
                .help(L("Regenerate Title (AI)", "AI 重新生成标题"))
            }

            TextField(L("Thread title…", "输入会话标题…"), text: $renameDraft)
                .textFieldStyle(.plain)
                .font(.ui(size: 12))
                .foregroundStyle(Color.difText)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.difPanel)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 1)
                )
                .focused($renameFieldFocused)
                .onSubmit {
                    commitRename()
                }

            HStack(spacing: 6) {
                Spacer()
                Button {
                    showRenamePopover = false
                } label: {
                    Text(L("Cancel", "取消"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(23))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    commitRename()
                } label: {
                    Text(L("Save", "保存"))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(trimmed.isEmpty ? Color.difText3 : Color.difAccent)
                        .padding(.horizontal, 11)
                        .frame(height: UI.s(23))
                        .liquidGlassControl(trimmed.isEmpty ? .neutral : .accent, in: Capsule(), interactive: !trimmed.isEmpty)
                }
                .buttonStyle(.plain)
                .disabled(trimmed.isEmpty)
            }
        }
        .padding(12)
        .frame(width: 280)
        .onAppear {
            renameDraft = thread.title
            DispatchQueue.main.async {
                renameFieldFocused = true
            }
        }
    }

    private func commitRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showRenamePopover = false
        viewModel.onRenameThread?(thread.id, trimmed)
    }
}

/// Compact 3-mode layout switcher (`右侧边栏` / `主视图居中` / `独立新窗口`).
struct AgentLayoutModeSwitcher: View {
    let currentMode: AgentWorkspaceLayoutMode
    let onSelect: (AgentWorkspaceLayoutMode) -> Void

    var body: some View {
        HStack(spacing: 1) {
            ForEach(AgentWorkspaceLayoutMode.allCases) { mode in
                let active = currentMode == mode
                Button {
                    onSelect(mode)
                } label: {
                    Image(systemName: symbol(for: mode))
                        .font(.ui(size: 10, weight: active ? .bold : .medium))
                        .foregroundStyle(active ? Color.difAccent : Color.difText2)
                        .frame(width: UI.s(20), height: UI.s(19))
                        .background(
                            Capsule()
                                .fill(active ? Color.difSelection.opacity(0.75) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help(label(for: mode))
            }
        }
        .padding(2)
        .glassRecessed(in: Capsule())
    }

    private func symbol(for mode: AgentWorkspaceLayoutMode) -> String {
        switch mode {
        case .rightPane: return "sidebar.right"
        case .replaceViewer: return "rectangle.inset.filled"
        case .detachedWindow: return "macwindow.on.rectangle"
        }
    }

    private func label(for mode: AgentWorkspaceLayoutMode) -> String {
        switch mode {
        case .rightPane: return L("Right Sidebar", "右侧边栏")
        case .replaceViewer: return L("Center Stage", "主视图居中")
        case .detachedWindow: return L("Detached Window", "独立新窗口")
        }
    }
}

// MARK: - Session Changed Files Strip & List

/// Header popover trigger summarizing all files modified in the active thread.
struct AgentChangedFilesPopoverButton: View {
    let files: [TurnChangedFile]
    @Binding var isPresented: Bool
    let onOpenDiff: (TurnChangedFile) -> Void

    var body: some View {
        let totalAdded = files.reduce(0) { $0 + $1.additions }
        let totalDeleted = files.reduce(0) { $0 + $1.deletions }

        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("\(files.count) changed", "已改 \(files.count) 个文件"))
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difText)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(L("Modified files across this thread (+\(totalAdded) -\(totalDeleted))", "本会话已修改文件 (+\(totalAdded) -\(totalDeleted))"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(L("Changed Files (\(files.count))", "本会话已改文件 (\(files.count))"))
                        .font(.ui(size: 11.5, weight: .semibold))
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
                .padding(.vertical, 9)

                Rectangle().fill(Color.difHairline).frame(height: 1)

                ScrollView {
                    AgentChangedFilesListView(files: files) { file in
                        isPresented = false
                        onOpenDiff(file)
                    }
                    .padding(8)
                }
                .frame(maxHeight: 280)
            }
            .frame(width: 340)
            .background(Color.difWindow)
        }
    }
}

/// Reusable clickable file diff summary list used in header popovers and standalone inspector drawers.
struct AgentChangedFilesListView: View {
    let files: [TurnChangedFile]
    let onOpenDiff: (TurnChangedFile) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(files) { file in
                Button {
                    onOpenDiff(file)
                } label: {
                    HStack(spacing: 7) {
                        Text(badgeLetter(for: file))
                            .font(.code(9.5, weight: .bold))
                            .foregroundStyle(badgeColor(for: file))
                            .frame(width: 16, height: 16)
                            .background(RoundedRectangle(cornerRadius: 4).fill(badgeColor(for: file).opacity(0.14)))

                        VStack(alignment: .leading, spacing: 1) {
                            Text((file.path as NSString).lastPathComponent)
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                            let dir = (file.path as NSString).deletingLastPathComponent
                            if !dir.isEmpty {
                                Text(dir)
                                    .font(.code(9.5))
                                    .foregroundStyle(Color.difText3)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }

                        Spacer(minLength: 6)

                        HStack(spacing: 4) {
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .foregroundStyle(Color.difAdded)
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .foregroundStyle(Color.difRemoved)
                            }
                        }
                        .font(.code(10, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difPanel))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func badgeLetter(for file: TurnChangedFile) -> String {
        if file.isUntracked { return "U" }
        return file.statusCode.isEmpty ? "M" : String(file.statusCode.prefix(1)).uppercased()
    }

    private func badgeColor(for file: TurnChangedFile) -> Color {
        switch badgeLetter(for: file) {
        case "A", "U": return .difAdded
        case "D": return .difRemoved
        case "R": return .teal
        default: return .difAccent
        }
    }
}

// MARK: - Smooth Message Timeline & Turn Minimap

private struct TimelineTurnFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct TimelineViewportSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

private struct MinimapCardHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Mutable reference cache for turn frames so scroll position tracking does not invalidate SwiftUI state on every pixel.
@MainActor
private final class TimelineTurnFramesCache {
    var frames: [UUID: CGRect] = [:]
}

/// Smoothly auto-scrolling timeline shared by the main pane, standalone window, and side-chat drawer.
struct AgentTimelineScrollView: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    var horizontalPadding: CGFloat = 14
    var verticalPadding: CGFloat = 14
    var emptyTitle: String = L("Ready to Assist", "准备就绪")
    var emptyDetail: String = L(
        "Ask about this diff, edit code in a worktree, or type @file / /skill to inject context.",
        "可针对当前 diff 提问、在 worktree 中协同修改代码，或输入 @file / /skill 快速注入上下文。"
    )
    var onAskSelectionOverride: ((String) -> Void)? = nil

    static func formatSelectionQuote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let quoted = trimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
        return quoted + "\n\n"
    }

    /// Strips common Markdown syntax into a clean single-paragraph plain excerpt for hover preview cards and quotes.
    static func plainMarkdownExcerpt(_ markdown: String, maxLength: Int = 240) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(12)

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("```") || line.hasPrefix("~~~") {
                continue
            }
            while line.hasPrefix(">") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("#") {
                let rest = line.drop(while: { $0 == "#" })
                if rest.first == " " || rest.isEmpty {
                    line = String(rest).trimmingCharacters(in: .whitespaces)
                }
            }
            for prefix in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "- ", "* ", "+ "] {
                if line.hasPrefix(prefix) {
                    line = String(line.dropFirst(prefix.count))
                    break
                }
            }
            if let dotRange = line.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                line.removeSubrange(dotRange)
            }
            let nonRule = line.filter { $0 != "-" && $0 != "=" && $0 != "|" && $0 != ":" && $0 != " " }
            if nonRule.isEmpty { continue }
            if line.hasPrefix("|") && line.hasSuffix("|") {
                line = line
                    .split(separator: "|", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " · ")
            }
            cleanedLines.append(line)
            if cleanedLines.count >= 12 { break }
        }

        var combined = cleanedLines.joined(separator: " ")
        combined = combined.replacingOccurrences(
            of: #"!?\[([^\]]+)\]\([^\)]+\)"#,
            with: "$1",
            options: .regularExpression
        )
        for token in ["**", "__", "~~", "`"] {
            combined = combined.replacingOccurrences(of: token, with: "")
        }
        combined = combined
            .replacingOccurrences(of: #"(?<!\S)\*+|\*+(?!\S)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard combined.count > maxLength else { return combined }
        let endIdx = combined.index(combined.startIndex, offsetBy: maxLength)
        return String(combined[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Returns a readable assistant excerpt or fallback status string for `turn`.
    static func assistantExcerpt(for turn: AgentTurnRecord) -> String {
        let direct = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let structured = turn.items.compactMap { item -> String? in
            if case .markdown(let text) = item.kind {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }.joined(separator: "\n\n")

        let source = (!direct.isEmpty && direct.count >= structured.count)
            ? direct
            : (!structured.isEmpty ? structured : direct)
        let plain = plainMarkdownExcerpt(source, maxLength: 260)
        if !plain.isEmpty {
            return plain
        }

        if let note = turn.items.reversed().compactMap({ item -> String? in
            switch item.kind {
            case .error(let msg): return msg
            case .statusNote(let msg, _): return msg
            default: return nil
            }
        }).first, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return plainMarkdownExcerpt(note, maxLength: 200)
        }

        switch turn.status {
        case .running:
            return L("Generating response…", "正在生成回复…")
        case .waitingApproval:
            return L("Waiting for approval…", "等待审批…")
        case .failed(let msg):
            let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? L("Turn failed", "执行失败") : trimmed
        case .cancelled:
            return L("Cancelled", "已取消")
        case .completed:
            let toolCount = turn.items.reduce(0) { count, item in
                if case .toolCall = item.kind { return count + 1 }
                return count
            }
            if toolCount > 0 {
                return L("Completed \(toolCount) tool steps", "已完成 \(toolCount) 个工具步骤")
            }
            return L("Completed", "已完成")
        }
    }

    /// Builds a concise user + assistant excerpt suitable for quoting into the composer.
    static func formatTurnQuote(for turn: AgentTurnRecord) -> String {
        let user = turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let assistant = assistantExcerpt(for: turn)
        let clampedUser = user.count > 180 ? String(user.prefix(180)) + "…" : user
        var parts: [String] = []
        if !clampedUser.isEmpty {
            parts.append(clampedUser)
        }
        if !assistant.isEmpty {
            parts.append(assistant)
        }
        return parts.joined(separator: "\n")
    }

    /// Determines which turn is currently active/visible near the top-center of the timeline viewport.
    static func resolveActiveTurnIndex(
        turns: [AgentTurnRecord],
        frames: [UUID: CGRect],
        viewportHeight: CGFloat,
        isNearBottom: Bool,
        pinnedTurnID: UUID? = nil
    ) -> Int? {
        guard !turns.isEmpty else { return nil }
        let safeHeight = max(1, viewportHeight)

        if isNearBottom {
            if let pinnedTurnID,
               let pinnedIdx = turns.firstIndex(where: { $0.id == pinnedTurnID }),
               let pinnedFrame = frames[pinnedTurnID],
               pinnedFrame.maxY > 0,
               pinnedFrame.minY < safeHeight {
                return pinnedIdx
            }
            return turns.count - 1
        }

        let targetY = min(115, safeHeight * 0.28)
        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for (idx, turn) in turns.enumerated() {
            guard let frame = frames[turn.id] else { continue }
            guard frame.maxY > 0, frame.minY < safeHeight else { continue }
            if frame.minY <= targetY && frame.maxY >= targetY {
                return idx
            }
            let dist: CGFloat
            if frame.minY > targetY {
                dist = frame.minY - targetY
            } else {
                dist = targetY - frame.maxY
            }
            if dist < bestDistance {
                bestDistance = dist
                bestIndex = idx
            }
        }

        return bestIndex ?? (turns.count - 1)
    }

    @State private var isNearBottom = true
    @State private var scrollToBottomToken = 0
    @State private var lastAutoScrollAt: Date = .distantPast
    @State private var scrollThrottleTask: Task<Void, Never>?
    @State private var viewportSize: CGSize = .zero
    @State private var activeTurnIndex: Int?
    @State private var pinnedTurnID: UUID?
    @State private var framesCache = TimelineTurnFramesCache()

    private var timelineFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(thread?.id)
        hasher.combine(thread?.turns.count ?? 0)
        if let last = thread?.turns.last {
            hasher.combine(last.id)
            hasher.combine(last.items.count)
            hasher.combine(last.assistantMarkdown.count)
            hasher.combine(last.thinkingText.count)
            hasher.combine(last.status.isActive)
            if let lastItem = last.items.last {
                hasher.combine(lastItem.id)
                switch lastItem.kind {
                case .thinking(let t, let s, _):
                    hasher.combine(t.count)
                    hasher.combine(s)
                case .markdown(let t):
                    hasher.combine(t.count)
                case .toolCall(_, _, _, _, let out, let st, _, _):
                    hasher.combine(out?.count ?? 0)
                    hasher.combine(st)
                case .runtimeRequest(_, _, _, _, let res):
                    hasher.combine(res?.decision)
                case .statusNote(let t, _):
                    hasher.combine(t)
                case .error(let t):
                    hasher.combine(t)
                }
            }
        }
        return hasher.finalize()
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let thread, !thread.turns.isEmpty {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 18) {
                                ForEach(Array(thread.turns.enumerated()), id: \.element.id) { index, turn in
                                    AlmaThreadTurnView(
                                        turn: turn,
                                        turnNumber: index + 1,
                                        repoRootPath: thread.worktreePath ?? thread.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot,
                                        onOpenURL: viewModel.onOpenLink,
                                        onResolveRuntimeRequest: { reqID, resolution in
                                            viewModel.onResolveRuntimeRequest?(thread.id, reqID, resolution)
                                        },
                                        onRollback: { turnID, filesOnly in
                                            viewModel.onRollbackCheckpoint?(thread.id, turnID, filesOnly)
                                        },
                                        onOpenChangedFileDiff: { file in
                                            viewModel.onOpenTurnChangedFileDiff?(file)
                                        },
                                        onRewindConversation: { turnID in
                                            viewModel.onRewindThread?(thread.id, turnID)
                                        },
                                        onConfirmRollbackFiles: { turnID, _, rollbackConversationToo in
                                            let filesOnly = !rollbackConversationToo
                                            if let onRollbackTurnFiles = viewModel.onRollbackTurnFiles {
                                                onRollbackTurnFiles(thread.id, turnID, filesOnly)
                                            } else {
                                                viewModel.onRollbackCheckpoint?(thread.id, turnID, filesOnly)
                                            }
                                        },
                                        onRequestRollbackFiles: { requestedTurn, requestedTurnNumber in
                                            viewModel.pendingRollbackTurnTarget = RollbackFilesSheetTarget(
                                                threadID: thread.id,
                                                turnNumber: requestedTurnNumber,
                                                turn: requestedTurn,
                                                repoRootPath: thread.worktreePath ?? thread.repoRootPath ?? viewModel.activeRepoOrWorktreeRoot
                                            )
                                        },
                                        onAskSelectionInCurrentThread: { quote in
                                            quoteTextIntoComposer(quote)
                                        },
                                        onOpenSelectionInSideChat: { quote in
                                            let targetThreadID = (thread.origin == .sideChat ? thread.parentThreadID : nil) ?? thread.id
                                            viewModel.onOpenSideChat?(targetThreadID, quote)
                                        },
                                        onPreviewImage: { images, selectedID in
                                            viewModel.presentImagePreview(images, selectedID: selectedID)
                                        }
                                    )
                                    .id(turn.id)
                                    .background(
                                        GeometryReader { turnGeo in
                                            Color.clear.preference(
                                                key: TimelineTurnFramesPreferenceKey.self,
                                                value: [turn.id: turnGeo.frame(in: .named("agentTimelineScroll"))]
                                            )
                                        }
                                    )
                                }

                                Color.clear
                                    .frame(height: 20)
                                    .id("workspace-timeline-bottom")
                                    .onAppear {
                                        isNearBottom = true
                                        pinnedTurnID = nil
                                        refreshActiveTurnIndex(turns: thread.turns)
                                    }
                                    .onDisappear {
                                        isNearBottom = false
                                        refreshActiveTurnIndex(turns: thread.turns)
                                    }
                            }
                            .padding(.leading, horizontalPadding)
                            .padding(.trailing, horizontalPadding + 28)
                            .padding(.vertical, verticalPadding)
                        }
                        .coordinateSpace(name: "agentTimelineScroll")
                        .background(
                            GeometryReader { viewportGeo in
                                Color.clear.preference(
                                    key: TimelineViewportSizePreferenceKey.self,
                                    value: viewportGeo.size
                                )
                            }
                        )
                        .onPreferenceChange(TimelineViewportSizePreferenceKey.self) { newSize in
                            if abs(newSize.width - viewportSize.width) > 0.5 || abs(newSize.height - viewportSize.height) > 0.5 {
                                viewportSize = newSize
                                refreshActiveTurnIndex(turns: thread.turns)
                            }
                        }
                        .onPreferenceChange(TimelineTurnFramesPreferenceKey.self) { frames in
                            framesCache.frames = frames
                            refreshActiveTurnIndex(turns: thread.turns)
                        }

                        if !isNearBottom {
                            Button {
                                pinnedTurnID = nil
                                isNearBottom = true
                                scrollToBottomToken += 1
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.down")
                                        .font(.ui(size: 10, weight: .bold))
                                    Text(L("Jump to latest", "回到底部"))
                                        .font(.ui(size: 11, weight: .semibold))
                                }
                                .foregroundStyle(Color.difText)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .glassCapsule()
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 10)
                        }

                        if viewportSize.height > 72 {
                            AgentTimelineTurnMinimapOverlay(
                                turns: thread.turns,
                                activeTurnIndex: activeTurnIndex,
                                viewportSize: viewportSize,
                                onJumpToTurn: { index in
                                    guard thread.turns.indices.contains(index) else { return }
                                    let targetTurn = thread.turns[index]
                                    pinnedTurnID = targetTurn.id
                                    activeTurnIndex = index
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        proxy.scrollTo(targetTurn.id, anchor: .top)
                                    }
                                },
                                onScrubToTurn: { index in
                                    guard thread.turns.indices.contains(index) else { return }
                                    let targetTurn = thread.turns[index]
                                    pinnedTurnID = targetTurn.id
                                    activeTurnIndex = index
                                    proxy.scrollTo(targetTurn.id, anchor: .top)
                                },
                                onQuoteTurn: { turn in
                                    quoteTextIntoComposer(Self.formatTurnQuote(for: turn))
                                }
                            )
                        }
                    }
                    .onAppear {
                        activeTurnIndex = thread.turns.isEmpty ? nil : thread.turns.count - 1
                        proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                    }
                    .onDisappear {
                        scrollThrottleTask?.cancel()
                        scrollThrottleTask = nil
                    }
                    .onChange(of: thread.id) { _, _ in
                        scrollThrottleTask?.cancel()
                        scrollThrottleTask = nil
                        pinnedTurnID = nil
                        isNearBottom = true
                        activeTurnIndex = thread.turns.isEmpty ? nil : thread.turns.count - 1
                        lastAutoScrollAt = Date()
                        proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                    }
                    .onChange(of: thread.turns.count) { _, newCount in
                        pinnedTurnID = nil
                        if isNearBottom {
                            activeTurnIndex = newCount > 0 ? newCount - 1 : nil
                        }
                    }
                    .onChange(of: timelineFingerprint) { _, _ in
                        guard isNearBottom else { return }
                        scheduleSmoothAutoScroll(proxy: proxy)
                    }
                    .onChange(of: scrollToBottomToken) { _, _ in
                        scrollThrottleTask?.cancel()
                        scrollThrottleTask = nil
                        pinnedTurnID = nil
                        activeTurnIndex = thread.turns.isEmpty ? nil : thread.turns.count - 1
                        lastAutoScrollAt = Date()
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                        }
                    }
                }
            } else {
                EmptyListState(
                    symbol: "bubble.left.and.sparkles",
                    title: emptyTitle,
                    detail: emptyDetail
                )
            }
        }
    }

    private func quoteTextIntoComposer(_ quote: String) {
        if let onAskSelectionOverride {
            onAskSelectionOverride(quote)
            return
        }
        let formatted = Self.formatSelectionQuote(quote)
        guard !formatted.isEmpty else { return }
        if viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.draftText = formatted
        } else {
            viewModel.draftText += "\n\n" + formatted
        }
        viewModel.composerFocusToken += 1
    }

    private func refreshActiveTurnIndex(turns: [AgentTurnRecord]) {
        let resolved = Self.resolveActiveTurnIndex(
            turns: turns,
            frames: framesCache.frames,
            viewportHeight: viewportSize.height,
            isNearBottom: isNearBottom,
            pinnedTurnID: pinnedTurnID
        )
        if resolved != activeTurnIndex {
            activeTurnIndex = resolved
        }
    }

    private func scheduleSmoothAutoScroll(proxy: ScrollViewProxy) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastAutoScrollAt)
        if elapsed >= 0.09 {
            scrollThrottleTask?.cancel()
            scrollThrottleTask = nil
            lastAutoScrollAt = now
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
            }
            return
        }

        scrollThrottleTask?.cancel()
        scrollThrottleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, isNearBottom else { return }
            lastAutoScrollAt = Date()
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
            }
        }
    }
}

// MARK: - Alma Turn Minimap & Hover Preview Card

/// Descriptor for one horizontal capsule tick in `AgentTimelineTurnMinimap`.
struct MinimapTickItem: Identifiable, Equatable, Sendable {
    let id: String
    let turnIndex: Int
    let isPrimary: Bool
    let baseWidth: CGFloat
}

/// Deterministic vertical layout for turn ticks and micro-ticks inside `AgentTimelineTurnMinimap`.
struct MinimapTickLayout: Equatable, Sendable {
    let ticks: [MinimapTickItem]
    let tickHeight: CGFloat
    let tickSpacing: CGFloat
    let railVerticalPadding: CGFloat
    let railTopY: CGFloat

    var railContentHeight: CGFloat {
        guard !ticks.isEmpty else { return 0 }
        return CGFloat(ticks.count) * tickHeight + CGFloat(max(0, ticks.count - 1)) * tickSpacing
    }

    var railContainerHeight: CGFloat {
        railContentHeight + railVerticalPadding * 2
    }

    var railContainerTopY: CGFloat {
        max(4, railTopY - railVerticalPadding)
    }

    func primaryTickCenterY(forTurnIndex turnIndex: Int) -> CGFloat {
        let tickIdx = ticks.firstIndex(where: { $0.turnIndex == turnIndex && $0.isPrimary })
            ?? ticks.firstIndex(where: { $0.turnIndex == turnIndex })
            ?? 0
        return railTopY + CGFloat(tickIdx) * (tickHeight + tickSpacing) + tickHeight / 2
    }

    func turnIndex(atLocalY localY: CGFloat) -> Int? {
        guard !ticks.isEmpty else { return nil }
        let adjustedY = localY - railVerticalPadding
        let pitch = max(1, tickHeight + tickSpacing)
        let rawIdx = Int(((adjustedY - tickHeight / 2) / pitch).rounded())
        let clamped = min(max(0, rawIdx), ticks.count - 1)
        return ticks[clamped].turnIndex
    }

    static func build(for turns: [AgentTurnRecord], viewportHeight: CGFloat) -> MinimapTickLayout {
        guard !turns.isEmpty else {
            return MinimapTickLayout(ticks: [], tickHeight: 2.5, tickSpacing: 5.5, railVerticalPadding: 10, railTopY: 14)
        }

        let maxMicroTicksPerTurn: Int = {
            if turns.count <= 14 { return 3 }
            if turns.count <= 28 { return 1 }
            return 0
        }()

        let microWidthPattern: [CGFloat] = [7, 9.5, 6.5, 8.5]
        var ticks: [MinimapTickItem] = []
        ticks.reserveCapacity(turns.count * (1 + maxMicroTicksPerTurn))

        for (idx, turn) in turns.enumerated() {
            let contentWeight = turn.userMessage.count
                + turn.assistantMarkdown.count
                + turn.thinkingText.count
                + turn.items.count * 120
            let primaryWidth = min(16, 10 + CGFloat(min(contentWeight, 2400)) / 400.0)
            ticks.append(
                MinimapTickItem(
                    id: "turn-\(turn.id.uuidString)-primary",
                    turnIndex: idx,
                    isPrimary: true,
                    baseWidth: primaryWidth
                )
            )

            let microCount: Int
            if maxMicroTicksPerTurn == 0 {
                microCount = 0
            } else if contentWeight > 1800 {
                microCount = min(3, maxMicroTicksPerTurn)
            } else if contentWeight > 850 {
                microCount = min(2, maxMicroTicksPerTurn)
            } else if contentWeight > 280 {
                microCount = min(1, maxMicroTicksPerTurn)
            } else {
                microCount = 0
            }

            if microCount > 0 {
                for sub in 0..<microCount {
                    let microWidth = microWidthPattern[(idx + sub) % microWidthPattern.count]
                    ticks.append(
                        MinimapTickItem(
                            id: "turn-\(turn.id.uuidString)-micro-\(sub)",
                            turnIndex: idx,
                            isPrimary: false,
                            baseWidth: microWidth
                        )
                    )
                }
            }
        }

        let railVerticalPadding: CGFloat = 10
        let maxRailContentHeight = max(36, viewportHeight - 28)
        let tickHeight: CGFloat = ticks.count > 96 ? 2.0 : 2.5
        let idealSpacing: CGFloat = 5.5
        let minSpacing: CGFloat = ticks.count > 96 ? 1.0 : 1.5
        let fittedSpacing: CGFloat = {
            guard ticks.count > 1 else { return idealSpacing }
            let availableForGaps = maxRailContentHeight - CGFloat(ticks.count) * tickHeight
            let raw = availableForGaps / CGFloat(ticks.count - 1)
            return min(idealSpacing, max(minSpacing, raw))
        }()

        let totalHeight = CGFloat(ticks.count) * tickHeight + CGFloat(max(0, ticks.count - 1)) * fittedSpacing
        let railTopY = max(14, (viewportHeight - totalHeight) / 2)

        return MinimapTickLayout(
            ticks: ticks,
            tickHeight: tickHeight,
            tickSpacing: fittedSpacing,
            railVerticalPadding: railVerticalPadding,
            railTopY: railTopY
        )
    }
}

/// Overlay container coordinating the right-aligned vertical tick rail and floating turn preview card.
struct AgentTimelineTurnMinimapOverlay: View {
    let turns: [AgentTurnRecord]
    let activeTurnIndex: Int?
    let viewportSize: CGSize
    let onJumpToTurn: (Int) -> Void
    let onScrubToTurn: (Int) -> Void
    let onQuoteTurn: (AgentTurnRecord) -> Void

    @State private var hoveredTurnIndex: Int?
    @State private var isHoveringRail = false
    @State private var isHoveringCard = false
    @State private var hoverDismissTask: Task<Void, Never>?
    @State private var measuredCardHeight: CGFloat = 0
    @State private var lastScrubbedTurnIndex: Int?
    @State private var quotedTurnID: UUID?
    @State private var quoteBadgeResetTask: Task<Void, Never>?

    var body: some View {
        let layout = MinimapTickLayout.build(for: turns, viewportHeight: viewportSize.height)
        let cardWidth = min(300, max(200, viewportSize.width - 50))

        ZStack(alignment: .topTrailing) {
            if let hoveredIndex = hoveredTurnIndex, turns.indices.contains(hoveredIndex) {
                let hoveredTurn = turns[hoveredIndex]
                let anchorY = layout.primaryTickCenterY(forTurnIndex: hoveredIndex)
                let effectiveHeight = measuredCardHeight > 12 ? measuredCardHeight : 114
                let minTop: CGFloat = 10
                let maxTop = max(minTop, viewportSize.height - effectiveHeight - 10)
                let cardTopY = min(max(minTop, anchorY - effectiveHeight / 2), maxTop)

                AgentTimelineTurnPreviewCard(
                    turn: hoveredTurn,
                    turnIndex: hoveredIndex,
                    cardWidth: cardWidth,
                    isRecentlyQuoted: quotedTurnID == hoveredTurn.id,
                    onJump: {
                        onJumpToTurn(hoveredIndex)
                    },
                    onQuote: {
                        onQuoteTurn(hoveredTurn)
                        markTurnQuoted(hoveredTurn.id)
                    }
                )
                .background(
                    GeometryReader { cardGeo in
                        Color.clear.preference(
                            key: MinimapCardHeightPreferenceKey.self,
                            value: cardGeo.size.height
                        )
                    }
                )
                // Invisible 6pt bridge meets the 26pt rail flush at W-32 so moving left to `+` never flickers.
                .padding(.trailing, 6)
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHoveringCard = hovering
                    if hovering {
                        cancelHoverDismiss()
                    } else {
                        scheduleHoverDismissIfNeeded()
                    }
                }
                .padding(.trailing, 32)
                .offset(y: cardTopY)
                .animation(.easeOut(duration: 0.12), value: hoveredTurnIndex)
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .trailing)))
            }

            AgentTimelineTurnMinimap(
                layout: layout,
                activeTurnIndex: activeTurnIndex,
                hoveredTurnIndex: hoveredTurnIndex,
                onHoverPhaseChanged: { phase in
                    switch phase {
                    case .active(let location):
                        isHoveringRail = true
                        cancelHoverDismiss()
                        if !isHoveringCard, let idx = layout.turnIndex(atLocalY: location.y) {
                            if hoveredTurnIndex != idx {
                                hoveredTurnIndex = idx
                            }
                        }
                    case .ended:
                        isHoveringRail = false
                        scheduleHoverDismissIfNeeded()
                    }
                },
                onDragChanged: { location, translation in
                    isHoveringRail = true
                    cancelHoverDismiss()
                    guard let idx = layout.turnIndex(atLocalY: location.y) else { return }
                    if hoveredTurnIndex != idx {
                        hoveredTurnIndex = idx
                    }
                    if abs(translation.height) > 3 && lastScrubbedTurnIndex != idx {
                        lastScrubbedTurnIndex = idx
                        onScrubToTurn(idx)
                    }
                },
                onDragEnded: { location in
                    lastScrubbedTurnIndex = nil
                    if let idx = layout.turnIndex(atLocalY: location.y) {
                        hoveredTurnIndex = idx
                        onJumpToTurn(idx)
                    }
                    isHoveringRail = false
                    scheduleHoverDismissIfNeeded()
                }
            )
            .padding(.trailing, 6)
            .offset(y: layout.railContainerTopY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .onPreferenceChange(MinimapCardHeightPreferenceKey.self) { height in
            if abs(height - measuredCardHeight) > 0.5 {
                measuredCardHeight = height
            }
        }
        .onChange(of: turns.count) { _, newCount in
            if let current = hoveredTurnIndex, current >= newCount {
                hoveredTurnIndex = newCount > 0 ? newCount - 1 : nil
            }
        }
        .onDisappear {
            hoverDismissTask?.cancel()
            hoverDismissTask = nil
            quoteBadgeResetTask?.cancel()
            quoteBadgeResetTask = nil
        }
    }

    private func cancelHoverDismiss() {
        hoverDismissTask?.cancel()
        hoverDismissTask = nil
    }

    private func scheduleHoverDismissIfNeeded() {
        cancelHoverDismiss()
        guard !isHoveringRail && !isHoveringCard else { return }
        hoverDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(170))
            guard !Task.isCancelled, !isHoveringRail, !isHoveringCard else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                hoveredTurnIndex = nil
            }
        }
    }

    private func markTurnQuoted(_ id: UUID) {
        quoteBadgeResetTask?.cancel()
        quotedTurnID = id
        quoteBadgeResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            if quotedTurnID == id {
                quotedTurnID = nil
            }
        }
    }
}

/// Right-aligned vertical turn tick rail with pointer hover and scrub support.
struct AgentTimelineTurnMinimap: View {
    let layout: MinimapTickLayout
    let activeTurnIndex: Int?
    let hoveredTurnIndex: Int?
    let onHoverPhaseChanged: (HoverPhase) -> Void
    let onDragChanged: (CGPoint, CGSize) -> Void
    let onDragEnded: (CGPoint) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .trailing, spacing: layout.tickSpacing) {
            ForEach(layout.ticks) { tick in
                let isPrimaryHovered = tick.isPrimary && hoveredTurnIndex == tick.turnIndex
                let isPrimaryActive = tick.isPrimary && activeTurnIndex == tick.turnIndex
                let isTurnHovered = hoveredTurnIndex == tick.turnIndex

                Capsule()
                    .fill(tickColor(
                        isPrimary: tick.isPrimary,
                        isPrimaryHovered: isPrimaryHovered,
                        isPrimaryActive: isPrimaryActive,
                        isTurnHovered: isTurnHovered
                    ))
                    .frame(
                        width: tickWidth(
                            baseWidth: tick.baseWidth,
                            isPrimaryHovered: isPrimaryHovered,
                            isPrimaryActive: isPrimaryActive,
                            isTurnHovered: isTurnHovered
                        ),
                        height: layout.tickHeight
                    )
            }
        }
        .padding(.vertical, layout.railVerticalPadding)
        .frame(width: 26, height: layout.railContainerHeight, alignment: .trailing)
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.12), value: hoveredTurnIndex)
        .animation(.easeOut(duration: 0.14), value: activeTurnIndex)
        .onContinuousHover(coordinateSpace: .local) { phase in
            onHoverPhaseChanged(phase)
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    onDragChanged(value.location, value.translation)
                }
                .onEnded { value in
                    onDragEnded(value.location)
                }
        )
    }

    private func tickWidth(
        baseWidth: CGFloat,
        isPrimaryHovered: Bool,
        isPrimaryActive: Bool,
        isTurnHovered: Bool
    ) -> CGFloat {
        if isPrimaryHovered { return 18 }
        if isPrimaryActive { return 16.5 }
        if isTurnHovered { return min(14, baseWidth + 2) }
        return baseWidth
    }

    private func tickColor(
        isPrimary: Bool,
        isPrimaryHovered: Bool,
        isPrimaryActive: Bool,
        isTurnHovered: Bool
    ) -> Color {
        if isPrimaryHovered {
            return colorScheme == .dark ? .white : .difAccent
        }
        if isPrimaryActive {
            return colorScheme == .dark ? Color.white.opacity(0.84) : Color.difAccent.opacity(0.86)
        }
        if isTurnHovered {
            return isPrimary ? Color.difText2.opacity(0.92) : Color.difText2.opacity(0.68)
        }
        return isPrimary ? Color.difText3.opacity(0.76) : Color.difText3.opacity(0.38)
    }
}

/// Floating glass preview card anchored beside a hovered turn tick, offering jump-to-turn and quote-to-composer.
struct AgentTimelineTurnPreviewCard: View {
    let turn: AgentTurnRecord
    let turnIndex: Int
    let cardWidth: CGFloat
    let isRecentlyQuoted: Bool
    let onJump: () -> Void
    let onQuote: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var promptTitle: String {
        let trimmed = turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Turn \(turnIndex + 1)", "第 \(turnIndex + 1) 轮") : trimmed
    }

    private var replySnippet: String {
        AgentTimelineScrollView.assistantExcerpt(for: turn)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onJump) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(promptTitle)
                        .font(.ui(size: 13, weight: .bold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.trailing, 34)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !replySnippet.isEmpty {
                        Text(replySnippet)
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(width: cardWidth, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)

            Button(action: onQuote) {
                Image(systemName: isRecentlyQuoted ? "checkmark" : "plus")
                    .font(.ui(size: 12, weight: .medium))
                    .foregroundStyle(isRecentlyQuoted ? Color.difAdded : Color.difText2)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(Color.difPanel.opacity(0.88))
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isRecentlyQuoted ? Color.difAdded.opacity(0.6) : Color.difHairline,
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(.plain)
            .padding(.top, 11)
            .padding(.trailing, 12)
            .help(L("Quote turn into composer", "引用本轮内容到输入框"))
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.difElevated.opacity(colorScheme == .dark ? 0.82 : 0.90))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
            radius: 14,
            x: 0,
            y: 6
        )
    }
}

// MARK: - Queued Messages Strip

struct AgentQueuedMessagesStrip: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord

    @State private var editingQueuedID: UUID?
    @State private var editingQueuedText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Queued (\(thread.queuedMessages.count))", "排队中 (\(thread.queuedMessages.count))"))
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                Spacer()
            }

            ForEach(Array(thread.queuedMessages.enumerated()), id: \.element.id) { idx, item in
                HStack(spacing: 6) {
                    if editingQueuedID == item.id {
                        TextField("", text: $editingQueuedText)
                            .textFieldStyle(.plain)
                            .font(.ui(size: 11))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.difWindow))
                            .onSubmit {
                                viewModel.onEditQueuedMessage?(thread.id, item.id, editingQueuedText)
                                editingQueuedID = nil
                            }
                        Button {
                            viewModel.onEditQueuedMessage?(thread.id, item.id, editingQueuedText)
                            editingQueuedID = nil
                        } label: {
                            Image(systemName: "checkmark")
                                .font(.ui(size: 10, weight: .bold))
                                .foregroundStyle(Color.difAdded)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(AgentPromptContextEnvelope.extract(from: item.text).userMessage)
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !item.attachments.isEmpty {
                            Text("+\(item.attachments.count)")
                                .font(.code(9.5))
                                .foregroundStyle(Color.difText3)
                        }

                        if idx > 0 {
                            Button {
                                viewModel.onReorderQueuedMessage?(thread.id, item.id, idx - 1)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText2)
                            }
                            .buttonStyle(.plain)
                        }

                        if idx + 1 < thread.queuedMessages.count {
                            Button {
                                viewModel.onReorderQueuedMessage?(thread.id, item.id, idx + 1)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText2)
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            editingQueuedID = item.id
                            editingQueuedText = item.text
                        } label: {
                            Image(systemName: "pencil")
                                .font(.ui(size: 10))
                                .foregroundStyle(Color.difText2)
                        }
                        .buttonStyle(.plain)
                        .help(L("Edit queued message", "编辑排队消息"))

                        Button {
                            viewModel.onPromoteQueuedMessageToSteer?(thread.id, item.id)
                        } label: {
                            Text(L("Steer", "插话"))
                                .font(.ui(size: 10, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.difSelection.opacity(0.65)))
                        }
                        .buttonStyle(.plain)
                        .help(L("Send now as steering prompt", "立即作为引导指令发送"))

                        Button {
                            viewModel.onRemoveQueuedMessage?(thread.id, item.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.ui(size: 9.5, weight: .bold))
                                .foregroundStyle(Color.difText3)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difPanel))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.difChip.opacity(0.45))
    }
}

// MARK: - Composer Panel & Context Meter

/// IME-safe composer with separated Model / Thinking Strength menus, Persona picker, and Context Remaining ring + popover.
struct AgentComposerPanel: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord?
    var onOpenPersonasManager: (() -> Void)? = nil

    @State private var showFileInserter = false
    @State private var showSkillInserter = false
    @State private var showContextPopover = false
    @State private var fileSearchQuery = ""
    @State private var skillSearchQuery = ""
    @State private var composerFocused = false
    @State private var isDropTargeted = false

    private var effectiveModelSelection: ModelSelection {
        thread?.modelSelection ?? viewModel.selectedModelSelection
    }

    private var effectiveRuntimeMode: RuntimeMode {
        thread?.runtimeMode ?? viewModel.selectedRuntimeMode
    }

    private var effectiveInteractionMode: InteractionMode {
        thread?.interactionMode ?? viewModel.selectedInteractionMode
    }

    private var activeDescriptor: ProviderModelDescriptor? {
        let sel = effectiveModelSelection
        if let modelID = sel.modelID,
           let exact = viewModel.availableModels.first(where: { $0.id == modelID && $0.provider == sel.provider }) {
            return exact
        }
        return viewModel.availableModels.first(where: { $0.provider == sel.provider && $0.isDefault })
            ?? viewModel.availableModels.first(where: { $0.provider == sel.provider })
    }

    var body: some View {
        let trimmed = viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRunning = thread?.isRunning ?? false
        let canSend = !trimmed.isEmpty || !viewModel.pendingAttachments.isEmpty

        return VStack(alignment: .leading, spacing: 7) {
            if !viewModel.pendingAttachments.isEmpty {
                AgentComposerAttachmentStrip(
                    attachments: viewModel.pendingAttachments,
                    onPreviewImage: { images, selectedID in
                        viewModel.presentImagePreview(images, selectedID: selectedID)
                    },
                    onRemove: { id in
                        viewModel.pendingAttachments.removeAll { $0.id == id }
                    }
                )
            }

            AlmaComposerEditor(
                text: $viewModel.draftText,
                placeholder: isRunning
                    ? L("Type to steer or queue next message…", "输入以引导当前任务或排队下一条消息…")
                    : L("Message agent… (Enter to send, Shift+Enter for newline)", "向 Agent 发送指令…（Enter 发送，Shift+Enter 换行）"),
                focusToken: viewModel.composerFocusToken,
                onSubmit: {
                    guard canSend else { return }
                    dispatchComposerMessage(mode: isRunning ? .steerActive : .startImmediately)
                },
                onCancel: {
                    showFileInserter = false
                    showSkillInserter = false
                },
                onFocusChange: { composerFocused = $0 },
                onPasteAttachments: { outcome in
                    let items = outcome.attachments
                    guard !items.isEmpty else { return false }
                    viewModel.pendingAttachments.append(contentsOf: items)
                    return outcome.shouldConsumePaste
                }
            )
            .frame(minHeight: UI.s(42), maxHeight: UI.s(110))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.difPanel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isDropTargeted
                            ? Color.difAccent
                            : (composerFocused ? Color.difAccent.opacity(0.65) : Color.difHairline),
                        lineWidth: isDropTargeted ? 1.5 : 1
                    )
            )

            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        providerAndModelMenu
                        thinkingStrengthMenu
                        personaPickerMenu
                        runtimeModeMenu
                        interactionModeToggle
                        fileInserterButton
                        skillInserterButton
                        attachmentButtons
                    }
                }

                Spacer(minLength: 4)

                contextMeterIconButton

                actionButtons(isRunning: isRunning, canSend: canSend)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .onDrop(of: [.fileURL, .image, .png, .tiff], isTargeted: $isDropTargeted) { providers in
            AgentAttachmentImageStore.loadDroppedAttachments(from: providers) { dropped in
                viewModel.pendingAttachments.append(contentsOf: dropped)
            }
        }
    }

    // MARK: Model & Thinking Menus (Item 1)

    private var providerAndModelMenu: some View {
        let sel = effectiveModelSelection
        let enabledInstances = viewModel.providerInstances.filter(\.isEnabled)
        let activeInstanceName: String? = {
            if let instanceID = sel.instanceID,
               let match = viewModel.providerInstances.first(where: { $0.id == instanceID && $0.kind == sel.provider }) {
                let sameKindCount = enabledInstances.filter { $0.kind == sel.provider }.count
                if sameKindCount > 1 || match.label.caseInsensitiveCompare(sel.provider.displayName) != .orderedSame {
                    return match.label
                }
            }
            return nil
        }()
        let providerLabel = activeInstanceName ?? sel.provider.displayName
        let titleText: String = {
            if let modelID = sel.modelID,
               let desc = viewModel.availableModels.first(where: { $0.id == modelID && $0.provider == sel.provider }) {
                return "\(providerLabel) · \(AgentModelDisplayHelpers.cleanBaseModelName(desc.name))"
            }
            if let modelID = sel.modelID {
                return "\(providerLabel) · \(AgentModelDisplayHelpers.cleanBaseModelName(modelID))"
            }
            return providerLabel
        }()

        return Menu {
            Button {
                viewModel.onRefreshProviders?()
            } label: {
                Label(L("Refresh Providers & Models", "刷新 Provider 与模型"), systemImage: "arrow.clockwise")
            }
            if let onOpenSettingsTab = viewModel.onOpenSettingsTab {
                Button {
                    onOpenSettingsTab("providers")
                } label: {
                    Label(L("Manage Providers & Instances…", "管理 Providers 与实例…"), systemImage: "slider.horizontal.3")
                }
            }
            Divider()

            ForEach(T3ProviderKind.allCases) { kind in
                let kindInstances = enabledInstances.filter { $0.kind == kind }
                let rawModels = viewModel.availableModels.filter { $0.provider == kind }
                let models = AgentModelDisplayHelpers.baseModels(from: rawModels, selectedModelID: sel.modelID)
                let health = viewModel.availableProviders.first(where: { $0.provider == kind })

                if kindInstances.count > 1 {
                    Menu(kind.displayName) {
                        ForEach(kindInstances) { instance in
                            let instModels = mergedModels(for: instance, baseModels: models, selectedModelID: sel.modelID)
                            let isSelectedInstance = sel.provider == kind && sel.instanceID == instance.id
                            if instModels.isEmpty {
                                Button {
                                    applyModelSelection(ModelSelection(
                                        provider: kind,
                                        instanceID: instance.id,
                                        modelID: nil,
                                        reasoningEffort: sel.reasoningEffort,
                                        options: sel.provider == kind ? sel.options : []
                                    ))
                                } label: {
                                    HStack {
                                        Text(instance.label)
                                        if isSelectedInstance && sel.modelID == nil {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            } else {
                                Menu(instance.label) {
                                    ForEach(instModels) { model in
                                        Button {
                                            var updated = AgentModelDisplayHelpers.selectionPreservingEffort(
                                                for: model,
                                                provider: kind,
                                                previous: sel,
                                                previousDescriptor: activeDescriptor
                                            )
                                            updated.instanceID = instance.id
                                            applyModelSelection(updated)
                                        } label: {
                                            HStack {
                                                Text(model.name)
                                                if isSelectedInstance && isModelMatch(model, selectedID: sel.modelID) {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    let singleInstance = kindInstances.first
                    let instModels = singleInstance.map { mergedModels(for: $0, baseModels: models, selectedModelID: sel.modelID) } ?? models
                    if instModels.isEmpty {
                        Button {
                            var next = ModelSelection(
                                provider: kind,
                                instanceID: singleInstance?.id,
                                modelID: nil,
                                reasoningEffort: sel.reasoningEffort,
                                options: sel.provider == kind ? sel.options : []
                            )
                            if kind != sel.provider {
                                next.options = []
                            }
                            applyModelSelection(next)
                        } label: {
                            HStack {
                                Text(singleInstance?.label ?? kind.displayName)
                                if let health, !health.isInstalled {
                                    Text(L("(Not installed)", "(未安装)"))
                                }
                                if sel.provider == kind && sel.modelID == nil {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    } else {
                        Menu(singleInstance?.label ?? kind.displayName) {
                            ForEach(instModels) { model in
                                Button {
                                    var updated = AgentModelDisplayHelpers.selectionPreservingEffort(
                                        for: model,
                                        provider: kind,
                                        previous: sel,
                                        previousDescriptor: activeDescriptor
                                    )
                                    updated.instanceID = singleInstance?.id
                                    applyModelSelection(updated)
                                } label: {
                                    HStack {
                                        Text(model.name)
                                        if sel.provider == kind && isModelMatch(model, selectedID: sel.modelID) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(titleText)
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func isModelMatch(_ baseModel: ProviderModelDescriptor, selectedID: String?) -> Bool {
        guard let selectedID else { return false }
        if baseModel.id == selectedID { return true }
        guard let selectedDesc = viewModel.availableModels.first(where: { $0.id == selectedID }) else {
            return false
        }
        return AgentModelDisplayHelpers.cleanBaseModelName(selectedDesc.name)
            .caseInsensitiveCompare(baseModel.name) == .orderedSame
    }

    private var thinkingStrengthMenu: some View {
        let sel = effectiveModelSelection
        let descriptor = activeDescriptor
        let thoughtOption = AgentModelDisplayHelpers.thinkingOption(in: descriptor)

        let choices: [(value: String, label: String)] = {
            if let thoughtOption, !thoughtOption.choices.isEmpty {
                return thoughtOption.choices.map {
                    ($0.value, AgentModelDisplayHelpers.friendlyReasoningLabel($0.value, fallback: $0.label))
                }
            }
            if let supported = descriptor?.supportedReasoningEfforts, !supported.isEmpty {
                return supported.map {
                    ($0, AgentModelDisplayHelpers.friendlyReasoningLabel($0))
                }
            }
            return [
                ("low", L("Low", "低")),
                ("medium", L("Medium", "中")),
                ("high", L("High", "高")),
                ("xhigh", L("Max", "极高")),
            ]
        }()

        let currentValue: String = {
            if let direct = sel.reasoningEffort, !direct.isEmpty {
                return direct
            }
            if let optionID = thoughtOption?.id,
               let match = sel.options.first(where: { $0.optionID == optionID }) {
                return match.value
            }
            return descriptor?.defaultReasoningEffort ?? "medium"
        }()

        let currentFriendlyLabel = AgentModelDisplayHelpers.friendlyReasoningLabel(
            currentValue,
            fallback: choices.first(where: { $0.value.caseInsensitiveCompare(currentValue) == .orderedSame })?.label
        )

        return Menu {
            ForEach(choices, id: \.value) { choice in
                Button {
                    var updated = sel
                    updated.reasoningEffort = choice.value
                    if let optionID = thoughtOption?.id {
                        updated.options.removeAll { $0.optionID == optionID }
                        updated.options.append(ProviderOptionSelection(optionID: optionID, value: choice.value))
                    }
                    applyModelSelection(updated)
                } label: {
                    HStack {
                        Text(choice.label)
                        if currentValue.caseInsensitiveCompare(choice.value) == .orderedSame {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "brain")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                Text(currentFriendlyLabel)
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("Thinking strength / reasoning effort", "思考深度 / 推理强度"))
    }

    // MARK: Persona Picker Pill (Item 6)

    private var personaPickerMenu: some View {
        let activePersona = viewModel.activePersona
        let currentID = thread?.personaID ?? viewModel.selectedPersonaID ?? activePersona?.id
        let displayName = activePersona?.name ?? L("SOUL", "默认人设")
        let tooltipText: String = {
            if let activePersona {
                return activePersona.summary.isEmpty
                    ? activePersona.name
                    : "\(activePersona.name) — \(activePersona.summary)"
            }
            return L("Select agent persona (SOUL / Developer / Architect / Custom .md)", "选择 Agent 人设（SOUL / 开发者 / 架构师 / 自定义 .md）")
        }()

        return Menu {
            if viewModel.availablePersonas.isEmpty {
                Text(L("No persona files loaded yet", "暂未加载人设文件"))
            } else {
                ForEach(viewModel.availablePersonas) { persona in
                    Button {
                        viewModel.selectedPersonaID = persona.id
                        viewModel.onSetThreadPersona?(thread?.id, persona.id)
                    } label: {
                        HStack {
                            Text(persona.isDefault ? "\(persona.name) (\(L("Default", "默认")))" : persona.name)
                            if currentID == persona.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }

                if thread?.personaID != nil || viewModel.selectedPersonaID != nil {
                    Divider()
                    Button {
                        viewModel.selectedPersonaID = nil
                        viewModel.onSetThreadPersona?(thread?.id, nil)
                    } label: {
                        Label(L("Reset to Default Persona", "恢复默认人设"), systemImage: "arrow.counterclockwise")
                    }
                }
            }

            Divider()

            Button {
                viewModel.onReloadSkills?()
            } label: {
                Label(L("Reload Personas & Skills", "重新加载人设与 Skills"), systemImage: "arrow.clockwise")
            }

            if let onOpenPersonasManager {
                Button {
                    onOpenPersonasManager()
                } label: {
                    Label(L("View & Preview Personas…", "查看与预览人设详情…"), systemImage: "person.text.rectangle")
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "person.crop.circle")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(displayName)
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .frame(maxWidth: 130)
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(tooltipText)
    }

    // MARK: Mode, Quick Insert & Attachments

    private var runtimeModeMenu: some View {
        let mode = effectiveRuntimeMode
        return Menu {
            ForEach(RuntimeMode.allCases) { item in
                Button {
                    viewModel.selectedRuntimeMode = item
                    viewModel.onUpdateRuntimeMode?(thread?.id, item)
                } label: {
                    HStack {
                        Text(runtimeModeLabel(item))
                        if mode == item { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: runtimeModeSymbol(mode))
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(mode == .fullAccess ? Color.orange : Color.difText2)
                Text(runtimeModeLabel(mode))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("Execution permission policy", "工具与文件编辑权限策略"))
    }

    private var interactionModeToggle: some View {
        let isPlan = effectiveInteractionMode == .plan
        return Button {
            let next: InteractionMode = isPlan ? .default : .plan
            viewModel.selectedInteractionMode = next
            viewModel.onUpdateInteractionMode?(thread?.id, next)
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: isPlan ? "list.bullet.clipboard" : "bolt.fill")
                    .font(.ui(size: 9.5, weight: .semibold))
                Text(isPlan ? L("Plan", "规划") : L("Build", "执行"))
                    .font(.ui(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(isPlan ? Color.difAccent : Color.difText2)
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(isPlan ? .accent : .neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(L("Toggle Plan vs Build mode", "切换规划模式 / 直接执行模式"))
    }

    private var fileInserterButton: some View {
        Button {
            viewModel.onRefreshWorkspaceFiles?()
            showFileInserter.toggle()
        } label: {
            Text("@file")
                .font(.code(10, weight: .semibold))
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 6.5)
                .frame(height: UI.s(22))
                .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showFileInserter, arrowEdge: .top) {
            QuickInsertPopover(
                title: L("Insert Workspace File", "插入工作区文件"),
                query: $fileSearchQuery,
                items: viewModel.workspaceFiles.filter {
                    fileSearchQuery.isEmpty || $0.localizedCaseInsensitiveContains(fileSearchQuery)
                }.prefix(50).map { ($0, $0) },
                onSelect: { path in
                    appendToDraft("@\(path) ")
                    if let root = viewModel.activeRepoOrWorktreeRoot {
                        let full = (root as NSString).appendingPathComponent(path)
                        viewModel.pendingAttachments.append(
                            ChatAttachment(kind: .repoPath, name: (path as NSString).lastPathComponent, path: full)
                        )
                    }
                    showFileInserter = false
                }
            )
        }
    }

    private var skillInserterButton: some View {
        let enabledSkills = viewModel.discoveredSkills.filter(\.isEnabled)
        return Button {
            if enabledSkills.isEmpty { viewModel.onReloadSkills?() }
            showSkillInserter.toggle()
        } label: {
            Text("/skill")
                .font(.code(10, weight: .semibold))
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 6.5)
                .frame(height: UI.s(22))
                .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showSkillInserter, arrowEdge: .top) {
            QuickInsertPopover(
                title: L("Insert Skill", "插入 Skill"),
                query: $skillSearchQuery,
                items: enabledSkills.filter {
                    skillSearchQuery.isEmpty
                        || $0.name.localizedCaseInsensitiveContains(skillSearchQuery)
                        || $0.description.localizedCaseInsensitiveContains(skillSearchQuery)
                }.map { ($0.name, "/\($0.name) — \($0.description)") },
                onSelect: { name in
                    appendToDraft("/\(name) ")
                    showSkillInserter = false
                }
            )
        }
    }

    private var attachmentButtons: some View {
        HStack(spacing: 4) {
            Button {
                viewModel.onCaptureScreenshot?()
            } label: {
                Image(systemName: "camera")
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("Capture screenshot", "截取屏幕区域"))

            Button {
                viewModel.onAttachFiles?()
            } label: {
                Image(systemName: "paperclip")
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("Attach files", "添加附件"))
        }
    }

    @ViewBuilder
    private func actionButtons(isRunning: Bool, canSend: Bool) -> some View {
        HStack(spacing: 5) {
            if isRunning {
                Button {
                    if let id = thread?.id {
                        viewModel.onInterruptRun?(id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.ui(size: 9))
                        Text(L("Stop", "停止"))
                            .font(.ui(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.difRemoved)
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(24))
                    .liquidGlassControl(.destructive, in: Capsule())
                }
                .buttonStyle(.plain)

                if canSend {
                    Menu {
                        Button {
                            dispatchComposerMessage(mode: .steerActive)
                        } label: {
                            Label(L("Steer Active Turn", "立即引导当前轮次"), systemImage: "arrow.triangle.turn.up.right.diamond")
                        }
                        Button {
                            dispatchComposerMessage(mode: .queueAfterActive)
                        } label: {
                            Label(L("Queue After Current Turn", "排入当前轮次之后"), systemImage: "text.append")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "paperplane.fill")
                                .font(.ui(size: 10))
                            Text(L("Steer", "插话"))
                                .font(.ui(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.accent, in: Capsule())
                    } primaryAction: {
                        dispatchComposerMessage(mode: .steerActive)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            } else {
                Button {
                    dispatchComposerMessage(mode: .startImmediately)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane.fill")
                            .font(.ui(size: 10))
                        Text(L("Send", "发送"))
                            .font(.ui(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(canSend ? Color.difAccent : Color.difText3)
                    .padding(.horizontal, 10)
                    .frame(height: UI.s(24))
                    .liquidGlassControl(canSend ? .accent : .neutral, in: Capsule(), interactive: canSend)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.55)
            }
        }
    }

    // MARK: Context Usage % Meter (Item 13)

    private var resolvedContextUsage: (used: Int, limit: Int, fraction: Double)? {
        if let exact = thread?.latestContextUsage {
            return exact
        }
        guard let turns = thread?.turns,
              let fallbackLimit = activeDescriptor?.contextWindow,
              fallbackLimit > 0 else {
            return nil
        }
        for turn in turns.reversed() {
            if let used = turn.trace?.effectiveUsedContextTokens {
                let fraction = min(1.0, max(0.0, Double(used) / Double(fallbackLimit)))
                return (used: used, limit: fallbackLimit, fraction: fraction)
            }
        }
        return nil
    }

    private var contextMeterIconButton: some View {
        let usage = resolvedContextUsage
        let remainingFraction = usage.map { max(0.0, min(1.0, 1.0 - $0.fraction)) }
        let ringColor: Color = {
            guard let remainingFraction else { return Color.difText3.opacity(0.35) }
            if remainingFraction < 0.15 { return .difRemoved }
            if remainingFraction < 0.40 { return .orange }
            return .difAdded
        }()
        let trackColor: Color = {
            guard let remainingFraction else { return Color.difText3.opacity(0.32) }
            return remainingFraction == 0 ? Color.difRemoved.opacity(0.42) : Color.difHairline
        }()
        let helpText: String = {
            if let usage, let remainingFraction {
                let remainingPct = String(format: "%.1f%%", remainingFraction * 100)
                let remainingTokens = formatTokenCount(max(0, usage.limit - usage.used))
                let limitLabel = formatTokenCount(usage.limit)
                return L(
                    "Context remaining: \(remainingPct) (\(remainingTokens) left of \(limitLabel))",
                    "剩余上下文 \(remainingPct)（剩余 \(remainingTokens) / 共 \(limitLabel)）"
                )
            }
            return L(
                "Context remaining (waiting for first turn usage)",
                "剩余上下文（等待首轮用量数据）"
            )
        }()

        return Button {
            showContextPopover.toggle()
        } label: {
            ZStack {
                Circle()
                    .stroke(trackColor, lineWidth: 2)
                if let remainingFraction, remainingFraction > 0 {
                    Circle()
                        .trim(from: 0, to: CGFloat(remainingFraction))
                        .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 12, height: 12)
            .frame(width: UI.s(22), height: UI.s(22))
            .liquidGlassControl(.neutral, in: Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .popover(isPresented: $showContextPopover, arrowEdge: .top) {
            contextUsagePopover(
                usage: usage,
                remainingFraction: remainingFraction,
                ringColor: remainingFraction == nil ? Color.difText3 : ringColor
            )
        }
    }

    private func contextUsagePopover(
        usage: (used: Int, limit: Int, fraction: Double)?,
        remainingFraction: Double?,
        ringColor: Color
    ) -> some View {
        let sel = effectiveModelSelection
        let modelLabel: String = {
            if let modelID = sel.modelID,
               let desc = viewModel.availableModels.first(where: { $0.id == modelID }) {
                return "\(sel.provider.displayName) · \(AgentModelDisplayHelpers.cleanBaseModelName(desc.name))"
            }
            if let modelID = sel.modelID {
                return "\(sel.provider.displayName) · \(AgentModelDisplayHelpers.cleanBaseModelName(modelID))"
            }
            return sel.provider.displayName
        }()
        let personaLabel = viewModel.activePersona?.name ?? L("Default (SOUL)", "默认人设")

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                ZStack {
                    Circle()
                        .stroke(Color.difHairline, lineWidth: 2.2)
                    if let remainingFraction, remainingFraction > 0 {
                        Circle()
                            .trim(from: 0, to: CGFloat(remainingFraction))
                            .stroke(ringColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
                .frame(width: 14, height: 14)

                Text(L("Context Window", "上下文窗口"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)

                Spacer()

                if let remainingFraction {
                    Text(L("\(String(format: "%.1f%%", remainingFraction * 100)) left",
                           "剩余 \(String(format: "%.1f%%", remainingFraction * 100))"))
                        .font(.code(10.5, weight: .semibold))
                        .foregroundStyle(ringColor)
                }
            }

            if let usage, let remainingFraction {
                let usedFraction = max(0.0, min(1.0, usage.fraction))
                let remainingTokens = max(0, usage.limit - usage.used)

                VStack(alignment: .leading, spacing: 6) {
                    GeometryReader { barGeo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.difHairline)
                            Capsule()
                                .fill(ringColor)
                                .frame(width: max(0, barGeo.size.width * CGFloat(remainingFraction)))
                        }
                    }
                    .frame(height: 6)

                    HStack {
                        Text(L("Remaining \(String(format: "%.1f%%", remainingFraction * 100))",
                               "剩余 \(String(format: "%.1f%%", remainingFraction * 100))"))
                            .font(.code(10, weight: .medium))
                            .foregroundStyle(Color.difText2)
                        Spacer()
                        Text(L("Used \(String(format: "%.1f%%", usedFraction * 100))",
                               "已用 \(String(format: "%.1f%%", usedFraction * 100))"))
                            .font(.code(10, weight: .medium))
                            .foregroundStyle(Color.difText3)
                    }
                }

                HStack(spacing: 8) {
                    contextMetricColumn(
                        title: L("Remaining", "剩余"),
                        value: formatTokenCount(remainingTokens),
                        valueColor: ringColor
                    )
                    contextMetricColumn(
                        title: L("Used", "已用"),
                        value: formatTokenCount(usage.used),
                        valueColor: Color.difText
                    )
                    contextMetricColumn(
                        title: L("Limit", "上限"),
                        value: formatTokenCount(usage.limit),
                        valueColor: Color.difText2
                    )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Waiting for first turn usage", "等待首轮用量数据"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                    Text(L("Send a message to inspect live remaining tokens, used context, and window limit.",
                           "发送首条消息后，将在此显示实时剩余 Token、已用上下文与窗口上限。"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(L("Model", "模型"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                    Spacer()
                    Text(modelLabel)
                        .font(.code(10.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Text(L("Persona", "人设"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                    Spacer()
                    Text(personaLabel)
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(12)
        .frame(width: 270)
    }

    private func contextMetricColumn(title: String, value: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.ui(size: 9.5))
                .foregroundStyle(Color.difText3)
            Text(value)
                .font(.code(11.5, weight: .semibold))
                .foregroundStyle(valueColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 10_000 {
            return "\(Int((Double(count) / 1_000).rounded()))k"
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000)
        }
        return "\(count)"
    }

    // MARK: Actions

    private func dispatchComposerMessage(mode: MessageDispatchMode) {
        let message = viewModel.draftText
        let attachments = viewModel.pendingAttachments
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            return
        }
        let targetThreadID = thread?.id ?? UUID()
        viewModel.draftText = ""
        viewModel.pendingAttachments = []
        viewModel.onSendMessage?(targetThreadID, message, attachments, mode)
    }

    private func appendToDraft(_ snippet: String) {
        if viewModel.draftText.isEmpty || viewModel.draftText.hasSuffix(" ") || viewModel.draftText.hasSuffix("\n") {
            viewModel.draftText.append(snippet)
        } else {
            viewModel.draftText.append(" \(snippet)")
        }
        viewModel.composerFocusToken += 1
    }

    private func applyModelSelection(_ selection: ModelSelection) {
        viewModel.selectedModelSelection = selection
        viewModel.onUpdateModelSelection?(thread?.id, selection)
    }

    private func mergedModels(
        for instance: ProviderInstanceConfig,
        baseModels: [ProviderModelDescriptor],
        selectedModelID: String?
    ) -> [ProviderModelDescriptor] {
        var result = baseModels
        var existingIDs = Set(baseModels.map(\.id))
        for rawCustom in instance.customModelIDs {
            let trimmed = rawCustom.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, existingIDs.insert(trimmed).inserted else { continue }
            result.append(ProviderModelDescriptor(
                id: trimmed,
                name: trimmed,
                provider: instance.kind,
                supportedReasoningEfforts: []
            ))
        }
        return AgentModelDisplayHelpers.baseModels(from: result, selectedModelID: selectedModelID)
    }

    private func runtimeModeLabel(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled: return L("No Tools", "禁用工具")
        case .readOnly: return L("Read Only", "只读")
        case .approvalRequired: return L("Ask Approvals", "需审批")
        case .autoAcceptEdits: return L("Auto-Edit", "自动编辑")
        case .fullAccess: return L("Full Access", "完全访问")
        }
    }

    private func runtimeModeSymbol(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled: return "nosign"
        case .readOnly: return "eye"
        case .approvalRequired: return "hand.raised"
        case .autoAcceptEdits: return "pencil.and.outline"
        case .fullAccess: return "shield.lefthalf.filled"
        }
    }
}

// MARK: - Side Chat Split Drawer (Item 10)

/// Independent contextual side-chat drawer allowing focused follow-up Q&A and 1-click Bring Back to main thread.
struct AgentSideChatDrawer: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let sideThread: AgentThreadRecord
    let isCompact: Bool
    @Binding var isCollapsed: Bool
    var isStandaloneIsland: Bool = false

    @State private var sideDraftText = ""
    @State private var sidePendingAttachments: [ChatAttachment] = []
    @State private var sideFocusToken = 0
    @State private var sideComposerFocused = false
    @State private var isSideDropTargeted = false

    var body: some View {
        let excerpt = (sideThread.sideChatSourceQuote ?? sideThread.title)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if isCompact {
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            isCollapsed.toggle()
                        }
                    } label: {
                        Image(systemName: isCollapsed ? "chevron.up" : "chevron.down")
                            .font(.ui(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.difText2)
                    }
                    .buttonStyle(.plain)
                }

                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difAccent)

                Text(L("Side Chat · \(excerpt)", "旁聊 · \(excerpt)"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(sideThread.sideChatSourceQuote ?? sideThread.title)

                Spacer(minLength: 4)

                Button {
                    viewModel.onBringBackSideChat?(sideThread.id)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.left.circle.fill")
                            .font(.ui(size: 10))
                        Text(L("Bring Back", "带回主对话"))
                            .font(.ui(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(21))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(sideThread.turns.isEmpty || sideThread.isRunning)
                .opacity((sideThread.turns.isEmpty || sideThread.isRunning) ? 0.5 : 1)
                .help(L("Package side-chat Q&A summary back into the main thread", "将旁聊问答结论打包带回主对话"))

                Button {
                    viewModel.activeSideChatThreadID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(20), height: UI.s(20))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Close Side Chat", "关闭旁聊"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(isStandaloneIsland ? Color.clear : Color.difPanel)

            if !isCompact || !isCollapsed {
                Rectangle().fill(Color.difHairline).frame(height: 1)

                AgentTimelineScrollView(
                    viewModel: viewModel,
                    thread: sideThread,
                    horizontalPadding: 11,
                    verticalPadding: 10,
                    emptyTitle: L("Focused Side Chat", "专注旁聊"),
                    emptyDetail: L(
                        "Ask follow-up questions about the quoted excerpt without polluting the main thread context.",
                        "围绕引用片段展开独立追问，不污染主对话上下文，完成后可一键带回。"
                    ),
                    onAskSelectionOverride: { quote in
                        let formatted = AgentTimelineScrollView.formatSelectionQuote(quote)
                        guard !formatted.isEmpty else { return }
                        if sideDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sideDraftText = formatted
                        } else {
                            sideDraftText += "\n\n" + formatted
                        }
                        sideFocusToken += 1
                    }
                )

                Rectangle().fill(Color.difHairline).frame(height: 1)

                sideComposerBar
            }
        }
        .background(isStandaloneIsland ? Color.clear : Color.difWindow)
    }

    private var sideComposerBar: some View {
        let trimmed = sideDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRunning = sideThread.isRunning
        let canSend = !trimmed.isEmpty || !sidePendingAttachments.isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            if !sidePendingAttachments.isEmpty {
                AgentComposerAttachmentStrip(
                    attachments: sidePendingAttachments,
                    onPreviewImage: { images, selectedID in
                        viewModel.presentImagePreview(images, selectedID: selectedID)
                    },
                    onRemove: { id in
                        sidePendingAttachments.removeAll { $0.id == id }
                    }
                )
            }

            HStack(alignment: .bottom, spacing: 6) {
                AlmaComposerEditor(
                    text: $sideDraftText,
                    placeholder: L("Ask in side chat…", "在旁聊中追问…"),
                    focusToken: sideFocusToken,
                    onSubmit: {
                        guard canSend else { return }
                        sendSideMessage()
                    },
                    onCancel: {},
                    onFocusChange: { sideComposerFocused = $0 },
                    onPasteAttachments: { outcome in
                        let items = outcome.attachments
                        guard !items.isEmpty else { return false }
                        sidePendingAttachments.append(contentsOf: items)
                        return outcome.shouldConsumePaste
                    }
                )
                .frame(minHeight: UI.s(32), maxHeight: UI.s(76))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isSideDropTargeted
                                ? Color.difAccent
                                : (sideComposerFocused ? Color.difAccent.opacity(0.65) : Color.difHairline),
                            lineWidth: isSideDropTargeted ? 1.5 : 1
                        )
                )

                if isRunning {
                    Button {
                        viewModel.onInterruptRun?(sideThread.id)
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.ui(size: 10))
                            .foregroundStyle(Color.difRemoved)
                            .frame(width: UI.s(26), height: UI.s(26))
                            .liquidGlassControl(.destructive, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        sendSideMessage()
                    } label: {
                        Image(systemName: "paperplane.fill")
                            .font(.ui(size: 10))
                            .foregroundStyle(canSend ? Color.difAccent : Color.difText3)
                            .frame(width: UI.s(26), height: UI.s(26))
                            .liquidGlassControl(canSend ? .accent : .neutral, in: Capsule(), interactive: canSend)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .opacity(canSend ? 1 : 0.55)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .onDrop(of: [.fileURL, .image, .png, .tiff], isTargeted: $isSideDropTargeted) { providers in
            AgentAttachmentImageStore.loadDroppedAttachments(from: providers) { dropped in
                sidePendingAttachments.append(contentsOf: dropped)
            }
        }
    }

    private func sendSideMessage() {
        let text = sideDraftText
        let attachments = sidePendingAttachments
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        sideDraftText = ""
        sidePendingAttachments = []
        viewModel.onSendMessage?(
            sideThread.id,
            text,
            attachments,
            sideThread.isRunning ? .steerActive : .startImmediately
        )
    }
}

// MARK: - Quick Insert Popover

private struct QuickInsertPopover: View {
    let title: String
    @Binding var query: String
    let items: [(id: String, display: String)]
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText)

            TextField(L("Filter…", "筛选…"), text: $query)
                .textFieldStyle(.plain)
                .font(.ui(size: 11.5))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.difChip))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if items.isEmpty {
                        Text(L("No matches", "无匹配项"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(items, id: \.id) { item in
                            Button {
                                onSelect(item.id)
                            } label: {
                                Text(item.display)
                                    .font(.code(11))
                                    .foregroundStyle(Color.difText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.difPanel))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(12)
        .frame(width: 300)
    }
}

// MARK: - IME-Safe NSTextView Composer

/// Multi-line composer matching `AgentFollowUpEditor` so `AppDelegate` responder and `hasMarkedText()` guards work natively.
struct AlmaComposerEditor: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var focusToken: Int
    var onSubmit: () -> Void
    var onCancel: () -> Void
    var onFocusChange: (Bool) -> Void
    var onPasteAttachments: ((AgentAttachmentImageStore.ClipboardPasteOutcome) -> Bool)? = nil

    final class TextView: NSTextView {
        var placeholder = "" { didSet { needsDisplay = true } }
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?
        var onFocusChange: ((Bool) -> Void)?
        var onPasteAttachments: ((AgentAttachmentImageStore.ClipboardPasteOutcome) -> Bool)?

        override func paste(_ sender: Any?) {
            let outcome = AgentAttachmentImageStore.extractPasteboardAttachments(from: .general)
            if !outcome.attachments.isEmpty {
                let consumed = onPasteAttachments?(outcome) ?? outcome.shouldConsumePaste
                if consumed { return }
            }
            super.paste(sender)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            if AgentAttachmentImageStore.canExtractAttachments(from: sender.draggingPasteboard) {
                return .copy
            }
            return super.draggingEntered(sender)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            let outcome = AgentAttachmentImageStore.extractPasteboardAttachments(from: sender.draggingPasteboard)
            guard !outcome.attachments.isEmpty, let onPasteAttachments else {
                return super.performDragOperation(sender)
            }
            _ = onPasteAttachments(outcome)
            return true
        }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (event.keyCode == 36 || event.keyCode == 76) && !hasMarkedText() {
                if flags.contains(.shift) {
                    super.keyDown(with: event)
                } else {
                    onSubmit?()
                }
                return
            }
            if event.keyCode == 53 && !hasMarkedText() {
                onCancel?()
                return
            }
            super.keyDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !hasMarkedText() else { return }
            let origin = NSPoint(
                x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 5),
                y: textContainerOrigin.y
            )
            (placeholder as NSString).draw(at: origin, withAttributes: [
                .font: font ?? NSFont.systemFont(ofSize: 12 * UI.scale),
                .foregroundColor: Palette.textTertiary,
            ])
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { onFocusChange?(true) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted {
                onFocusChange?(false)
                needsDisplay = true
            }
            return accepted
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaComposerEditor
        var lastToken = Int.min

        init(_ parent: AlmaComposerEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            if !view.hasMarkedText(), parent.text != view.string {
                parent.text = view.string
            }
            view.needsDisplay = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let view = TextView()
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = NSSize(width: 2, height: 3)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.registerForDraggedTypes([.fileURL, .png, .tiff])
        scroll.documentView = view
        configure(view)
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TextView else { return }
        context.coordinator.parent = self
        if !view.hasMarkedText() {
            configure(view)
            if view.string != text { view.string = text }
        }
        if context.coordinator.lastToken != focusToken {
            context.coordinator.lastToken = focusToken
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
            }
        }
    }

    private func configure(_ view: TextView) {
        let font = NSFont.systemFont(ofSize: 12 * UI.scale)
        if view.font != font { view.font = font }
        view.textColor = Palette.textPrimary
        view.insertionPointColor = Palette.accent
        view.typingAttributes = [.font: font, .foregroundColor: Palette.textPrimary]
        view.placeholder = placeholder
        view.onSubmit = onSubmit
        view.onCancel = onCancel
        view.onFocusChange = onFocusChange
        view.onPasteAttachments = onPasteAttachments
    }
}

// MARK: - Connect & Pairing Sheet

/// Modal sheet displaying T3 Connect QR pairing, endpoints, paired DPoP devices, Relay, and Direct Notify channels.
struct ConnectPairingSheet: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedChannel: DirectNotifyChannel = .bark

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("T3 Connect & Mobile Notifications", "T3 Connect 与移动端通知"))
                    .font(.ui(size: 13.5, weight: .semibold))
                Spacer()
                Toggle(isOn: Binding(
                    get: { viewModel.isConnectRunning },
                    set: { viewModel.onToggleConnectServer?($0) }
                )) {
                    Text(viewModel.isConnectRunning ? L("Server Active", "服务运行中") : L("Server Off", "服务已关闭"))
                        .font(.ui(size: 11.5, weight: .medium))
                }
                .toggleStyle(.switch)

                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(14)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    pairingCard
                    endpointsSection
                    pairedDevicesSection
                    relaySection
                    directNotifySection
                }
                .padding(16)
            }
        }
        .frame(width: 620, height: 640)
        .background(Color.difWindow)
    }

    private var pairingCard: some View {
        HStack(alignment: .top, spacing: 16) {
            Group {
                if let qr = viewModel.connectQRInfo, let image = makeQRImage(from: qr.pairingURL, size: 150) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 140, height: 140)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white))
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "qrcode")
                            .font(.ui(size: 32, weight: .light))
                            .foregroundStyle(Color.difText3)
                        Text(L("No active QR", "暂无配对二维码"))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                    }
                    .frame(width: 156, height: 156)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.difPanel))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: L("Pairing Code", "配对码"))
                if let qr = viewModel.connectQRInfo {
                    HStack(spacing: 8) {
                        Text(qr.pairingCode)
                            .font(.code(16, weight: .bold))
                            .foregroundStyle(Color.difText)
                            .textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(qr.pairingCode, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText2)
                        }
                        .buttonStyle(.plain)
                    }
                    Text(L("Expires \(qr.expiresAt.formatted(date: .omitted, time: .shortened))",
                           "有效期至 \(qr.expiresAt.formatted(date: .omitted, time: .shortened))"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                } else {
                    Text(L("Generate an ephemeral pairing QR & 12-character code to link T3 Mobile or Web.",
                           "生成一次性配对二维码和 12 位配对码以连接 T3 Mobile / Web。"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText2)
                }

                Button {
                    viewModel.onGeneratePairingQR?()
                } label: {
                    Label(L("Generate Pairing QR", "生成配对二维码"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 11)
                        .frame(height: UI.s(26))
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.difHairline, lineWidth: 1))
    }

    private var endpointsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: L("Reachable Endpoints (LAN / Tailscale / Relay)", "可达端点 (LAN / Tailscale / Relay)"))
            let endpoints = viewModel.connectQRInfo?.endpoints ?? viewModel.connectEndpoints
            if endpoints.isEmpty {
                Text(L("No active Connect endpoints advertised yet.", "尚未广播任何 Connect 端点。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(endpoints) { endpoint in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(endpoint.isReachable ? Color.difAdded : Color.difText3)
                            .frame(width: 6.5, height: 6.5)
                        Text(endpoint.label)
                            .font(.ui(size: 11.5, weight: .semibold))
                        Text(endpoint.kind.uppercased())
                            .font(.code(9.5, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                        Text(endpoint.wsURL.absoluteString)
                            .font(.code(10.5))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(endpoint.wsURL.absoluteString, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difText2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.difPanel))
                }
            }
        }
    }

    private var pairedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: L("Paired Devices", "已配对设备"))
            if viewModel.pairedDevices.isEmpty {
                Text(L("No mobile or web clients paired yet.", "暂无已配对的移动端或 Web 客户端。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(viewModel.pairedDevices) { device in
                    HStack(spacing: 8) {
                        Image(systemName: device.platform.lowercased().contains("ios") ? "iphone" : "desktopcomputer")
                            .font(.ui(size: 12))
                            .foregroundStyle(Color.difAccent)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(device.deviceName)
                                    .font(.ui(size: 12, weight: .semibold))
                                Text(device.verificationCode)
                                    .font(.code(10.5, weight: .bold))
                                    .foregroundStyle(Color.difAccent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.difSelection.opacity(0.6)))
                            }
                            Text("\(device.platform) · \(device.proofKeyThumbprint.prefix(12))")
                                .font(.code(10))
                                .foregroundStyle(Color.difText3)
                        }
                        Spacer()
                        if !device.isApproved {
                            Button {
                                viewModel.onApproveDevice?(device.id, true)
                            } label: {
                                Text(L("Approve", "批准"))
                                    .font(.ui(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.difAdded)
                                    .padding(.horizontal, 9)
                                    .frame(height: UI.s(22))
                                    .liquidGlassControl(.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(L("Approved", "已批准"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difAdded)
                        }

                        Button {
                            viewModel.onRevokeDevice?(device.id)
                        } label: {
                            Text(L("Revoke", "撤销"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difRemoved)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.destructive, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.difHairline, lineWidth: 0.75))
                }
            }
        }
    }

    private var relaySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: L("Relay & Tunnel", "Relay 中继与隧道"))
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L("Enable Relay / Remote Tunnel", "启用 Relay / 远程隧道"), isOn: $viewModel.relayConfig.isEnabled)
                    .font(.ui(size: 11.5))
                TextField(
                    L("Relay URL (e.g. https://relay.t3.codes)", "Relay 地址（例如 https://relay.t3.codes）"),
                    text: Binding(
                        get: { viewModel.relayConfig.relayURL ?? "" },
                        set: { viewModel.relayConfig.relayURL = $0.isEmpty ? nil : $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.code(11))

                HStack(spacing: 14) {
                    Toggle(L("Publish-only", "仅发布"), isOn: $viewModel.relayConfig.publishOnly)
                    Toggle(L("Use cloudflared", "使用 cloudflared"), isOn: $viewModel.relayConfig.useCloudflared)
                    Spacer()
                    Button {
                        viewModel.onUpdateRelayConfig?(viewModel.relayConfig)
                    } label: {
                        Text(L("Save Relay", "保存 Relay"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .font(.ui(size: 11))
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
        }
    }

    private var directNotifySection: some View {
        let index = viewModel.directNotifyConfigs.firstIndex(where: { $0.channel == selectedChannel })
        return VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: L("Direct Push Notifications (Zero-Account)", "直连推送通知（免账号）"))

            GlassTextSegmentedPicker(
                options: DirectNotifyChannel.allCases.map { ($0, $0.rawValue.capitalized) },
                selection: $selectedChannel,
                fontSize: 11,
                verticalPadding: 4
            )

            if let index {
                let configBinding = $viewModel.directNotifyConfigs[index]
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L("Enabled", "启用"), isOn: configBinding.isEnabled)
                        .font(.ui(size: 11.5))

                    TextField(
                        L("Endpoint URL", "推送 Endpoint URL"),
                        text: configBinding.endpointURL
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))

                    HStack(spacing: 8) {
                        TextField(
                            L("Topic / Device Key", "Topic / 设备 Key"),
                            text: Binding(
                                get: { viewModel.directNotifyConfigs[index].topicOrKey ?? "" },
                                set: { viewModel.directNotifyConfigs[index].topicOrKey = $0.isEmpty ? nil : $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))

                        SecureField(
                            L("Bearer / Auth Token (optional)", "认证 Token（可选）"),
                            text: Binding(
                                get: { viewModel.directNotifyConfigs[index].authToken ?? "" },
                                set: { viewModel.directNotifyConfigs[index].authToken = $0.isEmpty ? nil : $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                    }

                    HStack(spacing: 12) {
                        Toggle(L("Completion", "完成"), isOn: configBinding.notifyOnCompletion)
                        Toggle(L("Failure", "失败"), isOn: configBinding.notifyOnFailure)
                        Toggle(L("Approval", "待审批"), isOn: configBinding.notifyOnApproval)
                        Spacer()
                        Button {
                            viewModel.onTestDirectNotify?(viewModel.directNotifyConfigs[index])
                        } label: {
                            Text(L("Test", "测试"))
                                .font(.ui(size: 11, weight: .medium))
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(23))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            viewModel.onSaveDirectNotifyConfig?(viewModel.directNotifyConfigs[index])
                        } label: {
                            Text(L("Save", "保存"))
                                .font(.ui(size: 11, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(23))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .font(.ui(size: 11))
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
            }
        }
    }

    private func makeQRImage(from text: String, size: CGFloat) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, floor(size / max(1, output.extent.width)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

// MARK: - Schedules, Skills, Personas & TCC Sheet

/// Modal sheet for creating/running scheduled tasks, browsing local & built-in skills, previewing personas, and inspecting macOS TCC permissions.
struct SchedulesAndSkillsSheet: View {
    enum Tab: String, CaseIterable, Hashable {
        case schedules
        case skills
        case personas
        case permissions
    }

    @Bindable var viewModel: AgentWorkspaceViewModel
    let initialTab: Tab
    @Environment(\.dismiss) private var dismiss

    @State private var activeTab: Tab
    @State private var skillQuery = ""
    @State private var expandedSkillID: String?
    @State private var personaQuery = ""
    @State private var expandedPersonaID: String?

    // New schedule draft fields
    @State private var newName = ""
    @State private var newKind: ScheduleKind = .interval
    @State private var newIntervalMinutes = "30"
    @State private var newFixedHHMM = "09:00"
    @State private var newOnceDate = Date().addingTimeInterval(3600)
    @State private var newCronExpr = "0 9 * * 1-5"
    @State private var newThreadMode: ScheduleThreadMode = .newThread
    @State private var newRuntimeMode: RuntimeMode = .readOnly
    @State private var newIsHeartbeat = false
    @State private var newPrompt = ""

    init(viewModel: AgentWorkspaceViewModel, initialTab: Tab = .schedules) {
        self.viewModel = viewModel
        self.initialTab = initialTab
        _activeTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Automation, Skills, Personas & Permissions", "定时任务、Skills、人设与系统权限"))
                    .font(.ui(size: 13.5, weight: .semibold))
                    .lineLimit(1)

                Spacer()

                GlassTextSegmentedPicker(
                    options: [
                        (.schedules, L("Schedules", "定时任务")),
                        (.skills, L("Skills", "Skills")),
                        (.personas, L("Personas", "人设 (Personas)")),
                        (.permissions, L("Permissions", "权限")),
                    ],
                    selection: $activeTab,
                    equalWidth: false,
                    fontSize: 11,
                    horizontalPadding: 9,
                    verticalPadding: 4
                )

                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(14)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                Group {
                    switch activeTab {
                    case .schedules: schedulesTab
                    case .skills: skillsTab
                    case .personas: personasTab
                    case .permissions: permissionsTab
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 700, height: 640)
        .background(Color.difWindow)
    }

    // MARK: Schedules Tab

    private var schedulesTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionLabel(text: L("Create Scheduled Task", "新建定时任务"))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField(L("Task name", "任务名称"), text: $newName)
                        .textFieldStyle(.roundedBorder)
                        .font(.ui(size: 11.5))

                    Picker("", selection: $newKind) {
                        Text(L("Interval", "间隔")).tag(ScheduleKind.interval)
                        Text(L("Fixed Time", "每日定时")).tag(ScheduleKind.fixedTime)
                        Text(L("Once", "单次")).tag(ScheduleKind.once)
                        Text(L("Cron", "Cron")).tag(ScheduleKind.cron)
                    }
                    .frame(width: 120)
                }

                HStack(spacing: 8) {
                    switch newKind {
                    case .interval:
                        TextField(L("Minutes", "分钟"), text: $newIntervalMinutes)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                            .frame(width: 90)
                        Text(L("minutes", "分钟一次"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText2)
                    case .fixedTime:
                        TextField("HH:mm", text: $newFixedHHMM)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                            .frame(width: 90)
                    case .once:
                        DatePicker("", selection: $newOnceDate)
                            .labelsHidden()
                    case .cron:
                        TextField("0 9 * * 1-5", text: $newCronExpr)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                    }

                    Spacer()

                    Picker(L("Thread", "会话"), selection: $newThreadMode) {
                        Text(L("New Thread", "新建会话")).tag(ScheduleThreadMode.newThread)
                        Text(L("Continue", "继续会话")).tag(ScheduleThreadMode.continueThread)
                        Text(L("Fresh Session", "全新 Session")).tag(ScheduleThreadMode.freshSession)
                    }
                    .frame(width: 135)

                    Picker(L("Mode", "权限"), selection: $newRuntimeMode) {
                        Text(L("Read Only", "只读")).tag(RuntimeMode.readOnly)
                        Text(L("Approvals", "需审批")).tag(RuntimeMode.approvalRequired)
                        Text(L("Auto-Edit", "自动编辑")).tag(RuntimeMode.autoAcceptEdits)
                    }
                    .frame(width: 120)
                }

                TextField(L("Agent prompt or heartbeat instruction…", "输入定期执行的 Agent 指令…"), text: $newPrompt)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 11.5))

                HStack {
                    Toggle(L("Heartbeat (skip notify on HEARTBEAT_OK)", "Heartbeat（返回 HEARTBEAT_OK 时静默）"), isOn: $newIsHeartbeat)
                        .font(.ui(size: 11))
                    Spacer()
                    Button {
                        createScheduledTask()
                    } label: {
                        Label(L("Add Schedule", "添加任务"), systemImage: "plus")
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 11)
                            .frame(height: UI.s(25))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || newPrompt.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.difHairline, lineWidth: 1))

            SectionLabel(text: L("Configured Tasks (\(viewModel.scheduledTasks.count))", "已配置任务 (\(viewModel.scheduledTasks.count))"))
            if viewModel.scheduledTasks.isEmpty {
                Text(L("No scheduled tasks configured yet.", "暂无定时任务。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(viewModel.scheduledTasks) { task in
                    HStack(alignment: .top, spacing: 10) {
                        Toggle("", isOn: Binding(
                            get: { task.isEnabled },
                            set: { viewModel.onToggleScheduledTask?(task.id, $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(task.name)
                                    .font(.ui(size: 12, weight: .semibold))
                                Text(task.kind.rawValue)
                                    .font(.code(9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.difChip))
                                if task.isHeartbeat {
                                    Text("HEARTBEAT")
                                        .font(.code(9))
                                        .foregroundStyle(Color.difAccent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                                }
                            }
                            Text(task.prompt)
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText2)
                                .lineLimit(2)
                            HStack(spacing: 10) {
                                if let next = task.nextRunAt {
                                    Text(L("Next: \(next.formatted(date: .abbreviated, time: .shortened))",
                                           "下次: \(next.formatted(date: .abbreviated, time: .shortened))"))
                                }
                                if let status = task.lastStatus {
                                    Text(L("Last: \(status)", "上次: \(status)"))
                                }
                            }
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText3)
                        }

                        Spacer()

                        Button {
                            viewModel.onStartTask?(task)
                        } label: {
                            Label(L("Run Now", "立即执行"), systemImage: "play.fill")
                                .font(.ui(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            viewModel.onDeleteScheduledTask?(task.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difRemoved)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.difHairline, lineWidth: 0.75))
                }
            }
        }
    }

    private func createScheduledTask() {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = newPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else { return }

        let intervalSec = (Int(newIntervalMinutes) ?? 30) * 60
        let record = ScheduledTaskRecord(
            name: trimmedName,
            kind: newKind,
            intervalSeconds: newKind == .interval ? max(60, intervalSec) : nil,
            fixedTimeHHMM: newKind == .fixedTime ? newFixedHHMM : nil,
            onceAt: newKind == .once ? newOnceDate : nil,
            cronExpression: newKind == .cron ? newCronExpr : nil,
            threadMode: newThreadMode,
            repoRootPath: viewModel.activeRepoOrWorktreeRoot,
            prompt: trimmedPrompt,
            modelSelection: viewModel.selectedModelSelection,
            runtimeMode: newRuntimeMode,
            isHeartbeat: newIsHeartbeat
        )
        viewModel.onSaveScheduledTask?(record)
        newName = ""
        newPrompt = ""
    }

    // MARK: Skills Tab

    private var skillsTab: some View {
        let filtered = viewModel.discoveredSkills.filter {
            skillQuery.isEmpty
                || $0.name.localizedCaseInsensitiveContains(skillQuery)
                || $0.description.localizedCaseInsensitiveContains(skillQuery)
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField(L("Search discovered & built-in skills…", "搜索本地及内置 Skills…"), text: $skillQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 11.5))

                Button {
                    viewModel.onReloadSkills?()
                } label: {
                    Label(L("Reload", "重新扫描"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if filtered.isEmpty {
                Text(L("No skills discovered.", "未发现匹配的 Skill。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(filtered) { skill in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { skill.isEnabled },
                                set: { viewModel.onToggleSkillEnabled?(skill.id, $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("/\(skill.name)")
                                        .font(.code(11.5, weight: .semibold))
                                        .foregroundStyle(Color.difText)
                                    Text(skill.source.rawValue)
                                        .font(.code(9.5))
                                        .foregroundStyle(Color.difText2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difChip))
                                }
                                Text(skill.description)
                                    .font(.ui(size: 11))
                                    .foregroundStyle(Color.difText2)
                                    .lineLimit(2)
                            }

                            Spacer()

                            Button {
                                expandedSkillID = expandedSkillID == skill.id ? nil : skill.id
                            } label: {
                                Image(systemName: expandedSkillID == skill.id ? "chevron.down" : "chevron.right")
                                    .font(.ui(size: 10, weight: .bold))
                                    .foregroundStyle(Color.difText3)
                            }
                            .buttonStyle(.plain)
                        }

                        if expandedSkillID == skill.id, let body = skill.bodyMarkdown, !body.isEmpty {
                            AlmaMarkdownView(markdown: body, fontSize: 11.5)
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.difWindow.opacity(0.8)))
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.difHairline, lineWidth: 0.75))
                }
            }
        }
    }

    // MARK: Personas Tab (Item 6)

    private var personasTab: some View {
        let activePersonaID = viewModel.selectedThread?.personaID ?? viewModel.selectedPersonaID ?? viewModel.activePersona?.id
        let filtered = viewModel.availablePersonas.filter {
            personaQuery.isEmpty
                || $0.name.localizedCaseInsensitiveContains(personaQuery)
                || $0.summary.localizedCaseInsensitiveContains(personaQuery)
                || $0.promptMarkdown.localizedCaseInsensitiveContains(personaQuery)
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField(L("Search built-in & custom .md personas…", "搜索内置及自定义 .md 人设…"), text: $personaQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 11.5))

                Button {
                    viewModel.onReloadSkills?()
                } label: {
                    Label(L("Reload", "重新扫描"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if filtered.isEmpty {
                Text(L("No personas discovered.", "未发现匹配的人设。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(filtered) { persona in
                    let isActive = activePersonaID == persona.id
                    let isExpanded = expandedPersonaID == persona.id || filtered.count == 1
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: isActive ? "person.crop.circle.fill" : "person.crop.circle")
                                .font(.ui(size: 16))
                                .foregroundStyle(isActive ? Color.difAccent : Color.difText2)
                                .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(persona.name)
                                        .font(.ui(size: 12.5, weight: .semibold))
                                        .foregroundStyle(Color.difText)
                                    if persona.isDefault {
                                        Text(L("DEFAULT", "默认"))
                                            .font(.code(9, weight: .bold))
                                            .foregroundStyle(Color.difAccent)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                                    }
                                    Text(persona.source.rawValue)
                                        .font(.code(9.5))
                                        .foregroundStyle(Color.difText2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difChip))
                                }

                                if !persona.summary.isEmpty {
                                    Text(persona.summary)
                                        .font(.ui(size: 11))
                                        .foregroundStyle(Color.difText2)
                                }

                                if !persona.filePath.isEmpty {
                                    Text(persona.filePath)
                                        .font(.code(9.5))
                                        .foregroundStyle(Color.difText3)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer()

                            Button {
                                viewModel.selectedPersonaID = persona.id
                                viewModel.onSetThreadPersona?(viewModel.selectedThread?.id, persona.id)
                            } label: {
                                Text(isActive ? L("Active", "当前使用") : L("Use Persona", "启用此人设"))
                                    .font(.ui(size: 10.5, weight: .semibold))
                                    .foregroundStyle(isActive ? Color.difAdded : Color.difAccent)
                                    .padding(.horizontal, 9)
                                    .frame(height: UI.s(22))
                                    .liquidGlassControl(isActive ? .neutral : .accent, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                expandedPersonaID = expandedPersonaID == persona.id ? nil : persona.id
                            } label: {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.ui(size: 10, weight: .bold))
                                    .foregroundStyle(Color.difText3)
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                        }

                        if isExpanded && !persona.promptMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            AlmaMarkdownView(markdown: persona.promptMarkdown, fontSize: 11.5)
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.difWindow.opacity(0.85)))
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(isActive ? Color.difAccent.opacity(0.45) : Color.difHairline, lineWidth: isActive ? 1 : 0.75)
                    )
                }
            }
        }
    }

    // MARK: Permissions Tab

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionLabel(text: L("macOS TCC & System Permissions", "macOS TCC 与系统权限"))
                Spacer()
                Button {
                    viewModel.onRefreshTCCPermissions?()
                } label: {
                    Label(L("Refresh", "刷新"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            tccRow(
                id: "screenRecording",
                symbol: "camera.viewfinder",
                title: L("Screen Recording", "屏幕录制"),
                detail: L("Needed for region screenshots & computer-use visual context.", "用于区域截图与屏幕视觉上下文捕获。"),
                state: viewModel.tccPermissions.screenRecording
            )
            tccRow(
                id: "accessibility",
                symbol: "accessibility",
                title: L("Accessibility", "辅助功能"),
                detail: L("Allows optional UI automation skills to inspect active windows.", "允许 UI 自动化技能检查当前窗口。"),
                state: viewModel.tccPermissions.accessibility
            )
            tccRow(
                id: "notifications",
                symbol: "bell.badge",
                title: L("Notifications", "系统通知"),
                detail: L("Alerts when long-running turns finish or wait for approval.", "长耗时任务完成或等待审批时发送桌面通知。"),
                state: viewModel.tccPermissions.notifications
            )
            tccRow(
                id: "localNetwork",
                symbol: "wifi",
                title: L("Local Network", "本地网络"),
                detail: L("Used by T3 Connect LAN/Tailscale listener for mobile pairing.", "供 T3 Connect 局域网/Tailscale 移动端配对使用。"),
                state: viewModel.tccPermissions.localNetwork
            )
        }
    }

    private func tccRow(
        id: String,
        symbol: String,
        title: String,
        detail: String,
        state: MacTCCPermissionStatus.State
    ) -> some View {
        let (label, color): (String, Color) = switch state {
        case .granted: (L("Granted", "已授权"), .difAdded)
        case .denied: (L("Denied", "已拒绝"), .difRemoved)
        case .notDetermined: (L("Not Determined", "未决定"), .orange)
        case .unavailable: (L("Unavailable", "不可用"), .difText3)
        }

        return HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.ui(size: 15))
                .foregroundStyle(Color.difAccent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.ui(size: 12, weight: .semibold))
                Text(detail)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText2)
            }
            Spacer()
            Text(label)
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(color.opacity(0.15)))

            Button {
                viewModel.onOpenTCCSettings?(id)
            } label: {
                Text(L("Settings…", "打开设置…"))
                    .font(.ui(size: 11, weight: .medium))
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }
}
