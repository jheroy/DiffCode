import AppKit
import SwiftUI

// MARK: - View Modes & Filters

/// Display layout mode for the Swarm Board drawer.
enum SwarmBoardViewMode: String, Hashable, CaseIterable, Sendable {
    case threaded
    case timeline
}

/// Quick status filter for Swarm Board messages.
enum SwarmBoardStatusFilter: String, Hashable, CaseIterable, Sendable {
    case all
    case done
    case alert

    var title: String {
        switch self {
        case .all: return L("All", "全部")
        case .done: return "[done]"
        case .alert: return L("Alerts", "告警")
        }
    }
}

/// Topic or channel filter pill selection.
enum SwarmBoardTopicFilter: Hashable, Sendable {
    case all
    case thread(id: String)
    case channel(String)
}

// MARK: - Thread Tree Builder

/// Builds a cycle-safe, depth-bounded floor tree from flat Swarm Board messages.
enum SwarmBoardTreeBuilder {
    struct ReplyNode: Identifiable, Equatable, Sendable {
        let message: SwarmBoardMessage
        let depth: Int
        let visualIndentLevel: Int

        var id: Int { message.seq }
    }

    struct ThreadGroup: Identifiable, Equatable, Sendable {
        let root: SwarmBoardMessage
        let replies: [ReplyNode]

        var id: Int { root.seq }
    }

    static let maxVisualIndentLevel = 3

    static func buildThreads(from messages: [SwarmBoardMessage]) -> [ThreadGroup] {
        let sorted = messages.sorted { $0.seq < $1.seq }
        guard !sorted.isEmpty else { return [] }

        var bySeq: [Int: SwarmBoardMessage] = [:]
        bySeq.reserveCapacity(sorted.count)
        for message in sorted {
            bySeq[message.seq] = message
        }

        var childrenByParent: [Int: [SwarmBoardMessage]] = [:]
        var naturalRoots: [SwarmBoardMessage] = []

        for message in sorted {
            if let parentSeq = message.inferredParentSeq,
               parentSeq != message.seq,
               bySeq[parentSeq] != nil {
                childrenByParent[parentSeq, default: []].append(message)
            } else {
                naturalRoots.append(message)
            }
        }

        var visited: Set<Int> = []
        visited.reserveCapacity(sorted.count)
        var groups: [ThreadGroup] = []

        func collectDescendants(parentSeq: Int, depth: Int, into replies: inout [ReplyNode]) {
            guard let children = childrenByParent[parentSeq] else { return }
            for child in children {
                guard visited.insert(child.seq).inserted else { continue }
                let clampedIndent = min(depth, maxVisualIndentLevel)
                replies.append(ReplyNode(message: child, depth: depth, visualIndentLevel: clampedIndent))
                collectDescendants(parentSeq: child.seq, depth: depth + 1, into: &replies)
            }
        }

        for root in naturalRoots {
            guard visited.insert(root.seq).inserted else { continue }
            var replies: [ReplyNode] = []
            collectDescendants(parentSeq: root.seq, depth: 1, into: &replies)
            groups.append(ThreadGroup(root: root, replies: replies))
        }

        // Cycle-breaking fallback: if any messages only participate in disconnected cycles,
        // promote the lowest-seq remaining message as a root so every message renders once.
        if visited.count < sorted.count {
            for candidate in sorted where !visited.contains(candidate.seq) {
                guard visited.insert(candidate.seq).inserted else { continue }
                var replies: [ReplyNode] = []
                collectDescendants(parentSeq: candidate.seq, depth: 1, into: &replies)
                groups.append(ThreadGroup(root: candidate, replies: replies))
            }
        }

        return groups.sorted { $0.root.seq < $1.root.seq }
    }

    static func rootSeqMap(from groups: [ThreadGroup]) -> [Int: Int] {
        var map: [Int: Int] = [:]
        for group in groups {
            map[group.root.seq] = group.root.seq
            for reply in group.replies {
                map[reply.message.seq] = group.root.seq
            }
        }
        return map
    }
}

// MARK: - Formatting & Palette Helpers

enum SwarmBoardFormatting {
    static let previewMaxCharacters = 280
    static let previewMaxLines = 7

    struct StatusBadgeSpec: Equatable, Sendable {
        let label: String
        let isDone: Bool
        let isAlert: Bool
        let isWarning: Bool
    }

    static func normalizeAgentName(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("@") {
            trimmed.removeFirst()
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isCoordinatorMember(_ member: SwarmMemberSnapshot) -> Bool {
        member.isCoordinator
    }

    static func isKilledMember(_ member: SwarmMemberSnapshot) -> Bool {
        member.isKilledState
    }

    static func memberStatusColor(_ member: SwarmMemberSnapshot) -> Color {
        if member.isKilledState {
            return Color.difText3
        }
        if member.isStoppedState {
            return Color.difText3.opacity(0.65)
        }
        if member.isWaitingState {
            return Color.orange
        }
        if member.isActivelyWorking {
            let wake = member.wakeMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return wake == "working" ? Color.indigo : Color.difAdded
        }
        return Color.difText3.opacity(0.65)
    }

    static func memberStatusLabel(_ member: SwarmMemberSnapshot) -> String {
        if member.isKilledState {
            return L("Killed", "已结束")
        }
        if member.isStoppedState {
            return L("Stopped", "已停止")
        }
        if member.isWaitingState {
            return L("Waiting for mentions", "等待 @ 唤醒")
        }
        if member.isActivelyWorking {
            let wake = member.wakeMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return wake == "working" ? L("Working", "工作中") : L("Running", "运行中")
        }
        return L("Idle", "空闲")
    }

    static func agentAccentColor(name: String, isCoordinator: Bool, isDark: Bool) -> Color {
        if isCoordinator {
            return Color.difMovedAccent
        }
        let normalized = normalizeAgentName(name)
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let lightPalette: [UInt32] = [
            0x0D9488, // teal
            0x2563EB, // blue
            0x059669, // emerald
            0xD97706, // amber
            0xDB2777, // rose
            0x0284C7, // sky
            0x9333EA, // purple
            0xC2410C, // rust
        ]
        let darkPalette: [UInt32] = [
            0x2DD4BF, // teal
            0x60A5FA, // blue
            0x34D399, // emerald
            0xFBBF24, // amber
            0xF472B6, // rose
            0x38BDF8, // sky
            0xC084FC, // purple
            0xFB923C, // orange
        ]
        let palette = isDark ? darkPalette : lightPalette
        let hex = palette[Int(hash % UInt64(palette.count))]
        return Color(NSColor(hex: hex))
    }

    static func statusBadgeSpec(for rawTag: String?) -> StatusBadgeSpec? {
        guard let trimmed = rawTag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        let isDone = lower == "done" || lower == "completed" || lower == "complete" || lower == "ok"
        let isWarning = lower == "stall" || lower == "stalled" || lower == "warn" || lower == "warning" || lower == "waiting"
        let isAlert = isWarning || lower == "blocked" || lower == "error" || lower == "failed" || lower == "fail" || lower == "alert"
        return StatusBadgeSpec(label: trimmed, isDone: isDone, isAlert: isAlert, isWarning: isWarning)
    }

    static func isDoneMessage(_ message: SwarmBoardMessage) -> Bool {
        if let spec = statusBadgeSpec(for: message.statusTag), spec.isDone {
            return true
        }
        return message.text.localizedCaseInsensitiveContains("[done]")
    }

    static func isAlertMessage(_ message: SwarmBoardMessage) -> Bool {
        if let spec = statusBadgeSpec(for: message.statusTag), spec.isAlert {
            return true
        }
        let lowerKind = message.kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if lowerKind == "alert" || lowerKind == "error" || lowerKind == "stall" {
            return true
        }
        let lowerText = message.text.lowercased()
        return lowerText.contains("[stall]")
            || lowerText.contains("[blocked]")
            || lowerText.contains("[error]")
            || lowerText.contains("[alert]")
    }

    static func singleLineSnippet(_ text: String, maxChars: Int = 64) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count > maxChars else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxChars)
        return String(collapsed[..<idx]) + "…"
    }

