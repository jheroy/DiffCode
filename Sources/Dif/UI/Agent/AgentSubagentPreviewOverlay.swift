import AppKit
import SwiftUI

/// Target descriptor for the floating Liquid Glass subagent preview overlay.
struct AgentSubagentPreviewTarget: Identifiable, Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case session
        case result
    }

    let id: UUID
    var mode: Mode
    var parentThreadID: UUID?
    var subagentID: String
    var childThreadID: UUID?
    var childSessionID: String?
    var title: String
    var role: String?
    var agentType: String?
    var modelID: String?
    var status: AgentSubagentStatus
    var prompt: String?
    var resultText: String?
    var errorMessage: String?
    var usage: MessageTraceUsage?
    var durationMs: Int?
    var repoRootPath: String?
    var isCLISpawnedChild: Bool = false
    var providerLabel: String? = nil

    init(
        id: UUID = UUID(),
        mode: Mode,
        parentThreadID: UUID?,
        subagentID: String,
        childThreadID: UUID?,
        childSessionID: String?,
        title: String,
        role: String?,
        agentType: String?,
        modelID: String?,
        status: AgentSubagentStatus,
        prompt: String?,
        resultText: String?,
        errorMessage: String?,
        usage: MessageTraceUsage?,
        durationMs: Int?,
        repoRootPath: String?,
        isCLISpawnedChild: Bool = false,
        providerLabel: String? = nil
    ) {
        self.id = id
        self.mode = mode
        self.parentThreadID = parentThreadID
        self.subagentID = subagentID
        self.childThreadID = childThreadID
        self.childSessionID = childSessionID
        self.title = title
        self.role = role
        self.agentType = agentType
        self.modelID = modelID
        self.status = status
        self.prompt = prompt
        self.resultText = resultText
        self.errorMessage = errorMessage
        self.usage = usage
        self.durationMs = durationMs
        self.repoRootPath = repoRootPath
        self.isCLISpawnedChild = isCLISpawnedChild
        self.providerLabel = providerLabel
    }
}

