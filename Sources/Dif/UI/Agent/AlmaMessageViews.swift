import AppKit
import SwiftUI

// MARK: - Path Normalization Helper

/// Shortens relative `../../../` chains and absolute repo/home paths for clean UI presentation.
enum AlmaPathFormatter {
    private static let pathTokenRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?:(?:\.\./)+|(?<![A-Za-z0-9_:/])/)[^\s"'`,;)}\]<>]+"#)
    }()

    static func shortenPaths(in text: String, repoRootPath: String?) -> String {
        guard !text.isEmpty else { return text }
        guard text.contains("/") else { return text }
        guard let regex = pathTokenRegex else { return text }

        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let tokenRange = match.range
            let rawToken = nsText.substring(with: tokenRange)
            if shouldSkipURLToken(in: nsText, tokenRange: tokenRange, token: rawToken) {
                continue
            }
            let shortened = shortenSinglePath(rawToken, repoRootPath: repoRootPath)
            if shortened != rawToken {
                mutable.replaceCharacters(in: tokenRange, with: shortened)
            }
        }
        return mutable as String
    }

    static func shortenSinglePath(_ rawPath: String, repoRootPath: String?) -> String {
        var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return rawPath }

        // Strip leading `../` chains first so we never show ugly `../../../` paths.
        var hadParentTraversal = false
        while path.hasPrefix("../") {
            hadParentTraversal = true
            path.removeFirst(3)
        }
        if path == ".." {
            return "."
        }
        if hadParentTraversal {
            if path.isEmpty { return "." }
            // Check if the remainder looks like a rooted macOS path missing its leading slash.
            let rootedPrefixes = ["Users/", "Volumes/", "private/", "tmp/", "var/", "opt/", "etc/", "Library/", "System/", "Applications/"]
            if rootedPrefixes.contains(where: { path.hasPrefix($0) }) {
                path = "/" + path
            } else {
                path = normalizeRelativeSegments(path)
                return stripRepoPrefixIfPresent(path, repoRootPath: repoRootPath) ?? path
            }
        }

        if path.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: path).standardized.path
            if let relative = stripRepoPrefixIfPresent(standardized, repoRootPath: repoRootPath) {
                return relative
            }
            let homeDir = URL(fileURLWithPath: NSHomeDirectory()).standardized.path
            if standardized == homeDir {
                return "~"
            }
            if standardized.hasPrefix(homeDir + "/") {
                return "~/" + standardized.dropFirst(homeDir.count + 1)
            }
            return standardized
        }

        if path.contains("/../") || path.contains("/./") || path.hasPrefix("./") {
            let normalized = normalizeRelativeSegments(path)
            return stripRepoPrefixIfPresent(normalized, repoRootPath: repoRootPath) ?? normalized
        }

        return path
    }

    private static func shouldSkipURLToken(in text: NSString, tokenRange: NSRange, token: String) -> Bool {
        if token.contains("://") { return true }
        let lookbackStart = max(0, tokenRange.location - 24)
        let prefixRange = NSRange(location: lookbackStart, length: tokenRange.location - lookbackStart)
        let prefix = text.substring(with: prefixRange)
        // Skip paths inside URLs like `https://host/a/b` or `diffcode://open?path=...`.
        if let schemeRange = prefix.range(of: "://", options: .backwards) {
            let afterScheme = prefix[schemeRange.upperBound...]
            if !afterScheme.contains(where: { $0.isWhitespace }) {
                return true
            }
        }
        return false
    }

    private static func stripRepoPrefixIfPresent(_ path: String, repoRootPath: String?) -> String? {
        guard let repoRootPath, !repoRootPath.isEmpty else { return nil }
        let candidates = [
            URL(fileURLWithPath: repoRootPath).standardized.path,
            URL(fileURLWithPath: repoRootPath).resolvingSymlinksInPath().standardized.path
        ]
        for root in candidates where !root.isEmpty && root != "/" {
            if path == root {
                return "."
            }
            if path.hasPrefix(root + "/") {
                return String(path.dropFirst(root.count + 1))
            }
        }
        return nil
    }

    private static func normalizeRelativeSegments(_ path: String) -> String {
        var stack: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(component)
            }
        }
        return stack.isEmpty ? "." : stack.joined(separator: "/")
    }
}

// MARK: - Timeline Grouping Helper

/// Grouped timeline unit inside an assistant turn.
enum AlmaTimelineSegment: Identifiable {
    case item(AgentTurnItem)
    case activityGroup(id: String, steps: [ActivityStep])
    case toolGroup(id: String, entries: [ToolCallEntry])

    enum ActivityStep: Identifiable, Hashable {
        case thinking(itemID: UUID, text: String, durationSeconds: TimeInterval?)
        case toolCall(ToolCallEntry)
        case permissionDecision(
            itemID: UUID,
            requestID: String,
            title: String,
            detail: String?,
            questions: [UserInputQuestion],
            resolution: RuntimeRequestResolution
        )

        var id: String {
            switch self {
            case .thinking(let itemID, _, _):
                return "think-\(itemID.uuidString)"
            case .toolCall(let entry):
                return "tool-\(entry.id)"
            case .permissionDecision(let itemID, let requestID, _, _, _, _):
                return "perm-\(itemID.uuidString)-\(requestID)"
            }
        }
    }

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

        var isRunning: Bool {
            status == .inputStreaming || status == .inputAvailable
        }