    static func truncatedMarkdownPreview(
        _ text: String,
        maxChars: Int = previewMaxCharacters,
        maxLines: Int = previewMaxLines
    ) -> (preview: String, isTruncated: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false) }

        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        let needsTruncation = trimmed.count > maxChars || lines.count > maxLines
        guard needsTruncation else {
            return (trimmed, false)
        }

        var candidate = lines.prefix(maxLines).joined(separator: "\n")
        if candidate.count > maxChars {
            let cutIndex = candidate.index(candidate.startIndex, offsetBy: maxChars)
            candidate = String(candidate[..<cutIndex])
            if let lastSpace = candidate.lastIndex(where: { $0 == " " || $0 == "\n" }),
               candidate.distance(from: candidate.startIndex, to: lastSpace) > maxChars / 2 {
                candidate = String(candidate[..<lastSpace])
            }
        }
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.isEmpty {
            candidate = String(trimmed.prefix(maxChars))
        }

        // Balance unclosed fenced code block so truncated Markdown renders cleanly.
        let fenceCount = candidate.components(separatedBy: "```").count - 1
        if fenceCount % 2 != 0 {
            candidate += "\n…\n```"
        } else {
            candidate += "…"
        }
        return (candidate, true)
    }

    static func formattedTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(.dateTime.hour().minute().second())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

// MARK: - Precomputed Derived Index (Eliminates Per-Card O(N^2) Rebuilds)

/// Precomputed member/message lookup tables, filtered streams, and thread trees for a single
/// Swarm Board frame so `ForEach` rows perform O(1) dictionary/set lookups instead of O(N) rebuilds per card.
struct SwarmBoardDerivedIndex: Equatable, Sendable {
    let orderedMembers: [SwarmMemberSnapshot]
    let membersByNormalizedName: [String: SwarmMemberSnapshot]
    let allMessagesBySeq: [Int: SwarmBoardMessage]
    let distinctChannels: [String]
    let shouldShowChannelPills: Bool
    let filteredMessages: [SwarmBoardMessage]
    let filteredMessageSeqs: Set<Int>
    let threadGroups: [SwarmBoardTreeBuilder.ThreadGroup]
    let rootSeqByMessageSeq: [Int: Int]
    let subagentSessionIDs: Set<String>

