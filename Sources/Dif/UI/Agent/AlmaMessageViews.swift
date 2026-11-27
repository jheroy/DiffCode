import AppKit
import SwiftUI

// MARK: - Timeline Grouping Helper

/// Grouped timeline unit inside an assistant turn.
enum AlmaTimelineSegment: Identifiable {
    case item(AgentTurnItem)
    case toolGroup(id: String, entries: [ToolCallEntry])

    struct ToolCallEntry: Identifiable, Hashable {
        var itemID: UUID
        var callID: String
        var title: String
        var kind: String?
        var input: String?
        var output: String?
        var status: ToolCallStatus
        var segmentKey: String?
        var durationMs: Int?

        var id: String { "\(itemID.uuidString)-\(callID)" }
    }

    var id: String {
        switch self {
        case .item(let item): return item.id.uuidString
        case .toolGroup(let id, _): return id
        }
    }

    /// Groups consecutive `.toolCall` items sharing `segmentKey` (or adjacent calls when `segmentKey` is nil/matching).
    static func group(_ items: [AgentTurnItem]) -> [AlmaTimelineSegment] {
        var segments: [AlmaTimelineSegment] = []
        var pendingCalls: [ToolCallEntry] = []
        var activeSegmentKey: String? = nil

        func flushPendingCalls() {
            guard !pendingCalls.isEmpty else { return }
            let groupID = "tool-group-\(pendingCalls[0].itemID.uuidString)"
            segments.append(.toolGroup(id: groupID, entries: pendingCalls))
            pendingCalls.removeAll()
            activeSegmentKey = nil
        }

        for item in items {
            if case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs) = item.kind {
                let entry = ToolCallEntry(
                    itemID: item.id,
                    callID: callID,
                    title: title,
                    kind: kind,
                    input: input,
                    output: output,
                    status: status,
                    segmentKey: segmentKey,
                    durationMs: durationMs
                )
                if pendingCalls.isEmpty {
                    activeSegmentKey = segmentKey
                    pendingCalls.append(entry)
                } else if activeSegmentKey == segmentKey || segmentKey == nil || activeSegmentKey == nil {
                    if activeSegmentKey == nil { activeSegmentKey = segmentKey }
                    pendingCalls.append(entry)
                } else {
                    flushPendingCalls()
                    activeSegmentKey = segmentKey
                    pendingCalls.append(entry)
                }
            } else {
                flushPendingCalls()
                segments.append(.item(item))
            }
        }
        flushPendingCalls()
        return segments
    }
}

// MARK: - Turn View

/// Renders one user -> assistant turn in Alma's clean conversation layout.
struct AlmaThreadTurnView: View {
    let turn: AgentTurnRecord
    let turnNumber: Int
    var repoRootPath: String? = nil
    var onOpenURL: ((URL) -> OpenURLAction.Result)? = nil
    var onResolveRuntimeRequest: ((String, RuntimeRequestResolution) -> Void)? = nil
    var onRollback: ((UUID, Bool) -> Void)? = nil

    @State private var hoveringUserBubble = false
    @State private var showFullPrompt = false
    @State private var copiedUserPrompt = false

    private var segments: [AlmaTimelineSegment] {
        AlmaTimelineSegment.group(turn.items)
    }

    private var hasStructuredThinking: Bool {
        turn.items.contains {
            if case .thinking = $0.kind { return true }
            return false
        }
    }