/// Centered Liquid Glass modal overlay previewing either a subagent's full session timeline
/// (with a button to expand into full-page view) or its Markdown-rendered returned result.
struct AgentSubagentPreviewOverlay: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let target: AgentSubagentPreviewTarget
    let onDismiss: () -> Void
    let onOpenFullThread: (UUID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var copiedMarkdown = false
    @State private var keyController = ModalOverlayKeyController()

    private var parentThread: AgentThreadRecord? {
        guard let pid = target.parentThreadID else { return nil }
        return viewModel.threads.first(where: { $0.id == pid })
    }

    private var liveEntry: AgentThreadRecord.SubagentEntry? {
        parentThread?.subagentEntries.first(where: { $0.id == target.subagentID })
    }

    private var resolvedChildThreadID: UUID? {
        viewModel.resolveSubagentThreadID(
            parentThreadID: target.parentThreadID,
            subagentID: target.subagentID,
            childThreadID: liveEntry?.childThreadID ?? target.childThreadID
        )
    }

    private var liveChildThread: AgentThreadRecord? {
        guard let tid = resolvedChildThreadID else { return nil }
        return viewModel.threads.first(where: { $0.id == tid })
    }

    private var liveTitle: String {
        let candidate = liveChildThread?.title ?? liveEntry?.title ?? target.title
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? target.title : trimmed
    }

    private var liveRoleOrType: String? {
        let role = (liveChildThread?.subagentMetadata?.role ?? liveEntry?.role ?? target.role)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let role, !role.isEmpty, role != liveTitle {
            return role
        }
        let type = (liveEntry?.agentType ?? target.agentType)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let type, !type.isEmpty, type != liveTitle {
            return type
        }
        return nil
    }

    private var liveModelID: String? {
        let model = (
            liveChildThread?.subagentMetadata?.modelID
                ?? liveChildThread?.modelSelection.modelID
                ?? liveEntry?.modelID
                ?? target.modelID
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (model?.isEmpty == false) ? model : nil
    }

    private var isCLIChild: Bool {
        target.isCLISpawnedChild || liveChildThread?.spawnedByThreadID != nil
    }

    private var liveProviderLabel: String? {
        if let provider = liveChildThread?.modelSelection.provider.rawValue {
            return provider
        }
        return target.providerLabel
    }

    private var liveStatus: AgentSubagentStatus {
        if let entryStatus = liveEntry?.status {
            return entryStatus
        }
        if let thread = liveChildThread {
            if let metaStatus = thread.subagentMetadata?.status {
                return metaStatus
            }
            if thread.isRunning { return .running }
            switch thread.turns.last?.status ?? thread.latestTurnStatus {
            case .running: return .running
            case .waitingApproval: return .waiting
            case .failed: return .failed
            case .cancelled: return .cancelled
            case .completed, .none: return .completed
            }
        }
        return target.status
    }

    private var liveUsage: MessageTraceUsage? {
        liveEntry?.usage ?? target.usage
    }

    private var liveDurationMs: Int? {
        liveEntry?.durationMs ?? liveUsage?.durationMs ?? target.durationMs
    }

    private var livePrompt: String? {
        let p = (liveEntry?.prompt ?? liveChildThread?.subagentMetadata?.prompt ?? target.prompt)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (p?.isEmpty == false) ? p : nil
    }

    private var liveResultText: String? {
        if let direct = (liveEntry?.resultText ?? target.resultText)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !direct.isEmpty {
            return direct
        }
        if let thread = liveChildThread {
            for turn in thread.turns.reversed() {
                let md = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
                if !md.isEmpty { return md }
                let structured = turn.items.reversed().compactMap { item -> String? in
                    if case .markdown(let text) = item.kind {
                        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                    return nil
                }.first
                if let structured { return structured }
            }
        }
        return nil
    }

    private var liveErrorMessage: String? {
        let err = (liveEntry?.errorMessage ?? target.errorMessage)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (err?.isEmpty == false) ? err : nil
    }

    private var resolvedRepoRootPath: String? {
        liveChildThread?.worktreePath
            ?? liveChildThread?.repoRootPath
            ?? parentThread?.worktreePath
            ?? parentThread?.repoRootPath
            ?? target.repoRootPath
            ?? viewModel.activeRepoOrWorktreeRoot
    }

    private var resultMarkdownContent: String {
        if liveStatus == .failed {
            if let err = liveErrorMessage, let res = liveResultText, res != err {
                return "\(err)\n\n---\n\n\(res)"
            }
            if let err = liveErrorMessage {
                return err
            }
        }
        if let res = liveResultText {
            return res
        }
        if let err = liveErrorMessage {
            return err
        }
        if let prompt = livePrompt {
            return prompt
        }
        return ""
    }

    private var liveActivity: AlmaSubagentLiveActivity {
        AlmaSubagentLiveActivity.resolve(status: liveStatus, childThread: liveChildThread)
    }

    private var statusColor: Color {
        switch liveStatus {
        case .pending, .running: return Color.indigo
        case .waiting: return Color.orange
        case .completed: return Color.difAdded
        case .failed: return Color.difRemoved
        case .cancelled: return Color.difText3
        }
    }

    private var statusLabel: String {
        switch liveStatus {
        case .pending: return L("Starting", "启动中")
        case .running: return L("Running", "运行中")
        case .waiting: return L("Waiting", "等待中")
        case .completed: return L("Completed", "已完成")
        case .failed: return L("Failed", "失败")
        case .cancelled: return L("Cancelled", "已取消")
        }
    }

    var body: some View {
        let dark = colorScheme == .dark
        let rimColor: Color = if isCLIChild {
            liveStatus.isActive
                ? Color.teal.opacity(dark ? 0.58 : 0.48)
                : Color.teal.opacity(dark ? 0.36 : 0.30)
        } else {
            liveStatus.isActive
                ? Color.indigo.opacity(dark ? 0.50 : 0.40)
                : (dark ? Color(NSColor(hex: 0x7A88E8, alpha: 0.34)) : Color(NSColor(hex: 0x5B6CE1, alpha: 0.28)))
        }

        GeometryReader { geo in
            let horizontalInset: CGFloat = geo.size.width < 560 ? 28 : 48
            let verticalInset: CGFloat = geo.size.height < 520 ? 28 : 48
            let maxAvailW = max(280, geo.size.width - horizontalInset)
            let maxAvailH = max(240, geo.size.height - verticalInset)
            let modalWidth: CGFloat = target.mode == .session
                ? min(maxAvailW, max(min(540, maxAvailW), min(880, geo.size.width * 0.86)))
                : min(maxAvailW, max(min(480, maxAvailW), min(760, geo.size.width * 0.78)))
            let modalHeight: CGFloat = target.mode == .session
                ? min(maxAvailH, max(min(400, maxAvailH), min(780, geo.size.height * 0.84)))
                : min(maxAvailH, max(min(320, maxAvailH), min(640, geo.size.height * 0.74)))

            ZStack {
                Color.black.opacity(dark ? 0.34 : 0.18)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onDismiss()
                    }

                VStack(spacing: 0) {
                    headerBar(dark: dark, compactHeader: modalWidth < 540)
                    Rectangle()
                        .fill(Color.difHairline.opacity(0.75))
                        .frame(height: 1)
                    bodyContent(modalWidth: modalWidth)
                }
                .frame(width: modalWidth, height: modalHeight)
                .popupPanel(cornerRadius: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [rimColor, rimColor.opacity(0.32)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                        .allowsHitTesting(false)
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(
            ModalOverlayKeyBridge(
                controller: keyController,
                resignTextViewFirstResponderOnAttach: true
            ) { event in
                handleKeyDown(event)
            }
        )
        .onChange(of: target.id) { _, _ in
            copiedMarkdown = false
        }
    }

    private func headerBar(dark: Bool, compactHeader: Bool) -> some View {
        HStack(spacing: 8) {
            if isCLIChild {
                HStack(spacing: 3.5) {
                    Image(systemName: "terminal.fill")
                        .font(.ui(size: 10, weight: .semibold))
                    Text("dif")
                        .font(.code(9.5, weight: .bold))
                }
                .foregroundStyle(Color.teal)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.teal.opacity(0.16)))
            }

            AlmaSubagentStatusIcon(
                status: liveStatus,
                liveActivity: liveActivity,
                size: 13
            )

            Text(liveTitle)
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if !compactHeader, isCLIChild, let prov = liveProviderLabel {
                badgePill(prov, tint: Color.teal)
            } else if !compactHeader, let role = liveRoleOrType {
                badgePill(role, tint: Color.indigo)
            }

            if !compactHeader, let model = liveModelID {
                badgePill(model, tint: isCLIChild ? Color.teal : Color.difAccent)
            }

            if !compactHeader, isCLIChild, let mode = liveChildThread?.runtimeMode {
                badgePill(mode.rawValue, tint: Color.difText2)
            }

            if target.mode == .result {
                badgePill(
                    liveStatus == .failed && liveErrorMessage != nil
                        ? L("Error Output", "错误输出")
                        : L("Result Preview", "返回结果"),
                    tint: liveStatus == .failed ? Color.difRemoved : Color.difAdded
                )
            }

            Spacer(minLength: 8)

            if !compactHeader, let tokens = liveUsage?.totalTokens ?? liveUsage?.effectiveUsedContextTokens, tokens > 0 {
                Text(formatCompactTokenCount(tokens))
                    .font(.code(10))
                    .foregroundStyle(Color.difText3)
            }

            if !compactHeader, let ms = liveDurationMs {
                Text(formatCompactDurationMs(ms))
                    .font(.code(10))
                    .foregroundStyle(Color.difText3)
            }

            if !compactHeader {
                Text(statusLabel)
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(statusColor.opacity(0.14)))
            }

            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    if target.mode == .session, let childID = resolvedChildThreadID {
                        Button {
                            onDismiss()
                            onOpenFullThread(childID)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.ui(size: 10, weight: .bold))
                                Text(L("Full View", "完整显示"))
                                    .font(.ui(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .difHelp(L("Switch to full subagent conversation page", "切换到完整显示的 Subagent 会话页面"))
                    }

                    if target.mode == .result, !resultMarkdownContent.isEmpty {
                        Button {
                            copyToPasteboard(resultMarkdownContent)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copiedMarkdown ? "checkmark" : "doc.on.doc")
                                    .font(.ui(size: 10, weight: .semibold))
                                Text(copiedMarkdown ? L("Copied", "已复制") : L("Copy", "复制"))
                                    .font(.ui(size: 11, weight: .medium))
                            }
                            .foregroundStyle(copiedMarkdown ? Color.difAdded : Color.difText)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .difHelp(L("Copy Markdown result", "复制返回的 Markdown 内容"))
                    }

                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.ui(size: 10.5, weight: .bold))
                            .foregroundStyle(Color.difText2)
                            .frame(width: UI.s(26), height: UI.s(26))
                            .liquidGlassControl(.neutral, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Close preview (Esc)", "关闭预览 (Esc)"))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            dark
                ? Color.white.opacity(0.035)
                : Color.white.opacity(0.28)
        )
    }

    @ViewBuilder
    private func bodyContent(modalWidth: CGFloat) -> some View {
        Group {
            switch target.mode {
            case .session:
                if let liveChildThread {
                    AgentTimelineScrollView(
                        viewModel: viewModel,
                        thread: liveChildThread,
                        containerWidth: modalWidth,
                        horizontalPadding: 16,
                        verticalPadding: 14,
                        bottomOverlayInset: 0,
                        emptyTitle: liveTitle,
                        emptyDetail: L(
                            "Subagent session has no messages yet.",
                            "该 Subagent 会话暂未产生对话消息。"
                        ),
                        ignoreChatWidthMax: true,
                        onAskSelectionOverride: { quote in
                            quoteIntoParentComposer(quote)
                        }
                    )
                } else {
                    fallbackSessionBody(modalWidth: modalWidth)
                }

            case .result:
                resultMarkdownBody(modalWidth: modalWidth)
            }
        }
        .environment(\.almaLiquidGlassEnabled, Settings.shared.agentContentLiquidGlass)
    }

    private func fallbackSessionBody(modalWidth: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
                if let prompt = livePrompt {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("Prompt", "任务指令"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                        AlmaMarkdownView(
                            markdown: prompt,
                            repoRootPath: resolvedRepoRootPath,
                            fontSize: 12.5,
                            onOpenURL: viewModel.onOpenLink
                        )
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .almaGlassWell(.thinkingBody, cornerRadius: 10)
                }

                if let err = liveErrorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.ui(size: 12))
                            .foregroundStyle(Color.difRemoved)
                        AlmaMarkdownView(
                            markdown: err,
                            repoRootPath: resolvedRepoRootPath,
                            fontSize: 12.5,
                            onOpenURL: viewModel.onOpenLink
                        )
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .almaGlassPanel(.toolError, cornerRadius: 10)
                }

                if let res = liveResultText {
                    AlmaMarkdownView(
                        markdown: res,
                        repoRootPath: resolvedRepoRootPath,
                        isStreaming: liveStatus.isActive,
                        enableMultiBlockSelection: true,
                        onOpenURL: viewModel.onOpenLink,
                        onAskSelection: { quote in
                            quoteIntoParentComposer(quote)
                        }
                    )
                } else if liveErrorMessage == nil {
                    HStack(spacing: 8) {
                        if liveStatus.isActive {
                            AlmaSubagentStatusIcon(
                                status: liveStatus,
                                liveActivity: liveActivity,
                                size: 16
                            )
                        }
                        Text(liveStatus.isActive
                            ? "\(liveActivity.detailDescription)…"
                            : L("No conversation content recorded yet.", "暂无可预览的会话内容。"))
                            .font(.ui(size: 12))
                            .foregroundStyle(Color.difText3)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.almaMarkdownMaxWidth, max(120, modalWidth - 36))
        }
        .almaSelectionPillHost()
    }

    private func resultMarkdownBody(modalWidth: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            let markdown = resultMarkdownContent
            VStack(alignment: .leading, spacing: 12) {
                if markdown.isEmpty {
                    EmptyListState(
                        symbol: "doc.text",
                        title: L("No Result Yet", "暂无返回结果"),
                        detail: liveStatus.isActive
                            ? L("Subagent is still working on this task.", "Subagent 仍在处理该任务，稍后会自动更新。")
                            : L("This subagent did not return text output.", "该 Subagent 未返回文本结果。")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    AlmaMarkdownView(
                        markdown: markdown,
                        repoRootPath: resolvedRepoRootPath,
                        isStreaming: liveStatus.isActive,
                        enableMultiBlockSelection: true,
                        onOpenURL: viewModel.onOpenLink,
                        onAskSelection: { quote in
                            quoteIntoParentComposer(quote)
                        }
                    )
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.almaMarkdownMaxWidth, max(120, modalWidth - 36))
        }
        .almaSelectionPillHost()
    }

    private func quoteIntoParentComposer(_ quote: String) {
        let formatted = AgentTimelineScrollView.formatSelectionQuote(quote)
        guard !formatted.isEmpty else { return }
        onDismiss()
        if viewModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            viewModel.draftText = formatted
        } else {
            viewModel.draftText += "\n\n" + formatted
        }
        viewModel.composerFocusToken += 1
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedMarkdown = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.4))
            copiedMarkdown = false
        }
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.code(9.5))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.14)))
            .lineLimit(1)
    }

    private func formatCompactTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM tok", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk tok", Double(count) / 1_000.0)
        }
        return "\(count) tok"
    }

    private func formatCompactDurationMs(_ ms: Int) -> String {
        if ms < 1_000 {
            return "\(ms)ms"
        }
        let secs = Double(ms) / 1_000.0
        if secs < 60 {
            return String(format: "%.1fs", secs)
        }
        let mins = Int(secs) / 60
        let rem = Int(secs) % 60
        return "\(mins)m\(rem)s"
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // Let the image lightbox above handle Esc first if open.
        if viewModel.activeImagePreview != nil {
            return false
        }
        let composing = (event.window?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        guard !composing else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, mods.isEmpty {
            onDismiss()
            return true
        }
        return false
    }
}