    static func build(
        boardState: SwarmBoardState,
        subagentEntries: [AgentThreadRecord.SubagentEntry] = [],
        selectedMemberName: String? = nil,
        selectedTopic: SwarmBoardTopicFilter = .all,
        statusFilter: SwarmBoardStatusFilter = .all,
        searchQuery: String = ""
    ) -> SwarmBoardDerivedIndex {
        let orderedMembers = boardState.members.enumerated().sorted { lhs, rhs in
            let lCoord = SwarmBoardFormatting.isCoordinatorMember(lhs.element)
            let rCoord = SwarmBoardFormatting.isCoordinatorMember(rhs.element)
            if lCoord != rCoord { return lCoord }
            let lKilled = SwarmBoardFormatting.isKilledMember(lhs.element)
            let rKilled = SwarmBoardFormatting.isKilledMember(rhs.element)
            if lKilled != rKilled { return !lKilled }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var membersByNormalizedName: [String: SwarmMemberSnapshot] = [:]
        membersByNormalizedName.reserveCapacity(boardState.members.count)
        for member in boardState.members {
            membersByNormalizedName[SwarmBoardFormatting.normalizeAgentName(member.name)] = member
        }

        let sortedMessages = boardState.messages.sorted { $0.seq < $1.seq }
        var allMessagesBySeq: [Int: SwarmBoardMessage] = [:]
        allMessagesBySeq.reserveCapacity(sortedMessages.count)
        var seenChannels: Set<String> = []
        var distinctChannels: [String] = []
        for message in sortedMessages {
            allMessagesBySeq[message.seq] = message
            if let raw = message.channel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                let key = raw.lowercased()
                if seenChannels.insert(key).inserted {
                    distinctChannels.append(raw)
                }
            }
        }
        let shouldShowChannelPills = distinctChannels.count > 1
            || distinctChannels.contains(where: { $0.lowercased() != "main" })

        let normalizedSelectedMember = selectedMemberName.map(SwarmBoardFormatting.normalizeAgentName)
        let planThreads = boardState.plan?.threads ?? []
        let activeTopicThreadID: String?
        let activeTopicAllowedMembers: Set<String>?
        let activeTopicChannelLower: String?
        switch selectedTopic {
        case .all:
            activeTopicThreadID = nil
            activeTopicAllowedMembers = nil
            activeTopicChannelLower = nil
        case .thread(let threadID):
            activeTopicThreadID = threadID.lowercased()
            if let thread = planThreads.first(where: { $0.id == threadID }) {
                activeTopicAllowedMembers = Set(thread.tasks.map(SwarmBoardFormatting.normalizeAgentName))
            } else {
                activeTopicAllowedMembers = nil
            }
            activeTopicChannelLower = nil
        case .channel(let channelName):
            activeTopicThreadID = nil
            activeTopicAllowedMembers = nil
            activeTopicChannelLower = channelName.lowercased()
        }

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let numericQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query

        var filteredMessages: [SwarmBoardMessage] = []
        filteredMessages.reserveCapacity(sortedMessages.count)
        var filteredMessageSeqs: Set<Int> = []
        filteredMessageSeqs.reserveCapacity(sortedMessages.count)

        for message in sortedMessages {
            if let target = normalizedSelectedMember {
                let sender = SwarmBoardFormatting.normalizeAgentName(message.agent)
                let mentioned = message.mentions.contains {
                    SwarmBoardFormatting.normalizeAgentName($0) == target
                }
                if sender != target && !mentioned {
                    continue
                }
            }

            if let topicThreadLower = activeTopicThreadID, let allowedMembers = activeTopicAllowedMembers {
                let msgChannel = message.channel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if allowedMembers.isEmpty {
                    if msgChannel != topicThreadLower {
                        continue
                    }
                } else {
                    let sender = SwarmBoardFormatting.normalizeAgentName(message.agent)
                    let mentioned = message.mentions.contains {
                        allowedMembers.contains(SwarmBoardFormatting.normalizeAgentName($0))
                    }
                    if !allowedMembers.contains(sender) && !mentioned && msgChannel != topicThreadLower {
                        continue
                    }
                }
            } else if let channelLower = activeTopicChannelLower {
                let msgChannel = message.channel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if msgChannel != channelLower {
                    continue
                }
            }

            switch statusFilter {
            case .all:
                break
            case .done:
                if !SwarmBoardFormatting.isDoneMessage(message) {
                    continue
                }
            case .alert:
                if !SwarmBoardFormatting.isAlertMessage(message) {
                    continue
                }
            }

            if !query.isEmpty {
                let seqString = "#\(message.seq)"
                let matchesSeq = seqString == query || (!numericQuery.isEmpty && String(message.seq) == numericQuery)
                let matchesText = message.text.localizedCaseInsensitiveContains(query)
                let matchesAgent = message.agent.localizedCaseInsensitiveContains(query)
                let matchesTag = message.statusTag?.localizedCaseInsensitiveContains(query) == true
                let matchesChannel = message.channel?.localizedCaseInsensitiveContains(query) == true
                let matchesMention = message.mentions.contains { $0.localizedCaseInsensitiveContains(query) }
                if !matchesSeq && !matchesText && !matchesAgent && !matchesTag && !matchesChannel && !matchesMention {
                    continue
                }
            }

            filteredMessages.append(message)
            filteredMessageSeqs.insert(message.seq)
        }

        let threadGroups = SwarmBoardTreeBuilder.buildThreads(from: filteredMessages)
        let rootSeqByMessageSeq = SwarmBoardTreeBuilder.rootSeqMap(from: threadGroups)
        let subagentSessionIDs = Set(subagentEntries.compactMap(\.childSessionID))

        return SwarmBoardDerivedIndex(
            orderedMembers: orderedMembers,
            membersByNormalizedName: membersByNormalizedName,
            allMessagesBySeq: allMessagesBySeq,
            distinctChannels: distinctChannels,
            shouldShowChannelPills: shouldShowChannelPills,
            filteredMessages: filteredMessages,
            filteredMessageSeqs: filteredMessageSeqs,
            threadGroups: threadGroups,
            rootSeqByMessageSeq: rootSeqByMessageSeq,
            subagentSessionIDs: subagentSessionIDs
        )
    }
}

@MainActor
private final class SwarmBoardDerivedIndexCache {
    private struct CacheKey: Equatable {
        let boardState: SwarmBoardState
        let subagentEntries: [AgentThreadRecord.SubagentEntry]
        let selectedMemberName: String?
        let selectedTopic: SwarmBoardTopicFilter
        let statusFilter: SwarmBoardStatusFilter
        let searchQuery: String
    }

    private var lastKey: CacheKey?
    private var lastIndex: SwarmBoardDerivedIndex?

    func resolve(
        boardState: SwarmBoardState,
        subagentEntries: [AgentThreadRecord.SubagentEntry],
        selectedMemberName: String?,
        selectedTopic: SwarmBoardTopicFilter,
        statusFilter: SwarmBoardStatusFilter,
        searchQuery: String
    ) -> SwarmBoardDerivedIndex {
        let key = CacheKey(
            boardState: boardState,
            subagentEntries: subagentEntries,
            selectedMemberName: selectedMemberName,
            selectedTopic: selectedTopic,
            statusFilter: statusFilter,
            searchQuery: searchQuery
        )
        if let lastKey, lastKey == key, let lastIndex {
            return lastIndex
        }
        let built = SwarmBoardDerivedIndex.build(
            boardState: boardState,
            subagentEntries: subagentEntries,
            selectedMemberName: selectedMemberName,
            selectedTopic: selectedTopic,
            statusFilter: statusFilter,
            searchQuery: searchQuery
        )
        self.lastKey = key
        self.lastIndex = built
        return built
    }
}

// MARK: - Main Drawer View

/// Forum-style drawer inspecting a Swarm session's shared board, plan goal, roster, and reply threads.
struct AgentSwarmBoardDrawer: View {
    let boardState: SwarmBoardState
    var subagentEntries: [AgentThreadRecord.SubagentEntry]
    var repoRootPath: String?
    var initialHighlightedSeq: Int?
    var isCompactOverlay: Bool
    var onOpenMemberSession: ((_ memberName: String, _ conversationID: String?) -> Void)?
    var onOpenURL: ((URL) -> OpenURLAction.Result)?
    var onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass

    @State private var viewMode: SwarmBoardViewMode = .threaded
    @State private var isGoalExpanded: Bool = true
    @State private var selectedMemberName: String? = nil
    @State private var selectedTopic: SwarmBoardTopicFilter = .all
    @State private var statusFilter: SwarmBoardStatusFilter = .all
    @State private var searchQuery: String = ""
    @State private var isSearchVisible: Bool = false
    @State private var collapsedRootSeqs: Set<Int> = []
    @State private var expandedBodySeqs: Set<Int> = []
    @State private var highlightedSeq: Int? = nil
    @State private var highlightGeneration: Int = 0
    @State private var derivedCache = SwarmBoardDerivedIndexCache()
    @FocusState private var isSearchFieldFocused: Bool

