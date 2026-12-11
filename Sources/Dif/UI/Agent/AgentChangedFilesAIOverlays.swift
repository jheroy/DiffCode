import AppKit
import SwiftUI

// MARK: - Per-Thread Changed Files AI Task State

/// Tracks background AI review, commit message generation, and one-click AI commit
/// operations scoped to the files modified in a specific Agent thread.
struct AgentChangedFilesAITaskState: Equatable {
    enum ReviewPhase: Equatable {
        case idle
        case running(startedAt: Date)
        case completed(
            markdown: String,
            fileURL: URL?,
            filePaths: [String],
            modelLabel: String?,
            promptName: String?,
            hunkCount: Int?,
            provider: String?,
            modelID: String?,
            finishedAt: Date
        )
        case failed(message: String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    enum CommitMessageConflictPolicy: Equatable, Sendable {
        case none
        case safeOnly
        case includeWhole
    }

    enum CommitMessagePhase: Equatable {
        case idle
        case running(startedAt: Date)
        case completed(
            message: String,
            filePaths: [String],
            partialBadgesByPath: [String: String] = [:],
            partialHelpByPath: [String: String] = [:],
            conflictPolicy: CommitMessageConflictPolicy = .none,
            plannedFingerprint: SessionHunkCommitPlanner.WorkingTreeFingerprint? = nil,
            finishedAt: Date
        )
        case failed(message: String)
    }

    enum AICommitPhase: Equatable {
        case idle
        case running(startedAt: Date)
        case failed(message: String)
    }

    var review: ReviewPhase = .idle
    /// Agent review conversation streaming the latest changed-files review (opened by the review badge / button).
    var reviewThreadID: UUID? = nil
    var commitMessage: CommitMessagePhase = .idle
    var aiCommit: AICommitPhase = .idle
    var isCommittingDraft: Bool = false
    /// Lightweight per-file hunk-commit preview status shown inside the changed-files popover.
    var hunkPreviewByPath: [String: SessionHunkCommitPlanner.FilePreviewStatus] = [:]

    var isIdle: Bool {
        review == .idle && commitMessage == .idle && aiCommit == .idle && !isCommittingDraft
    }
}

/// Identifies which changed-files AI result modal is currently presented over the Agent workspace.
enum AgentChangedFilesAIResultOverlayTarget: Identifiable, Equatable {
    case review(threadID: UUID)
    case commitMessage(threadID: UUID)

    var id: String {
        switch self {
        case .review(let threadID): return "review:\(threadID.uuidString)"
        case .commitMessage(let threadID): return "commitMessage:\(threadID.uuidString)"
        }
    }

    var threadID: UUID {
        switch self {
        case .review(let id), .commitMessage(let id): return id
        }
    }
}

// MARK: - Header Status Badges Next to Changed Files Button

/// Compact Liquid Glass status pills displayed right beside the "Changed N files" button
/// while background review / commit-message / AI-commit jobs are running or ready to inspect.
struct AgentChangedFilesAIStatusBadges: View {
    let threadID: UUID
    let state: AgentChangedFilesAITaskState
    let onOpenReviewResult: () -> Void
    let onOpenCommitMessageEditor: () -> Void
    let onOpenRunningReview: () -> Void
    let onCancelCommitMessage: () -> Void
    let onCancelAICommit: () -> Void
    let onDismissReviewState: () -> Void
    let onDismissCommitMessageState: () -> Void
    let onDismissAICommitState: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            aiCommitBadge
            commitMessageBadge
            reviewBadge
        }
    }

    @ViewBuilder
    private var aiCommitBadge: some View {
        switch state.aiCommit {
        case .idle:
            EmptyView()
        case .running:
            Button(action: onCancelAICommit) {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.58)
                        .frame(width: 11, height: 11)
                    Text(L("AI Committing…", "AI 提交中…"))
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                }
                .padding(.horizontal, 7)
                .frame(height: UI.s(22))
                .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L("Generating commit message and committing (Click to cancel)", "正在生成提交信息并自动提交（点击取消）"))