    private var hasStructuredMarkdown: Bool {
        turn.items.contains {
            if case .markdown = $0.kind { return true }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            userBubbleRow

            VStack(alignment: .leading, spacing: 10) {
                if !hasStructuredThinking && !turn.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    AlmaThinkingBlockView(
                        text: turn.thinkingText,
                        isStreaming: turn.status.isActive && turn.assistantMarkdown.isEmpty,
                        durationSeconds: turn.thinkingDurationSeconds
                    )
                }

                ForEach(segments) { segment in
                    switch segment {
                    case .toolGroup(_, let entries):
                        AlmaToolGroupView(entries: entries, repoRootPath: repoRootPath)

                    case .item(let item):
                        itemView(for: item)
                    }
                }

                if !hasStructuredMarkdown && !turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    AlmaMarkdownView(
                        markdown: turn.assistantMarkdown,
                        repoRootPath: repoRootPath,
                        onOpenURL: onOpenURL
                    )
                }

                if turn.status.isActive && turn.items.isEmpty && turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(spacing: 7) {
                        AlmaWorkingDotGrid()
                        Text(L("Waiting for response…", "等待响应…"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difText3)
                    }
                    .padding(.vertical, 2)
                }

                if case .failed(let errorMessage) = turn.status, !errorMessage.isEmpty {
                    errorBanner(errorMessage)
                }

                if turn.trace != nil || !turn.status.isActive {
                    AlmaMessageTraceFooter(
                        status: turn.status,
                        trace: turn.trace,
                        startedAt: turn.startedAt,
                        finishedAt: turn.finishedAt
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func itemView(for item: AgentTurnItem) -> some View {
        switch item.kind {
        case let .thinking(text, isStreaming, durationSeconds):
            AlmaThinkingBlockView(
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds ?? turn.thinkingDurationSeconds
            )

        case .toolCall:
            EmptyView()

        case let .markdown(text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AlmaMarkdownView(
                    markdown: text,
                    repoRootPath: repoRootPath,
                    onOpenURL: onOpenURL
                )
            }

        case let .statusNote(text, isError):
            HStack(spacing: 6) {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(isError ? Color.difRemoved : Color.difText3)
                Text(text)
                    .font(.code(10.5))
                    .foregroundStyle(isError ? Color.difRemoved : Color.difText2)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isError ? Color.difRemoved.opacity(0.10) : Color.difChip.opacity(0.55))
            )

        case let .runtimeRequest(requestID, title, detail, questions, resolution):
            AlmaRuntimeRequestCard(
                requestID: requestID,
                title: title,
                detail: detail,
                questions: questions,
                resolution: resolution,
                onResolve: { res in
                    onResolveRuntimeRequest?(requestID, res)
                }
            )

        case let .error(message):
            errorBanner(message)
        }
    }

    // MARK: - User Bubble

    private var userBubbleRow: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 36)
                VStack(alignment: .leading, spacing: 7) {
                    if !turn.attachments.isEmpty {
                        attachmentStrip
                    }

                    Text(turn.userMessage)
                        .font(.ui(size: 12.5))
                        .foregroundStyle(Color.difText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if let full = turn.fullPrompt, full != turn.userMessage {
                        VStack(alignment: .leading, spacing: 5) {
                            Button {
                                withAnimation(.snappy(duration: 0.16)) {
                                    showFullPrompt.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: showFullPrompt ? "chevron.down" : "chevron.right")
                                        .font(.ui(size: 8.5, weight: .bold))
                                    Text(showFullPrompt ? L("Hide Full Context", "收起完整上下文") : L("Show Full Context", "查看完整上下文"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(Color.difText2)
                            }
                            .buttonStyle(.plain)

                            if showFullPrompt {
                                ScrollView {
                                    Text(full)
                                        .font(.code(10.5))
                                        .foregroundStyle(Color.difText2)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 180)
                                .padding(7)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.difPanel)
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.difSelection.opacity(0.72))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.difAccent.opacity(0.24), lineWidth: 0.75)
                )
                .frame(maxWidth: 480, alignment: .trailing)
            }

            HStack(spacing: 6) {
                Spacer()
                if hoveringUserBubble || copiedUserPrompt {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(turn.userMessage, forType: .string)
                        copiedUserPrompt = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.3))
                            copiedUserPrompt = false
                        }
                    } label: {
                        Label(
                            copiedUserPrompt ? L("Copied", "已复制") : L("Copy", "复制"),
                            systemImage: copiedUserPrompt ? "checkmark" : "doc.on.doc"
                        )
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(copiedUserPrompt ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.difChip))
                    }
                    .buttonStyle(.plain)