    init(
        boardState: SwarmBoardState,
        subagentEntries: [AgentThreadRecord.SubagentEntry] = [],
        repoRootPath: String? = nil,
        initialHighlightedSeq: Int? = nil,
        isCompactOverlay: Bool = false,
        onOpenMemberSession: ((_ memberName: String, _ conversationID: String?) -> Void)? = nil,
        onOpenURL: ((URL) -> OpenURLAction.Result)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.boardState = boardState
        self.subagentEntries = subagentEntries
        self.repoRootPath = repoRootPath
        self.initialHighlightedSeq = initialHighlightedSeq
        self.isCompactOverlay = isCompactOverlay
        self.onOpenMemberSession = onOpenMemberSession
        self.onOpenURL = onOpenURL
        self.onClose = onClose
    }

    // MARK: Derived State

    private var dark: Bool { colorScheme == .dark }

    private var displayTitle: String {
        let trimmed = boardState.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Swarm Board" : trimmed
    }

    private var planThreads: [SwarmPlanThread] {
        boardState.plan?.threads ?? []
    }

    private func currentDerivedIndex() -> SwarmBoardDerivedIndex {
        derivedCache.resolve(
            boardState: boardState,
            subagentEntries: subagentEntries,
            selectedMemberName: selectedMemberName,
            selectedTopic: selectedTopic,
            statusFilter: statusFilter,
            searchQuery: searchQuery
        )
    }

    private func shouldShowTopicBar(derived: SwarmBoardDerivedIndex) -> Bool {
        !planThreads.isEmpty || derived.shouldShowChannelPills
    }

    private var hasGoalSection: Bool {
        let title = boardState.plan?.goalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let line = boardState.plan?.goalLine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !title.isEmpty || !line.isEmpty
    }

    private var hasActiveFilters: Bool {
        selectedMemberName != nil
            || selectedTopic != .all
            || statusFilter != .all
            || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Body

    var body: some View {
        let derived = currentDerivedIndex()
        VStack(alignment: .leading, spacing: 0) {
            headerBar(derived: derived)
            hairlineDivider

            if hasGoalSection || !derived.orderedMembers.isEmpty {
                goalAndRosterSection(derived: derived)
                hairlineDivider
            }

            if shouldShowTopicBar(derived: derived) || !boardState.messages.isEmpty {
                filterToolbarSection(derived: derived)
                hairlineDivider
            }

            boardBodyContent(derived: derived)
        }
        .background(isCompactOverlay ? Color.clear : (panelLiquidGlass ? Color.clear : Color.difSidebar))
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(Color.difHairline)
            .frame(height: 1)
    }

    // MARK: Header Bar

    private func headerBar(derived: SwarmBoardDerivedIndex) -> some View {
        let totalCount = boardState.messages.count
        let visibleCount = derived.filteredMessages.count
        let countLabel = hasActiveFilters && totalCount > 0
            ? "\(visibleCount)/\(totalCount)"
            : "\(totalCount)"

        return HStack(spacing: 8) {
            Image(systemName: "rectangle.3.group.bubble.left.fill")
                .font(.ui(size: 12, weight: .semibold))
                .foregroundStyle(Color.difAccent)

            Text(displayTitle)
                .font(.ui(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(countLabel)
                .font(.code(10, weight: .semibold))
                .foregroundStyle(hasActiveFilters ? Color.difAccent : Color.difText2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(hasActiveFilters ? Color.difAccent.opacity(0.14) : Color.difChip)
                )
                .fixedSize()
                .difHelp(L("Board messages", "论坛消息数量"))

            Spacer(minLength: 4)

            GlassTextSegmentedPicker(
                options: [
                    (SwarmBoardViewMode.threaded, L("Threads", "论坛串")),
                    (SwarmBoardViewMode.timeline, L("Timeline", "时间线")),
                ],
                selection: $viewMode,
                equalWidth: false,
                fontSize: 11,
                horizontalPadding: isCompactOverlay ? 7 : 9,
                verticalPadding: 3,
                helps: [
                    .threaded: L("Group replies beneath each root post", "按回复串层级折叠显示"),
                    .timeline: L("Flat chronological message stream", "按消息序号时间线平铺显示"),
                ]
            )
            .fixedSize()

            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.ui(size: 10, weight: .bold))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(24), height: UI.s(24))
                    .liquidGlassControl(.neutral, in: Circle())
            }
            .buttonStyle(.plain)
            .difHelp(L("Close Swarm Board", "关闭 Swarm 论坛面板"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            if !isCompactOverlay {
                WindowDragArea()
            }
        }
    }

    // MARK: Goal & Member Roster

    private func goalAndRosterSection(derived: SwarmBoardDerivedIndex) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasGoalSection, let plan = boardState.plan {
                SwarmBoardGoalCard(
                    goalTitle: plan.goalTitle,
                    goalLine: plan.goalLine,
                    isExpanded: $isGoalExpanded
                )
            }

            if !derived.orderedMembers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(derived.orderedMembers) { member in
                            SwarmBoardMemberPill(
                                member: member,
                                isSelected: isMemberSelected(member),
                                canOpenSession: canOpenMemberSession(member, derived: derived),
                                isDark: dark,
                                onToggleFilter: {
                                    toggleMemberFilter(member.name)
                                },
                                onOpenSession: {
                                    onOpenMemberSession?(member.name, member.conversationID)
                                }
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(dark ? Color.white.opacity(0.02) : Color.black.opacity(0.015))
    }

    // MARK: Topic / Channel & Status Filter Bar

    private func filterToolbarSection(derived: SwarmBoardDerivedIndex) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if shouldShowTopicBar(derived: derived) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        topicFilterPill(
                            title: L("All", "全部"),
                            tooltip: L("Show all topics and channels", "显示全部版块与频道"),
                            isSelected: selectedTopic == .all
                        ) {
                            selectedTopic = .all
                        }

                        ForEach(planThreads) { thread in
                            topicFilterPill(
                                title: thread.title,
                                tooltip: thread.goal,
                                isSelected: selectedTopic == .thread(id: thread.id)
                            ) {
                                if selectedTopic == .thread(id: thread.id) {
                                    selectedTopic = .all
                                } else {
                                    selectedTopic = .thread(id: thread.id)
                                }
                            }
                        }

                        if derived.shouldShowChannelPills {
                            ForEach(derived.distinctChannels, id: \.self) { channel in
                                topicFilterPill(
                                    title: "#\(channel)",
                                    tooltip: L("Filter by channel #\(channel)", "按频道 #\(channel) 筛选"),
                                    isSelected: selectedTopic == .channel(channel)
                                ) {
                                    if selectedTopic == .channel(channel) {
                                        selectedTopic = .all
                                    } else {
                                        selectedTopic = .channel(channel)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }
            }

            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(SwarmBoardStatusFilter.allCases, id: \.self) { status in
                        statusFilterPill(status)
                    }
                }

                Spacer(minLength: 4)

                if isSearchVisible || !searchQuery.isEmpty {
                    compactSearchField
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .trailing)))
                }

                Button {
                    withAnimation(.almaEaseOut(duration: 0.18)) {
                        if isSearchVisible && searchQuery.isEmpty {
                            isSearchVisible = false
                            isSearchFieldFocused = false
                        } else {
                            isSearchVisible = true
                            isSearchFieldFocused = true
                        }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle((isSearchVisible || !searchQuery.isEmpty) ? Color.difAccent : Color.difText2)
                        .frame(width: UI.s(22), height: UI.s(22))
                        .background(
                            Circle().fill(
                                (isSearchVisible || !searchQuery.isEmpty)
                                    ? Color.difAccent.opacity(0.14)
                                    : Color.difChip
                            )
                        )
                }
                .buttonStyle(.plain)
                .difHelp(L("Search messages, @agent, or #seq", "搜索正文、@成员 或 #楼层"))

                if hasActiveFilters {
                    Button {
                        clearAllFilters()
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difAccent)
                            .frame(width: UI.s(22), height: UI.s(22))
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Reset all filters", "清除全部筛选条件"))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func topicFilterPill(
        title: String,
        tooltip: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.ui(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.difAccent : Color.difText2)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule().fill(isSelected ? Color.difAccent.opacity(dark ? 0.22 : 0.14) : Color.difChip)
                )
                .overlay(
                    Capsule().strokeBorder(
                        isSelected ? Color.difAccent.opacity(0.45) : Color.clear,
                        lineWidth: 0.75
                    )
                )
        }
        .buttonStyle(.plain)
        .difHelp(tooltip)
    }

