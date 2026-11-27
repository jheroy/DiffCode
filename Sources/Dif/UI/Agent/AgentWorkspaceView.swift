import AppKit
import CoreImage
import Observation
import SwiftUI

// MARK: - View Model

/// Decoupled observable state and action bridge for `AgentWorkspaceView`.
@MainActor
@Observable
final class AgentWorkspaceViewModel {
    // Thread & conversation state
    var threads: [AgentThreadRecord] = []
    var selectedThreadID: UUID?
    var includeArchivedThreads: Bool = false

    // Composer & provider controls
    var draftText: String = ""
    var pendingAttachments: [ChatAttachment] = []
    var composerFocusToken: Int = 0
    var connectSheetToken: Int = 0
    var schedulesSheetToken: Int = 0
    var availableProviders: [ProviderHealthStatus] = []
    var providerInstances: [ProviderInstanceConfig] = []
    var availableModels: [ProviderModelDescriptor] = []
    var selectedModelSelection: ModelSelection = ModelSelection()
    var selectedRuntimeMode: RuntimeMode = .approvalRequired
    var selectedInteractionMode: InteractionMode = .default

    // Workspace context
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
    var onSelectThread: ((UUID) -> Void)?
    var onCreateThread: ((AgentThreadOrigin) -> Void)?
    var onForkThread: ((UUID) -> Void)?
    var onPinThread: ((UUID, Bool) -> Void)?
    var onArchiveThread: ((UUID, Bool) -> Void)?
    var onDeleteThread: ((UUID) -> Void)?
    var onSendMessage: ((UUID, String, [ChatAttachment], MessageDispatchMode) -> Void)?
    var onInterruptRun: ((UUID) -> Void)?
    var onUpdateModelSelection: ((UUID?, ModelSelection) -> Void)?
    var onUpdateRuntimeMode: ((UUID?, RuntimeMode) -> Void)?
    var onUpdateInteractionMode: ((UUID?, InteractionMode) -> Void)?
    var onResolveRuntimeRequest: ((UUID, String, RuntimeRequestResolution) -> Void)?
    var onRollbackCheckpoint: ((UUID, UUID, Bool) -> Void)?

    // Queue management
    var onEditQueuedMessage: ((UUID, UUID, String) -> Void)?
    var onPromoteQueuedMessageToSteer: ((UUID, UUID) -> Void)?
    var onRemoveQueuedMessage: ((UUID, UUID) -> Void)?
    var onReorderQueuedMessage: ((UUID, UUID, Int) -> Void)?

    // Provider, attachment & workspace hooks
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
        let filtered = includeArchivedThreads ? threads : threads.filter { !$0.isArchived }
        return filtered.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var selectedThread: AgentThreadRecord? {
        if let selectedThreadID, let match = threads.first(where: { $0.id == selectedThreadID }) {
            return match
        }
        return visibleThreads.first
    }