                    if let onRollback, turn.checkpointID != nil {
                        Button {
                            onRollback(turn.id, true)
                        } label: {
                            Label(
                                L("Rollback files to before this turn", "回滚文件到此轮之前"),
                                systemImage: "arrow.uturn.backward"
                            )
                            .font(.ui(size: 10, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.difChip))
                        }
                        .buttonStyle(.plain)
                        .help(L("Restore git working tree files to the pre-turn checkpoint", "将工作区文件恢复到此轮开始前的检查点"))

                        Menu {
                            Button {
                                onRollback(turn.id, true)
                            } label: {
                                Label(L("Rollback files only", "仅回滚文件"), systemImage: "doc.badge.arrow.up")
                            }
                            Button(role: .destructive) {
                                onRollback(turn.id, false)
                            } label: {
                                Label(L("Rollback conversation & files", "同时回滚对话和文件"), systemImage: "arrow.uturn.backward.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.ui(size: 10, weight: .bold))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.difChip))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                } else {
                    Text("#\(turnNumber)")
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                }
            }
            .frame(height: UI.s(20))
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                hoveringUserBubble = hovering
            }
        }
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(turn.attachments) { attachment in
                    HStack(spacing: 4) {
                        Image(systemName: symbol(for: attachment.kind))
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                        Text(attachmentDisplayLabel(attachment))
                            .font(.code(10))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.difElevated.opacity(0.85))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 0.6)
                    )
                }
            }
        }
    }

    private func symbol(for kind: ChatAttachment.Kind) -> String {
        switch kind {
        case .image: return "photo"
        case .file: return "doc.text"
        case .pastedText: return "doc.on.clipboard"
        case .repoPath: return "link"
        }
    }

    private func attachmentDisplayLabel(_ attachment: ChatAttachment) -> String {
        if let start = attachment.startLine {
            if let end = attachment.endLine, end != start {
                return "\(attachment.name):\(start)-\(end)"
            }
            return "\(attachment.name):\(start)"
        }
        return attachment.name
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.ui(size: 12))
                .foregroundStyle(Color.difRemoved)
                .padding(.top, 1)
            Text(message)
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.difRemoved.opacity(0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.difRemoved.opacity(0.35), lineWidth: 1)
        )
    }
}

// MARK: - Thinking Block

/// Collapsible reasoning block matching Alma's shimmer-while-streaming and duration summary.
struct AlmaThinkingBlockView: View {
    let text: String
    let isStreaming: Bool
    let durationSeconds: TimeInterval?

    @State private var expanded = false
    @State private var shimmerPhase: CGFloat = -0.6

    private var headerTitle: String {
        if isStreaming {
            return L("Thinking…", "思考中…")
        }
        if let durationSeconds, durationSeconds >= 0.5 {
            let rounded = Int(durationSeconds.rounded())
            return L("Thought for \(rounded) seconds", "思考了 \(rounded) 秒")
        }
        return L("Thought", "已思考")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(isStreaming ? Color.difAccent : Color.difText3)

                    Text(headerTitle)
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(isStreaming ? Color.difText : Color.difText2)
                        .overlay {
                            if isStreaming {
                                LinearGradient(
                                    colors: [.clear, Color.white.opacity(0.55), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .offset(x: shimmerPhase * 120)
                                .mask(Text(headerTitle).font(.ui(size: 11.5, weight: .medium)))
                            }
                        }

                    Image(systemName: "chevron.right")
                        .font(.ui(size: 9, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color.difChip.opacity(0.6))
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onAppear {
                if isStreaming { startShimmer() }
            }
            .onChange(of: isStreaming) { _, active in
                if active { startShimmer() }
            }

            if expanded && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(text)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.difChip.opacity(0.5))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 0.75)
                    )
            }
        }
    }

    private func startShimmer() {
        shimmerPhase = -0.6
        withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
            shimmerPhase = 0.8
        }
    }
}

// MARK: - Grouped Tool-Call Card

/// Collapsible card aggregating consecutive tool calls with Alma status badges.
struct AlmaToolGroupView: View {
    let entries: [AlmaTimelineSegment.ToolCallEntry]
    var repoRootPath: String? = nil

    @State private var expanded = false

    private var aggregateStatus: ToolCallStatus {
        if entries.contains(where: { $0.status == .permissionRequested || $0.status == .approvalRequested }) {
            return .permissionRequested
        }
        if entries.contains(where: { $0.status == .inputStreaming || $0.status == .inputAvailable }) {
            return .inputAvailable
        }
        if entries.contains(where: { $0.status == .outputError || $0.status == .outputDenied || $0.status == .permissionDenied }) {
            return .outputError
        }
        if entries.allSatisfy({ $0.status == .cancelled }) {
            return .cancelled
        }
        return .outputAvailable
    }