    private func statusFilterPill(_ status: SwarmBoardStatusFilter) -> some View {
        let isSelected = statusFilter == status
        let tint: Color = switch status {
        case .all: Color.difAccent
        case .done: Color.difAdded
        case .alert: Color.orange
        }
        return Button {
            withAnimation(.almaEaseOut(duration: 0.16)) {
                statusFilter = (statusFilter == status && status != .all) ? .all : status
            }
        } label: {
            Text(status.title)
                .font(.ui(size: 10.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? tint : Color.difText2)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(isSelected ? tint.opacity(dark ? 0.22 : 0.14) : Color.difChip)
                )
                .overlay(
                    Capsule().strokeBorder(
                        isSelected ? tint.opacity(0.42) : Color.clear,
                        lineWidth: 0.75
                    )
                )
        }
        .buttonStyle(.plain)
    }

    private var compactSearchField: some View {
        HStack(spacing: 4) {
            TextField(L("Filter…", "筛选…"), text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText)
                .focused($isSearchFieldFocused)
                .frame(minWidth: 70, maxWidth: isCompactOverlay ? 120 : 165)

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.ui(size: 10))
                        .foregroundStyle(Color.difText3)
                }
                .buttonStyle(.plain)
                .difHelp(L("Clear search", "清空搜索"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .glassRecessed(in: Capsule())
    }

    // MARK: Board Messages Scroll Area

    @ViewBuilder
    private func boardBodyContent(derived: SwarmBoardDerivedIndex) -> some View {
        if boardState.messages.isEmpty {
            EmptyListState(
                symbol: "bubble.left.and.exclamationmark.bubble.right",
                title: L("No Swarm Messages Yet", "暂无 Swarm 讨论消息"),
                detail: L(
                    "Messages posted to the shared swarm board will appear here in real time.",
                    "Swarm 成员在共享论坛发布的消息会实时显示在这里。"
                )
            )
        } else if derived.filteredMessages.isEmpty {
            VStack(spacing: 10) {
                EmptyListState(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: L("No Matching Posts", "没有匹配的消息"),
                    detail: L(
                        "Try clearing the active member, topic, status, or search filter.",
                        "当前筛选条件下暂无消息，可尝试清除筛选条件。"
                    )
                )
                Button {
                    clearAllFilters()
                } label: {
                    Text(L("Clear Filters", "清除筛选条件"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                let horizontalPadding: CGFloat = isCompactOverlay ? 10 : 12
                let availableContentWidth = max(180, geo.size.width - horizontalPadding * 2)

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if viewMode == .threaded {
                                ForEach(derived.threadGroups) { group in
                                    threadGroupView(
                                        group: group,
                                        derived: derived,
                                        availableWidth: availableContentWidth,
                                        scrollProxy: proxy
                                    )
                                }
                            } else {
                                ForEach(derived.filteredMessages) { message in
                                    messageCardView(
                                        message: message,
                                        derived: derived,
                                        availableWidth: availableContentWidth,
                                        replyCount: 0,
                                        isRepliesCollapsed: false,
                                        onToggleReplies: nil,
                                        scrollProxy: proxy
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onAppear {
                        if let initial = initialHighlightedSeq {
                            jumpToMessage(seq: initial, proxy: proxy, derived: derived)
                        }
                    }
                    .onChange(of: initialHighlightedSeq) { _, newSeq in
                        if let newSeq {
                            jumpToMessage(seq: newSeq, proxy: proxy, derived: currentDerivedIndex())
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func threadGroupView(
        group: SwarmBoardTreeBuilder.ThreadGroup,
        derived: SwarmBoardDerivedIndex,
        availableWidth: CGFloat,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let isCollapsed = collapsedRootSeqs.contains(group.root.seq)
        VStack(alignment: .leading, spacing: 6) {
            messageCardView(
                message: group.root,
                derived: derived,
                availableWidth: availableWidth,
                replyCount: group.replies.count,
                isRepliesCollapsed: isCollapsed,
                onToggleReplies: group.replies.isEmpty ? nil : {
                    withAnimation(.almaDisclosureSpring) {
                        if isCollapsed {
                            collapsedRootSeqs.remove(group.root.seq)
                        } else {
                            collapsedRootSeqs.insert(group.root.seq)
                        }
                    }
                },
                scrollProxy: scrollProxy
            )

            if !group.replies.isEmpty && !isCollapsed {
                let indentUnit: CGFloat = isCompactOverlay ? 11 : 14
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(group.replies) { reply in
                        let indent = CGFloat(reply.visualIndentLevel) * indentUnit
                        messageCardView(
                            message: reply.message,
                            derived: derived,
                            availableWidth: max(140, availableWidth - indent),
                            replyCount: 0,
                            isRepliesCollapsed: false,
                            onToggleReplies: nil,
                            scrollProxy: scrollProxy
                        )
                        .padding(.leading, indent)
                        .overlay(alignment: .leading) {
                            replyGuideRails(level: reply.visualIndentLevel, unitWidth: indentUnit)
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func replyGuideRails(level: Int, unitWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<max(1, level), id: \.self) { index in
                let isInnermost = index == level - 1
                ZStack(alignment: .leading) {
                    Color.clear
                        .frame(width: unitWidth)
                    Rectangle()
                        .fill(isInnermost ? Color.difAccent.opacity(dark ? 0.42 : 0.32) : Color.difHairline)
                        .frame(width: isInnermost ? 1.5 : 1)
                        .padding(.leading, max(3, unitWidth * 0.35))
                        .padding(.vertical, 2)
                }
            }
        }
    }

    private func messageCardView(
        message: SwarmBoardMessage,
        derived: SwarmBoardDerivedIndex,
        availableWidth: CGFloat,
        replyCount: Int,
        isRepliesCollapsed: Bool,
        onToggleReplies: (() -> Void)?,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let normalizedAgent = SwarmBoardFormatting.normalizeAgentName(message.agent)
        let member = derived.membersByNormalizedName[normalizedAgent]
        let isCoordinator = member.map(SwarmBoardFormatting.isCoordinatorMember)
            ?? (normalizedAgent == "coordinator")
        let canPreviewSender = canOpenSession(forAgentName: message.agent, member: member, derived: derived)

        return SwarmBoardMessageCard(
            message: message,
            allMessagesBySeq: derived.allMessagesBySeq,
            isCoordinator: isCoordinator,
            canOpenSenderSession: canPreviewSender,
            senderConversationID: member?.conversationID,
            showChannelPill: derived.shouldShowChannelPills,
            replyCount: replyCount,
            isRepliesCollapsed: isRepliesCollapsed,
            isBodyExpanded: expandedBodySeqs.contains(message.seq),
            isHighlighted: highlightedSeq == message.seq,
            availableWidth: availableWidth,
            repoRootPath: repoRootPath,
            isDark: dark,
            onToggleReplies: onToggleReplies,
            onToggleBodyExpand: {
                withAnimation(.almaEaseOut(duration: 0.2)) {
                    if expandedBodySeqs.contains(message.seq) {
                        expandedBodySeqs.remove(message.seq)
                    } else {
                        expandedBodySeqs.insert(message.seq)
                    }
                }
            },
            onOpenSenderSession: {
                onOpenMemberSession?(message.agent, member?.conversationID)
            },
            onJumpToSeq: { targetSeq in
                jumpToMessage(seq: targetSeq, proxy: scrollProxy, derived: derived)
            },
            onSelectMention: { mention in
                toggleMemberFilter(mention)
            },
            onOpenURL: onOpenURL
        )
        .id(scrollID(for: message.seq))
    }

    // MARK: Member & Jump Helpers

    private func isMemberSelected(_ member: SwarmMemberSnapshot) -> Bool {
        guard let selectedMemberName else { return false }
        return SwarmBoardFormatting.normalizeAgentName(selectedMemberName)
            == SwarmBoardFormatting.normalizeAgentName(member.name)
    }

    private func canOpenMemberSession(_ member: SwarmMemberSnapshot, derived: SwarmBoardDerivedIndex) -> Bool {
        canOpenSession(forAgentName: member.name, member: member, derived: derived)
    }

    private func canOpenSession(
        forAgentName name: String,
        member: SwarmMemberSnapshot?,
        derived: SwarmBoardDerivedIndex
    ) -> Bool {
        guard onOpenMemberSession != nil,
              let convID = member?.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !convID.isEmpty else {
            return false
        }
        let isCoordinator = member.map(SwarmBoardFormatting.isCoordinatorMember)
            ?? (SwarmBoardFormatting.normalizeAgentName(name) == "coordinator")
        if !isCoordinator {
            return true
        }
        return derived.subagentSessionIDs.contains(convID)
    }

    private func toggleMemberFilter(_ rawName: String) {
        let normalized = SwarmBoardFormatting.normalizeAgentName(rawName)
        withAnimation(.almaEaseOut(duration: 0.16)) {
            if let current = selectedMemberName,
               SwarmBoardFormatting.normalizeAgentName(current) == normalized {
                selectedMemberName = nil
            } else {
                selectedMemberName = rawName
            }
        }
    }

    private func clearAllFilters() {
        withAnimation(.almaEaseOut(duration: 0.18)) {
            selectedMemberName = nil
            selectedTopic = .all
            statusFilter = .all
            searchQuery = ""
        }
    }

    private func scrollID(for seq: Int) -> String {
        "swarm-board-msg-\(seq)"
    }

    private func jumpToMessage(seq targetSeq: Int, proxy: ScrollViewProxy, derived: SwarmBoardDerivedIndex) {
        guard derived.allMessagesBySeq[targetSeq] != nil else { return }

        var needsLayoutYield = false

        if !derived.filteredMessageSeqs.contains(targetSeq) {
            selectedMemberName = nil
            selectedTopic = .all
            statusFilter = .all
            searchQuery = ""
            needsLayoutYield = true
        }

        if viewMode == .threaded {
            if let rootSeq = derived.rootSeqByMessageSeq[targetSeq] {
                if collapsedRootSeqs.contains(rootSeq) {
                    collapsedRootSeqs.remove(rootSeq)
                    needsLayoutYield = true
                }
            } else {
                let fullGroups = SwarmBoardTreeBuilder.buildThreads(from: boardState.messages)
                let fullRootMap = SwarmBoardTreeBuilder.rootSeqMap(from: fullGroups)
                if let rootSeq = fullRootMap[targetSeq], collapsedRootSeqs.contains(rootSeq) {
                    collapsedRootSeqs.remove(rootSeq)
                    needsLayoutYield = true
                }
            }
        }

        highlightGeneration &+= 1
        let activeGeneration = highlightGeneration

        Task { @MainActor in
            if needsLayoutYield {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(24))
            }
            withAnimation(.easeInOut(duration: 0.28)) {
                proxy.scrollTo(scrollID(for: targetSeq), anchor: .center)
            }
            withAnimation(.easeIn(duration: 0.16)) {
                highlightedSeq = targetSeq
            }
            try? await Task.sleep(for: .seconds(1.4))
            guard highlightGeneration == activeGeneration else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                if highlightedSeq == targetSeq {
                    highlightedSeq = nil
                }
            }
        }
    }
}

// MARK: - Goal Card

private struct SwarmBoardGoalCard: View {
    let goalTitle: String?
    let goalLine: String?
    @Binding var isExpanded: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass

    private var trimmedTitle: String {
        let t = goalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? L("Swarm Goal", "Swarm 目标") : t
    }

    private var trimmedLine: String? {
        let l = goalLine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return l.isEmpty ? nil : l
    }

    var body: some View {
        let dark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard trimmedLine != nil else { return }
                withAnimation(.almaDisclosureSpring) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "target")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)

                    Text(trimmedTitle)
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(isExpanded ? 2 : 1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if trimmedLine != nil {
                        AlmaCollapsibleChevron(isExpanded: isExpanded, size: 8.5)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let line = trimmedLine {
                AlmaCollapsibleContent(isExpanded: isExpanded) {
                    Text(line)
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 5)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(dark ? Color.white.opacity(0.045) : Color.difElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 0.75)
        )
    }
}

// MARK: - Roster Member Pill

private struct SwarmBoardMemberPill: View {
    let member: SwarmMemberSnapshot
    let isSelected: Bool
    let canOpenSession: Bool
    let isDark: Bool
    let onToggleFilter: () -> Void
    let onOpenSession: () -> Void

    private var isCoordinator: Bool {
        SwarmBoardFormatting.isCoordinatorMember(member)
    }

    private var statusColor: Color {
        SwarmBoardFormatting.memberStatusColor(member)
    }

    private var roleTint: Color {
        isCoordinator
            ? Color.difMovedAccent
            : SwarmBoardFormatting.agentAccentColor(name: member.name, isCoordinator: false, isDark: isDark)
    }

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onToggleFilter) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6.5, height: 6.5)

                    if isCoordinator {
                        Image(systemName: "crown.fill")
                            .font(.ui(size: 9, weight: .semibold))
                            .foregroundStyle(roleTint)
                    }

                    Text("@\(member.name)")
                        .font(.code(10.5, weight: isSelected || isCoordinator ? .semibold : .medium))
                        .foregroundStyle(
                            SwarmBoardFormatting.isKilledMember(member)
                                ? Color.difText3
                                : (isSelected ? Color.difAccent : (isCoordinator ? roleTint : Color.difText))
                        )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(
                "\(member.role) · \(SwarmBoardFormatting.memberStatusLabel(member))"
                    + (isSelected ? L(" (Click to clear filter)", "（点击取消筛选）") : L(" (Click to filter posts)", "（点击按成员筛选）"))
            )

            if canOpenSession {
                Button(action: onOpenSession) {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                }
                .buttonStyle(.plain)
                .difHelp(L("Preview @\(member.name) subagent session", "打开 @\(member.name) 的 Subagent 会话预览"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(
                isSelected
                    ? Color.difAccent.opacity(isDark ? 0.22 : 0.14)
                    : (isCoordinator ? roleTint.opacity(isDark ? 0.14 : 0.09) : Color.difChip)
            )
        )
        .overlay(
            Capsule().strokeBorder(
                isSelected
                    ? Color.difAccent.opacity(0.65)
                    : (isCoordinator ? roleTint.opacity(0.32) : Color.difHairline),
                lineWidth: isSelected ? 1 : 0.75
            )
        )
    }
}

// MARK: - Message Card

private struct SwarmBoardMessageCard: View {
    let message: SwarmBoardMessage
    let allMessagesBySeq: [Int: SwarmBoardMessage]
    let isCoordinator: Bool
    let canOpenSenderSession: Bool
    let senderConversationID: String?
    let showChannelPill: Bool
    let replyCount: Int
    let isRepliesCollapsed: Bool
    let isBodyExpanded: Bool
    let isHighlighted: Bool
    let availableWidth: CGFloat
    let repoRootPath: String?
    let isDark: Bool
    let onToggleReplies: (() -> Void)?
    let onToggleBodyExpand: () -> Void
    let onOpenSenderSession: () -> Void
    let onJumpToSeq: (Int) -> Void
    let onSelectMention: (String) -> Void
    let onOpenURL: ((URL) -> OpenURLAction.Result)?

    private var agentTint: Color {
        SwarmBoardFormatting.agentAccentColor(name: message.agent, isCoordinator: isCoordinator, isDark: isDark)
    }

    private var primaryReferenceSeq: Int? {
        message.inferredParentSeq ?? message.referencedSeqs.first
    }

    private var extraReferencedSeqs: [Int] {
        var seen: Set<Int> = []
        if let primary = primaryReferenceSeq {
            seen.insert(primary)
        }
        return message.referencedSeqs.filter { seq in
            seq != message.seq && seen.insert(seq).inserted
        }
    }

    private var extraMentions: [String] {
        var seen: Set<String> = []
        return message.mentions.filter { mention in
            let normalized = SwarmBoardFormatting.normalizeAgentName(mention)
            guard !normalized.isEmpty else { return false }
            return seen.insert(normalized).inserted
        }
    }

    private var bodyPreview: (markdown: String, isTruncated: Bool) {
        let full = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isBodyExpanded {
            return (full, SwarmBoardFormatting.truncatedMarkdownPreview(full).isTruncated)
        }
        let result = SwarmBoardFormatting.truncatedMarkdownPreview(full)
        return (result.preview, result.isTruncated)
    }

    var body: some View {
        let cardInnerWidth = max(120, availableWidth - 20)
        let preview = bodyPreview

        VStack(alignment: .leading, spacing: 7) {
            cardHeader

            if let targetSeq = primaryReferenceSeq {
                replyQuoteBar(targetSeq: targetSeq)
            }

            if !preview.markdown.isEmpty {
                AlmaMarkdownView(
                    markdown: preview.markdown,
                    repoRootPath: repoRootPath,
                    fontSize: 12,
                    onOpenURL: onOpenURL
                )
                .environment(\.almaMarkdownMaxWidth, cardInnerWidth)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if preview.isTruncated {
                Button(action: onToggleBodyExpand) {
                    HStack(spacing: 4) {
                        Text(isBodyExpanded ? L("Show less", "收起") : L("Show more", "展开全文"))
                            .font(.ui(size: 11, weight: .semibold))
                        Image(systemName: isBodyExpanded ? "chevron.up" : "chevron.down")
                            .font(.ui(size: 9, weight: .bold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }

            if !extraMentions.isEmpty || !extraReferencedSeqs.isEmpty {
                cardFooter
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    isHighlighted
                        ? Color.difAccent.opacity(isDark ? 0.14 : 0.08)
                        : (isDark ? Color.white.opacity(0.045) : Color.difElevated)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isHighlighted ? Color.difAccent : Color.difHairline,
                    lineWidth: isHighlighted ? 1.8 : 0.8
                )
        )
        .shadow(
            color: isHighlighted ? Color.difAccent.opacity(isDark ? 0.42 : 0.25) : .clear,
            radius: isHighlighted ? 6 : 0
        )
    }

    // MARK: Card Header

    private var cardHeader: some View {
        HStack(spacing: 6) {
            Text("#\(message.seq)")
                .font(.code(10, weight: .semibold))
                .foregroundStyle(isHighlighted ? Color.difAccent : Color.difText2)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(isHighlighted ? Color.difAccent.opacity(0.16) : Color.difChip)
                )

            senderBadge

            if message.kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "brief" {
                badgePill(L("brief", "brief"), tint: Color.indigo)
            }

            if let statusSpec = SwarmBoardFormatting.statusBadgeSpec(for: message.statusTag) {
                let tint: Color = statusSpec.isDone
                    ? Color.difAdded
                    : (statusSpec.isWarning ? Color.orange : (statusSpec.isAlert ? Color.difRemoved : Color.difText2))
                badgePill(statusSpec.label, tint: tint)
            }

            if showChannelPill,
               let channel = message.channel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !channel.isEmpty,
               channel.lowercased() != "main" {
                badgePill("#\(channel)", tint: Color.difText2)
            }

            Spacer(minLength: 4)

            if let timestamp = message.timestamp {
                Text(SwarmBoardFormatting.formattedTimestamp(timestamp))
                    .font(.code(9.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            }

            if replyCount > 0, let onToggleReplies {
                Button(action: onToggleReplies) {
                    HStack(spacing: 3) {
                        Image(systemName: "bubble.right")
                            .font(.ui(size: 9.5, weight: .semibold))
                        Text("\(replyCount)")
                            .font(.code(10, weight: .semibold))
                        AlmaCollapsibleChevron(isExpanded: !isRepliesCollapsed, size: 7.5)
                    }
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.difChip))
                }
                .buttonStyle(.plain)
                .difHelp(isRepliesCollapsed ? L("Expand replies", "展开回复串") : L("Collapse replies", "折叠回复串"))
            }
        }
    }

    @ViewBuilder
    private var senderBadge: some View {
        let label = HStack(spacing: 4) {
            if isCoordinator {
                Image(systemName: "crown.fill")
                    .font(.ui(size: 9, weight: .semibold))
            }
            Text("@\(message.agent)")
                .font(.code(10.5, weight: .semibold))
                .lineLimit(1)
            if canOpenSenderSession {
                Image(systemName: "arrow.up.forward.square")
                    .font(.ui(size: 9, weight: .semibold))
                    .opacity(0.8)
            }
        }
        .foregroundStyle(agentTint)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(
            Capsule().fill(agentTint.opacity(isDark ? 0.18 : 0.12))
        )
        .overlay(
            Capsule().strokeBorder(agentTint.opacity(isCoordinator ? 0.42 : 0.22), lineWidth: 0.7)
        )

        if canOpenSenderSession {
            Button(action: onOpenSenderSession) {
                label
            }
            .buttonStyle(.plain)
            .difHelp(L("Open @\(message.agent) subagent session", "打开 @\(message.agent) 的 Subagent 会话预览"))
        } else {
            label
        }
    }

    // MARK: Reply Quote Jump Bar

    private func replyQuoteBar(targetSeq: Int) -> some View {
        let isDirectReply = message.inferredParentSeq == targetSeq
        let targetMessage = allMessagesBySeq[targetSeq]
        let prefixText = isDirectReply
            ? "↩ \(L("Reply to", "回复")) #\(targetSeq)"
            : "↩ \(L("Ref", "引用")) #\(targetSeq)"

        return Button {
            onJumpToSeq(targetSeq)
        } label: {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.difAccent.opacity(0.75))
                    .frame(width: 2)
                    .padding(.vertical, 2)

                Text(prefixText)
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .fixedSize()

                if let targetMessage {
                    Text("@\(targetMessage.agent):")
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(
                            SwarmBoardFormatting.agentAccentColor(
                                name: targetMessage.agent,
                                isCoordinator: SwarmBoardFormatting.normalizeAgentName(targetMessage.agent) == "coordinator",
                                isDark: isDark
                            )
                        )
                        .fixedSize()

                    Text("\"\(SwarmBoardFormatting.singleLineSnippet(targetMessage.text))\"")
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.035))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .difHelp(L("Jump to #\(targetSeq)", "点击跳转到 #\(targetSeq)"))
    }

    // MARK: Card Footer

    private var cardFooter: some View {
        SwarmWrapLayout(horizontalSpacing: 5, verticalSpacing: 4) {
            ForEach(extraMentions, id: \.self) { mention in
                let clean = mention.hasPrefix("@") ? String(mention.dropFirst()) : mention
                let tint = SwarmBoardFormatting.agentAccentColor(
                    name: clean,
                    isCoordinator: SwarmBoardFormatting.normalizeAgentName(clean) == "coordinator",
                    isDark: isDark
                )
                Button {
                    onSelectMention(clean)
                } label: {
                    Text("@\(clean)")
                        .font(.code(9.5, weight: .medium))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(tint.opacity(isDark ? 0.14 : 0.10)))
                }
                .buttonStyle(.plain)
                .difHelp(L("Filter messages for @\(clean)", "按 @\(clean) 筛选消息"))
            }

            ForEach(extraReferencedSeqs, id: \.self) { refSeq in
                Button {
                    onJumpToSeq(refSeq)
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.ui(size: 8.5, weight: .semibold))
                        Text("#\(refSeq)")
                            .font(.code(9.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difAccent.opacity(isDark ? 0.16 : 0.10)))
                }
                .buttonStyle(.plain)
                .difHelp(L("Jump to #\(refSeq)", "点击跳转到 #\(refSeq)"))
            }
        }
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.code(9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(isDark ? 0.18 : 0.13)))
            .lineLimit(1)
    }
}

// MARK: - Wrapping Flow Layout

private struct SwarmWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 4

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
        return CGSize(
            width: maxWidth.isFinite ? max(maxRowWidth, min(maxWidth, maxRowWidth)) : maxRowWidth,
            height: totalHeight
        )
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