        var isWaitingApproval: Bool {
            status == .permissionRequested || status == .approvalRequested
        }
    }

    var id: String {
        switch self {
        case .item(let item): return item.id.uuidString
        case .activityGroup(let id, _): return id
        case .toolGroup(let id, _): return id
        }
    }

    /// Groups consecutive completed `.thinking`, `.toolCall`, and resolved `.runtimeRequest` steps into compact stacked activity bars.
    /// While a turn is actively running and no non-empty assistant reply precedes/follows the trailing steps,
    /// those pre-reply thinking/tool/permission steps remain unfolded until reply content begins or the turn finishes.
    static func group(
        _ items: [AgentTurnItem],
        isTurnActive: Bool = false,
        hasAssistantMarkdownFallback: Bool = false
    ) -> [AlmaTimelineSegment] {
        // Collect pending runtimeRequest IDs & normalized titles so we avoid redundant double-nested approval cards.
        var pendingRequestIDs = Set<String>()
        var pendingRequestTitles = Set<String>()
        for item in items {
            if case let .runtimeRequest(requestID, title, _, _, resolution) = item.kind, resolution == nil {
                pendingRequestIDs.insert(requestID)
                let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalized.isEmpty {
                    pendingRequestTitles.insert(normalized)
                }
            }
        }

        // Determine for each index whether non-empty assistant reply text follows it (or unstructured fallback reply has begun).
        var hasReplyAfter = Array(repeating: false, count: items.count)
        if !isTurnActive {
            hasReplyAfter = Array(repeating: true, count: items.count)
        } else {
            var seenReply = hasAssistantMarkdownFallback
            for idx in items.indices.reversed() {
                hasReplyAfter[idx] = seenReply
                if case let .markdown(text) = items[idx].kind,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    seenReply = true
                }
            }
        }

        var segments: [AlmaTimelineSegment] = []
        var pendingSteps: [ActivityStep] = []
        var pendingItems: [AgentTurnItem] = []

        func flushPendingSteps() {
            guard !pendingSteps.isEmpty else { return }
            if pendingSteps.count == 1, let loneItem = pendingItems.first {
                switch pendingSteps[0] {
                case .thinking, .permissionDecision:
                    // Keep a lone completed thinking block or isolated permission decision lightweight outside a group.
                    segments.append(.item(loneItem))
                    pendingSteps.removeAll()
                    pendingItems.removeAll()
                    return
                case .toolCall:
                    break
                }
            }
            let firstID: String
            switch pendingSteps[0] {
            case .thinking(let itemID, _, _):
                firstID = itemID.uuidString
            case .toolCall(let entry):
                firstID = entry.itemID.uuidString
            case .permissionDecision(let itemID, _, _, _, _, _):
                firstID = itemID.uuidString
            }
            segments.append(.activityGroup(id: "activity-group-\(firstID)", steps: pendingSteps))
            pendingSteps.removeAll()
            pendingItems.removeAll()
        }

        for (index, item) in items.enumerated() {
            let canFoldStep = !isTurnActive || hasReplyAfter[index]

            switch item.kind {
            case let .thinking(text, isStreaming, durationSeconds):
                if isStreaming {
                    // Active streaming thinking stays separated & expanded below completed steps.
                    flushPendingSteps()
                    segments.append(.item(item))
                } else {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty && (durationSeconds ?? 0) < 0.5 {
                        continue
                    }
                    if canFoldStep {
                        pendingSteps.append(.thinking(itemID: item.id, text: text, durationSeconds: durationSeconds))
                        pendingItems.append(item)
                    } else {
                        flushPendingSteps()
                        segments.append(.item(item))
                    }
                }

            case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs):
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
                if entry.isWaitingApproval {
                    let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if pendingRequestIDs.contains(callID) || (!normalizedTitle.isEmpty && pendingRequestTitles.contains(normalizedTitle)) {
                        // Avoid redundant double-nesting alongside its pending AlmaRuntimeRequestCard.
                        continue
                    }
                    flushPendingSteps()
                    segments.append(.item(item))
                } else if entry.isRunning {
                    // Active running tool stays separated & expanded outside/below the completed stack.
                    flushPendingSteps()
                    segments.append(.item(item))
                } else if canFoldStep {
                    pendingSteps.append(.toolCall(entry))
                    pendingItems.append(item)
                } else {
                    flushPendingSteps()
                    segments.append(.item(item))
                }

            case let .runtimeRequest(requestID, title, detail, questions, resolution):
                if let resolution, canFoldStep {
                    pendingSteps.append(.permissionDecision(
                        itemID: item.id,
                        requestID: requestID,
                        title: title,
                        detail: detail,
                        questions: questions,
                        resolution: resolution
                    ))
                    pendingItems.append(item)
                } else {
                    flushPendingSteps()
                    segments.append(.item(item))
                }

            default:
                flushPendingSteps()
                segments.append(.item(item))
            }
        }
        flushPendingSteps()
        return segments
    }

    /// Returns item IDs in the trailing pre-reply/unanswered phase of an active turn so completed steps remain expanded until reply text starts.
    static func trailingPreReplyItemIDs(
        in items: [AgentTurnItem],
        isTurnActive: Bool,
        hasAssistantMarkdownFallback: Bool
    ) -> Set<UUID> {
        guard isTurnActive, !hasAssistantMarkdownFallback else { return [] }
        var ids = Set<UUID>()
        for item in items.reversed() {
            if case let .markdown(text) = item.kind,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                break
            }
            ids.insert(item.id)
        }
        return ids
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
    var onOpenChangedFileDiff: ((TurnChangedFile) -> Void)? = nil
    var onRewindConversation: ((UUID) -> Void)? = nil
    var onConfirmRollbackFiles: ((UUID, [TurnChangedFile], Bool) -> Void)? = nil
    var onRequestRollbackFiles: ((AgentTurnRecord, Int) -> Void)? = nil
    var onAskSelectionInCurrentThread: ((String) -> Void)? = nil
    var onOpenSelectionInSideChat: ((String) -> Void)? = nil
    var onPreviewImage: (([ChatAttachment], UUID) -> Void)? = nil

    @State private var hoveringUserBubble = false
    @State private var hoveringAssistantTurn = false
    @State private var showFullPrompt = false
    @State private var copiedUserPrompt = false
    @State private var copiedAssistantReply = false
    @State private var changedFilesExpanded = true
    @State private var showRollbackFilesSheet = false

    private var hasStructuredMarkdown: Bool {
        turn.items.contains {
            if case .markdown(let text) = $0.kind {
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    private var hasFallbackAssistantMarkdown: Bool {
        !hasStructuredMarkdown && !turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var segments: [AlmaTimelineSegment] {
        AlmaTimelineSegment.group(
            turn.items,
            isTurnActive: turn.status.isActive,
            hasAssistantMarkdownFallback: hasFallbackAssistantMarkdown
        )
    }

    private var trailingPreReplyItemIDs: Set<UUID> {
        AlmaTimelineSegment.trailingPreReplyItemIDs(
            in: turn.items,
            isTurnActive: turn.status.isActive,
            hasAssistantMarkdownFallback: hasFallbackAssistantMarkdown
        )
    }

    private var hasStructuredThinking: Bool {
        turn.items.contains {
            if case .thinking = $0.kind { return true }
            return false
        }
    }

    private var canOfferFileRollback: Bool {
        !turn.changedFiles.isEmpty
            && turn.checkpointID != nil
            && (onConfirmRollbackFiles != nil || onRollback != nil)
    }

    private var assistantPlainTextForActions: String {
        let structured = turn.items.compactMap { item -> String? in
            if case .markdown(let text) = item.kind {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }.joined(separator: "\n\n")
        if !structured.isEmpty { return structured }
        return turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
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

                let preReplyIDs = trailingPreReplyItemIDs
                ForEach(segments) { segment in
                    switch segment {
                    case .activityGroup(_, let steps):
                        AlmaActivityGroupView(
                            steps: steps,
                            repoRootPath: repoRootPath,
                            fallbackThinkingDuration: turn.thinkingDurationSeconds
                        )

                    case .toolGroup(_, let entries):
                        AlmaToolGroupView(entries: entries, repoRootPath: repoRootPath)

                    case .item(let item):
                        itemView(for: item, keepExpandedWhileActive: preReplyIDs.contains(item.id))
                    }
                }
                .animation(.snappy(duration: 0.2), value: segments.map(\.id))

                if !hasStructuredMarkdown && !turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    AlmaMarkdownView(
                        markdown: turn.assistantMarkdown,
                        repoRootPath: repoRootPath,
                        onOpenURL: onOpenURL,
                        onAskSelection: onAskSelectionInCurrentThread,
                        onSideChatSelection: onOpenSelectionInSideChat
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

                if !turn.changedFiles.isEmpty {
                    changedFilesStrip
                }

                if !turn.status.isActive && !assistantPlainTextForActions.isEmpty {
                    assistantActionBar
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
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    hoveringAssistantTurn = hovering
                }
            }
        }
        .sheet(isPresented: $showRollbackFilesSheet) {
            AlmaRollbackFilesSheet(
                turnNumber: turnNumber,
                files: turn.changedFiles,
                repoRootPath: repoRootPath,
                onOpenFileDiff: onOpenChangedFileDiff,
                onConfirm: { rollbackConversationToo in
                    if let onConfirmRollbackFiles {
                        onConfirmRollbackFiles(turn.id, turn.changedFiles, rollbackConversationToo)
                    } else if let onRollback {
                        onRollback(turn.id, !rollbackConversationToo)
                    }
                }
            )
        }
    }

    @ViewBuilder
    private func itemView(for item: AgentTurnItem, keepExpandedWhileActive: Bool = false) -> some View {
        switch item.kind {
        case let .thinking(text, isStreaming, durationSeconds):
            AlmaThinkingBlockView(
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds ?? turn.thinkingDurationSeconds,
                keepExpandedWhileActive: keepExpandedWhileActive
            )

        case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs):
            let entry = AlmaTimelineSegment.ToolCallEntry(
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
            AlmaActiveOperationCard(
                entry: entry,
                repoRootPath: repoRootPath,
                keepExpandedWhileActive: keepExpandedWhileActive
            )

        case let .markdown(text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AlmaMarkdownView(
                    markdown: text,
                    repoRootPath: repoRootPath,
                    onOpenURL: onOpenURL,
                    onAskSelection: onAskSelectionInCurrentThread,
                    onSideChatSelection: onOpenSelectionInSideChat
                )
            }

        case let .statusNote(text, isError):
            HStack(spacing: 6) {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.ui(size: 10.5))
                    .foregroundStyle(isError ? Color.difRemoved : Color.difText3)
                Text(AlmaPathFormatter.shortenPaths(in: text, repoRootPath: repoRootPath))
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
                repoRootPath: repoRootPath,
                onResolve: { res in
                    onResolveRuntimeRequest?(requestID, res)
                }
            )

        case let .error(message):
            errorBanner(message)
        }
    }

    // MARK: - Assistant Quick Action / Selection Bar

    @ViewBuilder
    private var assistantActionBar: some View {
        let showActions = hoveringAssistantTurn || copiedAssistantReply
        if onAskSelectionInCurrentThread != nil || onOpenSelectionInSideChat != nil || showActions {
            HStack(spacing: 6) {
                if showActions || onAskSelectionInCurrentThread != nil || onOpenSelectionInSideChat != nil {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(assistantPlainTextForActions, forType: .string)
                        copiedAssistantReply = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.3))
                            copiedAssistantReply = false
                        }
                    } label: {
                        Label(
                            copiedAssistantReply ? L("Copied", "已复制") : L("Copy", "复制"),
                            systemImage: copiedAssistantReply ? "checkmark" : "doc.on.doc"
                        )
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(copiedAssistantReply ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.difChip.opacity(0.7)))
                    }
                    .buttonStyle(.plain)
                    .opacity(showActions ? 1.0 : 0.72)

                    if let onAskSelectionInCurrentThread {
                        Button {
                            onAskSelectionInCurrentThread(selectionExcerpt())
                        } label: {
                            Label(L("Quote & Ask", "引用提问"), systemImage: "quote.bubble")
                                .font(.ui(size: 10, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.difChip.opacity(0.7)))
                        }
                        .buttonStyle(.plain)
                        .opacity(showActions ? 1.0 : 0.78)
                    }

                    if let onOpenSelectionInSideChat {
                        Button {
                            onOpenSelectionInSideChat(selectionExcerpt())
                        } label: {
                            Label(L("Side Chat", "旁聊"), systemImage: "bubble.left.and.bubble.right")
                                .font(.ui(size: 10, weight: .medium))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.difAccent.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .opacity(showActions ? 1.0 : 0.85)
                    }
                }

                Spacer(minLength: 0)
            }
        }
    }

    private func selectionExcerpt() -> String {
        let trimmed = assistantPlainTextForActions.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 280 { return trimmed }
        return String(trimmed.prefix(280)) + "…"
    }

    // MARK: - Per-Turn Changed Files Strip

    private var changedFilesStrip: some View {
        let totalAdd = turn.changedFiles.reduce(0) { $0 + $1.additions }
        let totalDel = turn.changedFiles.reduce(0) { $0 + $1.deletions }

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    changedFilesExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)

                    Text(L("Modified \(turn.changedFiles.count) files", "修改了 \(turn.changedFiles.count) 个文件"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)

                    if totalAdd > 0 || totalDel > 0 {
                        HStack(spacing: 3) {
                            if totalAdd > 0 {
                                Text("+\(totalAdd)")
                                    .font(.code(10, weight: .semibold))
                                    .foregroundStyle(Color.difAdded)
                            }
                            if totalDel > 0 {
                                Text("-\(totalDel)")
                                    .font(.code(10, weight: .semibold))
                                    .foregroundStyle(Color.difRemoved)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: changedFilesExpanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.difText3)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.difPanel.opacity(0.7))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 0.75)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if changedFilesExpanded {
                AlmaWrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(turn.changedFiles) { file in
                        changedFileChip(file)
                    }
                }
            }
        }
    }

    private func changedFileChip(_ file: TurnChangedFile) -> some View {
        let name = URL(fileURLWithPath: file.path).lastPathComponent
        let statusColor: Color = switch file.statusCode.uppercased() {
        case "A": .difAdded
        case "D": .difRemoved
        case "R": Color(nsColor: Palette.status(.renamed))
        default: .difAccent
        }

        return Button {
            onOpenChangedFileDiff?(file)
        } label: {
            HStack(spacing: 5) {
                Text(file.statusCode.uppercased())
                    .font(.code(9.5, weight: .bold))
                    .foregroundStyle(statusColor)

                Text(name)
                    .font(.code(10.5, weight: .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)

                if file.additions > 0 {
                    Text("+\(file.additions)")
                        .font(.code(9.5, weight: .semibold))
                        .foregroundStyle(Color.difAdded)
                }
                if file.deletions > 0 {
                    Text("-\(file.deletions)")
                        .font(.code(9.5, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.difChip.opacity(0.68))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: 0.6)
            )
        }
        .buttonStyle(.plain)
        .help(file.path)
    }

    // MARK: - User Bubble

    private var userBubbleRow: some View {
        let imageAttachments = turn.attachments.filter { $0.kind == .image }
        let fileAttachments = turn.attachments.filter { $0.kind != .image }
        let hasText = !turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasExpandablePrompt = (turn.fullPrompt != nil && turn.fullPrompt != turn.userMessage)
        let showTextBubble = hasText || !fileAttachments.isEmpty || hasExpandablePrompt
        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 12,
            bottomLeadingRadius: 12,
            bottomTrailingRadius: 12,
            topTrailingRadius: imageAttachments.isEmpty ? 12 : 6,
            style: .continuous
        )

        return VStack(alignment: .trailing, spacing: 5) {
            if !imageAttachments.isEmpty {
                HStack {
                    Spacer(minLength: 36)
                    AgentMessageImageGallery(
                        attachments: imageAttachments,
                        tightBottomCorner: showTextBubble,
                        onPreviewImage: { selectedID in
                            onPreviewImage?(imageAttachments, selectedID)
                        }
                    )
                }
            }

            if showTextBubble {
                HStack {
                    Spacer(minLength: 36)
                    VStack(alignment: .leading, spacing: 7) {
                        if !fileAttachments.isEmpty {
                            attachmentStrip(fileAttachments)
                        }

                        if hasText {
                            Text(turn.userMessage)
                                .font(.ui(size: 12.5))
                                .foregroundStyle(Color.difText)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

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
                    bubbleShape
                        .fill(Color.difSelection.opacity(0.72))
                )
                .overlay(
                    bubbleShape
                        .strokeBorder(Color.difAccent.opacity(0.24), lineWidth: 0.75)
                )
                .frame(maxWidth: 480, alignment: .trailing)
                }
            }

            HStack(spacing: 6) {
                Spacer()
                if hoveringUserBubble || copiedUserPrompt {
                    if hasText {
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
                    }

                    if let onRewindConversation {
                        Button {
                            onRewindConversation(turn.id)
                        } label: {
                            Label(
                                L("Rewind Chat", "回滚会话"),
                                systemImage: "arrow.uturn.backward"
                            )
                            .font(.ui(size: 10, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.difChip))
                        }
                        .buttonStyle(.plain)
                        .help(L("Rewind conversation to this turn without modifying files on disk", "仅回滚对话到此轮，不修改磁盘上的文件"))
                    }

                    if canOfferFileRollback {
                        Button {
                            if let onRequestRollbackFiles {
                                onRequestRollbackFiles(turn, turnNumber)
                            } else {
                                showRollbackFilesSheet = true
                            }
                        } label: {
                            Label(
                                L("Rollback Files…", "回滚文件…"),
                                systemImage: "doc.badge.arrow.up"
                            )
                            .font(.ui(size: 10, weight: .medium))
                            .foregroundStyle(Color.difRemoved)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.difRemoved.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .help(L("Inspect modified files and confirm rolling back workspace files to before this turn", "预览修改的文件并确认是否恢复到本轮开始前的状态"))
                    }
                }

                // Always display turn number and sent timestamp without requiring hover.
                Text("#\(turnNumber) · \(formatClockTime(turn.startedAt))")
                    .font(.code(9.5))
                    .foregroundStyle(Color.difText3)
                    .help(formatFullDateTime(turn.startedAt))
            }
            .frame(height: UI.s(20))
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                hoveringUserBubble = hovering
            }
        }
    }

    private func attachmentStrip(_ attachments: [ChatAttachment]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(attachments) { attachment in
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

// MARK: - Stacked Activity Group Bar (Mixed Thinking + Tools)

/// Alma-style stacked circular icon summary bar folding consecutive completed thinking and tool-call steps.
struct AlmaActivityGroupView: View {
    let steps: [AlmaTimelineSegment.ActivityStep]
    var repoRootPath: String? = nil
    var fallbackThinkingDuration: TimeInterval? = nil

    @State private var expanded = false

    private var toolEntries: [AlmaTimelineSegment.ToolCallEntry] {
        steps.compactMap {
            if case .toolCall(let entry) = $0 { return entry }
            return nil
        }
    }

    private var thinkingCount: Int {
        steps.reduce(0) { count, step in
            if case .thinking = step { return count + 1 }
            return count
        }
    }

    private var permissionSteps: [RuntimeRequestResolution] {
        steps.compactMap {
            if case let .permissionDecision(_, _, _, _, _, resolution) = $0 { return resolution }
            return nil
        }
    }

    private var totalThinkingSeconds: TimeInterval {
        var total: TimeInterval = 0
        for step in steps {
            if case .thinking(_, _, let duration) = step {
                total += duration ?? 0
            }
        }
        if total <= 0, thinkingCount == 1, let fallbackThinkingDuration {
            return fallbackThinkingDuration
        }
        return total
    }

    private var totalToolDurationMs: Int? {
        let sum = toolEntries.compactMap(\.durationMs).reduce(0, +)
        return sum > 0 ? sum : nil
    }

    private var hasFailure: Bool {
        toolEntries.contains {
            $0.status == .outputError || $0.status == .outputDenied || $0.status == .permissionDenied
        } || permissionSteps.contains {
            $0.decision == .denyOnce || $0.decision == .denyAlways
        }
    }

    private var summaryText: String {
        let toolCount = toolEntries.count
        let permissionCount = permissionSteps.count

        if thinkingCount == 0 && permissionCount == 0 && toolCount == 1, let single = toolEntries.first {
            return AlmaPathFormatter.shortenPaths(in: single.title, repoRootPath: repoRootPath)
        }

        var parts: [String] = []
        if thinkingCount > 0 {
            if totalThinkingSeconds >= 0.5 {
                let sec = Int(totalThinkingSeconds.rounded())
                parts.append(L("Thought \(sec)s", "思考了 \(sec)s"))
            } else if toolCount == 0 && permissionCount == 0 {
                parts.append(L("Thought \(thinkingCount) steps", "思考了 \(thinkingCount) 段"))
            } else {
                parts.append(L("Thought", "思考"))
            }
        }

        if toolCount > 0 {
            let toolPhrase = toolCount == 1 ? L("1 tool", "1 个工具") : L("\(toolCount) tools", "\(toolCount) 个工具")
            if permissionCount == 0 {
                parts.append(L("Used \(toolPhrase)", "用了 \(toolPhrase)"))
            } else {
                parts.append(L(toolPhrase, "用了 \(toolPhrase)"))
            }
        }

        if permissionCount > 0 {
            let permPhrase = permissionCount == 1
                ? L("1 approval", "1 项权限")
                : L("\(permissionCount) approvals", "\(permissionCount) 项权限")
            parts.append(permPhrase)
        }

        return parts.joined(separator: " · ")
    }

    private var badgeSteps: [AlmaTimelineSegment.ActivityStep] {
        Array(steps.prefix(7))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    // Stacked overlapping circular badges (spacing: -6) matching Alma's activity bar.
                    HStack(spacing: -6) {
                        ForEach(Array(badgeSteps.enumerated()), id: \.element.id) { idx, step in
                            stepBadge(for: step)
                                .zIndex(Double(badgeSteps.count - idx))
                        }
                    }

                    Text(summaryText)
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if steps.count > badgeSteps.count {
                        Text("+\(steps.count - badgeSteps.count)")
                            .font(.code(9.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                    }

                    Spacer(minLength: 4)

                    if let ms = totalToolDurationMs {
                        Text(formatDurationMs(ms))
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                    }

                    if hasFailure {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difRemoved)
                    }

                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 9, weight: .bold))
                        .foregroundStyle(Color.difText3)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.difPanel)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(hasFailure ? Color.difRemoved.opacity(0.32) : Color.difHairline, lineWidth: 0.85)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps) { step in
                        switch step {
                        case let .thinking(_, text, duration):
                            AlmaThinkingBlockView(
                                text: text,
                                isStreaming: false,
                                durationSeconds: duration ?? fallbackThinkingDuration
                            )
                        case .toolCall(let entry):
                            AlmaToolEntryRow(entry: entry, repoRootPath: repoRootPath)
                        case let .permissionDecision(_, requestID, title, detail, questions, resolution):
                            AlmaRuntimeRequestCard(
                                requestID: requestID,
                                title: title,
                                detail: detail,
                                questions: questions,
                                resolution: resolution,
                                repoRootPath: repoRootPath,
                                onResolve: { _ in }
                            )
                        }
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.difPanel.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 0.75)
                )
            }
        }
    }

    private func stepBadge(for step: AlmaTimelineSegment.ActivityStep) -> some View {
        let (symbol, tint) = iconAndTint(for: step)
        return ZStack {
            Circle()
                .fill(Color.difPanel)
            Circle()
                .fill(tint.opacity(0.16))
            Image(systemName: symbol)
                .font(.ui(size: 9.5, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: 20, height: 20)
        .overlay(
            Circle()
                .strokeBorder(Color.difWindow, lineWidth: 1.5)
        )
    }

    private func iconAndTint(for step: AlmaTimelineSegment.ActivityStep) -> (String, Color) {
        switch step {
        case .thinking:
            return ("brain", .difAccent)
        case .toolCall(let entry):
            if entry.status == .outputError || entry.status == .outputDenied || entry.status == .permissionDenied {
                return (almaToolSymbol(kind: entry.kind, title: entry.title), .difRemoved)
            }
            let sym = almaToolSymbol(kind: entry.kind, title: entry.title)
            let tint: Color = switch sym {
            case "terminal": .orange
            case "pencil.line": .difAdded
            case "magnifyingglass": .difAccent
            case "globe": Color(nsColor: Palette.status(.renamed))
            default: .difText2
            }
            return (sym, tint)
        case let .permissionDecision(_, _, _, _, questions, resolution):
            switch resolution.decision {
            case .allowOnce, .allowAlways, .submitAnswers:
                return (questions.isEmpty ? "checkmark.shield.fill" : "questionmark.bubble.fill", .difAdded)
            case .denyOnce, .denyAlways:
                return ("hand.raised.slash.fill", .difRemoved)
            case .cancel:
                return ("hand.raised", .difText3)
            }
        }
    }
}

private func almaToolSymbol(kind: String?, title: String) -> String {
    switch kind?.lowercased() {
    case "read", "view": return "doc.text"
    case "search", "grep", "glob", "find": return "magnifyingglass"
    case "execute", "bash", "shell", "command", "run": return "terminal"
    case "edit", "write", "delete", "move", "patch": return "pencil.line"
    case "fetch", "web", "browser": return "globe"
    default: break
    }
    let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.hasPrefix("read ") || lower.hasPrefix("view ") || lower.contains("read_file") {
        return "doc.text"
    }
    if lower.hasPrefix("grep") || lower.hasPrefix("search") || lower.hasPrefix("find") || lower.hasPrefix("glob") {
        return "magnifyingglass"
    }
    if lower.hasPrefix("bash") || lower.hasPrefix("run ") || lower.hasPrefix("exec") || lower.contains("command") || lower.hasPrefix("sh ") {
        return "terminal"
    }
    if lower.hasPrefix("edit") || lower.hasPrefix("write") || lower.hasPrefix("create ") || lower.hasPrefix("delete ") {
        return "pencil.line"
    }
    if lower.hasPrefix("fetch") || lower.hasPrefix("web") || lower.contains("http") {
        return "globe"
    }
    return "wrench.and.screwdriver"
}

// MARK: - Thinking Block

/// Collapsible reasoning block with shimmer-while-streaming, auto-expand/auto-scroll during active streaming,
/// and smooth auto-collapse on completion unless pinned open by the user.
struct AlmaThinkingBlockView: View {
    let text: String
    let isStreaming: Bool
    let durationSeconds: TimeInterval?
    var keepExpandedWhileActive: Bool = false

    @State private var expanded = false
    @State private var userPinnedOpen = false
    @State private var shimmerPhase: CGFloat = -0.6

    private var shouldStayOpen: Bool {
        isStreaming || keepExpandedWhileActive
    }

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
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    expanded.toggle()
                }
                userPinnedOpen = expanded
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
                if shouldStayOpen {
                    expanded = true
                    userPinnedOpen = false
                }
                if isStreaming {
                    startShimmer()
                }
            }
            .onChange(of: isStreaming) { _, active in
                if active {
                    startShimmer()
                }
            }
            .onChange(of: shouldStayOpen) { _, keepOpen in
                if keepOpen {
                    userPinnedOpen = false
                    withAnimation(.snappy(duration: 0.18)) {
                        expanded = true
                    }
                } else if !userPinnedOpen {
                    withAnimation(.snappy(duration: 0.18)) {
                        expanded = false
                    }
                }
            }

            if expanded && !trimmedText.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(text)
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText2)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Color.clear
                                .frame(height: 1)
                                .id("thinking-stream-bottom")
                        }
                        .padding(10)
                    }
                    .frame(maxHeight: 220)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.difChip.opacity(0.5))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isStreaming ? Color.difAccent.opacity(0.32) : Color.difHairline, lineWidth: 0.75)
                    )
                    .onAppear {
                        if isStreaming {
                            proxy.scrollTo("thinking-stream-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: text) { _, _ in
                        if isStreaming {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo("thinking-stream-bottom", anchor: .bottom)
                            }
                        }
                    }
                }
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