    private var summaryTitle: String {
        if entries.count == 1, let first = entries.first {
            return first.title
        }
        let running = entries.filter { $0.status == .inputStreaming || $0.status == .inputAvailable }.count
        if running > 0 {
            return L("Running \(entries.count) tools…", "正在执行 \(entries.count) 个工具…")
        }
        return L("\(entries.count) tool calls", "\(entries.count) 次工具调用")
    }

    private var totalDurationMs: Int? {
        let sum = entries.compactMap(\.durationMs).reduce(0, +)
        return sum > 0 ? sum : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: entries.count == 1 ? icon(for: entries[0].kind) : "wrench.and.screwdriver")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)

                    Text(summaryTitle)
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if entries.count > 1 {
                        Text("\(entries.count)")
                            .font(.code(10, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                    }

                    Spacer(minLength: 6)

                    if let ms = totalDurationMs {
                        Text(formatDurationMs(ms))
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                    }

                    AlmaToolStatusBadge(status: aggregateStatus)

                    Image(systemName: "chevron.right")
                        .font(.ui(size: 9, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Rectangle()
                    .fill(Color.difHairline)
                    .frame(height: 0.75)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entries) { entry in
                        AlmaToolEntryRow(entry: entry, repoRootPath: repoRootPath)
                    }
                }
                .padding(8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.difPanel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
    }

    private var borderColor: Color {
        switch aggregateStatus {
        case .permissionRequested, .approvalRequested:
            return Color.orange.opacity(0.45)
        case .outputError, .outputDenied, .permissionDenied:
            return Color.difRemoved.opacity(0.35)
        default:
            return Color.difHairline
        }
    }

    private func icon(for kind: String?) -> String {
        switch kind?.lowercased() {
        case "read": return "doc.text"
        case "search", "grep", "glob": return "magnifyingglass"
        case "execute", "bash", "shell", "command": return "terminal"
        case "edit", "write", "delete", "move": return "pencil.line"
        case "fetch", "web": return "globe"
        default: return "wrench.and.screwdriver"
        }
    }
}

private struct AlmaToolEntryRow: View {
    let entry: AlmaTimelineSegment.ToolCallEntry
    let repoRootPath: String?

    @State private var showDetail = false

    private var hasPayload: Bool {
        !(entry.input?.isEmpty ?? true) || !(entry.output?.isEmpty ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasPayload else { return }
                withAnimation(.snappy(duration: 0.14)) {
                    showDetail.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(entry.title)
                        .font(.code(11, weight: .medium))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let kind = entry.kind, !kind.isEmpty {
                        Text(kind)
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.difChip))
                    }

                    Spacer(minLength: 4)

                    if let ms = entry.durationMs {
                        Text(formatDurationMs(ms))
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText3)
                    }

                    AlmaToolStatusBadge(status: entry.status)

                    if hasPayload {
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.difText3)
                            .rotationEffect(.degrees(showDetail ? 90 : 0))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showDetail {
                VStack(alignment: .leading, spacing: 6) {
                    if let input = entry.input, !input.isEmpty {
                        Text(L("Input", "输入"))
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                        ScrollView(.horizontal, showsIndicators: true) {
                            Text(input)
                                .font(.code(10.5))
                                .foregroundStyle(Color.difText2)
                                .textSelection(.enabled)
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difWindow.opacity(0.65)))
                    }
                    if let output = entry.output, !output.isEmpty {
                        Text(L("Output", "输出"))
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                        ScrollView {
                            Text(output)
                                .font(.code(10.5))
                                .foregroundStyle(Color.difText)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 200)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difWindow.opacity(0.85)))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.difChip.opacity(0.55))
        )
    }
}

/// Visual badge matching Alma tool-call status states.
struct AlmaToolStatusBadge: View {
    let status: ToolCallStatus
    @State private var pulse = false