        case .failed(let message):
            statusFailurePill(
                label: L("Commit Failed", "提交失败"),
                tooltip: message,
                onDismiss: onDismissAICommitState
            )
        }
    }

    @ViewBuilder
    private var commitMessageBadge: some View {
        switch state.commitMessage {
        case .idle:
            EmptyView()
        case .running:
            Button(action: onCancelCommitMessage) {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.58)
                        .frame(width: 11, height: 11)
                    Text(L("Drafting Commit…", "生成提交信息…"))
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                }
                .padding(.horizontal, 7)
                .frame(height: UI.s(22))
                .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L("Generating commit message in background (Click to cancel)", "后台生成提交信息中（点击取消）"))

        case .completed:
            HStack(spacing: 0) {
                Button(action: onOpenCommitMessageEditor) {
                    HStack(spacing: 4) {
                        Image(systemName: "text.badge.checkmark")
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difAdded)
                        Text(L("Commit Ready", "提交信息已生成"))
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(Color.difText)
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 4)
                    .frame(height: UI.s(22))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Click to inspect, edit, and commit", "点击查看、编辑并提交"))

                Button(action: onDismissCommitMessageState) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 8, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 16, height: UI.s(22))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 3)
                .help(L("Dismiss", "关闭状态提示"))
            }
            .liquidGlassControl(.accent, in: Capsule())
            .fixedSize()

        case .failed(let message):
            statusFailurePill(
                label: L("Draft Failed", "生成失败"),
                tooltip: message,
                onDismiss: onDismissCommitMessageState
            )
        }
    }

    @ViewBuilder
    private var reviewBadge: some View {
        switch state.review {
        case .idle:
            EmptyView()
        case .running:
            Button(action: onOpenRunningReview) {
                HStack(spacing: 4) {
                    AlmaWorkingDotGrid(phase: .triangleMorph, size: 10, tint: .indigo)
                    Text(L("Reviewing…", "审查中…"))
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.indigo)
                }
                .padding(.horizontal, 7)
                .frame(height: UI.s(22))
                .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L("AI Code Review running in background (Click to open the review conversation)", "后台 AI 审查进行中（点击打开审查会话）"))

        case .completed:
            HStack(spacing: 0) {
                Button(action: onOpenReviewResult) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difAdded)
                        Text(L("Review Ready", "审查完成"))
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(Color.difText)
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 4)
                    .frame(height: UI.s(22))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Click to open the AI Code Review conversation", "点击打开 AI 审查会话"))

                Button(action: onDismissReviewState) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 8, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 16, height: UI.s(22))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 3)
                .help(L("Dismiss", "关闭状态提示"))
            }
            .liquidGlassControl(.accent, in: Capsule())
            .fixedSize()

        case .failed(let message):
            statusFailurePill(
                label: L("Review Failed", "审查失败"),
                tooltip: message,
                onDismiss: onDismissReviewState
            )
        }
    }

    private func statusFailurePill(label: String, tooltip: String, onDismiss: @escaping () -> Void) -> some View {
        Button(action: onDismiss) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.ui(size: 9, weight: .semibold))
                    .foregroundStyle(Color.difRemoved)
                Text(label)
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difRemoved)
                Image(systemName: "xmark")
                    .font(.ui(size: 7.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .liquidGlassControl(.neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(tooltip)
    }
}

// MARK: - Review Result Overlay (Matches Subagent Preview Overlay Visuals)

/// Liquid Glass modal overlay displaying the AI code review result for the active thread's modified files,
/// styled consistently with `AgentSubagentPreviewOverlay`.
struct AgentChangedFilesReviewResultOverlay: View {
    let threadTitle: String
    let repoRootPath: String?
    let markdown: String
    let fileURL: URL?
    let filePaths: [String]
    let modelLabel: String?
    var promptName: String? = nil
    let onDismiss: () -> Void
    let onRerunReview: (AIReviewPromptPreset?) -> Void
    var onManageReviewPrompts: (() -> Void)? = nil
    var onCopyMetadata: (() -> Void)? = nil
    let onOpenReportFile: ((URL) -> Void)?
    let onOpenURL: ((URL) -> OpenURLAction.Result)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false
    @State private var copiedMetadata = false
    @State private var keyController = ModalOverlayKeyController()

    var body: some View {
        let dark = colorScheme == .dark
        let rimColor = Color(NSColor.dyn(0x5B6CE1, 0x7A88E8)).opacity(dark ? 0.44 : 0.34)

        GeometryReader { geo in
            let horizontalInset: CGFloat = geo.size.width < 560 ? 28 : 48
            let verticalInset: CGFloat = geo.size.height < 520 ? 28 : 48
            let maxAvailW = max(280, geo.size.width - horizontalInset)
            let maxAvailH = max(240, geo.size.height - verticalInset)
            let modalWidth = min(maxAvailW, max(min(500, maxAvailW), min(800, geo.size.width * 0.80)))
            let modalHeight = min(maxAvailH, max(min(340, maxAvailH), min(680, geo.size.height * 0.76)))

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

                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if !filePaths.isEmpty {
                                HStack(spacing: 6) {
                                    Image(systemName: "doc.on.doc")
                                        .font(.ui(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.difText3)
                                    Text(L("Reviewed \(filePaths.count) file(s): \(filePaths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))",
                                           "审查范围（\(filePaths.count) 个文件）：\(filePaths.map { ($0 as NSString).lastPathComponent }.joined(separator: "、"))"))
                                        .font(.ui(size: 10.5))
                                        .foregroundStyle(Color.difText3)
                                        .lineLimit(2)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .almaGlassWell(.codeWell, cornerRadius: 8)
                            }

                            AlmaMarkdownView(
                                markdown: markdown,
                                repoRootPath: repoRootPath,
                                isStreaming: false,
                                onOpenURL: onOpenURL
                            )
                            .environment(\.almaMarkdownMaxWidth, max(280, modalWidth - 40))
                        }
                        .padding(18)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                let composing = (event.window?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                guard !composing else { return false }
                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if event.keyCode == 53, mods.isEmpty {
                    onDismiss()
                    return true
                }
                return false
            }
        )
    }

    private func headerBar(dark: Bool, compactHeader: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difAdded)

            VStack(alignment: .leading, spacing: 1) {
                Text(L("AI Code Review", "AI 代码审查结果"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                if !threadTitle.isEmpty {
                    Text(threadTitle)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
            }

            if let promptName, !promptName.isEmpty, !compactHeader {
                Text(promptName)
                    .font(.ui(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difSelection))
                    .lineLimit(1)
            }

            if let modelLabel, !modelLabel.isEmpty, !compactHeader {
                Text(modelLabel)
                    .font(.code(9.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difText3.opacity(dark ? 0.16 : 0.10)))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            GlassGroup(spacing: 6) {
                if let onCopyMetadata {
                    Button {
                        onCopyMetadata()
                        copiedMetadata = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            copiedMetadata = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedMetadata ? "checkmark" : "square.on.square.dashed")
                                .font(.ui(size: 10.5, weight: .medium))
                            if !compactHeader {
                                Text(copiedMetadata ? L("Copied", "已复制") : L("Copy Metadata", "复制元数据"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(copiedMetadata ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 8)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("Copy review report metadata to paste into another session for follow-up chat",
                            "复制审查报告元数据，粘贴到其他会话中即可继续对话"))
                }

                if let fileURL, let onOpenReportFile {
                    Button {
                        onOpenReportFile(fileURL)
                        onDismiss()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.ui(size: 10.5, weight: .medium))
                            if !compactHeader {
                                Text(L("Open Report", "打开报告"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 8)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("Open full Markdown review report in editor", "在主视图打开完整 Markdown 审查报告"))
                }

                let presets = Settings.shared.effectiveReviewPromptPresets
                let defaultPresetID = Settings.shared.defaultReviewPromptPresetID
                let autoFixPresets = presets.filter(\.autoFixInSourceSession)
                let readOnlyPresets = presets.filter { !$0.autoFixInSourceSession }
                if presets.count > 1 {
                    Menu {
                        if !autoFixPresets.isEmpty {
                            Section(L("Auto-Fix & Re-Review (dif enabled)", "发回自动修复并复核（启用 dif）")) {
                                ForEach(autoFixPresets) { preset in
                                    Button {
                                        onDismiss()
                                        onRerunReview(preset)
                                    } label: {
                                        let title = preset.id == defaultPresetID
                                            ? L("\(preset.displayName) (Default)", "\(preset.displayName)（默认）")
                                            : preset.displayName
                                        Text(title)
                                        Text(L("Auto-sends issues back to fix & re-review", "审出问题发回原会话自动修复并复核"))
                                    }
                                }
                            }
                        }
                        if !readOnlyPresets.isEmpty {
                            Section(L("Read-Only Review", "仅审查（只读）")) {
                                ForEach(readOnlyPresets) { preset in
                                    Button {
                                        onDismiss()
                                        onRerunReview(preset)
                                    } label: {
                                        let title = preset.id == defaultPresetID
                                            ? L("\(preset.displayName) (Default)", "\(preset.displayName)（默认）")
                                            : preset.displayName
                                        Text(title)
                                        Text(L("Read-only report without code edits", "仅输出审查报告，不修改代码"))
                                    }
                                }
                            }
                        }
                        if let onManageReviewPrompts {
                            Divider()
                            Button {
                                onDismiss()
                                onManageReviewPrompts()
                            } label: {
                                Label(L("Manage Review Prompts…", "管理审查提示词…"), systemImage: "slider.horizontal.3")
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .frame(width: UI.s(24), height: UI.s(24))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L("Re-run AI Review with selected prompt", "选择提示词重新执行 AI 审查"))
                } else {
                    Button {
                        onDismiss()
                        onRerunReview(nil)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .frame(width: UI.s(24), height: UI.s(24))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L("Re-run AI Review", "重新执行 AI 审查"))
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(markdown, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Copy review Markdown", "复制审查结果 Markdown"))

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Close (Esc)", "关闭 (Esc)"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - Commit Message Editor & Submit Overlay

/// Liquid Glass modal overlay allowing the user to inspect, edit, and directly commit
/// the generated commit message for the active thread's modified files.
struct AgentChangedFilesCommitMessageOverlay: View {
    let threadTitle: String
    let initialMessage: String
    let filePaths: [String]
    let partialBadgesByPath: [String: String]
    let partialHelpByPath: [String: String]
    let isCommitting: Bool
    let onMessageChange: (String) -> Void
    let onRegenerate: () -> Void
    let onCommit: (String) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var draftMessage: String
    @State private var copied = false
    @State private var keyController = ModalOverlayKeyController()

    init(
        threadTitle: String,
        initialMessage: String,
        filePaths: [String],
        partialBadgesByPath: [String: String] = [:],
        partialHelpByPath: [String: String] = [:],
        isCommitting: Bool,
        onMessageChange: @escaping (String) -> Void,
        onRegenerate: @escaping () -> Void,
        onCommit: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.threadTitle = threadTitle
        self.initialMessage = initialMessage
        self.filePaths = filePaths
        self.partialBadgesByPath = partialBadgesByPath
        self.partialHelpByPath = partialHelpByPath
        self.isCommitting = isCommitting
        self.onMessageChange = onMessageChange
        self.onRegenerate = onRegenerate
        self.onCommit = onCommit
        self.onDismiss = onDismiss
        _draftMessage = State(initialValue: initialMessage)
    }

    private var canCommit: Bool {
        !isCommitting && !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let dark = colorScheme == .dark
        let rimColor = Color(NSColor.dyn(0x2563EB, 0x60A5FA)).opacity(dark ? 0.42 : 0.30)

        GeometryReader { geo in
            let horizontalInset: CGFloat = geo.size.width < 560 ? 28 : 48
            let verticalInset: CGFloat = geo.size.height < 480 ? 28 : 48
            let maxAvailW = max(320, geo.size.width - horizontalInset)
            let maxAvailH = max(280, geo.size.height - verticalInset)
            let modalWidth = min(maxAvailW, max(min(460, maxAvailW), min(620, geo.size.width * 0.72)))
            let modalHeight = min(maxAvailH, max(min(320, maxAvailH), min(460, geo.size.height * 0.64)))

            ZStack {
                Color.black.opacity(dark ? 0.34 : 0.18)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !isCommitting { onDismiss() }
                    }

                VStack(spacing: 0) {
                    headerBar

                    Rectangle()
                        .fill(Color.difHairline.opacity(0.75))
                        .frame(height: 1)

                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("Commit Message", "提交信息（可编辑）"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difText2)

                        TextEditor(text: $draftMessage)
                            .font(.code(12))
                            .foregroundStyle(Color.difText)
                            .scrollContentBackground(.hidden)
                            .padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .almaGlassWell(.codeWell, cornerRadius: 10)
                            .clearSharedWindowUndoOnDisappear()
                            .onChange(of: draftMessage) { _, updated in
                                onMessageChange(updated)
                            }
                            .onChange(of: initialMessage) { _, updated in
                                if draftMessage != updated {
                                    draftMessage = updated
                                }
                            }

                        if !filePaths.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                let partialCount = partialBadgesByPath.count
                                HStack(spacing: 6) {
                                    Text(L("Files to commit (\(filePaths.count))", "本次提交文件（\(filePaths.count) 个）"))
                                        .font(.ui(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Color.difText3)
                                    if partialCount > 0 {
                                        Text(L("\(partialCount) hunk-scoped", "含 \(partialCount) 个按块部分提交"))
                                            .font(.ui(size: 9.5, weight: .semibold))
                                            .foregroundStyle(Color.difAccent)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                                            .help(L(
                                                "Only hunks attributed to this session will be committed; other edits in the same file stay in the working tree.",
                                                "仅提交归属于本会话的变更块，同文件中的其他会话或本地改动将保留在工作区。"
                                            ))
                                    }
                                }
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 5) {
                                        ForEach(filePaths, id: \.self) { path in
                                            let badge = partialBadgesByPath[path]
                                            HStack(spacing: 4) {
                                                Text((path as NSString).lastPathComponent)
                                                    .font(.code(10, weight: .medium))
                                                    .foregroundStyle(Color.difText2)
                                                if let badge {
                                                    Text(badge)
                                                        .font(.ui(size: 9, weight: .semibold))
                                                        .foregroundStyle(Color.difAccent)
                                                }
                                            }
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(
                                                Capsule().fill(
                                                    badge != nil
                                                        ? Color.difAccent.opacity(0.12)
                                                        : Color.difText3.opacity(0.12)
                                                )
                                            )
                                            .help(partialHelpByPath[path].map { "\(path)\n\($0)" } ?? path)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(14)

                    Rectangle()
                        .fill(Color.difHairline.opacity(0.75))
                        .frame(height: 1)

                    HStack(spacing: 8) {
                        Button {
                            onDismiss()
                            onRegenerate()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.ui(size: 10.5, weight: .medium))
                                Text(L("Regenerate", "重新生成"))
                                    .font(.ui(size: 11, weight: .medium))
                            }
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isCommitting)

                        Spacer()

                        Button(action: onDismiss) {
                            Text(L("Cancel", "取消"))
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 12)
                                .frame(height: UI.s(28))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isCommitting)

                        Button {
                            onCommit(draftMessage)
                        } label: {
                            HStack(spacing: 5) {
                                if isCommitting {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.65)
                                } else {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.ui(size: 11.5, weight: .semibold))
                                }
                                Text(isCommitting ? L("Committing…", "正在提交…") : L("Commit", "提交"))
                                    .font(.ui(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(canCommit ? Color.difAccent : Color.difText3)
                            .padding(.horizontal, 14)
                            .frame(height: UI.s(28))
                            .liquidGlassControl(canCommit ? .accent : .neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canCommit)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .frame(width: modalWidth, height: modalHeight)
                .popupPanel(cornerRadius: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [rimColor, rimColor.opacity(0.30)],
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
                resignTextViewFirstResponderOnAttach: false
            ) { event in
                guard !isCommitting else { return false }
                let composing = (event.window?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                guard !composing else { return false }
                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if event.keyCode == 53, mods.isEmpty {
                    onDismiss()
                    return true
                }
                return false
            }
        )
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.badge.checkmark")
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difAccent)

            VStack(alignment: .leading, spacing: 1) {
                Text(L("Generated Commit Message", "生成的提交信息"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                if !threadTitle.isEmpty {
                    Text(threadTitle)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            GlassGroup(spacing: 6) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(draftMessage, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(copied ? Color.difAdded : Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L("Copy commit message", "复制提交信息"))

                Button {
                    if !isCommitting { onDismiss() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(24), height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isCommitting)
                .help(L("Close (Esc)", "关闭 (Esc)"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