    var activeRepoOrWorktreeRoot: String? {
        selectedThread?.worktreePath ?? selectedThread?.repoRootPath ?? activeWorktreePath ?? activeRepoRootPath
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

// MARK: - Main Workspace View

/// Persistent, compact Alma-inspired workspace pane for multi-turn agent threads, approvals, skills, schedules, and mobile connect.
struct AgentWorkspaceView: View {
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var showConnectSheet = false
    @State private var showSchedulesSkillsSheet = false
    @State private var showFileInserter = false
    @State private var showSkillInserter = false
    @State private var fileSearchQuery = ""
    @State private var skillSearchQuery = ""
    @State private var composerFocused = false
    @State private var isNearBottom = true
    @State private var scrollToBottomToken = 0
    @State private var editingQueuedID: UUID?
    @State private var editingQueuedText = ""

    private var thread: AgentThreadRecord? { viewModel.selectedThread }

    private var effectiveModelSelection: ModelSelection {
        thread?.modelSelection ?? viewModel.selectedModelSelection
    }

    private var effectiveRuntimeMode: RuntimeMode {
        thread?.runtimeMode ?? viewModel.selectedRuntimeMode
    }

    private var effectiveInteractionMode: InteractionMode {
        thread?.interactionMode ?? viewModel.selectedInteractionMode
    }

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
        VStack(spacing: 0) {
            threadHeaderBar
            Rectangle().fill(Color.difHairline).frame(height: 1)

            timelineArea

            if let thread, !thread.queuedMessages.isEmpty {
                Rectangle().fill(Color.difHairline).frame(height: 1)
                queuedMessagesStrip(for: thread)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)
            composerArea
        }
        .background(Color.difWindow)
        .sheet(isPresented: $showConnectSheet) {
            ConnectPairingSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showSchedulesSkillsSheet) {
            SchedulesAndSkillsSheet(viewModel: viewModel)
        }
        .onChange(of: viewModel.connectSheetToken) { _, _ in
            showConnectSheet = true
        }
        .onChange(of: viewModel.schedulesSheetToken) { _, _ in
            showSchedulesSkillsSheet = true
        }
    }

    // MARK: - Header & Thread Switcher

    private var threadHeaderBar: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(viewModel.visibleThreads) { item in
                    Button {
                        viewModel.selectedThreadID = item.id
                        viewModel.onSelectThread?(item.id)
                    } label: {
                        HStack {
                            if item.isPinned { Image(systemName: "pin.fill") }
                            Text(item.title)
                            if item.isRunning { Text("●") }
                            if item.id == thread?.id { Image(systemName: "checkmark") }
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
                HStack(spacing: 6) {
                    if thread?.isRunning == true {
                        AlmaWorkingDotGrid()
                    } else if thread?.hasUnread == true {
                        Circle()
                            .fill(Color.difAccent)
                            .frame(width: 6.5, height: 6.5)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                    }

                    Text(thread?.title ?? L("New Agent Thread", "新建 Agent 会话"))
                        .font(.ui(size: 12.5, weight: .semibold))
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
            .fixedSize(horizontal: false, vertical: true)

            if let branchLabel = activeContextPillLabel {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.ui(size: 9.5, weight: .semibold))
                    Text(branchLabel)
                        .font(.code(10))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 7)
                .frame(height: UI.s(22))
                .background(Capsule().fill(Color.difChip))
                .help(viewModel.activeRepoOrWorktreeRoot ?? branchLabel)
            }

            Spacer(minLength: 4)

            if let thread {
                Menu {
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
                        .font(.ui(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L("Thread Actions", "会话操作"))
            }

            Button {
                viewModel.onCreateThread?(.chat)
            } label: {
                Image(systemName: "plus")
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(24), height: UI.s(24))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("New Thread", "新建会话"))

            Button {
                showSchedulesSkillsSheet = true
            } label: {
                Image(systemName: "calendar.badge.clock")
                    .font(.ui(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(24), height: UI.s(24))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("Schedules, Skills & Permissions", "定时任务、Skills 与权限"))

            Button {
                showConnectSheet = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "qrcode")
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(viewModel.isConnectRunning ? Color.difAccent : Color.difText2)
                    if viewModel.isConnectRunning {
                        Circle()
                            .fill(Color.difAdded)
                            .frame(width: 5.5, height: 5.5)
                            .offset(x: 2, y: -2)
                    }
                }
                .frame(width: UI.s(24), height: UI.s(24))
                .liquidGlassControl(viewModel.isConnectRunning ? .accent : .neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L("T3 Connect Pairing & Notifications", "T3 Connect 配对与通知"))

            if let onClose = viewModel.onClosePanel {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10.5, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(22), height: UI.s(22))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Close Agent Pane", "关闭 Agent 面板"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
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

    // MARK: - Message Timeline

    private var timelineArea: some View {
        ZStack(alignment: .bottom) {
            if let thread, !thread.turns.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(Array(thread.turns.enumerated()), id: \.element.id) { index, turn in
                                AlmaThreadTurnView(
                                    turn: turn,
                                    turnNumber: index + 1,
                                    repoRootPath: viewModel.activeRepoOrWorktreeRoot,
                                    onOpenURL: viewModel.onOpenLink,
                                    onResolveRuntimeRequest: { reqID, resolution in
                                        viewModel.onResolveRuntimeRequest?(thread.id, reqID, resolution)
                                    },
                                    onRollback: { turnID, filesOnly in
                                        viewModel.onRollbackCheckpoint?(thread.id, turnID, filesOnly)
                                    }
                                )
                            }

                            Color.clear
                                .frame(height: 1)
                                .id("workspace-timeline-bottom")
                                .onAppear { isNearBottom = true }
                                .onDisappear { isNearBottom = false }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                    }
                    .onAppear {
                        proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                    }
                    .onChange(of: timelineFingerprint) { _, _ in
                        if isNearBottom {
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: scrollToBottomToken) { _, _ in
                        withAnimation(.snappy(duration: 0.2)) {
                            proxy.scrollTo("workspace-timeline-bottom", anchor: .bottom)
                        }
                    }
                }
            } else {
                EmptyListState(
                    symbol: "bubble.left.and.sparkles",
                    title: L("Ready to Assist", "准备就绪"),
                    detail: L(
                        "Ask about this diff, edit code in a worktree, or type @file / /skill to inject context.",
                        "可针对当前 diff 提问、在 worktree 中协同修改代码，或输入 @file / /skill 快速注入上下文。"
                    )
                )
            }

            if !isNearBottom && !(thread?.turns.isEmpty ?? true) {
                Button {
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
        }
    }

    // MARK: - Queued Message Strip

    private func queuedMessagesStrip(for thread: AgentThreadRecord) -> some View {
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
                        Text(item.text)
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

    // MARK: - IME-Safe Composer

    private var composerArea: some View {
        let trimmed = viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRunning = thread?.isRunning ?? false
        let canSend = !trimmed.isEmpty || !viewModel.pendingAttachments.isEmpty

        return VStack(alignment: .leading, spacing: 7) {
            if !viewModel.pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(viewModel.pendingAttachments) { item in
                            HStack(spacing: 4) {
                                Image(systemName: item.kind == .image ? "photo" : "doc.text")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                Text(item.name)
                                    .font(.code(10))
                                    .foregroundStyle(Color.difText)
                                    .lineLimit(1)
                                Button {
                                    viewModel.pendingAttachments.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.ui(size: 8.5, weight: .bold))
                                        .foregroundStyle(Color.difText3)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(Color.difChip))
                        }
                    }
                }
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
                onFocusChange: { composerFocused = $0 }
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
                    .strokeBorder(composerFocused ? Color.difAccent.opacity(0.65) : Color.difHairline, lineWidth: 1)
            )

            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        providerAndModelMenu
                        thinkingStrengthMenu
                        runtimeModeMenu
                        interactionModeToggle
                        fileInserterButton
                        skillInserterButton
                        attachmentButtons
                    }
                }

                Spacer(minLength: 4)

                actionButtons(isRunning: isRunning, canSend: canSend)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var providerAndModelMenu: some View {
        let sel = effectiveModelSelection
        let titleText: String = {
            if let modelID = sel.modelID,
               let desc = viewModel.availableModels.first(where: { $0.id == modelID }) {
                return "\(sel.provider.displayName) · \(desc.name)"
            }
            return sel.modelID.map { "\(sel.provider.displayName) · \($0)" } ?? sel.provider.displayName
        }()

        return Menu {
            Button {
                viewModel.onRefreshProviders?()
            } label: {
                Label(L("Refresh Providers & Models", "刷新 Provider 与模型"), systemImage: "arrow.clockwise")
            }
            Divider()

            ForEach(T3ProviderKind.allCases) { kind in
                let models = viewModel.availableModels.filter { $0.provider == kind }
                let health = viewModel.availableProviders.first(where: { $0.provider == kind })
                if models.isEmpty {
                    Button {
                        applyModelSelection(ModelSelection(provider: kind, modelID: nil))
                    } label: {
                        HStack {
                            Text(kind.displayName)
                            if let health, !health.isInstalled {
                                Text(L("(Not installed)", "(未安装)"))
                            }
                            if sel.provider == kind && sel.modelID == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                } else {
                    Menu(kind.displayName) {
                        ForEach(models) { model in
                            Button {
                                applyModelSelection(
                                    ModelSelection(
                                        provider: kind,
                                        instanceID: sel.instanceID,
                                        modelID: model.id,
                                        reasoningEffort: model.defaultReasoningEffort ?? sel.reasoningEffort,
                                        options: sel.options
                                    )
                                )
                            } label: {
                                HStack {
                                    Text(model.name)
                                    if sel.provider == kind && sel.modelID == model.id {
                                        Image(systemName: "checkmark")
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

    private var thinkingStrengthMenu: some View {
        let sel = effectiveModelSelection
        let descriptor = viewModel.activeModelDescriptor
        let thoughtOption = descriptor?.options.first(where: {
            let key = $0.id.lowercased()
            return key.contains("thought") || key.contains("reason")
        })

        let choices: [(value: String, label: String)] = {
            if let thoughtOption, !thoughtOption.choices.isEmpty {
                return thoughtOption.choices.map { ($0.value, $0.label) }
            }
            if let supported = descriptor?.supportedReasoningEfforts, !supported.isEmpty {
                return supported.map { ($0, $0.capitalized) }
            }
            return [
                ("low", L("Low", "低")),
                ("medium", L("Medium", "中")),
                ("high", L("High", "高")),
                ("xhigh", L("Max", "极高")),
            ]
        }()

        let currentValue: String = {
            if let optionID = thoughtOption?.id,
               let match = sel.options.first(where: { $0.optionID == optionID }) {
                return match.value
            }
            return sel.reasoningEffort ?? descriptor?.defaultReasoningEffort ?? "medium"
        }()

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
                        if currentValue == choice.value {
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
                Text(currentValue)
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

    private func dispatchComposerMessage(mode: MessageDispatchMode) {
        let message = viewModel.draftText
        let attachments = viewModel.pendingAttachments
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            return
        }
        let targetThreadID = thread?.id ?? UUID()
        viewModel.draftText = ""
        viewModel.pendingAttachments = []
        isNearBottom = true
        viewModel.onSendMessage?(targetThreadID, message, attachments, mode)
        scrollToBottomToken += 1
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

    final class TextView: NSTextView {
        var placeholder = "" { didSet { needsDisplay = true } }
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?
        var onFocusChange: ((Bool) -> Void)?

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

// MARK: - Schedules, Skills & TCC Sheet

/// Modal sheet for creating/running scheduled tasks, browsing local & built-in skills, and inspecting macOS TCC permissions.
struct SchedulesAndSkillsSheet: View {
    enum Tab: String, CaseIterable, Hashable {
        case schedules
        case skills
        case permissions
    }

    @Bindable var viewModel: AgentWorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var activeTab: Tab = .schedules
    @State private var skillQuery = ""
    @State private var expandedSkillID: String?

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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Automation, Skills & Permissions", "定时任务、Skills 与系统权限"))
                    .font(.ui(size: 13.5, weight: .semibold))

                Spacer()

                GlassTextSegmentedPicker(
                    options: [
                        (.schedules, L("Schedules", "定时任务")),
                        (.skills, L("Skills", "Skills")),
                        (.permissions, L("Permissions", "权限")),
                    ],
                    selection: $activeTab,
                    equalWidth: false,
                    fontSize: 11,
                    horizontalPadding: 10,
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
                    case .permissions: permissionsTab
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 660, height: 640)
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