    var body: some View {
        switch status {
        case .inputStreaming, .inputAvailable:
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                    .opacity(pulse ? 0.35 : 1.0)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                            pulse = true
                        }
                    }
                Text(status == .inputStreaming ? L("Pending", "准备中") : L("Running", "运行中"))
                    .font(.ui(size: 10, weight: .medium))
                    .foregroundStyle(Color.orange)
            }

        case .outputAvailable, .approvalResponded:
            Image(systemName: "checkmark.circle.fill")
                .font(.ui(size: 11))
                .foregroundStyle(Color.difAdded)

        case .outputError, .outputDenied, .permissionDenied:
            Image(systemName: "xmark.circle.fill")
                .font(.ui(size: 11))
                .foregroundStyle(Color.difRemoved)

        case .permissionRequested, .approvalRequested:
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.ui(size: 10))
                Text(L("Approval", "待审批"))
                    .font(.ui(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(0.15)))

        case .cancelled:
            Text(L("Cancelled", "已取消"))
                .font(.ui(size: 9.5, weight: .medium))
                .foregroundStyle(Color.difText3)
        }
    }
}

// MARK: - Interactive Approval & Elicitation Card

/// Inline card for runtime permission requests and `ask_question` multi-option / free-text forms.
struct AlmaRuntimeRequestCard: View {
    let requestID: String
    let title: String
    let detail: String?
    let questions: [UserInputQuestion]
    let resolution: RuntimeRequestResolution?
    let onResolve: (RuntimeRequestResolution) -> Void