// MARK: - Active Operation Card (Separated While Streaming/Running)

/// Expanded live card for an actively running tool call kept outside the completed activity stack until it finishes.
struct AlmaActiveOperationCard: View {
    let entry: AlmaTimelineSegment.ToolCallEntry
    var repoRootPath: String? = nil
    var keepExpandedWhileActive: Bool = false

    @State private var expanded = true
    @State private var userPinnedOpen = false

    private var shouldStayOpen: Bool {
        entry.isRunning || keepExpandedWhileActive
    }

    private var shortenedTitle: String {
        AlmaPathFormatter.shortenPaths(in: entry.title, repoRootPath: repoRootPath)
    }

    private var shortenedInput: String? {
        guard let input = entry.input, !input.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: input, repoRootPath: repoRootPath)
    }

    private var shortenedOutput: String? {
        guard let output = entry.output, !output.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: output, repoRootPath: repoRootPath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    expanded.toggle()
                }
                userPinnedOpen = expanded
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: almaToolSymbol(kind: entry.kind, title: entry.title))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(entry.isRunning ? Color.orange : Color.difAccent)

                    Text(shortenedTitle)
                        .font(.code(11.5, weight: .medium))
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

                    Spacer(minLength: 6)

                    if let ms = entry.durationMs {
                        Text(formatDurationMs(ms))
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                    }

                    AlmaToolStatusBadge(status: entry.status)

                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 9, weight: .bold))
                        .foregroundStyle(Color.difText3)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded && (shortenedInput != nil || shortenedOutput != nil) {
                Rectangle()
                    .fill(Color.difHairline)
                    .frame(height: 0.75)

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            if let input = shortenedInput {
                                Text(L("Input", "输入"))
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                                Text(input)
                                    .font(.code(10.5))
                                    .foregroundStyle(Color.difText2)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difWindow.opacity(0.65)))
                            }
                            if let output = shortenedOutput {
                                Text(L("Output", "输出"))
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                                Text(output)
                                    .font(.code(10.5))
                                    .foregroundStyle(Color.difText)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difWindow.opacity(0.85)))
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("active-op-bottom")
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 220)
                    .onAppear {
                        if entry.isRunning {
                            proxy.scrollTo("active-op-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: entry.output) { _, _ in
                        if entry.isRunning {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo("active-op-bottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: entry.input) { _, _ in
                        if entry.isRunning {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo("active-op-bottom", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.difPanel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(entry.isRunning ? Color.orange.opacity(0.38) : Color.difHairline, lineWidth: 1)
        )
        .onAppear {
            expanded = shouldStayOpen
            if shouldStayOpen {
                userPinnedOpen = false
            }
        }
        .onChange(of: shouldStayOpen) { _, keepOpen in
            if keepOpen {
                userPinnedOpen = false
                withAnimation(.snappy(duration: 0.18)) {
                    expanded = true
                }
            } else if !userPinnedOpen {
                withAnimation(.snappy(duration: 0.18)) {
                    expanded = false
                }
            }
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
            return AlmaPathFormatter.shortenPaths(in: first.title, repoRootPath: repoRootPath)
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
                    Image(systemName: entries.count == 1 ? almaToolSymbol(kind: entries[0].kind, title: entries[0].title) : "wrench.and.screwdriver")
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
}

private struct AlmaToolEntryRow: View {
    let entry: AlmaTimelineSegment.ToolCallEntry
    let repoRootPath: String?

    @State private var showDetail = false
    @State private var userPinnedOpen = false

    private var shortenedTitle: String {
        AlmaPathFormatter.shortenPaths(in: entry.title, repoRootPath: repoRootPath)
    }

    private var shortenedInput: String? {
        guard let input = entry.input, !input.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: input, repoRootPath: repoRootPath)
    }

    private var shortenedOutput: String? {
        guard let output = entry.output, !output.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: output, repoRootPath: repoRootPath)
    }

    private var hasPayload: Bool {
        shortenedInput != nil || shortenedOutput != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasPayload || entry.isRunning else { return }
                withAnimation(.snappy(duration: 0.14)) {
                    showDetail.toggle()
                }
                userPinnedOpen = showDetail
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: almaToolSymbol(kind: entry.kind, title: entry.title))
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difText2)

                    Text(shortenedTitle)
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

            if showDetail && hasPayload {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            if let input = shortenedInput {
                                Text(L("Input", "输入"))
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                                Text(input)
                                    .font(.code(10.5))
                                    .foregroundStyle(Color.difText2)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difWindow.opacity(0.65)))
                            }
                            if let output = shortenedOutput {
                                Text(L("Output", "输出"))
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                                Text(output)
                                    .font(.code(10.5))
                                    .foregroundStyle(Color.difText)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difWindow.opacity(0.85)))
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("tool-row-bottom")
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: 220)
                    .onAppear {
                        if entry.isRunning {
                            proxy.scrollTo("tool-row-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: entry.output) { _, _ in
                        if entry.isRunning {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo("tool-row-bottom", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.difChip.opacity(0.55))
        )
        .onAppear {
            if entry.isRunning {
                showDetail = true
                userPinnedOpen = false
            }
        }
        .onChange(of: entry.isRunning) { _, running in
            if running {
                userPinnedOpen = false
                withAnimation(.snappy(duration: 0.18)) {
                    showDetail = true
                }
            } else if !userPinnedOpen {
                withAnimation(.snappy(duration: 0.18)) {
                    showDetail = false
                }
            }
        }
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
/// Pending requests stay expanded with decision buttons; resolved requests collapse by default into a compact single line.
struct AlmaRuntimeRequestCard: View {
    let requestID: String
    let title: String
    let detail: String?
    let questions: [UserInputQuestion]
    let resolution: RuntimeRequestResolution?
    var repoRootPath: String? = nil
    let onResolve: (RuntimeRequestResolution) -> Void

    @State private var selectedOptions: [String: Set<String>] = [:]
    @State private var freeTextAnswers: [String: String] = [:]
    @State private var expandedResolved = false

    private var normalizedTitle: String {
        AlmaPathFormatter.shortenPaths(in: title, repoRootPath: repoRootPath)
    }

    private var normalizedDetail: String? {
        guard let detail, !detail.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: detail, repoRootPath: repoRootPath)
    }

    var body: some View {
        if let resolution {
            resolvedCompactCard(resolution)
        } else {
            pendingExpandedCard
        }
    }

    private var pendingExpandedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: questions.isEmpty ? "hand.raised.fill" : "questionmark.bubble.fill")
                    .font(.ui(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(normalizedTitle)
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer(minLength: 8)
                Text(L("Action Required", "需要确认"))
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
            }

            if let detailText = normalizedDetail {
                Text(detailText)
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

            if questions.isEmpty {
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
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
        )
    }

    private func resolvedCompactCard(_ resolution: RuntimeRequestResolution) -> some View {
        let hasExpandableContent = normalizedDetail != nil || !resolution.answers.isEmpty
        let iconName: String = switch resolution.decision {
        case .allowOnce, .allowAlways, .submitAnswers:
            questions.isEmpty ? "checkmark.shield.fill" : "questionmark.bubble.fill"
        case .denyOnce, .denyAlways:
            "hand.raised.slash.fill"
        case .cancel:
            "hand.raised"
        }
        let iconColor: Color = switch resolution.decision {
        case .allowOnce, .allowAlways, .submitAnswers: .difAdded
        case .denyOnce, .denyAlways: .difRemoved
        case .cancel: .difText3
        }

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasExpandableContent else { return }
                withAnimation(.snappy(duration: 0.16)) {
                    expandedResolved.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: iconName)
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(iconColor)

                    Text(normalizedTitle)
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 6)

                    resolutionBadge(resolution)

                    if hasExpandableContent {
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.difText3)
                            .rotationEffect(.degrees(expandedResolved ? 90 : 0))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expandedResolved && hasExpandableContent {
                Rectangle()
                    .fill(Color.difHairline)
                    .frame(height: 0.75)

                VStack(alignment: .leading, spacing: 6) {
                    resolvedSummary(resolution)

                    if let detailText = normalizedDetail {
                        ScrollView {
                            Text(detailText)
                                .font(.code(10.5))
                                .foregroundStyle(Color.difText2)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                        .padding(7)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.difChip.opacity(0.55))
                        )
                    }
                }
                .padding(8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.difPanel.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 0.75)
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

/// Compact collapsible trace bar displaying status, completion time, tokens, cache hit %, TTFT, tool count, and duration.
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

    private var cacheDisplayValue: String? {
        guard let trace else { return nil }
        if let hitRate = trace.cacheHitRate, (trace.cachedInputTokens ?? 0) > 0 {
            return "\(Int((hitRate * 100).rounded()))%"
        }
        if let cached = trace.cachedInputTokens, cached > 0 {
            return formatTokenCount(cached)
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
                HStack(alignment: .center, spacing: 6) {
                    AlmaWrapLayout(horizontalSpacing: 8, verticalSpacing: 4) {
                        statusChip

                        if !status.isActive, let finishedAt {
                            Text(formatClockTime(finishedAt))
                                .font(.code(9.5))
                                .foregroundStyle(Color.difText3)
                                .help(formatFullDateTime(finishedAt))
                        }

                        if let trace {
                            if let input = trace.inputTokens {
                                metricPill(label: "in", value: formatTokenCount(input))
                            }
                            if let output = trace.outputTokens {
                                metricPill(label: "out", value: formatTokenCount(output))
                            }
                            if let cacheValue = cacheDisplayValue {
                                metricPill(label: "cache", value: cacheValue, tint: .difAdded)
                            }
                            if let ttft = trace.firstTokenLatencyMs, ttft >= 0 {
                                metricPill(label: "TTFT", value: formatLatencySeconds(ttft))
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
                .padding(.vertical, 4.5)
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
                    if let ttft = trace.firstTokenLatencyMs, ttft >= 0 {
                        detailCell("First Token (TTFT)", formatLatencySeconds(ttft))
                    }
                    if let used = trace.effectiveUsedContextTokens, let limit = trace.contextWindowTokens, limit > 0 {
                        let pct = trace.contextUsageFraction.map { String(format: " (%.1f%%)", $0 * 100) } ?? ""
                        detailCell("Context Used / Window", "\(formatTokenCount(used)) / \(formatTokenCount(limit))\(pct)")
                    } else if let v = trace.contextWindowTokens {
                        detailCell("Context Window", formatTokenCount(v))
                    }
                    detailCell("Tool Calls", "\(trace.toolCallsCount)")
                    if trace.stepsCount > 0 { detailCell("Steps", "\(trace.stepsCount)") }
                    if let ms = computedDurationMs { detailCell("Duration", formatDurationMs(ms)) }
                    detailCell("Started", formatClockTime(startedAt))
                    if let finishedAt { detailCell("Finished", formatClockTime(finishedAt)) }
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

// MARK: - Wrapping Flow Layout

/// Lightweight flow layout wrapping telemetry pills and changed-file chips cleanly in narrow panes.
private struct AlmaWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0 && rowWidth + horizontalSpacing + size.width > maxWidth {
                totalHeight += rowHeight + verticalSpacing
                maxRowWidth = max(maxRowWidth, rowWidth)
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth = rowWidth == 0 ? size.width : rowWidth + horizontalSpacing + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalHeight += rowHeight
        maxRowWidth = max(maxRowWidth, rowWidth)
        return CGSize(width: maxWidth.isFinite ? max(maxRowWidth, min(maxWidth, maxRowWidth)) : maxRowWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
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

private func formatClockTime(_ date: Date) -> String {
    let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
    return String(format: "%02d:%02d:%02d", comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0)
}

private func formatFullDateTime(_ date: Date) -> String {
    let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    return String(
        format: "%04d-%02d-%02d %02d:%02d:%02d",
        comps.year ?? 0, comps.month ?? 0, comps.day ?? 0,
        comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0
    )
}

private func formatLatencySeconds(_ ms: Int) -> String {
    if ms >= 60_000 {
        return formatDurationMs(ms)
    }
    return String(format: "%.2fs", Double(ms) / 1000.0)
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