    @State private var selectedOptions: [String: Set<String>] = [:]
    @State private var freeTextAnswers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: questions.isEmpty ? "hand.raised.fill" : "questionmark.bubble.fill")
                    .font(.ui(size: 12.5, weight: .semibold))
                    .foregroundStyle(resolution == nil ? Color.orange : Color.difAdded)
                Text(title)
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer(minLength: 8)
                if let resolution {
                    resolutionBadge(resolution)
                } else {
                    Text(L("Action Required", "需要确认"))
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.15)))
                }
            }

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.code(11))
                    .foregroundStyle(Color.difText2)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.difChip.opacity(0.65))
                    )
            }

            if let resolution {
                resolvedSummary(resolution)
            } else if questions.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        onResolve(RuntimeRequestResolution(decision: .allowOnce))
                    } label: {
                        Text(L("Allow Once", "允许本次"))
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAdded)
                            .padding(.horizontal, 11)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        onResolve(RuntimeRequestResolution(decision: .allowAlways))
                    } label: {
                        Text(L("Allow Always", "始终允许"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 11)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        onResolve(RuntimeRequestResolution(decision: .denyOnce))
                    } label: {
                        Text(L("Deny", "拒绝"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difRemoved)
                            .padding(.horizontal, 11)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.destructive, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                questionForm
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.difPanel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(resolution == nil ? Color.orange.opacity(0.45) : Color.difHairline, lineWidth: 1)
        )
    }

    private var questionForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 6) {
                    if let header = question.header, !header.isEmpty {
                        Text(header.uppercased())
                            .font(.ui(size: 9.5, weight: .bold))
                            .kerning(0.5)
                            .foregroundStyle(Color.difText3)
                    }
                    Text(question.question)
                        .font(.ui(size: 12, weight: .medium))
                        .foregroundStyle(Color.difText)

                    if !question.options.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(question.options) { option in
                                let chosen = selectedOptions[question.id, default: []].contains(option.label)
                                Button {
                                    toggleOption(option.label, for: question)
                                } label: {
                                    HStack(alignment: .top, spacing: 7) {
                                        Image(systemName: question.isMultiSelect
                                              ? (chosen ? "checkmark.square.fill" : "square")
                                              : (chosen ? "largecircle.fill.circle" : "circle"))
                                            .font(.ui(size: 12))
                                            .foregroundStyle(chosen ? Color.difAccent : Color.difText3)
                                            .padding(.top, 1)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(option.label)
                                                .font(.ui(size: 11.5, weight: chosen ? .semibold : .regular))
                                                .foregroundStyle(Color.difText)
                                            if let desc = option.description, !desc.isEmpty {
                                                Text(desc)
                                                    .font(.ui(size: 10.5))
                                                    .foregroundStyle(Color.difText2)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(chosen ? Color.difSelection.opacity(0.55) : Color.difChip.opacity(0.5))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(chosen ? Color.difAccent.opacity(0.6) : Color.clear, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    let binding = Binding<String>(
                        get: { freeTextAnswers[question.id] ?? "" },
                        set: { freeTextAnswers[question.id] = $0 }
                    )
                    Group {
                        if question.isSecret {
                            SecureField(L("Enter secret value…", "输入敏感值…"), text: binding)
                        } else {
                            TextField(
                                question.options.isEmpty
                                    ? L("Type your answer…", "输入回答…")
                                    : L("Or type custom answer…", "或输入自定义回答…"),
                                text: binding
                            )
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(.ui(size: 11.5))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.difWindow.opacity(0.75))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 0.75)
                    )
                }
            }

            HStack(spacing: 8) {
                Button {
                    submitQuestions()
                } label: {
                    Text(L("Submit Answers", "提交回答"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 12)
                        .frame(height: UI.s(26))
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    onResolve(RuntimeRequestResolution(decision: .cancel))
                } label: {
                    Text(L("Cancel", "取消"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(26))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func toggleOption(_ label: String, for question: UserInputQuestion) {
        if question.isMultiSelect {
            var set = selectedOptions[question.id, default: []]
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
            selectedOptions[question.id] = set
        } else {
            selectedOptions[question.id] = [label]
        }
    }

    private func submitQuestions() {
        var answers: [String: [String]] = [:]
        for question in questions {
            var values = Array(selectedOptions[question.id, default: []])
            let custom = (freeTextAnswers[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                values.append(custom)
            }
            if !values.isEmpty {
                answers[question.id] = values
            }
        }
        onResolve(RuntimeRequestResolution(decision: .submitAnswers, answers: answers))
    }

    @ViewBuilder
    private func resolutionBadge(_ resolution: RuntimeRequestResolution) -> some View {
        let (label, color): (String, Color) = switch resolution.decision {
        case .allowOnce: (L("Allowed Once", "已允许本次"), .difAdded)
        case .allowAlways: (L("Allowed Always", "已始终允许"), .difAdded)
        case .denyOnce, .denyAlways: (L("Denied", "已拒绝"), .difRemoved)
        case .submitAnswers: (L("Submitted", "已提交"), .difAdded)
        case .cancel: (L("Cancelled", "已取消"), .difText3)
        }
        Text(label)
            .font(.ui(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    @ViewBuilder
    private func resolvedSummary(_ resolution: RuntimeRequestResolution) -> some View {
        if !resolution.answers.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(questions) { question in
                    if let ans = resolution.answers[question.id], !ans.isEmpty {
                        Text("\(question.header ?? question.id): \(question.isSecret ? "••••••" : ans.joined(separator: ", "))")
                            .font(.code(10.5))
                            .foregroundStyle(Color.difText2)
                    }
                }
            }
        }
    }
}

// MARK: - Message Trace & Token Footer

/// Compact collapsible trace bar displaying tokens, cache hit rate, tool count, duration, and terminal status.
struct AlmaMessageTraceFooter: View {
    let status: AgentTurnStatus
    let trace: MessageTraceUsage?
    let startedAt: Date
    let finishedAt: Date?

    @State private var expanded = false

    private var computedDurationMs: Int? {
        if let ms = trace?.durationMs, ms > 0 { return ms }
        if let finishedAt {
            return max(0, Int(finishedAt.timeIntervalSince(startedAt) * 1000))
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard trace != nil else { return }
                withAnimation(.snappy(duration: 0.14)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    statusChip

                    if let trace {
                        if let input = trace.inputTokens {
                            metricPill(label: "in", value: formatTokenCount(input))
                        }
                        if let cached = trace.cachedInputTokens, cached > 0 {
                            let hitText = trace.cacheHitRate.map { "\(Int(($0 * 100).rounded()))%" } ?? formatTokenCount(cached)
                            metricPill(label: "cache", value: hitText, tint: .difAdded)
                        }
                        if let output = trace.outputTokens {
                            metricPill(label: "out", value: formatTokenCount(output))
                        }
                        if let reasoning = trace.reasoningTokens, reasoning > 0 {
                            metricPill(label: "think", value: formatTokenCount(reasoning))
                        }
                        if trace.toolCallsCount > 0 {
                            metricPill(label: "tools", value: "\(trace.toolCallsCount)")
                        }
                    }

                    if let ms = computedDurationMs {
                        metricPill(label: "time", value: formatDurationMs(ms))
                    }

                    Spacer(minLength: 4)

                    if trace != nil {
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.difText3)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.difChip.opacity(0.38))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded, let trace {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), alignment: .leading)], spacing: 6) {
                    if let v = trace.inputTokens { detailCell("Input Tokens", formatTokenCount(v)) }
                    if let v = trace.cachedInputTokens {
                        let pct = trace.cacheHitRate.map { String(format: " (%.0f%%)", $0 * 100) } ?? ""
                        detailCell("Cached Input", "\(formatTokenCount(v))\(pct)")
                    }
                    if let v = trace.cacheWriteInputTokens { detailCell("Cache Write", formatTokenCount(v)) }
                    if let v = trace.outputTokens { detailCell("Output Tokens", formatTokenCount(v)) }
                    if let v = trace.reasoningTokens { detailCell("Reasoning Tokens", formatTokenCount(v)) }
                    if let v = trace.totalTokens { detailCell("Total Tokens", formatTokenCount(v)) }
                    if let v = trace.contextWindowTokens { detailCell("Context Window", formatTokenCount(v)) }
                    detailCell("Tool Calls", "\(trace.toolCallsCount)")
                    if trace.stepsCount > 0 { detailCell("Steps", "\(trace.stepsCount)") }
                    if let ms = computedDurationMs { detailCell("Duration", formatDurationMs(ms)) }
                    if let reason = trace.stopReason, !reason.isEmpty { detailCell("Stop Reason", reason) }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.difPanel)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 0.75)
                )
            }
        }
    }

    @ViewBuilder
    private var statusChip: some View {
        let (label, color): (String, Color) = switch status {
        case .running: (L("Running", "运行中"), .difAccent)
        case .waitingApproval: (L("Waiting Approval", "等待确认"), .orange)
        case .completed: (L("Completed", "已完成"), .difAdded)
        case .failed: (L("Failed", "失败"), .difRemoved)
        case .cancelled: (L("Cancelled", "已取消"), .difText3)
        }
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.ui(size: 10, weight: .semibold))
                .foregroundStyle(color)
        }
    }

    private func metricPill(label: String, value: String, tint: Color = .difText2) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.code(9.5))
                .foregroundStyle(Color.difText3)
            Text(value)
                .font(.code(9.5, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private func detailCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.ui(size: 9.5))
                .foregroundStyle(Color.difText3)
            Text(value)
                .font(.code(10.5, weight: .semibold))
                .foregroundStyle(Color.difText)
        }
    }
}

// MARK: - Shared Indicators & Formatting

/// Animated 2x2 dot grid matching Alma's active working indicator.
struct AlmaWorkingDotGrid: View {
    @State private var tick = 0

    var body: some View {
        let activeIndex = tick % 4
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                dot(activeIndex == 0)
                dot(activeIndex == 1)
            }
            HStack(spacing: 2) {
                dot(activeIndex == 3)
                dot(activeIndex == 2)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(240))
                tick = (tick + 1) % 4
            }
        }
    }

    private func dot(_ lit: Bool) -> some View {
        Circle()
            .fill(lit ? Color.difAccent : Color.difText3.opacity(0.35))
            .frame(width: 2.5, height: 2.5)
    }
}

private func formatDurationMs(_ ms: Int) -> String {
    if ms < 1000 { return "\(ms)ms" }
    let seconds = Double(ms) / 1000.0
    if seconds < 60 { return String(format: "%.1fs", seconds) }
    let mins = Int(seconds) / 60
    let rem = Int(seconds) % 60
    return "\(mins)m \(rem)s"
}

private func formatTokenCount(_ count: Int) -> String {
    if count >= 1_000_000 {
        return String(format: "%.2fM", Double(count) / 1_000_000.0)
    }
    if count >= 1_000 {
        return String(format: "%.1fk", Double(count) / 1_000.0)
    }
    return "\(count)"
}
