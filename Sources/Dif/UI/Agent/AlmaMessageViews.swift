import AppKit
import SwiftUI

// MARK: - Path Normalization Helper

/// Shortens relative `../../../` chains and absolute repo/home paths for clean UI presentation.
enum AlmaPathFormatter {
    private static let standardizedHomeDir: String = URL(fileURLWithPath: NSHomeDirectory()).standardized.path
    private static let pathTokenRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?:(?:\.\./)+|(?<![A-Za-z0-9_:/])/)[^\s"'`,;)}\]<>]+"#)
    }()

    private struct ShortenCacheKey: Hashable, Sendable {
        let repoRootPath: String?
        let text: String
    }

    private final class ShortenCache: @unchecked Sendable {
        static let shared = ShortenCache()
        private let cache = BoundedLRUCache<ShortenCacheKey, String>(
            maxEntries: 2048,
            maxBytes: 1_500_000
        )

        func get(_ key: ShortenCacheKey) -> String? {
            cache.get(key)
        }

        func set(_ value: String, for key: ShortenCacheKey) {
            let cost = key.text.utf8.count + value.utf8.count + (key.repoRootPath?.utf8.count ?? 0) + 64
            cache.set(value, for: key, cost: cost)
        }
    }

    static func shortenPaths(in text: String, repoRootPath: String?) -> String {
        guard !text.isEmpty else { return text }
        guard text.contains("/") else { return text }
        let cacheKey = ShortenCacheKey(repoRootPath: repoRootPath, text: text)
        if let hit = ShortenCache.shared.get(cacheKey) {
            return hit
        }
        guard let regex = pathTokenRegex else { return text }

        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else {
            ShortenCache.shared.set(text, for: cacheKey)
            return text
        }

        let repoCandidates = resolveRepoRootCandidates(repoRootPath)
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let tokenRange = match.range
            let rawToken = nsText.substring(with: tokenRange)
            if shouldSkipURLToken(in: nsText, tokenRange: tokenRange, token: rawToken) {
                continue
            }
            let shortened = shortenSinglePath(rawToken, repoRootCandidates: repoCandidates)
            if shortened != rawToken {
                mutable.replaceCharacters(in: tokenRange, with: shortened)
            }
        }
        let result = mutable as String
        ShortenCache.shared.set(result, for: cacheKey)
        return result
    }

    static func shortenSinglePath(_ rawPath: String, repoRootPath: String?) -> String {
        shortenSinglePath(rawPath, repoRootCandidates: resolveRepoRootCandidates(repoRootPath))
    }

    private static func shortenSinglePath(_ rawPath: String, repoRootCandidates: [String]) -> String {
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
                return stripRepoPrefixIfPresent(path, repoRootCandidates: repoRootCandidates) ?? path
            }
        }

        if path.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: path).standardized.path
            if let relative = stripRepoPrefixIfPresent(standardized, repoRootCandidates: repoRootCandidates) {
                return relative
            }
            let homeDir = standardizedHomeDir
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
            return stripRepoPrefixIfPresent(normalized, repoRootCandidates: repoRootCandidates) ?? normalized
        }

        return path
    }

    private static func resolveRepoRootCandidates(_ repoRootPath: String?) -> [String] {
        guard let repoRootPath, !repoRootPath.isEmpty else { return [] }
        let standardized = URL(fileURLWithPath: repoRootPath).standardized.path
        let canonical = CanonicalPathCache.resolve(repoRootPath)
        let raw = canonical == standardized ? [standardized] : [standardized, canonical]
        return raw.filter { !$0.isEmpty && $0 != "/" }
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

    private static func stripRepoPrefixIfPresent(_ path: String, repoRootCandidates: [String]) -> String? {
        for root in repoRootCandidates {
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
enum AlmaTimelineSegment: Identifiable, Sendable {
    case item(AgentTurnItem)
    case activityGroup(id: String, steps: [ActivityStep])
    case toolGroup(id: String, entries: [ToolCallEntry])
    case subagentGroup(id: String, entries: [SubagentEntry])

    enum ActivityStep: Identifiable, Hashable, Sendable {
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

        var itemID: UUID {
            switch self {
            case .thinking(let itemID, _, _): return itemID
            case .toolCall(let entry): return entry.itemID
            case .permissionDecision(let itemID, _, _, _, _, _): return itemID
            }
        }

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

    struct SubagentEntry: Identifiable, Hashable, Sendable {
        var itemID: UUID
        var subagentID: String
        var title: String
        var role: String?
        var agentType: String?
        var modelID: String?
        var status: AgentSubagentStatus
        var prompt: String?
        var resultText: String?
        var errorMessage: String?
        var childThreadID: UUID?
        var childSessionID: String?
        var usage: MessageTraceUsage?
        var durationMs: Int?

        var id: String { "\(itemID.uuidString)-\(subagentID)" }
    }

    struct ToolCallEntry: Identifiable, Hashable, Sendable {
        var itemID: UUID
        var callID: String
        var title: String
        var kind: String?
        var input: String?
        var output: String?
        var status: ToolCallStatus
        var segmentKey: String?
        var durationMs: Int?
        var createdAt: Date
        /// Cached formatted presentation derived once at initialization instead of re-decoding JSON on every property read.
        let formattedCommand: FormattedCommandToolCall
        /// Cached formatted output derived once at initialization (e.g. unwrapping command JSON envelopes).
        let formattedOutput: String?
        /// Non-zero command exit code extracted from `output`, displayed beside the error icon when non-nil.
        let nonZeroExitCode: Int?

        private struct FormatCacheKey: Hashable, Sendable {
            let title: String
            let kind: String?
            let input: String?
        }

        private static let formattedCommandCache = BoundedLRUCache<FormatCacheKey, FormattedCommandToolCall>(
            maxEntries: 512,
            maxBytes: 1_000_000
        )

        init(
            itemID: UUID,
            callID: String,
            title: String,
            kind: String?,
            input: String?,
            output: String?,
            status: ToolCallStatus,
            segmentKey: String? = nil,
            durationMs: Int? = nil,
            createdAt: Date = Date()
        ) {
            self.itemID = itemID
            self.callID = callID
            self.title = title
            self.kind = kind
            self.input = input
            self.output = output
            self.segmentKey = segmentKey
            self.durationMs = durationMs
            self.createdAt = createdAt
            let resolvedFormatted: FormattedCommandToolCall
            if status == .inputStreaming {
                resolvedFormatted = CommandToolFormatter.format(rawTitle: title, rawKind: kind, inputText: input)
            } else {
                let key = FormatCacheKey(title: title, kind: kind, input: input)
                if let cached = Self.formattedCommandCache.get(key) {
                    resolvedFormatted = cached
                } else {
                    let formatted = CommandToolFormatter.format(rawTitle: title, rawKind: kind, inputText: input)
                    let cost = title.utf8.count
                        + (kind?.utf8.count ?? 0)
                        + (input?.utf8.count ?? 0)
                        + formatted.title.utf8.count
                        + (formatted.input?.utf8.count ?? 0)
                        + 128
                    Self.formattedCommandCache.set(formatted, for: key, cost: cost)
                    resolvedFormatted = formatted
                }
            }
            self.formattedCommand = resolvedFormatted
            self.formattedOutput = CommandToolFormatter.formatToolOutput(
                output,
                isCommandTool: resolvedFormatted.isCommandTool,
                isReadFileTool: resolvedFormatted.isReadFileTool
            )
            self.nonZeroExitCode = CommandToolFormatter.extractNonZeroExitCode(
                from: output,
                isCommandTool: resolvedFormatted.isCommandTool
            )
            self.status = CommandToolFormatter.resolvedToolStatus(
                status,
                output: output,
                isCommandTool: resolvedFormatted.isCommandTool,
                isReadFileTool: resolvedFormatted.isReadFileTool
            )
        }

        static func == (lhs: ToolCallEntry, rhs: ToolCallEntry) -> Bool {
            lhs.itemID == rhs.itemID
                && lhs.callID == rhs.callID
                && lhs.title == rhs.title
                && lhs.kind == rhs.kind
                && lhs.input == rhs.input
                && lhs.output == rhs.output
                && lhs.status == rhs.status
                && lhs.segmentKey == rhs.segmentKey
                && lhs.durationMs == rhs.durationMs
                && lhs.createdAt == rhs.createdAt
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(itemID)
            hasher.combine(callID)
            hasher.combine(title)
            hasher.combine(kind)
            hasher.combine(input)
            hasher.combine(output)
            hasher.combine(status)
            hasher.combine(segmentKey)
            hasher.combine(durationMs)
            hasher.combine(createdAt)
        }

        var id: String { "\(itemID.uuidString)-\(callID)" }

        var isRunning: Bool {
            status == .inputStreaming || status == .inputAvailable
        }

        var isWaitingApproval: Bool {
            status == .permissionRequested || status == .approvalRequested
        }

        var isCommandTool: Bool {
            formattedCommand.isCommandTool
        }

        /// True when this entry renders as a command-execution panel (structured command tool or terminal-classified row).
        var isCommandExecutionPanelTool: Bool {
            isCommandTool || almaToolSymbol(kind: displayKind, title: displayTitle) == "terminal"
        }

        var isReadFileTool: Bool {
            formattedCommand.isReadFileTool
        }

        var hasCollapsibleOutput: Bool {
            formattedCommand.hasCollapsibleOutput
        }

        var displayTitle: String {
            let resolved = formattedCommand.title
            return resolved.isEmpty ? title : resolved
        }

        var displayKind: String? {
            formattedCommand.kind ?? kind
        }

        var displayInput: String? {
            if isReadFileTool { return nil }
            return formattedCommand.isCommandTool ? formattedCommand.input : input
        }

        var displayOutput: String? {
            formattedOutput
        }

        var hasOutput: Bool {
            !(formattedOutput?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }

        /// Returns initial row expansion state for `AlmaToolEntryRow`, honoring the disclosure setting.
        func initialDetailExpanded(disclosureMode: Settings.AgentToolDisclosureMode) -> Bool {
            switch disclosureMode {
            case .minimal:
                return false
            case .collapsed:
                if isReadFileTool { return false }
                if isRunning { return true }
                return false
            case .expanded:
                if isReadFileTool { return hasOutput }
                if isRunning { return true }
                if isCommandTool && hasOutput { return true }
                return false
            }
        }

        /// Legacy compatibility wrapper for boolean command output default.
        func initialDetailExpanded(defaultCommandOutputExpanded: Bool) -> Bool {
            initialDetailExpanded(disclosureMode: defaultCommandOutputExpanded ? .expanded : .collapsed)
        }

        /// Returns initial inner output disclosure state (`true` for read-file and non-command tools since read-file rows collapse directly at the card level).
        func initialOutputExpanded(disclosureMode: Settings.AgentToolDisclosureMode) -> Bool {
            isCommandTool ? (disclosureMode == .expanded) : true
        }

        /// Legacy compatibility wrapper for boolean command output default.
        func initialOutputExpanded(defaultCommandOutputExpanded: Bool) -> Bool {
            initialOutputExpanded(disclosureMode: defaultCommandOutputExpanded ? .expanded : .collapsed)
        }
    }

    var id: String {
        switch self {
        case .item(let item): return item.id.uuidString
        case .activityGroup(let id, _): return id
        case .toolGroup(let id, _): return id
        case .subagentGroup(let id, _): return id
        }
    }

    var underlyingItemIDs: [UUID] {
        switch self {
        case .item(let item): return [item.id]
        case .activityGroup(_, let steps): return steps.map(\.itemID)
        case .toolGroup(_, let entries): return entries.map(\.itemID)
        case .subagentGroup(_, let entries): return entries.map(\.itemID)
        }
    }

    /// Groups consecutive completed `.thinking`, `.toolCall`, and resolved `.runtimeRequest` steps into compact stacked activity bars.
    /// While a turn is actively running and no non-empty assistant reply precedes/follows the trailing steps,
    /// those pre-reply thinking/tool/permission steps remain unfolded until reply content begins or the turn finishes.
    static func isQuestionToolCall(title: String, kind: String?) -> Bool {
        let normalizedKind = (kind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedKind == "ask_question" || normalizedKind == "question" || normalizedKind == "elicitation" {
            return true
        }
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalizedTitle == "ask_question"
            || normalizedTitle == "run ask_question"
            || normalizedTitle == "askuserquestion"
            || normalizedTitle == "run askuserquestion"
            || normalizedTitle == "request_user_input"
            || normalizedTitle == "requestuserinput"
            || normalizedTitle == "question"
    }

    struct ItemFingerprint: Hashable, Sendable {
        let id: UUID
        let kindTag: UInt8
        let primaryCount: Int
        let secondaryCount: Int
        let tertiaryCount: Int
        let quaternaryCount: Int
        let hashA: UInt64
        let hashB: UInt64
        let hashC: UInt64
        let label: String
        let usage: MessageTraceUsage?
        let resolution: RuntimeRequestResolution?
        let questions: [UserInputQuestion]

        private static func fnv1a64(_ text: String?) -> UInt64 {
            guard let text else { return 0 }
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            return hash
        }

        private static func fnv1a64Attachments(_ attachments: [ChatAttachment]) -> UInt64 {
            guard !attachments.isEmpty else { return 0 }
            var hash: UInt64 = 14_695_981_039_346_656_037
            func mix(_ string: String) {
                for byte in string.utf8 {
                    hash ^= UInt64(byte)
                    hash &*= 1_099_511_628_211
                }
                hash ^= 0xFF
                hash &*= 1_099_511_628_211
            }
            for attachment in attachments {
                mix(attachment.id.uuidString)
                mix(attachment.kind.rawValue)
                mix(attachment.name)
                mix(attachment.mimeType ?? "")
                mix(attachment.path ?? "")
                mix(attachment.inlineText ?? "")
                hash ^= UInt64(bitPattern: Int64(attachment.byteSize))
                hash &*= 1_099_511_628_211
            }
            return hash
        }

        init(_ item: AgentTurnItem) {
            self.id = item.id
            switch item.kind {
            case let .thinking(text, isStreaming, duration):
                self.kindTag = 1
                self.primaryCount = text.utf8.count
                self.secondaryCount = duration.map { Int(($0 * 1000).rounded()) } ?? Int.min
                self.tertiaryCount = isStreaming ? 1 : 0
                self.quaternaryCount = 0
                self.hashA = Self.fnv1a64(text)
                self.hashB = 0
                self.hashC = 0
                self.label = ""
                self.usage = nil
                self.resolution = nil
                self.questions = []
            case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs):
                self.kindTag = 2
                self.primaryCount = input?.utf8.count ?? -1
                self.secondaryCount = output?.utf8.count ?? -1
                self.tertiaryCount = durationMs ?? Int.min
                self.quaternaryCount = 0
                self.hashA = Self.fnv1a64(input)
                self.hashB = Self.fnv1a64(output)
                self.hashC = 0
                self.label = "\(callID)\0\(title)\0\(kind ?? "")\0\(segmentKey ?? "")\0\(status.rawValue)"
                self.usage = nil
                self.resolution = nil
                self.questions = []
            case let .markdown(text):
                self.kindTag = 3
                self.primaryCount = text.utf8.count
                self.secondaryCount = 0
                self.tertiaryCount = 0
                self.quaternaryCount = 0
                self.hashA = Self.fnv1a64(text)
                self.hashB = 0
                self.hashC = 0
                self.label = ""
                self.usage = nil
                self.resolution = nil
                self.questions = []
            case let .userSteerMessage(text, fullPrompt, attachments, timestamp):
                self.kindTag = 4
                self.primaryCount = text.utf8.count
                self.secondaryCount = fullPrompt?.utf8.count ?? -1
                self.tertiaryCount = attachments.count
                self.quaternaryCount = Int((timestamp.timeIntervalSinceReferenceDate * 1000).rounded())
                self.hashA = Self.fnv1a64(text)
                self.hashB = Self.fnv1a64(fullPrompt)
                self.hashC = Self.fnv1a64Attachments(attachments)
                self.label = ""
                self.usage = nil
                self.resolution = nil
                self.questions = []
            case let .statusNote(text, isError):
                self.kindTag = 5
                self.primaryCount = text.utf8.count
                self.secondaryCount = isError ? 1 : 0
                self.tertiaryCount = 0
                self.quaternaryCount = 0
                self.hashA = Self.fnv1a64(text)
                self.hashB = 0
                self.hashC = 0
                self.label = ""
                self.usage = nil
                self.resolution = nil
                self.questions = []
            case let .runtimeRequest(requestID, title, detail, questions, resolution):
                self.kindTag = 6
                self.primaryCount = detail?.utf8.count ?? -1
                self.secondaryCount = questions.count
                self.tertiaryCount = resolution?.answers.count ?? -1
                self.quaternaryCount = 0
                self.hashA = Self.fnv1a64(detail)
                self.hashB = 0
                self.hashC = 0
                self.label = "\(requestID)\0\(title)"
                self.usage = nil
                self.resolution = resolution
                self.questions = questions
            case let .subagent(subID, title, role, agentType, modelID, status, prompt, result, error, childTID, childSessionID, usage, durationMs):
                self.kindTag = 7
                self.primaryCount = prompt?.utf8.count ?? -1
                self.secondaryCount = result?.utf8.count ?? -1
                self.tertiaryCount = error?.utf8.count ?? -1
                self.quaternaryCount = durationMs ?? Int.min
                self.hashA = Self.fnv1a64(prompt)
                self.hashB = Self.fnv1a64(result)
                self.hashC = Self.fnv1a64(error)
                self.label = "\(subID)\0\(title)\0\(role ?? "")\0\(agentType ?? "")\0\(modelID ?? "")\0\(status.rawValue)\0\(childTID?.uuidString ?? "")\0\(childSessionID ?? "")"
                self.usage = usage
                self.resolution = nil
                self.questions = []
            case let .error(text):
                self.kindTag = 8
                self.primaryCount = text.utf8.count
                self.secondaryCount = 0
                self.tertiaryCount = 0
                self.quaternaryCount = 0
                self.hashA = Self.fnv1a64(text)
                self.hashB = 0
                self.hashC = 0
                self.label = ""
                self.usage = nil
                self.resolution = nil
                self.questions = []
            }
        }
    }

    private struct GroupCacheKey: Hashable, Sendable {
        let fingerprints: [ItemFingerprint]
        let hasAssistantMarkdownFallback: Bool
        let toolDisclosureMode: Settings.AgentToolDisclosureMode
    }

    private final class GroupCache: @unchecked Sendable {
        static let shared = GroupCache()
        private let cache = BoundedLRUCache<GroupCacheKey, [AlmaTimelineSegment]>(
            maxEntries: 512,
            maxBytes: 4_000_000
        )

        func get(_ key: GroupCacheKey) -> [AlmaTimelineSegment]? {
            cache.get(key)
        }

        func set(_ value: [AlmaTimelineSegment], for key: GroupCacheKey) {
            let cost = max(256, key.fingerprints.count * 128 + value.count * 256)
            cache.set(value, for: key, cost: cost)
        }
    }

    static func group(
        _ items: [AgentTurnItem],
        isTurnActive: Bool = false,
        hasAssistantMarkdownFallback: Bool = false,
        toolDisclosureMode: Settings.AgentToolDisclosureMode = .collapsed
    ) -> [AlmaTimelineSegment] {
        let cacheKey: GroupCacheKey? = !isTurnActive
            ? GroupCacheKey(
                fingerprints: items.map(ItemFingerprint.init),
                hasAssistantMarkdownFallback: hasAssistantMarkdownFallback,
                toolDisclosureMode: toolDisclosureMode
            )
            : nil
        if let cacheKey, let hit = GroupCache.shared.get(cacheKey) {
            return hit
        }

        // Collect pending runtimeRequest IDs & normalized titles so we avoid redundant double-nested approval/question cards.
        var pendingRequestIDs = Set<String>()
        var pendingRequestTitles = Set<String>()
        var hasPendingInteractiveQuestion = false
        for item in items {
            if case let .runtimeRequest(requestID, title, _, questions, resolution) = item.kind, resolution == nil {
                pendingRequestIDs.insert(requestID)
                let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalized.isEmpty {
                    pendingRequestTitles.insert(normalized)
                }
                if !questions.isEmpty {
                    hasPendingInteractiveQuestion = true
                }
            }
        }

        // Determine for each index whether non-empty assistant reply text or a subsequent user steer follows it.
        var hasReplyAfter = Array(repeating: false, count: items.count)
        if !isTurnActive {
            hasReplyAfter = Array(repeating: true, count: items.count)
        } else {
            var seenReply = hasAssistantMarkdownFallback
            for idx in items.indices.reversed() {
                hasReplyAfter[idx] = seenReply
                switch items[idx].kind {
                case .markdown(let text):
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        seenReply = true
                    }
                case .userSteerMessage:
                    seenReply = true
                default:
                    break
                }
            }
        }

        var segments: [AlmaTimelineSegment] = []
        var pendingSteps: [ActivityStep] = []
        var pendingItems: [AgentTurnItem] = []
        var pendingSubagents: [SubagentEntry] = []

        func flushPendingSubagents() {
            guard !pendingSubagents.isEmpty else { return }
            let firstID = pendingSubagents[0].itemID.uuidString
            segments.append(.subagentGroup(id: "subagent-group-\(firstID)", entries: pendingSubagents))
            pendingSubagents.removeAll()
        }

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

            if case let .subagent(
                subID, title, role, agentType, modelID, status, prompt, resultText, errorMessage,
                childThreadID, childSessionID, usage, durationMs
            ) = item.kind {
                flushPendingSteps()
                pendingSubagents.append(SubagentEntry(
                    itemID: item.id,
                    subagentID: subID,
                    title: title,
                    role: role,
                    agentType: agentType,
                    modelID: modelID,
                    status: status,
                    prompt: prompt,
                    resultText: resultText,
                    errorMessage: errorMessage,
                    childThreadID: childThreadID,
                    childSessionID: childSessionID,
                    usage: usage,
                    durationMs: durationMs
                ))
                continue
            }

            flushPendingSubagents()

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
                let isWaitingApproval = status == .permissionRequested || status == .approvalRequested
                let isRunning = status == .inputStreaming || status == .inputAvailable
                if isWaitingApproval {
                    let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if pendingRequestIDs.contains(callID)
                        || (!normalizedTitle.isEmpty && pendingRequestTitles.contains(normalizedTitle))
                        || (hasPendingInteractiveQuestion && Self.isQuestionToolCall(title: title, kind: kind)) {
                        // Avoid redundant double-nesting alongside its pending AlmaRuntimeRequestCard.
                        continue
                    }
                    flushPendingSteps()
                    segments.append(.item(item))
                } else if isRunning {
                    if hasPendingInteractiveQuestion && Self.isQuestionToolCall(title: title, kind: kind) {
                        // Suppress active raw-JSON `ask_question` tool box while the interactive selection UI is open.
                        continue
                    }
                    // Active running tool stays separated & expanded outside/below the completed stack.
                    flushPendingSteps()
                    segments.append(.item(item))
                } else if canFoldStep {
                    let entry = ToolCallEntry(
                        itemID: item.id,
                        callID: callID,
                        title: title,
                        kind: kind,
                        input: input,
                        output: output,
                        status: status,
                        segmentKey: segmentKey,
                        durationMs: durationMs,
                        createdAt: item.createdAt
                    )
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
        flushPendingSubagents()
        if let cacheKey {
            GroupCache.shared.set(segments, for: cacheKey)
        }
        return segments
    }

    /// View-layer render block that coalesces consecutive active/pre-reply non-approval tool calls
    /// into a single shared Liquid Glass surface with lightweight collapsible formatted rows inside.
    enum VisibleBlock: Identifiable {
        case segment(AlmaTimelineSegment)
        case activeToolPanel(id: String, entries: [ToolCallEntry])

        var id: String {
            switch self {
            case .segment(let segment): return segment.id
            case .activeToolPanel(let id, _): return id
            }
        }

        /// Stable view identity shared across the live multi-row tool panel and its folded
        /// single-line `activityGroup` summary when they share the same leading item, so SwiftUI
        /// collapses the panel height smoothly in place instead of swapping views instantaneously.
        var stableTransitionID: String {
            switch self {
            case .activeToolPanel(_, let entries):
                if let firstID = entries.first?.itemID {
                    return "foldable-activity-\(firstID.uuidString)"
                }
                return id
            case .segment(.activityGroup(_, let steps)):
                if let firstID = steps.first?.itemID {
                    return "foldable-activity-\(firstID.uuidString)"
                }
                return id
            case .segment(let segment):
                return segment.id
            }
        }

        var underlyingItemIDs: [UUID] {
            switch self {
            case .segment(let segment): return segment.underlyingItemIDs
            case .activeToolPanel(_, let entries): return entries.map(\.itemID)
            }
        }
    }

    static func coalesceVisibleBlocks(from segments: [AlmaTimelineSegment]) -> [VisibleBlock] {
        var blocks: [VisibleBlock] = []
        blocks.reserveCapacity(segments.count)
        var pendingTools: [ToolCallEntry] = []

        func flushPendingTools() {
            guard let first = pendingTools.first else { return }
            blocks.append(.activeToolPanel(
                id: "active-tool-panel-\(first.itemID.uuidString)",
                entries: pendingTools
            ))
            pendingTools.removeAll(keepingCapacity: true)
        }

        for segment in segments {
            if case .item(let item) = segment,
               case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs) = item.kind,
               status != .permissionRequested && status != .approvalRequested {
                let entry = ToolCallEntry(
                    itemID: item.id,
                    callID: callID,
                    title: title,
                    kind: kind,
                    input: input,
                    output: output,
                    status: status,
                    segmentKey: segmentKey,
                    durationMs: durationMs,
                    createdAt: item.createdAt
                )
                pendingTools.append(entry)
                continue
            }
            flushPendingTools()
            blocks.append(.segment(segment))
        }
        flushPendingTools()
        return blocks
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
            switch item.kind {
            case .markdown(let text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ids
                }
            case .userSteerMessage:
                return ids
            default:
                break
            }
            ids.insert(item.id)
        }
        return ids
    }
}

// MARK: - Turn Handover Divider (Model Switch / Rebuilt Session)

/// Centered horizontal timeline divider inspired by t3code's `TimelineSystemDivider`,
/// marking mid-thread model switches or newly created underlying sessions.
struct AlmaTimelineHandoverDivider: View {
    let handover: TurnHandoverInfo

    private var iconName: String {
        switch handover.kind {
        case .modelSwitch:
            return "arrow.left.arrow.right"
        case .sessionRebuilt:
            return "arrow.triangle.2.circlepath"
        case .providerAndModelSwitch:
            return "arrow.left.arrow.right"
        }
    }

    private var titleText: String {
        switch handover.kind {
        case .modelSwitch:
            return L("Model switch", "切换模型")
        case .sessionRebuilt:
            return L("Session handover", "会话交接")
        case .providerAndModelSwitch:
            return L("Context handover", "会话交接")
        }
    }

    private var detailText: String {
        let providerChanged = handover.fromProvider != nil
            && handover.toProvider != nil
            && handover.fromProvider != handover.toProvider
        let modelChanged = handover.fromModelID != handover.toModelID
            && (handover.fromModelID != nil || handover.toModelID != nil)
        let effortChanged = handover.fromReasoningEffort != handover.toReasoningEffort
            && (handover.fromReasoningEffort != nil || handover.toReasoningEffort != nil)

        func endpoint(provider: T3ProviderKind?, model: String?, effort: String?, includeEffort: Bool) -> String {
            var parts: [String] = []
            if providerChanged, let provider {
                parts.append(provider.displayName)
            }
            if let model, !model.isEmpty {
                parts.append(model)
            } else if !providerChanged, let provider {
                parts.append(provider.displayName)
            }
            if includeEffort, let effort, !effort.isEmpty {
                parts.append(effort)
            }
            return parts.joined(separator: " · ")
        }

        switch handover.kind {
        case .modelSwitch:
            if modelChanged || providerChanged {
                let from = endpoint(
                    provider: handover.fromProvider,
                    model: handover.fromModelID,
                    effort: handover.fromReasoningEffort,
                    includeEffort: effortChanged
                )
                let to = endpoint(
                    provider: handover.toProvider,
                    model: handover.toModelID,
                    effort: handover.toReasoningEffort,
                    includeEffort: effortChanged
                )
                if !from.isEmpty && !to.isEmpty {
                    return "\(from) → \(to)"
                }
                return to.isEmpty ? from : to
            }
            let fromEffort = handover.fromReasoningEffort ?? L("default", "默认")
            let toEffort = handover.toReasoningEffort ?? L("default", "默认")
            return "\(fromEffort) → \(toEffort)"

        case .sessionRebuilt:
            let reasonLabel = localizedReason(handover.reason)
            let activeModel = handover.toModelID ?? handover.toProvider?.displayName
            if let activeModel, !activeModel.isEmpty {
                return "\(reasonLabel) (\(activeModel))"
            }
            return reasonLabel

        case .providerAndModelSwitch:
            let from = endpoint(
                provider: handover.fromProvider,
                model: handover.fromModelID,
                effort: handover.fromReasoningEffort,
                includeEffort: effortChanged
            )
            let to = endpoint(
                provider: handover.toProvider,
                model: handover.toModelID,
                effort: handover.toReasoningEffort,
                includeEffort: effortChanged
            )
            let transition = (!from.isEmpty && !to.isEmpty) ? "\(from) → \(to)" : (to.isEmpty ? from : to)
            let reasonLabel = localizedReason(handover.reason)
            if !transition.isEmpty && handover.reason != "provider_switch" {
                return "\(transition) · \(reasonLabel)"
            }
            return transition.isEmpty ? reasonLabel : transition
        }
    }

    private func localizedReason(_ reason: String?) -> String {
        switch reason {
        case "worktree_changed":
            return L("New session (worktree changed)", "新建会话（工作树切换）")
        case "fork":
            return L("New session (forked thread)", "新建会话（分支分叉）")
        case "rollback":
            return L("New session (after rollback)", "新建会话（回滚后重建）")
        case "rewind":
            return L("New session (after rewind)", "新建会话（回退后重建）")
        case "provider_switch":
            return L("New session (provider switched)", "新建会话（切换 Provider）")
        default:
            return L("New underlying session", "新建底层会话")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)
                .frame(maxWidth: .infinity)

            HStack(spacing: 5) {
                Image(systemName: iconName)
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(handover.kind == .modelSwitch ? Color.difAccent : Color.orange)

                Text(titleText)
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)

                if !detailText.isEmpty {
                    Text("·")
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText3)
                    Text(detailText)
                        .font(.code(10, weight: .medium))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.difText3.opacity(0.08))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.difHairline, lineWidth: 0.75)
                    )
            )
            .fixedSize(horizontal: false, vertical: true)

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)
                .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Turn View

/// Renders one user -> assistant turn in Alma's clean conversation layout.
/// Isolates hover state changes inside lightweight leaf action bars so scrolling with the pointer
/// over timeline turns or user bubbles never re-evaluates the parent turn/markdown body.
@Observable
@MainActor
final class AlmaHoverRelay {
    var isHovering: Bool = false
    @ObservationIgnored private var activeRowKeys: Set<String> = []

    func setRowHovering(_ hovering: Bool, rowKey: String) {
        if hovering {
            activeRowKeys.insert(rowKey)
        } else {
            activeRowKeys.remove(rowKey)
        }
        let next = !activeRowKeys.isEmpty
        if isHovering != next {
            isHovering = next
        }
    }

    func clearAllHover() {
        activeRowKeys.removeAll()
        if isHovering {
            isHovering = false
        }
    }
}

struct AlmaHoverGatedContent<Content: View>: View {
    let relay: AlmaHoverRelay
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(relay.isHovering)
    }
}

private struct AlmaUseFlatConversationKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct AlmaUseFlatSurfaceKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct AlmaLiquidGlassEnabledKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    var almaUseFlatConversation: Bool {
        get { self[AlmaUseFlatConversationKey.self] }
        set { self[AlmaUseFlatConversationKey.self] = newValue }
    }

    var almaUseFlatSurface: Bool {
        get { self[AlmaUseFlatSurfaceKey.self] }
        set { self[AlmaUseFlatSurfaceKey.self] = newValue }
    }

    var almaLiquidGlassEnabled: Bool {
        get { self[AlmaLiquidGlassEnabledKey.self] }
        set { self[AlmaLiquidGlassEnabledKey.self] = newValue }
    }
}

struct AlmaThreadTurnView: View, Equatable {
    nonisolated static func == (lhs: AlmaThreadTurnView, rhs: AlmaThreadTurnView) -> Bool {
        turnsEqualFast(lhs.turn, rhs.turn)
            && lhs.turnNumber == rhs.turnNumber
            && lhs.handover == rhs.handover
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.animateEntry == rhs.animateEntry
            && lhs.animatedSteerItemIDs == rhs.animatedSteerItemIDs
            && lhs.hidePendingInteractiveQuestions == rhs.hidePendingInteractiveQuestions
            && lhs.questionDraftsByRequestID == rhs.questionDraftsByRequestID
            && lhs.availableContentWidth == rhs.availableContentWidth
            && lhs.toolDisclosureMode == rhs.toolDisclosureMode
            && lhs.suppressInlineTraceFooter == rhs.suppressInlineTraceFooter
            && lhs.isRecentTurnForStableLayout == rhs.isRecentTurnForStableLayout
            && lhs.subagentLiveActivitiesByID == rhs.subagentLiveActivitiesByID
            && lhs.canRollbackFilesOverride == rhs.canRollbackFilesOverride
            && (lhs.onOpenURL != nil) == (rhs.onOpenURL != nil)
            && (lhs.onResolveRuntimeRequest != nil) == (rhs.onResolveRuntimeRequest != nil)
            && (lhs.onUpdateQuestionDraft != nil) == (rhs.onUpdateQuestionDraft != nil)
            && (lhs.onRollback != nil) == (rhs.onRollback != nil)
            && (lhs.onOpenChangedFileDiff != nil) == (rhs.onOpenChangedFileDiff != nil)
            && (lhs.onRewindConversation != nil) == (rhs.onRewindConversation != nil)
            && (lhs.onConfirmRollbackFiles != nil) == (rhs.onConfirmRollbackFiles != nil)
            && (lhs.onRequestRollbackFiles != nil) == (rhs.onRequestRollbackFiles != nil)
            && (lhs.onAskSelectionInCurrentThread != nil) == (rhs.onAskSelectionInCurrentThread != nil)
            && (lhs.onCiteSelectionInCurrentThread != nil) == (rhs.onCiteSelectionInCurrentThread != nil)
            && (lhs.onOpenSelectionInSideChat != nil) == (rhs.onOpenSelectionInSideChat != nil)
            && (lhs.onNavigateToCitation != nil) == (rhs.onNavigateToCitation != nil)
            && (lhs.onOpenReferencedThread != nil) == (rhs.onOpenReferencedThread != nil)
            && (lhs.onOpenSessionReference != nil) == (rhs.onOpenSessionReference != nil)
            && (lhs.onOpenQuotedCodeLocation != nil) == (rhs.onOpenQuotedCodeLocation != nil)
            && (lhs.onPreviewImage != nil) == (rhs.onPreviewImage != nil)
            && (lhs.onOpenSubagent != nil) == (rhs.onOpenSubagent != nil)
            && (lhs.onPreviewSubagentSession != nil) == (rhs.onPreviewSubagentSession != nil)
            && (lhs.onPreviewSubagentResult != nil) == (rhs.onPreviewSubagentResult != nil)
    }

    let turn: AgentTurnRecord
    let turnNumber: Int
    var handover: TurnHandoverInfo? = nil
    var repoRootPath: String? = nil
    var animateEntry: Bool = false
    var animatedSteerItemIDs: Set<UUID> = []
    var hidePendingInteractiveQuestions: Bool = false
    var questionDraftsByRequestID: [String: RuntimeRequestDraft] = [:]
    var availableContentWidth: CGFloat? = nil
    var toolDisclosureMode: Settings.AgentToolDisclosureMode = Settings.shared.agentToolDisclosureMode
    var suppressInlineTraceFooter: Bool = false
    var isRecentTurnForStableLayout: Bool = false
    var subagentLiveActivitiesByID: [String: AlmaSubagentLiveActivity] = [:]
    var canRollbackFilesOverride: Bool? = nil
    nonisolated(unsafe) var onOpenURL: ((URL) -> OpenURLAction.Result)? = nil
    nonisolated(unsafe) var onResolveRuntimeRequest: ((String, RuntimeRequestResolution) -> Void)? = nil
    nonisolated(unsafe) var onUpdateQuestionDraft: ((String, RuntimeRequestDraft) -> Void)? = nil
    nonisolated(unsafe) var onRollback: ((UUID, Bool) -> Void)? = nil
    nonisolated(unsafe) var onOpenChangedFileDiff: ((TurnChangedFile) -> Void)? = nil
    nonisolated(unsafe) var onRewindConversation: ((UUID) -> Void)? = nil
    nonisolated(unsafe) var onConfirmRollbackFiles: ((UUID, [TurnChangedFile], Bool) -> Void)? = nil
    nonisolated(unsafe) var onRequestRollbackFiles: ((AgentTurnRecord, Int, Bool) -> Void)? = nil
    nonisolated(unsafe) var onAskSelectionInCurrentThread: ((String) -> Void)? = nil
    nonisolated(unsafe) var onCiteSelectionInCurrentThread: ((UUID, String, String?, String?, String?) -> Void)? = nil
    nonisolated(unsafe) var onOpenSelectionInSideChat: ((String) -> Void)? = nil
    nonisolated(unsafe) var onNavigateToCitation: ((AssistantCitation) -> Void)? = nil
    nonisolated(unsafe) var onOpenReferencedThread: ((AssistantCitationCodec.ThreadLinkReference) -> Void)? = nil
    nonisolated(unsafe) var onOpenSessionReference: ((SessionReference) -> Void)? = nil
    nonisolated(unsafe) var onOpenQuotedCodeLocation: ((AlmaUserQuotedCodeBlock) -> Void)? = nil
    nonisolated(unsafe) var onPreviewImage: (([ChatAttachment], UUID) -> Void)? = nil
    nonisolated(unsafe) var onOpenSubagent: ((UUID?, String) -> Void)? = nil
    nonisolated(unsafe) var onPreviewSubagentSession: ((AlmaTimelineSegment.SubagentEntry) -> Void)? = nil
    nonisolated(unsafe) var onPreviewSubagentResult: ((AlmaTimelineSegment.SubagentEntry) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaUseFlatConversation) private var useFlatConversation
    @Environment(\.timelineTurnAnchorRegistry) private var turnAnchorRegistry
    @State private var assistantHoverRelay = AlmaHoverRelay()
    @State private var copiedAssistantReply = false
    @State private var changedFilesExpanded = true
    @State private var showRollbackFilesSheet = false
    @State private var rollbackFilesConversationToo = false
    @State private var showHistoricalProcessFold = false
    @State private var knownItemIDs: Set<UUID> = []
    @State private var knownFallbackThinking = false
    @State private var knownFallbackMarkdown = false
    @State private var hasMountedInitialContent = false

    struct HistoricalProcessFoldResult {
        let foldedSegments: [AlmaTimelineSegment]
        let trailingSegments: [AlmaTimelineSegment]
        let toolCount: Int
        let stepCount: Int
    }

    nonisolated static func hasNonWhitespaceContent(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace && !$0.isNewline }
    }

    nonisolated static func isSubstantiveReplyMarkdown(_ text: String) -> Bool {
        guard hasNonWhitespaceContent(text) else { return false }
        if text.contains("```") {
            return true
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.utf8.count >= 1_500 || trimmed.count >= 500 {
            return true
        }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.count >= 5 && trimmed.count >= 280 {
            return true
        }

        var listItemCount = 0
        for line in lines {
            if line.hasPrefix("#") {
                let afterHashes = line.drop(while: { $0 == "#" })
                if afterHashes.first == " " {
                    return true
                }
            }
            if line.hasPrefix("|") && line.contains("---") {
                return true
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                listItemCount += 1
            } else if let dotIdx = line.firstIndex(of: "."),
                      dotIdx != line.startIndex,
                      line[..<dotIdx].allSatisfy(\.isNumber),
                      line.index(after: dotIdx) < line.endIndex,
                      line[line.index(after: dotIdx)] == " " {
                listItemCount += 1
            }
            if listItemCount >= 2 {
                return true
            }
        }
        return false
    }

    private nonisolated static func segmentContainsExecutionWork(_ segment: AlmaTimelineSegment) -> Bool {
        switch segment {
        case .toolGroup, .subagentGroup:
            return true
        case .activityGroup(_, let steps):
            return steps.contains {
                switch $0 {
                case .toolCall, .permissionDecision:
                    return true
                case .thinking:
                    return false
                }
            }
        case .item(let item):
            switch item.kind {
            case .toolCall, .subagent, .runtimeRequest:
                return true
            case .thinking, .markdown, .statusNote, .error, .userSteerMessage:
                return false
            }
        }
    }

    /// Collapses multi-segment intermediate tool/thinking/prose preamble inside large completed turns
    /// into a single expandable summary bar while leaving the final reply visible (similar to t3code `deriveTurnFolds`).
    nonisolated static func deriveHistoricalProcessFold(
        in segments: [AlmaTimelineSegment],
        isTurnActive: Bool,
        hasFallbackAssistantMarkdown: Bool
    ) -> HistoricalProcessFoldResult? {
        guard !isTurnActive, segments.count >= 3 else { return nil }

        let splitIndex: Int
        if hasFallbackAssistantMarkdown {
            splitIndex = segments.count
        } else {
            var hasExecutionAfter = Array(repeating: false, count: segments.count)
            var seenExecution = false
            for idx in segments.indices.reversed() {
                hasExecutionAfter[idx] = seenExecution
                if segmentContainsExecutionWork(segments[idx]) {
                    seenExecution = true
                }
            }

            // Never fold a substantive reply (e.g. a full report before a late subagent addendum)
            // or any reply markdown that is no longer followed by tool/subagent execution.
            guard let firstReplyIdx = segments.indices.first(where: { idx in
                guard case .item(let item) = segments[idx],
                      case .markdown(let text) = item.kind,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return false
                }
                return isSubstantiveReplyMarkdown(text) || !hasExecutionAfter[idx]
            }) else {
                return nil
            }
            splitIndex = firstReplyIdx
        }

        guard splitIndex >= 2 else { return nil }
        let prefix = Array(segments[..<splitIndex])
        let trailing = Array(segments[splitIndex...])

        var toolCount = 0
        var stepCount = 0
        var activityGroupCount = 0
        for segment in prefix {
            switch segment {
            case .activityGroup(_, let steps):
                activityGroupCount += 1
                stepCount += steps.count
                for step in steps {
                    if case .toolCall = step { toolCount += 1 }
                }
            case .toolGroup(_, let entries):
                activityGroupCount += 1
                stepCount += entries.count
                toolCount += entries.count
            case .subagentGroup(_, let entries):
                stepCount += entries.count
            case .item(let item):
                switch item.kind {
                case .error, .userSteerMessage:
                    return nil
                case .runtimeRequest(_, _, _, _, let resolution) where resolution == nil:
                    return nil
                case .toolCall:
                    toolCount += 1
                    stepCount += 1
                case .thinking, .runtimeRequest, .subagent, .markdown, .statusNote:
                    stepCount += 1
                }
            }
        }

        // Only fold when there are multiple process blocks or dense tool/thinking activity before the final reply.
        guard prefix.count >= 3 || activityGroupCount >= 2 || stepCount >= 8 else {
            return nil
        }

        return HistoricalProcessFoldResult(
            foldedSegments: prefix,
            trailingSegments: trailing,
            toolCount: toolCount,
            stepCount: stepCount
        )
    }

    private var hasStructuredMarkdown: Bool {
        turn.items.contains {
            if case .markdown(let text) = $0.kind {
                return Self.hasNonWhitespaceContent(text)
            }
            return false
        }
    }

    private var hasFallbackAssistantMarkdown: Bool {
        !hasStructuredMarkdown && Self.hasNonWhitespaceContent(turn.assistantMarkdown)
    }

    private var trailingPreReplyItemIDs: Set<UUID> {
        AlmaTimelineSegment.trailingPreReplyItemIDs(
            in: turn.items,
            isTurnActive: turn.status.isActive,
            hasAssistantMarkdownFallback: hasFallbackAssistantMarkdown
        )
    }

    /// Item IDs that already have a subsequent operation (another thinking block, tool call, reply, permission request, or status/error) started after them.
    private var itemsFollowedBySubsequentOperation: Set<UUID> {
        var result = Set<UUID>()
        var sawFollowingOperation = hasFallbackAssistantMarkdown
        for item in turn.items.reversed() {
            if sawFollowingOperation {
                result.insert(item.id)
            }
            switch item.kind {
            case .thinking, .toolCall, .runtimeRequest, .subagent, .userSteerMessage, .error:
                sawFollowingOperation = true
            case .markdown(let text), .statusNote(let text, _):
                if Self.hasNonWhitespaceContent(text) {
                    sawFollowingOperation = true
                }
            }
        }
        return result
    }

    private var hasStructuredThinking: Bool {
        turn.items.contains {
            if case .thinking = $0.kind { return true }
            return false
        }
    }

    private var canOfferFileRollback: Bool {
        let hasRollbackTarget = (onRequestRollbackFiles != nil ? canRollbackFilesOverride : nil)
            ?? (!turn.changedFiles.isEmpty && turn.checkpointID != nil)
        return hasRollbackTarget
            && (onRequestRollbackFiles != nil || onConfirmRollbackFiles != nil || onRollback != nil)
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

    /// Keeps active turns and the latest turns in a stable eager `VStack` so completing a reply never
    /// flips `useLazyLayout` from `false` to `true` and destroys/rebuilds the Markdown view tree.
    nonisolated static func shouldUseLazyMarkdownLayout(
        markdownByteCount: Int,
        isTurnActive: Bool,
        isSegmentStreaming: Bool,
        isRecentTurnForStableLayout: Bool,
        thresholdBytes: Int = 1_800
    ) -> Bool {
        guard !isTurnActive, !isSegmentStreaming, !isRecentTurnForStableLayout else {
            return false
        }
        return markdownByteCount > thresholdBytes
    }

    var body: some View {
        if useFlatConversation {
            AlmaFlatTurnView(
                turn: turn,
                turnNumber: turnNumber,
                handover: handover,
                repoRootPath: repoRootPath,
                animateEntry: animateEntry,
                animatedSteerItemIDs: animatedSteerItemIDs,
                hidePendingInteractiveQuestions: hidePendingInteractiveQuestions,
                questionDraftsByRequestID: questionDraftsByRequestID,
                availableContentWidth: availableContentWidth,
                toolDisclosureMode: toolDisclosureMode,
                suppressInlineTraceFooter: suppressInlineTraceFooter,
                isRecentTurnForStableLayout: isRecentTurnForStableLayout,
                subagentLiveActivitiesByID: subagentLiveActivitiesByID,
                canRollbackFilesOverride: canRollbackFilesOverride,
                onOpenURL: onOpenURL,
                onResolveRuntimeRequest: onResolveRuntimeRequest,
                onUpdateQuestionDraft: onUpdateQuestionDraft,
                onRollback: onRollback,
                onOpenChangedFileDiff: onOpenChangedFileDiff,
                onRewindConversation: onRewindConversation,
                onConfirmRollbackFiles: onConfirmRollbackFiles,
                onRequestRollbackFiles: onRequestRollbackFiles,
                onAskSelectionInCurrentThread: onAskSelectionInCurrentThread,
                onCiteSelectionInCurrentThread: onCiteSelectionInCurrentThread,
                onOpenSelectionInSideChat: onOpenSelectionInSideChat,
                onNavigateToCitation: onNavigateToCitation,
                onOpenReferencedThread: onOpenReferencedThread,
                onOpenSessionReference: onOpenSessionReference,
                onOpenQuotedCodeLocation: onOpenQuotedCodeLocation,
                onPreviewImage: onPreviewImage,
                onOpenSubagent: onOpenSubagent,
                onPreviewSubagentSession: onPreviewSubagentSession,
                onPreviewSubagentResult: onPreviewSubagentResult,
                onShowRollbackSheet: { rollbackConversationToo in
                    self.rollbackFilesConversationToo = rollbackConversationToo
                    self.showRollbackFilesSheet = true
                }
            )
            .sheet(isPresented: $showRollbackFilesSheet) {
                AlmaRollbackFilesSheet(
                    turnNumber: turnNumber,
                    files: turn.changedFiles,
                    repoRootPath: repoRootPath,
                    initialRollbackConversationToo: rollbackFilesConversationToo,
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
        } else {
            legacyGlassBody
        }
    }

    @ViewBuilder
    private var legacyGlassBody: some View {
        let isTurnActive = turn.status.isActive
        let structuredMarkdownPresent = hasStructuredMarkdown
        let fallbackMarkdownPresent = !structuredMarkdownPresent && Self.hasNonWhitespaceContent(turn.assistantMarkdown)
        let resolvedSegments = AlmaTimelineSegment.group(
            turn.items,
            isTurnActive: isTurnActive,
            hasAssistantMarkdownFallback: fallbackMarkdownPresent,
            toolDisclosureMode: toolDisclosureMode
        )
        let processFold = Self.deriveHistoricalProcessFold(
            in: resolvedSegments,
            isTurnActive: isTurnActive,
            hasFallbackAssistantMarkdown: fallbackMarkdownPresent
        )
        let visibleSegments = processFold?.trailingSegments ?? resolvedSegments
        let visibleBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(from: visibleSegments)
        let preReplyIDs = isTurnActive ? trailingPreReplyItemIDs : []
        let followedItemIDs: Set<UUID> = isTurnActive ? itemsFollowedBySubsequentOperation : []
        let showsThinkingFallback = !hasStructuredThinking && Self.hasNonWhitespaceContent(turn.thinkingText)
        let showsEmptyWaiting = isTurnActive && turn.items.isEmpty && !Self.hasNonWhitespaceContent(turn.assistantMarkdown)
        let hasActionBar = !isTurnActive && (structuredMarkdownPresent || fallbackMarkdownPresent)
        let hasTraceFooter = !suppressInlineTraceFooter && (turn.trace != nil || !isTurnActive)
        let animateThinkingFallback = hasMountedInitialContent && isTurnActive && showsThinkingFallback && !knownFallbackThinking
        let animateMarkdownFallback = hasMountedInitialContent && isTurnActive && fallbackMarkdownPresent && !knownFallbackMarkdown

        VStack(alignment: .leading, spacing: 12) {
            if let handover {
                AlmaTimelineHandoverDivider(handover: handover)
            }

            userBubbleRow

            VStack(alignment: .leading, spacing: 10) {
                if showsThinkingFallback {
                    AlmaStreamingCardReveal(
                        animateInsertion: animateThinkingFallback,
                        isActiveStreaming: turn.status.isActive
                    ) {
                        AlmaThinkingBlockView(
                            itemID: turn.id,
                            text: turn.thinkingText,
                            isStreaming: showsEmptyWaiting,
                            durationSeconds: turn.thinkingDurationSeconds,
                            turnIsActive: turn.status.isActive,
                            hasSubsequentOperation: !turn.items.isEmpty || !turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                    .transition(.opacity)
                }

                if let processFold {
                    historicalProcessFoldSection(
                        processFold,
                        preReplyIDs: preReplyIDs,
                        followedItemIDs: followedItemIDs
                    )
                }

                if visibleBlocks.count > 28 {
                    let lazyBlocks = Array(visibleBlocks.dropLast(4))
                    let eagerBlocks = Array(visibleBlocks.suffix(4))
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(lazyBlocks, id: \.stableTransitionID) { block in
                            visibleBlockView(
                                block,
                                isTurnActive: isTurnActive,
                                preReplyIDs: preReplyIDs,
                                followedItemIDs: followedItemIDs
                            )
                        }
                    }
                    ForEach(eagerBlocks, id: \.stableTransitionID) { block in
                        visibleBlockView(
                            block,
                            isTurnActive: isTurnActive,
                            preReplyIDs: preReplyIDs,
                            followedItemIDs: followedItemIDs
                        )
                    }
                } else {
                    ForEach(visibleBlocks, id: \.stableTransitionID) { block in
                        visibleBlockView(
                            block,
                            isTurnActive: isTurnActive,
                            preReplyIDs: preReplyIDs,
                            followedItemIDs: followedItemIDs
                        )
                    }
                }

                if fallbackMarkdownPresent {
                    AlmaStreamingCardReveal(
                        animateInsertion: animateMarkdownFallback,
                        isActiveStreaming: isTurnActive,
                        animateStreamingHeight: false
                    ) {
                        AlmaMarkdownView(
                            markdown: turn.assistantMarkdown,
                            repoRootPath: repoRootPath,
                            isStreaming: isTurnActive,
                            useLazyLayout: Self.shouldUseLazyMarkdownLayout(
                                markdownByteCount: turn.assistantMarkdown.utf8.count,
                                isTurnActive: isTurnActive,
                                isSegmentStreaming: isTurnActive,
                                isRecentTurnForStableLayout: isRecentTurnForStableLayout
                            ),
                            enableMultiBlockSelection: true,
                            onOpenURL: onOpenURL,
                            onAskSelection: onAskSelectionInCurrentThread,
                            onCiteSelection: onCiteSelectionInCurrentThread.map { cb in
                                { snippet, prefix, suffix, comment in
                                    cb(turn.id, snippet, prefix, suffix, comment)
                                }
                            },
                            onSideChatSelection: onOpenSelectionInSideChat
                        )
                        .equatable()
                    }
                    .transition(.opacity)
                }

                if showsEmptyWaiting {
                    HStack(spacing: 7) {
                        AlmaWorkingDotGrid(phase: .analyzingMorph, size: 13)
                        AlmaShimmerText(
                            text: L("Waiting for response…", "等待响应…"),
                            isActive: true,
                            font: .ui(size: 11.5, weight: .medium),
                            activeColor: .difText3,
                            inactiveColor: .difText3
                        )
                        Spacer(minLength: 8)
                        AlmaActiveElapsedTimerPill(startedAt: turn.startedAt)
                    }
                    .padding(.vertical, 2)
                    .transition(.opacity)
                }

                if case .failed(let errorMessage) = turn.status, !errorMessage.isEmpty {
                    errorBanner(errorMessage)
                        .transition(.opacity)
                }

                if !turn.changedFiles.isEmpty {
                    changedFilesStrip
                        .transition(.opacity)
                }

                if hasActionBar {
                    assistantActionBar
                        .transition(.opacity)
                }

                if hasTraceFooter {
                    AlmaMessageTraceFooter(
                        turnID: turn.id,
                        status: turn.status,
                        trace: turn.trace,
                        startedAt: turn.startedAt,
                        finishedAt: turn.finishedAt,
                        activeDotPhase: AlmaDotIndicatorPhase.resolve(for: turn)
                    )
                    .transition(.identity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .almaScrollGatedHover { hovering in
                if assistantHoverRelay.isHovering != hovering {
                    assistantHoverRelay.isHovering = hovering
                }
            }
        }
        .onAppear {
            guard isTurnActive else { return }
            syncKnownStreamingContent(
                showsThinkingFallback: showsThinkingFallback,
                hasFallbackMarkdown: fallbackMarkdownPresent
            )
        }
        .onChange(of: turn.items.count) { _, _ in
            guard isTurnActive else { return }
            syncKnownStreamingContentDeferred(
                showsThinkingFallback: showsThinkingFallback,
                hasFallbackMarkdown: fallbackMarkdownPresent
            )
        }
        .onChange(of: showsThinkingFallback) { _, newValue in
            if newValue, isTurnActive {
                syncKnownStreamingContentDeferred(
                    showsThinkingFallback: true,
                    hasFallbackMarkdown: fallbackMarkdownPresent
                )
            }
        }
        .onChange(of: fallbackMarkdownPresent) { _, newValue in
            if newValue, isTurnActive {
                syncKnownStreamingContentDeferred(
                    showsThinkingFallback: showsThinkingFallback,
                    hasFallbackMarkdown: true
                )
            }
        }
        .sheet(isPresented: $showRollbackFilesSheet) {
            AlmaRollbackFilesSheet(
                turnNumber: turnNumber,
                files: turn.changedFiles,
                repoRootPath: repoRootPath,
                initialRollbackConversationToo: rollbackFilesConversationToo,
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

    private func syncKnownStreamingContent(showsThinkingFallback: Bool, hasFallbackMarkdown: Bool) {
        knownItemIDs.formUnion(turn.items.map(\.id))
        if showsThinkingFallback { knownFallbackThinking = true }
        if hasFallbackMarkdown { knownFallbackMarkdown = true }
        hasMountedInitialContent = true
    }

    private func syncKnownStreamingContentDeferred(showsThinkingFallback: Bool, hasFallbackMarkdown: Bool) {
        let ids = turn.items.map(\.id)
        Task { @MainActor in
            await Task.yield()
            knownItemIDs.formUnion(ids)
            if showsThinkingFallback { knownFallbackThinking = true }
            if hasFallbackMarkdown { knownFallbackMarkdown = true }
            hasMountedInitialContent = true
        }
    }

    @ViewBuilder
    private func visibleBlockView(
        _ block: AlmaTimelineSegment.VisibleBlock,
        isTurnActive: Bool,
        preReplyIDs: Set<UUID>,
        followedItemIDs: Set<UUID>
    ) -> some View {
        let isNewCard = hasMountedInitialContent
            && isTurnActive
            && !block.underlyingItemIDs.contains(where: knownItemIDs.contains)
        AlmaStreamingCardReveal(
            animateInsertion: isNewCard,
            isActiveStreaming: isTurnActive,
            animateStreamingHeight: false
        ) {
            switch block {
            case .activeToolPanel(_, let entries):
                AlmaFoldableActivityView(
                    mode: .liveToolPanel(entries: entries, keepExpandedIDs: preReplyIDs),
                    repoRootPath: repoRootPath,
                    fallbackThinkingDuration: turn.thinkingDurationSeconds,
                    animateInitialFold: false
                )
                .equatable()
            case .segment(.activityGroup(_, let steps)):
                if isTurnActive {
                    let shouldAnimateInitialFold = hasMountedInitialContent
                        && steps.contains(where: { knownItemIDs.contains($0.itemID) })
                    AlmaFoldableActivityView(
                        mode: .foldedActivity(steps: steps),
                        repoRootPath: repoRootPath,
                        fallbackThinkingDuration: turn.thinkingDurationSeconds,
                        animateInitialFold: shouldAnimateInitialFold
                    )
                    .equatable()
                } else {
                    AlmaActivityGroupView(
                        steps: steps,
                        repoRootPath: repoRootPath,
                        fallbackThinkingDuration: turn.thinkingDurationSeconds
                    )
                    .equatable()
                }
            case .segment(let segment):
                segmentView(
                    for: segment,
                    preReplyIDs: preReplyIDs,
                    followedItemIDs: followedItemIDs
                )
            }
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private func segmentView(
        for segment: AlmaTimelineSegment,
        preReplyIDs: Set<UUID>,
        followedItemIDs: Set<UUID>
    ) -> some View {
        switch segment {
        case .activityGroup(_, let steps):
            AlmaActivityGroupView(
                steps: steps,
                repoRootPath: repoRootPath,
                fallbackThinkingDuration: turn.thinkingDurationSeconds
            )
            .equatable()

        case .toolGroup(_, let entries):
            AlmaToolGroupView(entries: entries, repoRootPath: repoRootPath)
                .equatable()

        case .subagentGroup(_, let entries):
            AlmaSubagentGroupView(
                entries: entries,
                liveActivitiesBySubagentID: subagentLiveActivitiesByID,
                onOpenSubagent: onOpenSubagent,
                onPreviewSubagentSession: onPreviewSubagentSession,
                onPreviewSubagentResult: onPreviewSubagentResult
            )
            .equatable()

        case .item(let item):
            itemView(
                for: item,
                keepExpandedWhileActive: preReplyIDs.contains(item.id),
                hasSubsequentOperation: followedItemIDs.contains(item.id)
            )
        }
    }

    @ViewBuilder
    private func historicalProcessFoldSection(
        _ fold: HistoricalProcessFoldResult,
        preReplyIDs: Set<UUID>,
        followedItemIDs: Set<UUID>
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.almaDisclosureSpring) {
                    showHistoricalProcessFold.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difText3)

                    let toolSuffix = fold.toolCount > 0
                        ? L(" · \(fold.toolCount) tools", " · \(fold.toolCount) 次工具")
                        : ""
                    Text(
                        showHistoricalProcessFold
                            ? L("Hide earlier steps (\(fold.foldedSegments.count) blocks\(toolSuffix))", "收起前置过程（\(fold.foldedSegments.count) 段\(toolSuffix)）")
                            : L("Earlier work (\(fold.foldedSegments.count) blocks\(toolSuffix))", "查看前置执行过程（\(fold.foldedSegments.count) 段\(toolSuffix)）")
                    )
                    .font(.ui(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)

                    Spacer(minLength: 4)

                    AlmaCollapsibleChevron(isExpanded: showHistoricalProcessFold)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            AlmaCollapsibleContent(isExpanded: showHistoricalProcessFold) {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 0.75)

                    if fold.foldedSegments.count > 12 {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(fold.foldedSegments) { segment in
                                segmentView(
                                    for: segment,
                                    preReplyIDs: preReplyIDs,
                                    followedItemIDs: followedItemIDs
                                )
                            }
                        }
                        .padding(8)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(fold.foldedSegments) { segment in
                                segmentView(
                                    for: segment,
                                    preReplyIDs: preReplyIDs,
                                    followedItemIDs: followedItemIDs
                                )
                            }
                        }
                        .padding(8)
                    }
                }
            }
        }
        .almaGlassPanel(.activitySummary, cornerRadius: 10)
    }

    @ViewBuilder
    private func itemView(
        for item: AgentTurnItem,
        keepExpandedWhileActive: Bool = false,
        hasSubsequentOperation: Bool = false
    ) -> some View {
        switch item.kind {
        case let .thinking(text, isStreaming, durationSeconds):
            AlmaThinkingBlockView(
                itemID: item.id,
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds ?? turn.thinkingDurationSeconds,
                keepExpandedWhileActive: keepExpandedWhileActive,
                turnIsActive: turn.status.isActive,
                hasSubsequentOperation: hasSubsequentOperation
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
                durationMs: durationMs,
                createdAt: item.createdAt
            )
            AlmaActiveOperationCard(
                entry: entry,
                repoRootPath: repoRootPath,
                keepExpandedWhileActive: keepExpandedWhileActive
            )
            .equatable()

        case let .markdown(text):
            if Self.hasNonWhitespaceContent(text) {
                let isMarkdownStreaming = turn.status.isActive && !hasSubsequentOperation
                AlmaMarkdownView(
                    markdown: text,
                    repoRootPath: repoRootPath,
                    isStreaming: isMarkdownStreaming,
                    useLazyLayout: Self.shouldUseLazyMarkdownLayout(
                        markdownByteCount: text.utf8.count,
                        isTurnActive: turn.status.isActive,
                        isSegmentStreaming: isMarkdownStreaming,
                        isRecentTurnForStableLayout: isRecentTurnForStableLayout
                    ),
                    enableMultiBlockSelection: true,
                    onOpenURL: onOpenURL,
                    onAskSelection: onAskSelectionInCurrentThread,
                    onCiteSelection: onCiteSelectionInCurrentThread.map { cb in
                        { snippet, prefix, suffix, comment in
                            cb(turn.id, snippet, prefix, suffix, comment)
                        }
                    },
                    onSideChatSelection: onOpenSelectionInSideChat
                )
                .equatable()
            }

        case let .userSteerMessage(text, fullPrompt, attachments, timestamp):
            AlmaUserBubbleBlock(
                text: text,
                fullPrompt: fullPrompt,
                attachments: attachments,
                timestamp: timestamp,
                turnNumber: nil,
                animateEntry: animatedSteerItemIDs.contains(item.id),
                onPreviewImage: onPreviewImage,
                onOpenSessionReference: onOpenSessionReference,
                onOpenQuotedCodeLocation: onOpenQuotedCodeLocation
            )
            .id(item.id)
            .background {
                if let turnAnchorRegistry {
                    TimelineTurnAnchorMarker(
                        turnID: item.id,
                        rowKey: "steer-\(item.id.uuidString)",
                        isHeader: true,
                        registry: turnAnchorRegistry
                    )
                    .allowsHitTesting(false)
                }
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
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .almaGlassPanel(isError ? .toolError : .statusNote, cornerRadius: 8)

        case let .runtimeRequest(requestID, title, detail, questions, resolution):
            if hidePendingInteractiveQuestions && resolution == nil && !questions.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.bubble.fill")
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difAccent)
                    Text(L("Waiting for your selection in the interactive prompt below…", "请在下方弹出的选择卡片中作答…"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .almaGlassPanel(.statusNote, cornerRadius: 8)
            } else {
                AlmaRuntimeRequestCard(
                    requestID: requestID,
                    title: title,
                    detail: detail,
                    questions: questions,
                    resolution: resolution,
                    repoRootPath: repoRootPath,
                    initialDraft: questionDraftsByRequestID[requestID],
                    onDraftChange: { draft in
                        onUpdateQuestionDraft?(requestID, draft)
                    },
                    onResolve: { res in
                        onResolveRuntimeRequest?(requestID, res)
                    }
                )
            }

        case let .subagent(
            id, title, role, agentType, modelID, status, prompt, resultText, errorMessage,
            childThreadID, childSessionID, usage, durationMs
        ):
            AlmaSubagentCardView(
                entry: AlmaTimelineSegment.SubagentEntry(
                    itemID: item.id,
                    subagentID: id,
                    title: title,
                    role: role,
                    agentType: agentType,
                    modelID: modelID,
                    status: status,
                    prompt: prompt,
                    resultText: resultText,
                    errorMessage: errorMessage,
                    childThreadID: childThreadID,
                    childSessionID: childSessionID,
                    usage: usage,
                    durationMs: durationMs
                ),
                liveActivity: subagentLiveActivitiesByID[id] ?? .resolve(status: status, childThread: nil),
                onOpenSubagent: onOpenSubagent,
                onPreviewSubagentSession: onPreviewSubagentSession,
                onPreviewSubagentResult: onPreviewSubagentResult
            )

        case let .error(message):
            errorBanner(message)
        }
    }

    // MARK: - Assistant Quick Action / Selection Bar

    @ViewBuilder
    private var assistantActionBar: some View {
        AlmaHoverGatedContent(relay: assistantHoverRelay) { isHovering in
            let showActions = isHovering || copiedAssistantReply
            if onAskSelectionInCurrentThread != nil || onOpenSelectionInSideChat != nil || showActions {
                HStack(spacing: 6) {
                    if showActions || onAskSelectionInCurrentThread != nil || onOpenSelectionInSideChat != nil {
                        Menu {
                            Button {
                                AgentSnapshotClipboard.copyText(assistantPlainTextForActions)
                                flashAssistantCopied()
                            } label: {
                                Label(L("Copy Original (Reply)", "复制回复原内容"), systemImage: "doc.on.text")
                            }

                            Button {
                                let combined = turn.userMessage.isEmpty
                                    ? assistantPlainTextForActions
                                    : "User:\n\(turn.userMessage)\n\nAssistant:\n\(assistantPlainTextForActions)"
                                AgentSnapshotClipboard.copyText(combined)
                                flashAssistantCopied()
                            } label: {
                                Label(L("Copy Whole Turn (Original)", "复制整轮对话原内容"), systemImage: "doc.on.doc")
                            }

                            Divider()

                            Button {
                                let snapshot = AlmaAssistantReplySnapshotView(
                                    markdown: assistantPlainTextForActions,
                                    repoRootPath: repoRootPath
                                )
                                if AgentSnapshotClipboard.copyViewAsImage(snapshot, fixedWidth: 740, colorScheme: colorScheme) {
                                    flashAssistantCopied()
                                }
                            } label: {
                                Label(L("Copy Reply as Image", "复制回复为图片"), systemImage: "photo")
                            }

                            Button {
                                let snapshot = AlmaTurnSnapshotView(
                                    userMessage: turn.userMessage,
                                    assistantMarkdown: assistantPlainTextForActions,
                                    turnNumber: turnNumber,
                                    startedAt: turn.startedAt,
                                    repoRootPath: repoRootPath
                                )
                                if AgentSnapshotClipboard.copyViewAsImage(snapshot, fixedWidth: 760, colorScheme: colorScheme) {
                                    flashAssistantCopied()
                                }
                            } label: {
                                Label(L("Copy Whole Turn as Image", "复制整轮对话为图片"), systemImage: "photo.on.rectangle.angled")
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
                            .almaGlassChip(tint: copiedAssistantReply ? .difAdded : nil)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .opacity(showActions ? 1.0 : 0.72)
                        .difHelp(L("Copy reply or snapshot as text or image", "复制文本或生成对话图片"))

                        if onCiteSelectionInCurrentThread != nil || onAskSelectionInCurrentThread != nil {
                            Button {
                                let excerpt = selectionExcerpt()
                                if let onCiteSelectionInCurrentThread {
                                    onCiteSelectionInCurrentThread(turn.id, excerpt, nil, nil, nil)
                                } else {
                                    onAskSelectionInCurrentThread?(excerpt)
                                }
                            } label: {
                                Label(L("Quote & Ask", "引用提问"), systemImage: "quote.bubble")
                                    .font(.ui(size: 10, weight: .medium))
                                    .foregroundStyle(Color.difText2)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .almaGlassChip()
                            }
                            .buttonStyle(.plain)
                            .opacity(showActions ? 1.0 : 0.78)
                            .difHelp(L("Quote this reply into the current composer", "引用本条回复内容到当前输入框"))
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
                                    .almaGlassChip(tint: .difAccent)
                            }
                            .buttonStyle(.plain)
                            .opacity(showActions ? 1.0 : 0.85)
                            .difHelp(L("Open this reply in side chat", "在旁聊中围绕本条回复继续追问"))
                        }
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func selectionExcerpt() -> String {
        let trimmed = assistantPlainTextForActions.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 280 { return trimmed }
        return String(trimmed.prefix(280)) + "…"
    }

    private func flashAssistantCopied() {
        copiedAssistantReply = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            copiedAssistantReply = false
        }
    }

    // MARK: - Per-Turn Changed Files Strip

    private var changedFilesStrip: some View {
        let totalAdd = turn.changedFiles.reduce(0) { $0 + $1.additions }
        let totalDel = turn.changedFiles.reduce(0) { $0 + $1.deletions }

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.almaDisclosureSpring) {
                    changedFilesExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difAdded)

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

                    AlmaCollapsibleChevron(isExpanded: changedFilesExpanded, size: 8.5)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(changedFilesExpanded ? L("Collapse changed files", "收起变更文件列表") : L("Expand changed files", "展开变更文件列表"))

            AlmaCollapsibleContent(isExpanded: changedFilesExpanded) {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 0.75)

                    AlmaWrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(turn.changedFiles) { file in
                            changedFileChip(file)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .almaGlassPanel(.changedFiles, cornerRadius: 10)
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
            .padding(.horizontal, 7.5)
            .padding(.vertical, 4)
            .almaGlassChip(tint: statusColor, cornerRadius: 7)
        }
        .buttonStyle(.plain)
        .difHelp(file.path)
    }

    // MARK: - User Bubble

    private var userBubbleRow: some View {
        let rollbackAction: ((Bool) -> Void)? = canOfferFileRollback ? { rollbackConversationToo in
            if let onRequestRollbackFiles {
                onRequestRollbackFiles(turn, turnNumber, rollbackConversationToo)
            } else {
                rollbackFilesConversationToo = rollbackConversationToo
                showRollbackFilesSheet = true
            }
        } : nil
        let rewindAction: (() -> Void)? = onRewindConversation.map { callback in
            { callback(turn.id) }
        }
        return AlmaUserBubbleBlock(
            turnID: turn.id,
            text: turn.userMessage,
            fullPrompt: turn.fullPrompt,
            attachments: turn.attachments,
            timestamp: turn.startedAt,
            turnNumber: turnNumber,
            guestSenderName: turn.guestSenderName,
            animateEntry: animateEntry,
            onPreviewImage: onPreviewImage,
            onRewind: rewindAction,
            onRollbackFiles: rollbackAction,
            onNavigateToCitation: onNavigateToCitation,
            onOpenThreadReference: onOpenReferencedThread,
            onOpenSessionReference: onOpenSessionReference,
            onOpenQuotedCodeLocation: onOpenQuotedCodeLocation
        )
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
        .padding(10)
        .almaGlassPanel(.toolError, cornerRadius: 10)
    }
}

/// Attaches a `.global` geometry observer ONLY to the single user bubble currently targeted by an active send flight.
/// Historical bubbles mount zero geometry observers so manual scrolling in long threads stays completely overhead-free.
private struct AlmaConditionalFlightTargetObserver: ViewModifier {
    let isActive: Bool
    let turnID: UUID?
    let coordinator: AgentMessageFlightCoordinator?

    func body(content: Content) -> some View {
        if isActive, let turnID, let coordinator {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                coordinator.reportTargetGlobalRect(rect, for: turnID)
            }
        } else {
            content
        }
    }
}

/// Pure policy helpers for deciding when a large user message should default to a compact
/// 5-line preview with an interactive expand/collapse toggle.
enum AlmaUserBubbleLayoutPolicy {
    nonisolated static let collapsedMaxLines: Int = 5

    nonisolated static func shouldCollapseLongText(
        _ text: String,
        maxBubbleWidth: CGFloat,
        fontSize: CGFloat = 13.0,
        maxLines: Int = collapsedMaxLines
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxLines > 0 else { return false }
        // O(1) fast path for typical short prompts during long-session scrolling.
        if trimmed.utf8.count < 100, !trimmed.contains("\n"), !trimmed.contains("\r") {
            return false
        }
        let normalized = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if paragraphs.count > maxLines {
            return true
        }
        let usableWidth = max(120, maxBubbleWidth - 24)
        let effectiveFont = max(10, fontSize)
        var estimatedLines = 0
        for para in paragraphs {
            if para.isEmpty {
                estimatedLines += 1
            } else {
                var lineWidth: CGFloat = 0
                for scalar in para.unicodeScalars {
                    let v = scalar.value
                    let isWide = (0x1100...0x11FF).contains(v)
                        || (0x2E80...0x9FFF).contains(v)
                        || (0xAC00...0xD7AF).contains(v)
                        || (0xF900...0xFAFF).contains(v)
                        || (0xFE10...0xFE6F).contains(v)
                        || (0xFF00...0xFF60).contains(v)
                        || (0x1F300...0x1FAFF).contains(v)
                    lineWidth += effectiveFont * (isWide ? 1.02 : 0.56)
                }
                estimatedLines += max(1, Int(ceil(lineWidth / usableWidth)))
            }
            if estimatedLines > maxLines {
                return true
            }
        }
        return false
    }

    /// Text as it is actually painted: inline session/image tokens collapse to the label the
    /// bubble renders (a pill), so a one-line message carrying a pasted session chip is not
    /// mistaken for a multi-line one by counting the encoded payload as visible characters.
    nonisolated static func displayMeasurementText(for text: String) -> String {
        var projected = ""
        for segment in SessionReferenceCodec.parseSegments(from: text) {
            switch segment {
            case .text(let chunk):
                projected += ImageReferenceCodec.plainDisplayString(from: chunk)
            case .session(let reference):
                let title = reference.title.isEmpty ? reference.id.uuidString : reference.title
                // The pill truncates its label, so a very long title must not inflate the estimate.
                projected += String(title.prefix(Self.pillLabelCharacterBudget))
            }
        }
        return projected
    }

    /// Roughly what a pill shows before it truncates (its text box is capped at 220 pt).
    nonisolated static let pillLabelCharacterBudget = 24

    /// Single entry point for both the classic and the flat user bubbles so a long message
    /// always renders as a 5-line preview until the reader expands it.
    nonisolated static func collapsedLineLimit(
        for text: String,
        maxBubbleWidth: CGFloat,
        fontSize: CGFloat,
        isExpanded: Bool
    ) -> Int? {
        guard !isExpanded else { return nil }
        return shouldCollapseLongText(
            displayMeasurementText(for: text),
            maxBubbleWidth: maxBubbleWidth,
            fontSize: fontSize
        ) ? collapsedMaxLines : nil
    }
}

/// Shared right-aligned Liquid Glass user message bubble used for both turn prompts and mid-turn steer messages.
struct AlmaUserBubbleBlock: View {
    var turnID: UUID? = nil
    let text: String
    var fullPrompt: String? = nil
    var attachments: [ChatAttachment] = []
    let timestamp: Date
    var turnNumber: Int? = nil
    var guestSenderName: String? = nil
    var animateEntry: Bool = false
    var onPreviewImage: (([ChatAttachment], UUID) -> Void)? = nil
    var onRewind: (() -> Void)? = nil
    var onRollbackFiles: ((_ rollbackConversationToo: Bool) -> Void)? = nil
    var onNavigateToCitation: ((AssistantCitation) -> Void)? = nil
    var onOpenThreadReference: ((AssistantCitationCodec.ThreadLinkReference) -> Void)? = nil
    var onOpenSessionReference: ((SessionReference) -> Void)? = nil
    var onOpenQuotedCodeLocation: ((AlmaUserQuotedCodeBlock) -> Void)? = nil

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentMessageFlightCoordinator) private var flightCoordinator
    @State private var hoverRelay = AlmaHoverRelay()
    @State private var showFullPrompt = false
    @State private var isLongTextExpanded = false
    @State private var copiedPrompt = false

    var body: some View {
        let imageAttachments = attachments.filter { $0.kind == .image }
        let fileAttachments = attachments.filter { $0.kind != .image }
        let extracted = Self.extractBubbleContent(
            from: text,
            fullPrompt: fullPrompt,
            hasAttachments: !attachments.isEmpty
        )
        let trimmedText = extracted.plainBody
        let proseText = extracted.proseText
        let hasProse = !proseText.isEmpty
        let hasText = !trimmedText.isEmpty
        let hasQuotedCode = !extracted.quotedCodeBlocks.isEmpty
            || extracted.bodySegments.contains { if case .codeBlock = $0 { return true }; return false }
        let hasStructuredRefs = !extracted.citations.isEmpty || !extracted.threadReferences.isEmpty
        let hasExpandablePrompt = (fullPrompt != nil && fullPrompt != text)
        let showTextBubble = hasProse || hasQuotedCode || hasStructuredRefs || !fileAttachments.isEmpty || (hasExpandablePrompt && showFullPrompt)
        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 12,
            bottomLeadingRadius: 12,
            bottomTrailingRadius: 12,
            topTrailingRadius: imageAttachments.isEmpty ? 12 : 6,
            style: .continuous
        )
        let maxBubbleWidth = envMaxWidth.map { min(640, max(120, $0 - 36)) } ?? 640
        let userFontSize = CGFloat(Settings.shared.markdownFontSize)
        let measurementText = AlmaUserBubbleLayoutPolicy.displayMeasurementText(for: proseText)
        let isLongTextCollapsible = hasProse && AlmaUserBubbleLayoutPolicy.shouldCollapseLongText(
            measurementText,
            maxBubbleWidth: maxBubbleWidth,
            fontSize: userFontSize
        )
        let effectiveLineLimit = AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
            for: proseText,
            maxBubbleWidth: maxBubbleWidth,
            fontSize: userFontSize,
            isExpanded: isLongTextExpanded
        )
        let isActiveFlightTarget = turnID != nil && flightCoordinator?.activeFlight?.targetTurnID == turnID
        let isHiddenForFlight = turnID.map { flightCoordinator?.hiddenTurnIDs.contains($0) ?? false } ?? false
        let handledByFlight = turnID.map { flightCoordinator?.flightHandledTurnIDs.contains($0) ?? false } ?? false

        let trimmedGuestName = guestSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedGuestName = (trimmedGuestName?.isEmpty == false) ? trimmedGuestName : nil

        VStack(alignment: .trailing, spacing: 5) {
            if !imageAttachments.isEmpty || showTextBubble {
                HStack {
                    Spacer(minLength: 36)
                    VStack(alignment: .trailing, spacing: 5) {
                        if let guestName = resolvedGuestName, !showTextBubble {
                            HStack(spacing: 4) {
                                Image(systemName: "person.wave.2.fill")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                Text("\(L("Guest", "访客")) · \(guestName)")
                                    .font(.ui(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(Color.purple)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.purple.opacity(colorScheme == .dark ? 0.18 : 0.11)))
                            .overlay(Capsule().strokeBorder(Color.purple.opacity(0.30), lineWidth: 0.7))
                        }

                        if !imageAttachments.isEmpty {
                            AgentMessageImageGallery(
                                attachments: imageAttachments,
                                tightBottomCorner: showTextBubble,
                                onPreviewImage: { selectedID in
                                    onPreviewImage?(imageAttachments, selectedID)
                                }
                            )
                        }

                        if showTextBubble {
                            VStack(alignment: .leading, spacing: 0) {
                                if let guestName = resolvedGuestName {
                                    HStack(spacing: 4) {
                                        Image(systemName: "person.wave.2.fill")
                                            .font(.ui(size: 9.5, weight: .semibold))
                                        Text("\(L("Guest", "访客")) · \(guestName)")
                                            .font(.ui(size: 10.5, weight: .semibold))
                                    }
                                    .foregroundStyle(Color.purple)
                                    .padding(.horizontal, 7.5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.purple.opacity(colorScheme == .dark ? 0.18 : 0.11)))
                                    .overlay(Capsule().strokeBorder(Color.purple.opacity(0.28), lineWidth: 0.7))
                                    .padding(.bottom, 6)
                                }

                                AlmaUserBubbleCoreBody(
                                    trimmedText: proseText,
                                    fileAttachments: fileAttachments,
                                    imageAttachments: imageAttachments,
                                    quotedCodeBlocks: extracted.quotedCodeBlocks,
                                    bodySegments: extracted.bodySegments,
                                    citations: extracted.citations,
                                    threadReferences: extracted.threadReferences,
                                    isDark: colorScheme == .dark,
                                    collapsedLineLimit: effectiveLineLimit,
                                    onNavigateToCitation: onNavigateToCitation,
                                    onOpenThreadReference: onOpenThreadReference,
                                    onOpenSessionReference: onOpenSessionReference,
                                    onOpenQuotedCodeLocation: onOpenQuotedCodeLocation
                                )

                                if isLongTextCollapsible {
                                    Button {
                                        withAnimation(.timingCurve(0.30, 0.0, 0.20, 1.0, duration: 0.26)) {
                                            isLongTextExpanded.toggle()
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(isLongTextExpanded ? L("Show less", "收起") : L("Show more", "展开全部"))
                                                .font(.ui(size: 11, weight: .medium))
                                            Image(systemName: isLongTextExpanded ? "chevron.up" : "chevron.down")
                                                .font(.ui(size: 9, weight: .semibold))
                                        }
                                        .foregroundStyle(Color.difAccent)
                                        .padding(.top, 5)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .difHelp(isLongTextExpanded ? L("Collapse long message", "收起长消息") : L("Expand full message", "展开查看完整消息"))
                                }

                                if hasExpandablePrompt {
                                    AlmaCollapsibleContent(
                                        isExpanded: showFullPrompt,
                                        fillWidth: false
                                    ) {
                                        if let full = fullPrompt {
                                            ScrollView {
                                                Text(full)
                                                    .font(.code(10.5))
                                                    .foregroundStyle(Color.difText2)
                                                    .textSelection(.enabled)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .frame(maxHeight: 180)
                                            .padding(7)
                                            .almaGlassWell(.codeWell, cornerRadius: 7)
                                            .padding(.top, (hasText || !fileAttachments.isEmpty) ? 7 : 0)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .almaGlassPanel(.userBubble, customShape: bubbleShape)
                            .modifier(AlmaUserMessageEntryModifier(shouldAnimate: animateEntry && !handledByFlight, bubbleShape: bubbleShape))
                            .frame(maxWidth: maxBubbleWidth, alignment: .trailing)
                        }
                    }
                    .opacity(isHiddenForFlight ? 0 : 1)
                    .modifier(AlmaConditionalFlightTargetObserver(
                        isActive: isActiveFlightTarget,
                        turnID: turnID,
                        coordinator: flightCoordinator
                    ))
                }
            }

            HStack(spacing: 6) {
                Spacer()
                AlmaHoverGatedContent(relay: hoverRelay) { isHovering in
                    if isHovering || copiedPrompt || showFullPrompt {
                        if let full = fullPrompt, full != text {
                            let contextHelp = showFullPrompt
                                ? L("Hide Full Context", "收起完整上下文")
                                : L("Show Full Context", "查看完整上下文")
                            Button {
                                withAnimation(.almaDisclosureSpring) {
                                    showFullPrompt.toggle()
                                }
                            } label: {
                                Image(systemName: showFullPrompt ? "chevron.down" : "text.alignleft")
                                    .font(.ui(size: 10, weight: .medium))
                                    .foregroundStyle(Color.difText2)
                                    .frame(width: UI.s(22), height: UI.s(20))
                                    .almaGlassChip()
                            }
                            .buttonStyle(.plain)
                            .difHelp(contextHelp)
                        }

                        if hasText || !attachments.isEmpty {
                            Button {
                                AgentSnapshotClipboard.copyUserMessage(text: trimmedText, attachments: attachments)
                                flashCopied()
                            } label: {
                                Image(systemName: copiedPrompt ? "checkmark" : "doc.on.doc")
                                    .font(.ui(size: 10, weight: .medium))
                                    .foregroundStyle(copiedPrompt ? Color.difAdded : Color.difText2)
                                    .frame(width: UI.s(22), height: UI.s(20))
                                    .almaGlassChip(tint: copiedPrompt ? .difAdded : nil)
                            }
                            .buttonStyle(.plain)
                            .difHelp(
                                copiedPrompt
                                    ? L("Copied", "已复制")
                                    : (imageAttachments.isEmpty
                                        ? L("Copy message", "复制")
                                        : L("Copy message with images", "复制消息及图片"))
                            )
                        }

                        if onRewind != nil || onRollbackFiles != nil {
                            Menu {
                                Button {
                                    onRewind?()
                                } label: {
                                    Label(L("Rewind Conversation", "回滚会话"), systemImage: "arrow.uturn.backward")
                                }
                                .disabled(onRewind == nil)

                                Divider()

                                Button {
                                    onRollbackFiles?(false)
                                } label: {
                                    Label(L("Rollback Files…", "回滚文件…"), systemImage: "doc.badge.arrow.up")
                                }
                                .disabled(onRollbackFiles == nil)

                                Button {
                                    onRollbackFiles?(true)
                                } label: {
                                    Label(L("Rollback Files & Conversation…", "回滚文件和会话…"), systemImage: "arrow.uturn.backward.circle")
                                }
                                .disabled(onRollbackFiles == nil)
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.ui(size: 10, weight: .medium))
                                    .foregroundStyle(Color.difText2)
                                    .frame(width: UI.s(22), height: UI.s(20))
                                    .almaGlassChip()
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .difHelp(L("Rollback conversation or files…", "回滚会话或文件…"))
                        }
                    }
                }

                let footerLabel = if let turnNumber {
                    "#\(turnNumber) · \(formatClockTime(timestamp))"
                } else {
                    formatClockTime(timestamp)
                }
                Text(footerLabel)
                    .font(.code(9.5))
                    .foregroundStyle(Color.difText3)
                    .difHelp(formatFullDateTime(timestamp))
            }
            .frame(height: UI.s(20))
            .opacity(isHiddenForFlight ? 0 : 1)
            .animation(.easeOut(duration: 0.16), value: isHiddenForFlight)
        }
        .almaScrollGatedHover { hovering in
            if hoverRelay.isHovering != hovering {
                withAnimation(.easeInOut(duration: 0.12)) {
                    hoverRelay.isHovering = hovering
                }
            }
        }
    }

    private func flashCopied() {
        copiedPrompt = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            copiedPrompt = false
        }
    }

    static func extractBubbleContent(
        from rawText: String,
        fullPrompt: String? = nil,
        hasAttachments: Bool
    ) -> AlmaUserBubbleExtractedContent {
        let envelopeStripped = AgentPromptContextEnvelope.stripLeadingEnvelopes(from: rawText)
        let segments = AssistantCitationCodec.parseSegments(from: envelopeStripped.userMessage)
        var citations: [AssistantCitation] = []
        var threadRefs: [AssistantCitationCodec.ThreadLinkReference] = []
        var textParts: [String] = []

        for segment in segments {
            switch segment {
            case .text(let chunk):
                textParts.append(chunk)
            case .citation(let c):
                citations.append(c)
            case .threadRef(let ref):
                threadRefs.append(ref)
            }
        }

        let joined = textParts.joined()
        let cleaned = T3ComposerContextCodec
            .displayTextForDesktop(joined, hasAttachments: hasAttachments)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var quotedCodeBlocks: [AlmaUserQuotedCodeBlock] = []
        var seenQuoteKeys: Set<String> = []

        func appendQuotedBlock(_ block: AlmaUserQuotedCodeBlock) {
            let dedupeKey = "\(block.filePath ?? "")|\(block.lineLabel ?? "")|\(block.code)"
            guard seenQuoteKeys.insert(dedupeKey).inserted else { return }
            quotedCodeBlocks.append(block)
        }

        // 1. Recover any quoted code blocks from legacy double-wrapped `<!--DIFFCODE_CONTEXT-->` tags in `rawText`.
        for ctx in envelopeStripped.contexts {
            for block in Self.extractSelectedCodeBlocks(from: ctx) {
                appendQuotedBlock(block)
            }
        }

        // 2. Recover `Selected code from ...` blocks stored in `fullPrompt` when matching this bubble's `@path (L...)` reference.
        if let fullPrompt, !fullPrompt.isEmpty {
            for block in Self.extractSelectedCodeBlocks(from: fullPrompt) {
                if let filePath = block.filePath, let lineLabel = block.lineLabel {
                    let marker = "@\(filePath) (\(lineLabel))"
                    if cleaned.contains(marker) {
                        appendQuotedBlock(block)
                    }
                }
            }
        }

        // Strip redundant leading `@filePath (lineLabel)` lines that are already displayed in `quotedCodeBlocks` headers.
        let bodyForSegments = Self.stripMatchedLeadingFileReferences(from: cleaned, matching: quotedCodeBlocks)
        let bodySegments = Self.parseBodySegments(from: bodyForSegments)

        return AlmaUserBubbleExtractedContent(
            plainBody: cleaned,
            quotedCodeBlocks: quotedCodeBlocks,
            bodySegments: bodySegments,
            citations: citations,
            threadReferences: threadRefs
        )
    }

    private static func parseLineLabel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("L"), trimmed.count >= 2 else { return nil }
        let afterL = trimmed.dropFirst()
        guard let firstDigit = afterL.first, firstDigit.isASCII, firstDigit.isNumber else { return nil }
        return trimmed
    }

    private static func parseSelectedCodeHeader(_ line: String) -> (filePath: String, lineLabel: String, sideLabel: String?)? {
        let prefix = "Selected code from `"
        guard line.hasPrefix(prefix) else { return nil }
        let afterPrefix = line.dropFirst(prefix.count)
        guard let closeTick = afterPrefix.firstIndex(of: "`") else { return nil }
        let filePath = String(afterPrefix[..<closeTick]).trimmingCharacters(in: .whitespaces)
        guard !filePath.isEmpty else { return nil }

        let remainder = String(afterPrefix[afterPrefix.index(after: closeTick)...])
        guard remainder.hasPrefix(" ("), remainder.hasSuffix("):") else { return nil }
        let metaStart = remainder.index(remainder.startIndex, offsetBy: 2)
        let metaEnd = remainder.index(remainder.endIndex, offsetBy: -2)
        guard metaStart < metaEnd else { return nil }
        let meta = String(remainder[metaStart..<metaEnd])
        let parts = meta.split(separator: ",", maxSplits: 1).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard let firstPart = parts.first, let lineLabel = parseLineLabel(firstPart) else { return nil }
        let sideLabel: String? = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        return (filePath, lineLabel, sideLabel)
    }

    private static func parseAtFileLineHeader(_ line: String) -> (filePath: String, lineLabel: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("@"), trimmed.hasSuffix(")"),
              !trimmed.contains(SessionReferenceCodec.tokenPrefix),
              let openParen = trimmed.range(of: " (", options: .backwards) else {
            return nil
        }
        let pathStart = trimmed.index(after: trimmed.startIndex)
        guard pathStart < openParen.lowerBound else { return nil }
        let filePath = String(trimmed[pathStart..<openParen.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !filePath.isEmpty else { return nil }
        let labelStart = openParen.upperBound
        let labelEnd = trimmed.index(before: trimmed.endIndex)
        guard labelStart < labelEnd else { return nil }
        let rawLabel = String(trimmed[labelStart..<labelEnd])
        guard let lineLabel = parseLineLabel(rawLabel) else { return nil }
        return (filePath, lineLabel)
    }

    private static func parseFenceOpener(_ line: String) -> (tickCount: Int, language: String?)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var tickCount = 0
        for ch in trimmed {
            if ch == "`" {
                tickCount += 1
            } else {
                break
            }
        }
        guard tickCount >= 3 else { return nil }
        let info = String(trimmed.dropFirst(tickCount)).trimmingCharacters(in: .whitespaces)
        if info.contains("`") { return nil }
        return (tickCount, info.isEmpty ? nil : info)
    }

    private static func isFenceCloser(_ line: String, minTicks: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var tickCount = 0
        for ch in trimmed {
            if ch == "`" {
                tickCount += 1
            } else {
                return false
            }
        }
        return tickCount >= minTicks
    }

    private static func extractSelectedCodeBlocks(from source: String) -> [AlmaUserQuotedCodeBlock] {
        let lines = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var blocks: [AlmaUserQuotedCodeBlock] = []
        var idx = 0
        while idx + 2 < lines.count {
            guard let header = parseSelectedCodeHeader(lines[idx]),
                  let opener = parseFenceOpener(lines[idx + 1]) else {
                idx += 1
                continue
            }
            var closeIdx: Int? = nil
            var scan = idx + 2
            while scan < lines.count {
                if isFenceCloser(lines[scan], minTicks: opener.tickCount) {
                    closeIdx = scan
                    break
                }
                scan += 1
            }
            guard let closeIdx else {
                idx += 1
                continue
            }
            let code = lines[(idx + 2)..<closeIdx].joined(separator: "\n")
            blocks.append(AlmaUserQuotedCodeBlock(
                id: "selected-\(blocks.count)-\(header.filePath)-\(header.lineLabel)",
                filePath: header.filePath,
                lineLabel: header.lineLabel,
                sideLabel: header.sideLabel,
                language: opener.language,
                code: code
            ))
            idx = closeIdx + 1
        }
        return blocks
    }

    private static func stripMatchedLeadingFileReferences(
        from text: String,
        matching blocks: [AlmaUserQuotedCodeBlock]
    ) -> String {
        guard !blocks.isEmpty, !text.isEmpty else { return text }
        var lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var didStrip = false
        while let first = lines.first {
            if first.trimmingCharacters(in: .whitespaces).isEmpty {
                if didStrip {
                    lines.removeFirst()
                    continue
                }
                break
            }
            if let parsed = parseAtFileLineHeader(first),
               blocks.contains(where: { $0.filePath == parsed.filePath && $0.lineLabel == parsed.lineLabel }) {
                lines.removeFirst()
                didStrip = true
                continue
            }
            break
        }
        return didStrip ? lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) : text
    }

    private static func parseBodySegments(from text: String) -> [AlmaUserBubbleBodySegment] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.contains("```") else { return [.text(trimmed)] }

        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var segments: [AlmaUserBubbleBodySegment] = []
        var textBuffer: [String] = []
        var codeCount = 0

        func flushTextBuffer() {
            let chunk = textBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            textBuffer.removeAll(keepingCapacity: true)
            if !chunk.isEmpty {
                segments.append(.text(chunk))
            }
        }

        var idx = 0
        while idx < lines.count {
            if idx + 2 < lines.count,
               let fileHeader = parseAtFileLineHeader(lines[idx]),
               let opener = parseFenceOpener(lines[idx + 1]) {
                var closeIdx: Int? = nil
                var scan = idx + 2
                while scan < lines.count {
                    if isFenceCloser(lines[scan], minTicks: opener.tickCount) {
                        closeIdx = scan
                        break
                    }
                    scan += 1
                }
                if let closeIdx {
                    flushTextBuffer()
                    let code = lines[(idx + 2)..<closeIdx].joined(separator: "\n")
                    segments.append(.codeBlock(AlmaUserQuotedCodeBlock(
                        id: "inline-\(codeCount)-\(fileHeader.filePath)-\(fileHeader.lineLabel)",
                        filePath: fileHeader.filePath,
                        lineLabel: fileHeader.lineLabel,
                        sideLabel: nil,
                        language: opener.language,
                        code: code
                    )))
                    codeCount += 1
                    idx = closeIdx + 1
                    continue
                }
            }

            if idx + 1 < lines.count,
               let opener = parseFenceOpener(lines[idx]) {
                var closeIdx: Int? = nil
                var scan = idx + 1
                while scan < lines.count {
                    if isFenceCloser(lines[scan], minTicks: opener.tickCount) {
                        closeIdx = scan
                        break
                    }
                    scan += 1
                }
                if let closeIdx {
                    flushTextBuffer()
                    let code = lines[(idx + 1)..<closeIdx].joined(separator: "\n")
                    segments.append(.codeBlock(AlmaUserQuotedCodeBlock(
                        id: "fence-\(codeCount)-\(opener.language ?? "text")",
                        filePath: nil,
                        lineLabel: nil,
                        sideLabel: nil,
                        language: opener.language,
                        code: code
                    )))
                    codeCount += 1
                    idx = closeIdx + 1
                    continue
                }
            }

            textBuffer.append(lines[idx])
            idx += 1
        }

        flushTextBuffer()
        return segments
    }
}

@MainActor
enum AgentBubbleTypography {
    static func readingFont(for slot: MarkdownFontSlot, size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let typography = MarkdownTypographyStyle.current()
        let style = Settings.shared.markdownSlotStyle(for: slot)
        let bodyStyle = Settings.shared.markdownSlotStyle(for: .body)
        let family = style.fontFamily
            ?? Settings.shared.markdownFontFamily
            ?? Settings.shared.uiFontFamily
        let resolvedSize = (style.fontSize ?? bodyStyle.fontSize).map { CGFloat($0) * typography.uiScaleFactor } ?? size
        let baseWeight = style.fontWeight ?? bodyStyle.fontWeight ?? CodeFontWeight.effectiveWeight(requested: weight, base: typography.bodyWeight)
        let isBold = (style.emphasis != .regular ? style.emphasis : bodyStyle.emphasis).isBold
        let isItalic = (style.emphasis != .regular ? style.emphasis : bodyStyle.emphasis).isItalic
        let effectiveWeight = isBold
            ? typography.boostedBoldWeight(from: baseWeight)
            : baseWeight
        return SystemFonts.swiftUIFont(
            family: family,
            size: resolvedSize,
            weight: effectiveWeight,
            italic: isItalic
        )
    }

    static func toolOutputFont(size: CGFloat, weight: CodeFontWeight = .regular) -> Font {
        let typography = MarkdownTypographyStyle.current()
        let style = Settings.shared.markdownSlotStyle(for: .toolOutput)
        let family = style.fontFamily ?? Settings.shared.codeFontFamily
        let resolvedSize = style.fontSize.map { CGFloat($0) * typography.uiScaleFactor } ?? size
        let baseWeight = style.fontWeight ?? weight
        let effectiveWeight = style.emphasis.isBold
            ? typography.boostedBoldWeight(from: baseWeight)
            : baseWeight
        return Font(CodeFont.resolveFont(
            family: family,
            size: resolvedSize,
            weight: effectiveWeight,
            italic: style.emphasis.isItalic,
            ligatures: false
        ))
    }

    static var readingLineSpacing: CGFloat {
        CGFloat(Settings.shared.markdownLineSpacing)
    }

    static var codeLineSpacing: CGFloat {
        CGFloat(Settings.shared.markdownCodeLineSpacing)
    }

    static var fauxBoldShadowOffset: CGFloat {
        max(0.35, CGFloat(Settings.shared.markdownFauxBoldStrength) * 0.11)
    }

    static func bodyTextColor(isDark: Bool) -> Color {
        MarkdownTypographyStyle.current().resolvedSwiftUIColor(
            for: MarkdownInlineSpanStyle(),
            blockRole: .body,
            isHeading: false,
            baseColor: .difText,
            colorScheme: isDark ? .dark : .light
        )
    }

    struct ResolvedBubbleStyle {
        let font: Font
        /// AppKit twin of `font`, used for text measurement that must agree with SwiftUI's layout.
        let ctFont: CTFont
        let color: Color
        let lineSpacing: CGFloat
        let needsFauxBold: Bool
        let fauxBoldShadowOffset: CGFloat
    }

    static func resolvedUserBubbleStyle(isDark: Bool) -> ResolvedBubbleStyle {
        let settings = Settings.shared
        let typography = MarkdownTypographyStyle.current(settings: settings)
        let style = settings.markdownSlotStyle(for: .userBubble)
        let bodyStyle = settings.markdownSlotStyle(for: .body)
        let family = style.fontFamily
            ?? settings.markdownFontFamily
            ?? settings.uiFontFamily
        let resolvedSize = (style.fontSize ?? bodyStyle.fontSize).map { CGFloat($0) * typography.uiScaleFactor }
            ?? CGFloat(settings.markdownFontSize)
        let baseWeight = style.fontWeight ?? bodyStyle.fontWeight ?? CodeFontWeight.effectiveWeight(requested: .regular, base: typography.bodyWeight)
        let effectiveEmphasis = style.emphasis != .regular ? style.emphasis : bodyStyle.emphasis
        let effectiveWeight = effectiveEmphasis.isBold
            ? typography.boostedBoldWeight(from: baseWeight)
            : baseWeight
        let font = SystemFonts.swiftUIFont(
            family: family,
            size: resolvedSize,
            weight: effectiveWeight,
            italic: effectiveEmphasis.isItalic
        )
        let ctFont = SystemFonts.resolveCTFont(
            family: family,
            size: resolvedSize,
            weight: effectiveWeight,
            italic: effectiveEmphasis.isItalic
        )
        let needsFauxBold = effectiveEmphasis.isBold && !SystemFonts.canRenderBoldDifference(
            family: family,
            baseWeight: baseWeight,
            boldWeight: effectiveWeight,
            italic: effectiveEmphasis.isItalic,
            design: .default
        )
        let color = typography.resolvedSwiftUIColor(
            for: MarkdownInlineSpanStyle(),
            blockRole: .body,
            isHeading: false,
            baseColor: .difText,
            colorScheme: isDark ? .dark : .light
        )
        return ResolvedBubbleStyle(
            font: font,
            ctFont: ctFont,
            color: color,
            lineSpacing: typography.lineSpacing,
            needsFauxBold: needsFauxBold,
            fauxBoldShadowOffset: typography.fauxBoldShadowOffset
        )
    }

    static func needsFauxBold(for slot: MarkdownFontSlot, baseRequested: Font.Weight = .regular) -> Bool {
        let typography = MarkdownTypographyStyle.current()
        let style = Settings.shared.markdownSlotStyle(for: slot)
        let bodyStyle = Settings.shared.markdownSlotStyle(for: .body)
        let isMono = (slot == .toolOutput)
        let effectiveEmphasis = (!isMono && style.emphasis == .regular) ? bodyStyle.emphasis : style.emphasis
        guard effectiveEmphasis.isBold else { return false }
        let family = isMono
            ? (style.fontFamily ?? Settings.shared.codeFontFamily)
            : (style.fontFamily ?? Settings.shared.markdownFontFamily ?? Settings.shared.uiFontFamily)
        let baseWeight = style.fontWeight ?? (isMono ? .regular : (bodyStyle.fontWeight ?? CodeFontWeight.effectiveWeight(requested: baseRequested, base: typography.bodyWeight)))
        let effectiveWeight = typography.boostedBoldWeight(from: baseWeight)
        return !SystemFonts.canRenderBoldDifference(
            family: family,
            baseWeight: baseWeight,
            boldWeight: effectiveWeight,
            italic: effectiveEmphasis.isItalic,
            design: isMono ? .monospaced : .default
        )
    }
}

/// Transparent tap targets layered exactly over the inline session capsules a user bubble renders as images.
private struct AlmaSessionPillHitOverlay: View {
    let rawText: String
    let isDark: Bool
    var onOpen: (SessionReference) -> Void

    var body: some View {
        let style = AgentBubbleTypography.resolvedUserBubbleStyle(isDark: isDark)
        let pillFontScale = max(0.85, CGFloat(Settings.shared.markdownFontSize) / 12.0)
        GeometryReader { geo in
            let targets = SessionReferencePillHitTester.hitTargets(
                in: rawText,
                ctFont: style.ctFont,
                lineSpacing: style.lineSpacing,
                maxWidth: geo.size.width,
                pillFontScale: pillFontScale,
                isDark: isDark
            )
            ZStack(alignment: .topLeading) {
                ForEach(targets) { target in
                    Color.clear
                        .frame(width: max(1, target.rect.width), height: max(1, target.rect.height))
                        .offset(x: target.rect.minX, y: target.rect.minY)
                        .contentShape(Rectangle())
                        .onTapGesture { onOpen(target.reference) }
                        .difHelp(L("Open referenced session", "打开引用的会话"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

struct AlmaUserQuotedCodeBlock: Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let filePath: String?
    let lineLabel: String?
    let sideLabel: String?
    let language: String?
    let code: String

    var effectiveLanguage: String? {
        if let language {
            let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty { return trimmed }
        }
        if let filePath {
            let ext = URL(fileURLWithPath: filePath).pathExtension
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !ext.isEmpty { return ext }
        }
        return nil
    }

    /// Parses 1-based line bounds from labels such as `"L5133"` or `"L5133-L5134"`.
    var lineRangeBounds: (start: Int, end: Int?)? {
        guard let lineLabel else { return nil }
        let trimmed = lineLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("L") else { return nil }
        let parts = trimmed.split(separator: "-", maxSplits: 1).map(String.init)
        guard let firstRaw = parts.first?.dropFirst(),
              let start = Int(firstRaw),
              start > 0 else {
            return nil
        }
        if parts.count > 1 {
            let secondPart = parts[1].hasPrefix("L") ? String(parts[1].dropFirst()) : parts[1]
            if let end = Int(secondPart), end > start {
                return (start, end)
            }
        }
        return (start, nil)
    }
}

enum AlmaUserBubbleBodySegment: Equatable, Sendable {
    case text(String)
    case codeBlock(AlmaUserQuotedCodeBlock)
}

struct AlmaUserBubbleExtractedContent: Equatable, Sendable {
    let plainBody: String
    let quotedCodeBlocks: [AlmaUserQuotedCodeBlock]
    let bodySegments: [AlmaUserBubbleBodySegment]
    let citations: [AssistantCitation]
    let threadReferences: [AssistantCitationCodec.ThreadLinkReference]

    var proseText: String {
        bodySegments.compactMap { segment -> String? in
            if case .text(let chunk) = segment { return chunk }
            return nil
        }
        .joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Formatted syntax-highlighted code quote card rendered inside user message bubbles.
struct AlmaUserQuotedCodeCard: View {
    let block: AlmaUserQuotedCodeBlock
    let isDark: Bool
    var isInteractive: Bool = true
    var onOpenLocation: ((AlmaUserQuotedCodeBlock) -> Void)? = nil

    @State private var copied = false
    @State private var isHeaderHovered = false
    @State private var copiedResetTask: Task<Void, Never>?

    private var canJumpToLocation: Bool {
        guard isInteractive,
              onOpenLocation != nil,
              let filePath = block.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !filePath.isEmpty,
              filePath != "selection" else {
            return false
        }
        return true
    }

    var body: some View {
        let codeLines = block.code.split(separator: "\n", omittingEmptySubsequences: false)
        let isTallCode = codeLines.count > 12
        let fontSize = CGFloat(Settings.shared.markdownFontSize)
        let codeFontSize = max(10.5, fontSize - 1.5)
        let codeFont = MarkdownTypographyStyle
            .current(fontSizeOverride: fontSize)
            .swiftUICodeFont(pointSize: codeFontSize)
        let highlighted = AlmaCodeSyntaxHighlighter.attributedCode(
            code: block.code,
            lang: block.effectiveLanguage,
            isDark: isDark
        )

        VStack(alignment: .leading, spacing: 0) {
            headerBar

            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)

            if isTallCode {
                ScrollView(.vertical, showsIndicators: true) {
                    codeBody(highlighted: highlighted, codeFont: codeFont)
                }
                .frame(maxHeight: 200)
            } else {
                codeBody(highlighted: highlighted, codeFont: codeFont)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .almaGlassWell(.codeWell, cornerRadius: 8)
    }

    @ViewBuilder
    private var headerBar: some View {
        HStack(spacing: 6) {
            if let filePath = block.filePath {
                if canJumpToLocation, let onOpenLocation {
                    Button {
                        onOpenLocation(block)
                    } label: {
                        fileLocationLabel(filePath: filePath, showJumpIndicator: true)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        isHeaderHovered = hovering
                    }
                    .difHelp(L("Jump to source location", "点击跳转到原代码位置"))
                } else {
                    fileLocationLabel(filePath: filePath, showJumpIndicator: false)
                }
            } else {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(block.effectiveLanguage ?? "code")
                    .font(.code(10, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if block.filePath != nil, let lang = block.effectiveLanguage {
                Text(lang)
                    .font(.code(9.5, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            }

            if isInteractive {
                Button {
                    AgentSnapshotClipboard.copyText(block.code)
                    copied = true
                    copiedResetTask?.cancel()
                    copiedResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.3))
                        guard !Task.isCancelled else { return }
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.ui(size: 9.5, weight: .medium))
                        .foregroundStyle(copied ? Color.difAdded : Color.difText3)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .difHelp(copied ? L("Copied", "已复制") : L("Copy code", "复制代码"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(isDark ? Color.white.opacity(0.03) : Color.black.opacity(0.025))
    }

    @ViewBuilder
    private func fileLocationLabel(filePath: String, showJumpIndicator: Bool) -> some View {
        HStack(spacing: 6) {
            FileIcon(path: filePath, size: 11)
            Text(filePath)
                .font(.code(10.5, weight: .medium))
                .foregroundStyle(isHeaderHovered ? Color.difAccent : Color.difText)
                .underline(isHeaderHovered, color: Color.difAccent.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)

            if let lineLabel = block.lineLabel {
                Text(lineLabel)
                    .font(.code(9.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difSelection.opacity(isHeaderHovered ? 0.95 : 0.75)))
            }

            if let sideLabel = block.sideLabel {
                Text(sideLabel == "HEAD" ? "HEAD" : L("Working Tree", "工作区"))
                    .font(.ui(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.difChip))
            }

            if showJumpIndicator {
                Image(systemName: "arrow.up.right")
                    .font(.ui(size: 9, weight: .semibold))
                    .foregroundStyle(isHeaderHovered ? Color.difAccent : Color.difText3)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func codeBody(highlighted: AttributedString, codeFont: Font) -> some View {
        let textView = Text(highlighted)
            .font(codeFont)
            .lineSpacing(AgentBubbleTypography.codeLineSpacing)
            .fixedSize(horizontal: true, vertical: true)
            .textSelection(.enabled)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)

        ViewThatFits(in: .horizontal) {
            textView
                .frame(maxWidth: .infinity, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: true) {
                textView
            }
        }
    }
}

/// Shared inner text + file-attachment layout reused by both `AlmaUserBubbleBlock` and the send-flight overlay bubble.
struct AlmaUserBubbleCoreBody: View {
    let trimmedText: String
    let fileAttachments: [ChatAttachment]
    var imageAttachments: [ChatAttachment] = []
    var quotedCodeBlocks: [AlmaUserQuotedCodeBlock] = []
    var bodySegments: [AlmaUserBubbleBodySegment] = []
    var citations: [AssistantCitation] = []
    var threadReferences: [AssistantCitationCodec.ThreadLinkReference] = []
    let isDark: Bool
    var collapsedLineLimit: Int? = nil
    var isInteractive: Bool = true
    var onNavigateToCitation: ((AssistantCitation) -> Void)? = nil
    var onOpenThreadReference: ((AssistantCitationCodec.ThreadLinkReference) -> Void)? = nil
    var onOpenSessionReference: ((SessionReference) -> Void)? = nil
    var onOpenQuotedCodeLocation: ((AlmaUserQuotedCodeBlock) -> Void)? = nil

    var body: some View {
        let resolvedSegments: [AlmaUserBubbleBodySegment] = {
            if !bodySegments.isEmpty { return bodySegments }
            if !trimmedText.isEmpty { return [.text(trimmedText)] }
            return []
        }()
        let hasSegments = !resolvedSegments.isEmpty
        let hasQuotes = !quotedCodeBlocks.isEmpty
        let hasRefs = !citations.isEmpty || !threadReferences.isEmpty
        if !fileAttachments.isEmpty {
            attachmentStrip(fileAttachments)
                .padding(.bottom, (hasSegments || hasQuotes || hasRefs) ? 7 : 0)
        }

        if hasRefs {
            AlmaUserCitationCardStrip(
                citations: citations,
                threadReferences: threadReferences,
                onNavigateToCitation: onNavigateToCitation,
                onOpenThreadReference: onOpenThreadReference
            )
            .padding(.bottom, (hasSegments || hasQuotes) ? 7 : 0)
        }

        if hasQuotes {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(quotedCodeBlocks) { block in
                    AlmaUserQuotedCodeCard(
                        block: block,
                        isDark: isDark,
                        isInteractive: isInteractive,
                        onOpenLocation: onOpenQuotedCodeLocation
                    )
                }
            }
            .padding(.bottom, hasSegments ? 7 : 0)
        }

        if hasSegments {
            let bubbleStyle = AgentBubbleTypography.resolvedUserBubbleStyle(isDark: isDark)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(resolvedSegments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let chunk):
                        userMessageTextView(chunk)
                            .font(bubbleStyle.font)
                            .lineSpacing(bubbleStyle.lineSpacing)
                            .foregroundStyle(bubbleStyle.color)
                            .shadow(
                                color: bubbleStyle.needsFauxBold ? bubbleStyle.color.opacity(0.85) : .clear,
                                radius: 0,
                                x: bubbleStyle.needsFauxBold ? bubbleStyle.fauxBoldShadowOffset : 0,
                                y: 0
                            )
                            .lineLimit(collapsedLineLimit)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    case .codeBlock(let block):
                        AlmaUserQuotedCodeCard(
                            block: block,
                            isDark: isDark,
                            isInteractive: isInteractive,
                            onOpenLocation: onOpenQuotedCodeLocation
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func userMessageTextView(_ rawText: String) -> some View {
        let hasSession = rawText.contains(SessionReferenceCodec.tokenPrefix)
        let hasImage = ImageReferenceCodec.containsImageReferences(in: rawText)
        if !hasSession && !hasImage {
            Text(rawText)
        } else {
            Self.composedUserMessageText(rawText: rawText, imageAttachments: imageAttachments, isDark: isDark)
                .overlay(alignment: .topLeading) {
                    if hasSession,
                       let onOpenSessionReference,
                       collapsedLineLimit == nil {
                        AlmaSessionPillHitOverlay(
                            rawText: rawText,
                            isDark: isDark,
                            onOpen: onOpenSessionReference
                        )
                    }
                }
        }
    }

    private static func composedUserMessageText(
        rawText: String,
        imageAttachments: [ChatAttachment],
        isDark: Bool
    ) -> Text {
        let fontSize = CGFloat(Settings.shared.markdownFontSize)
        let fontScale = max(0.85, fontSize / 12.0)
        let baseline = ImageReferencePillRenderer.baselineOffset(fontScale: fontScale)

        var parts: [Text] = []
        for segment in SessionReferenceCodec.parseSegments(from: rawText) {
            switch segment {
            case .text(let chunk):
                for imageSeg in ImageReferenceCodec.parseSegments(from: chunk) {
                    switch imageSeg {
                    case .text(let plain):
                        if !plain.isEmpty {
                            parts.append(Text(plain))
                        }
                    case .image(let imgRef):
                        let resolvedIdx = ImageReferenceCodec.displayIndex(
                            for: imgRef.attachmentID,
                            fallbackIndex: imgRef.index,
                            in: imageAttachments
                        )
                        let pillImage = ImageReferencePillRenderer.renderPillImage(
                            reference: imgRef,
                            resolvedIndex: resolvedIdx,
                            fontScale: fontScale,
                            isDark: isDark
                        )
                        parts.append(Text(Image(nsImage: pillImage)).baselineOffset(baseline))
                    }
                }
            case .session(let ref):
                let pillImage = SessionReferencePillRenderer.renderPillImage(
                    reference: ref,
                    fontScale: fontScale,
                    isDark: isDark
                )
                parts.append(Text(Image(nsImage: pillImage)).baselineOffset(baseline))
            }
        }
        return parts.reduce(Text(""), +)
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
                    .almaGlassChip(tint: .difAccent, cornerRadius: 5)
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
}

/// Constrains a child to `maxWidth` while preserving its tight intrinsic width when narrower than `maxWidth`.
/// Unlike `.frame(maxWidth:)`, this never expands a short bubble to fill `maxWidth` inside `.position(...)`.
struct AlmaShrinkWrappedMaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cap = max(1, min(maxWidth, proposal.width ?? maxWidth))
        let measured = subview.sizeThatFits(ProposedViewSize(width: cap, height: proposal.height))
        return CGSize(width: min(cap, measured.width), height: measured.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// Lightweight GPU-rasterized visual twin of `AlmaUserBubbleBlock` flown from the composer into the timeline on send.
struct AlmaUserBubbleFlightPreview: View {
    let text: String
    let attachments: [ChatAttachment]
    let maxBubbleWidth: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaUseFlatSurface) private var useFlatSurface

    var body: some View {
        let imageAttachments = attachments.filter { $0.kind == .image }
        let fileAttachments = attachments.filter { $0.kind != .image }
        let extracted = AlmaUserBubbleBlock.extractBubbleContent(from: text, hasAttachments: !attachments.isEmpty)
        let proseText = extracted.proseText
        let hasProse = !proseText.isEmpty
        let hasQuotedCode = !extracted.quotedCodeBlocks.isEmpty
            || extracted.bodySegments.contains { if case .codeBlock = $0 { return true }; return false }
        let hasRefs = !extracted.citations.isEmpty || !extracted.threadReferences.isEmpty
        let showTextBubble = hasProse || hasQuotedCode || hasRefs || !fileAttachments.isEmpty
        let bubbleShape = useFlatSurface
            ? UnevenRoundedRectangle(
                topLeadingRadius: 22,
                bottomLeadingRadius: 22,
                bottomTrailingRadius: 22,
                topTrailingRadius: 5,
                style: .continuous
            )
            : UnevenRoundedRectangle(
                topLeadingRadius: 12,
                bottomLeadingRadius: 12,
                bottomTrailingRadius: 12,
                topTrailingRadius: imageAttachments.isEmpty ? 12 : 6,
                style: .continuous
            )
        let dark = colorScheme == .dark
        let userFontSize = CGFloat(Settings.shared.markdownFontSize)
        let measurementText = AlmaUserBubbleLayoutPolicy.displayMeasurementText(for: proseText)
        let isLongTextCollapsible = hasProse && AlmaUserBubbleLayoutPolicy.shouldCollapseLongText(
            measurementText,
            maxBubbleWidth: maxBubbleWidth,
            fontSize: userFontSize
        )
        let collapsedLimit = AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
            for: proseText,
            maxBubbleWidth: maxBubbleWidth,
            fontSize: userFontSize,
            isExpanded: false
        )

        VStack(alignment: .trailing, spacing: 5) {
            if !imageAttachments.isEmpty {
                AgentMessageImageGallery(
                    attachments: imageAttachments,
                    tightBottomCorner: showTextBubble,
                    onPreviewImage: { _ in }
                )
            }

            if showTextBubble {
                AlmaShrinkWrappedMaxWidthLayout(maxWidth: maxBubbleWidth) {
                    VStack(alignment: .leading, spacing: 0) {
                        AlmaUserBubbleCoreBody(
                            trimmedText: proseText,
                            fileAttachments: fileAttachments,
                            imageAttachments: imageAttachments,
                            quotedCodeBlocks: extracted.quotedCodeBlocks,
                            bodySegments: extracted.bodySegments,
                            citations: extracted.citations,
                            threadReferences: extracted.threadReferences,
                            isDark: dark,
                            collapsedLineLimit: collapsedLimit,
                            isInteractive: false
                        )

                        if isLongTextCollapsible {
                            HStack(spacing: 4) {
                                Text(L("Show more", "展开全部"))
                                    .font(.ui(size: 11, weight: .medium))
                                Image(systemName: "chevron.down")
                                    .font(.ui(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(Color.difAccent)
                            .padding(.top, 5)
                        }
                    }
                    .padding(.horizontal, useFlatSurface ? 15 : 12)
                    .padding(.vertical, useFlatSurface ? 10 : 9)
                    .modifier(AlmaFlightBubbleSurfaceModifier(
                        useFlatSurface: useFlatSurface,
                        bubbleShape: bubbleShape,
                        isDark: dark
                    ))
                }
            }
        }
        .drawingGroup(opaque: false)
    }
}

private struct AlmaFlightBubbleSurfaceModifier: ViewModifier {
    let useFlatSurface: Bool
    let bubbleShape: UnevenRoundedRectangle
    let isDark: Bool

    func body(content: Content) -> some View {
        if useFlatSurface {
            let fill = isDark ? Color.difElevated : Color.difPanel
            let border = isDark ? Color.difHairline : Color.difBorder.opacity(0.75)
            content
                .background(bubbleShape.fill(fill))
                .clipShape(bubbleShape)
                .overlay(bubbleShape.strokeBorder(border, lineWidth: 0.75))
        } else {
            content.almaGlassPanel(.userBubble, customShape: bubbleShape)
        }
    }
}

// MARK: - Stacked Activity Group Bar (Mixed Thinking + Tools)

/// Unified foldable container shared by the live multi-row tool panel and its folded
/// single-line `AlmaActivityGroupView` summary when both share the same leading item identity.
/// Folding collapses the live multi-row body in place using Alma's 240ms height / 180ms fade curve
/// while smoothly revealing the single-line summary bar—zero view-swap jump and zero turn-wide spring churn.
struct AlmaFoldableActivityView: View, Equatable {
    enum Mode: Equatable {
        case liveToolPanel(entries: [AlmaTimelineSegment.ToolCallEntry], keepExpandedIDs: Set<UUID>)
        case foldedActivity(steps: [AlmaTimelineSegment.ActivityStep])
    }

    let mode: Mode
    var repoRootPath: String? = nil
    var fallbackThinkingDuration: TimeInterval? = nil
    var animateInitialFold: Bool = false

    nonisolated static func == (lhs: AlmaFoldableActivityView, rhs: AlmaFoldableActivityView) -> Bool {
        lhs.mode == rhs.mode
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fallbackThinkingDuration == rhs.fallbackThinkingDuration
            && lhs.animateInitialFold == rhs.animateInitialFold
    }

    @State private var userExpanded = false
    @State private var isAutoCollapsingInitialFold: Bool
    @State private var didTriggerInitialCollapse = false
    @State private var lastLiveEntries: [AlmaTimelineSegment.ToolCallEntry] = []
    @State private var lastKeepExpandedIDs: Set<UUID> = []

    init(
        mode: Mode,
        repoRootPath: String? = nil,
        fallbackThinkingDuration: TimeInterval? = nil,
        animateInitialFold: Bool = false
    ) {
        self.mode = mode
        self.repoRootPath = repoRootPath
        self.fallbackThinkingDuration = fallbackThinkingDuration
        self.animateInitialFold = animateInitialFold
        let startsAutoCollapse: Bool = if case .foldedActivity = mode, animateInitialFold {
            true
        } else {
            false
        }
        _isAutoCollapsingInitialFold = State(initialValue: startsAutoCollapse)
        if case let .liveToolPanel(entries, keepExpandedIDs) = mode {
            _lastLiveEntries = State(initialValue: entries)
            _lastKeepExpandedIDs = State(initialValue: keepExpandedIDs)
        }
    }

    private var isFolded: Bool {
        if case .foldedActivity = mode { return true }
        return false
    }

    private var activeSummarySteps: [AlmaTimelineSegment.ActivityStep] {
        switch mode {
        case .foldedActivity(let steps):
            return steps
        case .liveToolPanel(let entries, _):
            return entries.map { .toolCall($0) }
        }
    }

    private var liveEntriesForTransition: [AlmaTimelineSegment.ToolCallEntry] {
        switch mode {
        case .liveToolPanel(let entries, _):
            return entries
        case .foldedActivity(let steps):
            if !lastLiveEntries.isEmpty {
                return lastLiveEntries
            }
            return steps.compactMap {
                if case .toolCall(let entry) = $0 { return entry }
                return nil
            }
        }
    }

    var body: some View {
        let showLivePanel = !isFolded
        let showFoldedBody = isFolded && (userExpanded || isAutoCollapsingInitialFold)
        let panelRole: AlmaGlassPanelRole = isFolded ? .activitySummary : .toolCall

        VStack(alignment: .leading, spacing: 0) {
            // Single-line summary header slides open smoothly when transitioning from live multi-row panel -> folded bar.
            AlmaCollapsibleContent(isExpanded: isFolded) {
                AlmaActivityGroupHeaderButton(
                    steps: activeSummarySteps,
                    repoRootPath: repoRootPath,
                    fallbackThinkingDuration: fallbackThinkingDuration,
                    expanded: userExpanded,
                    onToggle: {
                        isAutoCollapsingInitialFold = false
                        didTriggerInitialCollapse = true
                        userExpanded.toggle()
                    }
                )
            }

            // Live multi-row tool panel stays mounted on the same view identity and collapses 240ms/180ms in place.
            AlmaCollapsibleContent(isExpanded: showLivePanel) {
                let entries = liveEntriesForTransition
                let keepIDs: Set<UUID> = if case let .liveToolPanel(_, ids) = mode { ids } else { lastKeepExpandedIDs }
                let isMultiRow = entries.count > 1
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.difHairline.opacity(0.65))
                                .frame(height: 0.5)
                                .padding(.horizontal, 10)
                        }
                        AlmaUnifiedToolCallView(
                            entry: entry,
                            repoRootPath: repoRootPath,
                            keepExpandedWhileActive: keepIDs.contains(entry.itemID),
                            style: .panelRow(isMultiRow: isMultiRow)
                        )
                        .equatable()
                    }
                }
            }

            // Folded activity details (expanded manually by user, or briefly mounted to animate initial collapse of newly merged thinking+tool groups).
            AlmaCollapsibleContent(
                isExpanded: showFoldedBody,
                onFirstHeightMeasured: { _ in
                    guard isAutoCollapsingInitialFold, !didTriggerInitialCollapse else { return }
                    didTriggerInitialCollapse = true
                    Task { @MainActor in
                        await Task.yield()
                        isAutoCollapsingInitialFold = false
                    }
                }
            ) {
                if case .foldedActivity(let steps) = mode {
                    AlmaActivityGroupExpandedBody(
                        steps: steps,
                        repoRootPath: repoRootPath,
                        fallbackThinkingDuration: fallbackThinkingDuration
                    )
                }
            }
        }
        .almaGlassPanel(panelRole, cornerRadius: 10)
        .onChange(of: mode) { oldMode, newMode in
            if case let .liveToolPanel(entries, keepIDs) = newMode {
                lastLiveEntries = entries
                lastKeepExpandedIDs = keepIDs
            } else if case let .liveToolPanel(entries, keepIDs) = oldMode {
                lastLiveEntries = entries
                lastKeepExpandedIDs = keepIDs
            }
        }
    }
}

private struct AlmaActivityGroupHeaderButton: View {
    let steps: [AlmaTimelineSegment.ActivityStep]
    var repoRootPath: String? = nil
    var fallbackThinkingDuration: TimeInterval? = nil
    let expanded: Bool
    let onToggle: () -> Void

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
            return AlmaPathFormatter.shortenPaths(in: single.displayTitle, repoRootPath: repoRootPath)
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
        Button(action: onToggle) {
            HStack(spacing: 8) {
                HStack(spacing: -6) {
                    ForEach(Array(badgeSteps.enumerated()), id: \.element.id) { idx, step in
                        AlmaActivityGroupView.stepBadgeView(for: step)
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
                        .almaGlassChip()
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

                AlmaCollapsibleChevron(isExpanded: expanded)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .difHelp(expanded ? L("Collapse activity steps", "收起执行步骤") : L("Expand activity steps", "展开查看执行步骤"))
    }
}

private struct AlmaActivityGroupExpandedBody: View {
    let steps: [AlmaTimelineSegment.ActivityStep]
    var repoRootPath: String? = nil
    var fallbackThinkingDuration: TimeInterval? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 0.75)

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
                        AlmaUnifiedToolCallView(
                            entry: entry,
                            repoRootPath: repoRootPath,
                            keepExpandedWhileActive: false,
                            style: .groupedWellRow
                        )
                        .equatable()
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
        }
    }
}

// MARK: - Stacked Activity Group Bar (Mixed Thinking + Tools)

/// Alma-style stacked circular icon summary bar folding consecutive completed thinking and tool-call steps.
struct AlmaActivityGroupView: View, Equatable {
    let steps: [AlmaTimelineSegment.ActivityStep]
    var repoRootPath: String? = nil
    var fallbackThinkingDuration: TimeInterval? = nil

    nonisolated static func == (lhs: AlmaActivityGroupView, rhs: AlmaActivityGroupView) -> Bool {
        lhs.steps == rhs.steps
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fallbackThinkingDuration == rhs.fallbackThinkingDuration
    }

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
            return AlmaPathFormatter.shortenPaths(in: single.displayTitle, repoRootPath: repoRootPath)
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
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.almaDisclosureSpring) {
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
                            .almaGlassChip()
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

                    AlmaCollapsibleChevron(isExpanded: expanded)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(expanded ? L("Collapse activity steps", "收起执行步骤") : L("Expand activity steps", "展开查看执行步骤"))

            AlmaCollapsibleContent(isExpanded: expanded) {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 0.75)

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
                                AlmaUnifiedToolCallView(
                                    entry: entry,
                                    repoRootPath: repoRootPath,
                                    keepExpandedWhileActive: false,
                                    style: .groupedWellRow
                                )
                                .equatable()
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
                }
            }
        }
        .almaGlassPanel(.activitySummary, cornerRadius: 10)
    }

    private func stepBadge(for step: AlmaTimelineSegment.ActivityStep) -> some View {
        Self.stepBadgeView(for: step)
    }

    static func stepBadgeView(for step: AlmaTimelineSegment.ActivityStep) -> some View {
        let (symbol, tint) = iconAndTintStatic(for: step)
        return ZStack {
            Circle()
                .fill(Color.difPanel)
            Circle()
                .fill(tint.opacity(0.20))
            Image(systemName: symbol)
                .font(.ui(size: 9.5, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: 20, height: 20)
        .overlay(
            Circle()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1.2)
        )
    }

    private func iconAndTint(for step: AlmaTimelineSegment.ActivityStep) -> (String, Color) {
        Self.iconAndTintStatic(for: step)
    }

    private static func iconAndTintStatic(for step: AlmaTimelineSegment.ActivityStep) -> (String, Color) {
        switch step {
        case .thinking:
            return ("brain", .difAccent)
        case .toolCall(let entry):
            if entry.status == .outputError || entry.status == .outputDenied || entry.status == .permissionDenied {
                return (almaToolSymbol(kind: entry.displayKind, title: entry.displayTitle), .difRemoved)
            }
            let sym = almaToolSymbol(kind: entry.displayKind, title: entry.displayTitle)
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

func almaToolSymbol(kind: String?, title: String) -> String {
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

/// Tracks progressive reveal counts across list recycling so live thinking blocks stream smoothly even when a provider emits summary chunks in bursts.
@MainActor
final class AlmaThinkingRevealCache {
    static let shared = AlmaThinkingRevealCache()
    private let cache = BoundedLRUCache<UUID, Int>(
        maxEntries: 400,
        maxBytes: 64 * 1024,
        clearOnMainActor: true
    )

    func get(_ id: UUID) -> Int? {
        cache.get(id)
    }

    func set(_ count: Int, for id: UUID) {
        cache.set(count, for: id, cost: 64)
    }
}

/// Shared 60fps UTF-8 byte-based progressive streaming helper for thinking and markdown views.
@MainActor
enum AlmaSmoothStreamingHelper {
    static func nextRevealUTF8Count(current: Int, target: Int) -> Int {
        guard current < target else { return target }
        let remaining = target - current
        let step = max(4, min(remaining, Int(ceil(Double(remaining) / 16.0))))
        return min(target, current + step)
    }

    static func alignedPrefixString(
        in text: String,
        targetUTF8Bytes: Int
    ) -> (text: String, advancedUTF8Bytes: Int) {
        let totalBytes = text.utf8.count
        guard targetUTF8Bytes > 0 else { return ("", 0) }
        guard targetUTF8Bytes < totalBytes else { return (text, totalBytes) }

        let utf8 = text.utf8
        var scalarAlignedIdx = utf8.index(text.startIndex, offsetBy: targetUTF8Bytes)
        while scalarAlignedIdx < text.endIndex && (utf8[scalarAlignedIdx] & 0b1100_0000) == 0b1000_0000 {
            scalarAlignedIdx = utf8.index(after: scalarAlignedIdx)
        }
        guard scalarAlignedIdx < text.endIndex else { return (text, totalBytes) }
        let alignedEnd = text.rangeOfComposedCharacterSequence(at: scalarAlignedIdx).upperBound
        let advancedBytes = utf8.distance(from: text.startIndex, to: alignedEnd)
        return (String(text[..<alignedEnd]), advancedBytes)
    }
}

/// Collapsible reasoning block with shimmer-while-streaming, smooth progressive reveal for burst chunks, auto-expand/auto-scroll during active streaming,
/// and smooth auto-collapse on completion unless pinned open by the user.
struct AlmaThinkingBlockView: View {
    var itemID: UUID? = nil
    let text: String
    let isStreaming: Bool
    let durationSeconds: TimeInterval?
    var keepExpandedWhileActive: Bool = false
    var turnIsActive: Bool = false
    var hasSubsequentOperation: Bool = false

    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var expanded: Bool
    @State private var userToggled = false
    @State private var autoCollapseTask: Task<Void, Never>?
    @State private var revealTask: Task<Void, Never>?
    @State private var revealedCount: Int = 0
    @State private var isHostVisible: Bool = true
    @State private var isFollowingEmbeddedBottom: Bool = true
    @State private var animatedBoxHeight: CGFloat = 0
    @State private var lastScrolledContentHeight: CGFloat = 0

    @MainActor
    init(
        itemID: UUID? = nil,
        text: String,
        isStreaming: Bool,
        durationSeconds: TimeInterval?,
        keepExpandedWhileActive: Bool = false,
        turnIsActive: Bool = false,
        hasSubsequentOperation: Bool = false
    ) {
        self.itemID = itemID
        self.text = text
        self.isStreaming = isStreaming
        self.durationSeconds = durationSeconds
        self.keepExpandedWhileActive = keepExpandedWhileActive
        self.turnIsActive = turnIsActive
        self.hasSubsequentOperation = hasSubsequentOperation
        let initiallyExpanded = (Settings.shared.agentToolDisclosureMode == .minimal)
            || isStreaming
            || keepExpandedWhileActive
        _expanded = State(initialValue: initiallyExpanded)
    }

    /// Trims leading/trailing whitespace and trailing blank lines emitted by reasoning streams
    /// so the thinking container wraps tightly around the visible content.
    static func normalizedDisplayText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var displayText: String {
        Self.normalizedDisplayText(text)
    }

    /// Any subsequent tool call, thinking block, reply text, or turn completion immediately completes progressive reveal.
    private var shouldFinishImmediately: Bool {
        !turnIsActive || hasSubsequentOperation
    }

    private var effectiveRevealedCount: Int {
        shouldFinishImmediately ? displayText.count : min(revealedCount, displayText.count)
    }

    private var hasPendingReveal: Bool {
        !shouldFinishImmediately && effectiveRevealedCount < displayText.count
    }

    private var visuallyStreaming: Bool {
        isStreaming || hasPendingReveal
    }

    private var shouldStayOpen: Bool {
        visuallyStreaming || keepExpandedWhileActive
    }

    private var visibleText: String {
        let source = displayText
        let count = effectiveRevealedCount
        guard count < source.count else { return source }
        guard count > 0 else { return "" }
        return Self.normalizedDisplayText(String(source.prefix(count)))
    }

    private var headerTitle: String {
        if visuallyStreaming {
            return L("Thinking…", "思考中…")
        }
        if let durationSeconds, durationSeconds >= 0.5 {
            let rounded = Int(durationSeconds.rounded())
            return L("Thought for \(rounded) seconds", "思考了 \(rounded) 秒")
        }
        return L("Thought", "已思考")
    }

    var body: some View {
        let trimmedText = displayText

        VStack(alignment: .leading, spacing: 6) {
            Button {
                autoCollapseTask?.cancel()
                expanded.toggle()
                userToggled = true
            } label: {
                HStack(spacing: 6) {
                    if visuallyStreaming {
                        AlmaWorkingDotGrid(phase: .particleSphere, size: 13)
                    } else {
                        Image(systemName: "brain")
                            .font(.ui(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                    }

                    AlmaShimmerText(
                        text: headerTitle,
                        isActive: visuallyStreaming,
                        font: .ui(size: 11.5, weight: .medium),
                        activeColor: .difText,
                        inactiveColor: .difText2
                    )

                    AlmaCollapsibleChevron(isExpanded: expanded)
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
            .difHelp(expanded ? L("Collapse reasoning process", "收起思考过程") : L("Expand reasoning process", "展开查看思考过程"))
            .onAppear {
                initializeRevealState()
                if shouldStayOpen {
                    expanded = true
                    userToggled = false
                } else if !userToggled {
                    expanded = Settings.shared.agentToolDisclosureMode == .minimal
                }
                if visuallyStreaming {
                    scheduleRevealIfNeeded()
                }
            }
            .onDisappear {
                autoCollapseTask?.cancel()
                revealTask?.cancel()
            }
            .onChange(of: displayText) { _, newValue in
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || shouldFinishImmediately {
                    revealTask?.cancel()
                    revealTask = nil
                    revealedCount = newValue.count
                    storeRevealProgress(revealedCount)
                } else {
                    if revealedCount > newValue.count {
                        revealedCount = newValue.count
                        storeRevealProgress(revealedCount)
                    }
                    if !turnIsActive && !isStreaming && newValue.isEmpty {
                        revealedCount = 0
                    } else if turnIsActive || isStreaming || revealedCount < newValue.count {
                        scheduleRevealIfNeeded()
                    }
                }
            }
            .onChange(of: shouldFinishImmediately) { _, finish in
                if finish {
                    finishRevealImmediately()
                }
            }
            .onChange(of: shouldStayOpen) { _, keepOpen in
                autoCollapseTask?.cancel()
                if keepOpen {
                    userToggled = false
                    expanded = true
                } else if !userToggled && expanded && Settings.shared.agentToolDisclosureMode != .minimal {
                    autoCollapseTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(700))
                        guard !Task.isCancelled, !shouldStayOpen, !userToggled,
                              Settings.shared.agentToolDisclosureMode != .minimal else { return }
                        expanded = false
                    }
                }
            }
            .onChange(of: Settings.shared.agentToolDisclosureMode) { _, newMode in
                autoCollapseTask?.cancel()
                guard !userToggled else { return }
                let target = (newMode == .minimal) || shouldStayOpen
                if expanded != target {
                    expanded = target
                }
            }

            AlmaCollapsibleContent(isExpanded: expanded && !trimmedText.isEmpty) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            let thinkingFauxBold = AgentBubbleTypography.needsFauxBold(for: .thinking)
                            Text(visibleText)
                                .font(AgentBubbleTypography.readingFont(
                                    for: .thinking,
                                    size: max(10.5, CGFloat(Settings.shared.markdownFontSize) - 1.5)
                                ))
                                .lineSpacing(AgentBubbleTypography.readingLineSpacing * 0.85)
                                .foregroundStyle(Color.difText2)
                                .shadow(
                                    color: thinkingFauxBold ? Color.difText2.opacity(0.85) : .clear,
                                    radius: 0,
                                    x: thinkingFauxBold ? AgentBubbleTypography.fauxBoldShadowOffset : 0,
                                    y: 0
                                )
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Color.clear
                                .frame(height: 0)
                                .id("thinking-stream-bottom")
                        }
                        .padding(10)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentH in
                            guard contentH > 1 else { return }
                            let targetH = min(220, max(36, ceil(contentH)))
                            let lineWrappedOrExpanded = contentH > lastScrolledContentHeight + 6.0
                            if lineWrappedOrExpanded {
                                lastScrolledContentHeight = contentH
                                if visuallyStreaming && isFollowingEmbeddedBottom && !animationsPaused && isHostVisible {
                                    var tx = Transaction(animation: nil)
                                    tx.disablesAnimations = true
                                    withTransaction(tx) {
                                        proxy.scrollTo("thinking-stream-bottom", anchor: .bottom)
                                    }
                                }
                            } else if contentH < lastScrolledContentHeight {
                                lastScrolledContentHeight = contentH
                            }
                            if animatedBoxHeight <= 1
                                || !visuallyStreaming
                                || animationsPaused
                                || !isHostVisible
                                || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                                animatedBoxHeight = targetH
                            } else if abs(targetH - animatedBoxHeight) >= 6.0 || (targetH >= 220 && abs(targetH - animatedBoxHeight) > 0.5) {
                                withAnimation(.timingCurve(0.25, 0.1, 0.25, 1.0, duration: 0.22)) {
                                    animatedBoxHeight = targetH
                                }
                            }
                        }
                        .background(
                            AlmaEmbeddedScrollUserGuard(isFollowingBottom: $isFollowingEmbeddedBottom)
                        )
                    }
                    .frame(height: animatedBoxHeight > 1 ? animatedBoxHeight : nil)
                    .frame(maxHeight: 220)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.difChip.opacity(0.5))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(visuallyStreaming ? Color.difAccent.opacity(0.32) : Color.difHairline, lineWidth: 0.75)
                    )
                    .onAppear {
                        if visuallyStreaming && isFollowingEmbeddedBottom {
                            proxy.scrollTo("thinking-stream-bottom", anchor: .bottom)
                        }
                    }
                }
            }
        }
        .almaTrackAnimationVisibility(active: visuallyStreaming, isVisible: $isHostVisible)
        .onChange(of: isHostVisible) { _, visible in
            if visible && visuallyStreaming {
                scheduleRevealIfNeeded()
            }
        }
        .onChange(of: animationsPaused) { _, paused in
            if !paused && isHostVisible && visuallyStreaming {
                scheduleRevealIfNeeded()
            }
        }
    }

    private func initializeRevealState() {
        let total = displayText.count
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !shouldFinishImmediately else {
            finishRevealImmediately()
            return
        }
        if let itemID, let cached = AlmaThinkingRevealCache.shared.get(itemID) {
            if !turnIsActive && !isStreaming && cached >= total {
                revealedCount = total
            } else {
                revealedCount = min(cached, total)
            }
            return
        }
        if isStreaming || turnIsActive {
            revealedCount = 0
        } else {
            revealedCount = total
        }
        storeRevealProgress(revealedCount)
    }

    private func finishRevealImmediately() {
        revealTask?.cancel()
        revealTask = nil
        let total = displayText.count
        revealedCount = total
        storeRevealProgress(total)
    }

    private func scheduleRevealIfNeeded() {
        guard !shouldFinishImmediately else {
            finishRevealImmediately()
            return
        }
        let total = displayText.count
        guard revealedCount < total else {
            storeRevealProgress(revealedCount)
            revealTask?.cancel()
            revealTask = nil
            return
        }
        guard !animationsPaused, isHostVisible else { return }
        guard revealTask == nil else { return }
        revealTask = Task { @MainActor in
            while !Task.isCancelled && !shouldFinishImmediately {
                if animationsPaused || !isHostVisible {
                    break
                }
                let currentTotal = displayText.count
                guard revealedCount < currentTotal else { break }
                let remaining = currentTotal - revealedCount
                let step = max(2, min(remaining, Int(ceil(Double(remaining) / 18.0))))
                revealedCount += step
                storeRevealProgress(revealedCount)
                try? await Task.sleep(for: .milliseconds(16))
            }
            let finalTotal = displayText.count
            if shouldFinishImmediately && revealedCount < finalTotal {
                revealedCount = finalTotal
                storeRevealProgress(finalTotal)
            }
            revealTask = nil
        }
    }

    private func storeRevealProgress(_ count: Int) {
        guard let itemID else { return }
        AlmaThinkingRevealCache.shared.set(count, for: itemID)
    }
}

// MARK: - Active Operation Card (Separated While Streaming/Running)

/// Expanded live card for an actively running tool call kept outside the completed activity stack until it finishes.
/// Single shared Liquid Glass panel wrapping 1..N consecutive active/pre-reply tool calls.
/// Each tool renders as a lightweight collapsible formatted text row separated by thin hairlines,
/// reducing N Liquid Glass backdrop passes, N shadows, and N reveal wrappers down to O(1).
struct AlmaActiveToolPanelView: View, Equatable {
    let entries: [AlmaTimelineSegment.ToolCallEntry]
    var repoRootPath: String? = nil
    var keepExpandedIDs: Set<UUID> = []

    nonisolated static func == (lhs: AlmaActiveToolPanelView, rhs: AlmaActiveToolPanelView) -> Bool {
        lhs.entries == rhs.entries
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.keepExpandedIDs == rhs.keepExpandedIDs
    }

    var body: some View {
        let isMultiRow = entries.count > 1
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if index > 0 {
                    Rectangle()
                        .fill(Color.difHairline.opacity(0.65))
                        .frame(height: 0.5)
                        .padding(.horizontal, 10)
                }
                AlmaUnifiedToolCallView(
                    entry: entry,
                    repoRootPath: repoRootPath,
                    keepExpandedWhileActive: keepExpandedIDs.contains(entry.itemID),
                    style: .panelRow(isMultiRow: isMultiRow)
                )
                .equatable()
            }
        }
        .almaGlassPanel(.toolCall, cornerRadius: 10)
    }
}

/// Unified collapsible tool-call view backing panel rows, standalone active operation cards, and grouped well rows.
private struct AlmaUnifiedToolCallView: View, Equatable {
    enum PresentationStyle: Equatable, Sendable {
        case panelRow(isMultiRow: Bool)
        case standaloneCard
        case groupedWellRow

        var isGroupedWell: Bool {
            if case .groupedWellRow = self { return true }
            return false
        }

        var isMultiRowPanel: Bool {
            if case .panelRow(let isMultiRow) = self { return isMultiRow }
            return false
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    let entry: AlmaTimelineSegment.ToolCallEntry
    let repoRootPath: String?
    let keepExpandedWhileActive: Bool
    let style: PresentationStyle

    @State private var expanded: Bool
    @State private var showOutput: Bool
    @State private var userPinnedOpen = false
    @State private var userToggledOutput = false
    @State private var isFollowingEmbeddedBottom = true

    nonisolated static func == (lhs: AlmaUnifiedToolCallView, rhs: AlmaUnifiedToolCallView) -> Bool {
        lhs.entry == rhs.entry
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.keepExpandedWhileActive == rhs.keepExpandedWhileActive
            && lhs.style == rhs.style
    }

    @MainActor
    init(
        entry: AlmaTimelineSegment.ToolCallEntry,
        repoRootPath: String?,
        keepExpandedWhileActive: Bool,
        style: PresentationStyle
    ) {
        self.entry = entry
        self.repoRootPath = repoRootPath
        self.keepExpandedWhileActive = keepExpandedWhileActive
        self.style = style
        let mode = Settings.shared.agentToolDisclosureMode
        _expanded = State(initialValue: Self.defaultExpanded(
            for: entry,
            mode: mode,
            keepExpandedWhileActive: keepExpandedWhileActive,
            style: style
        ))
        _showOutput = State(initialValue: entry.initialOutputExpanded(disclosureMode: mode))
    }

    private static func defaultExpanded(
        for entry: AlmaTimelineSegment.ToolCallEntry,
        mode: Settings.AgentToolDisclosureMode,
        keepExpandedWhileActive: Bool,
        style: PresentationStyle
    ) -> Bool {
        switch style {
        case .panelRow(let isMultiRow):
            switch mode {
            case .minimal:
                return false
            case .collapsed:
                if entry.isReadFileTool { return false }
                return isMultiRow ? entry.isRunning : (entry.isRunning || keepExpandedWhileActive)
            case .expanded:
                if entry.isReadFileTool { return entry.hasOutput }
                return isMultiRow ? (entry.isRunning || entry.hasOutput) : true
            }
        case .standaloneCard:
            switch mode {
            case .minimal:
                return false
            case .collapsed:
                return entry.isReadFileTool ? false : true
            case .expanded:
                return entry.isReadFileTool ? entry.hasOutput : true
            }
        case .groupedWellRow:
            return entry.initialDetailExpanded(disclosureMode: mode)
        }
    }

    private var shouldStayOpen: Bool {
        let mode = Settings.shared.agentToolDisclosureMode
        if mode == .minimal || entry.isReadFileTool { return false }
        switch style {
        case .panelRow(let isMultiRow):
            if isMultiRow {
                return entry.isRunning || (mode == .expanded && entry.hasOutput)
            }
            return entry.isRunning || keepExpandedWhileActive
        case .standaloneCard:
            return entry.isRunning || keepExpandedWhileActive
        case .groupedWellRow:
            return entry.isRunning
        }
    }

    private var shortenedTitle: String {
        AlmaPathFormatter.shortenPaths(in: entry.displayTitle, repoRootPath: repoRootPath)
    }

    private var shortenedInput: String? {
        guard let input = entry.displayInput, !input.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: input, repoRootPath: repoRootPath)
    }

    private var shortenedOutput: String? {
        guard let output = entry.displayOutput, !output.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: output, repoRootPath: repoRootPath)
    }

    private var isFailedOutput: Bool {
        entry.status == .outputError || entry.status == .outputDenied || entry.status == .permissionDenied
    }

    private var iconTint: Color {
        if isFailedOutput { return Color.difRemoved }
        if style.isGroupedWell { return Color.difText2 }
        return entry.isRunning ? Color.orange : Color.difAccent
    }

    var body: some View {
        let hasPayload = !(entry.displayInput?.isEmpty ?? true) || !(entry.displayOutput?.isEmpty ?? true)
        let canToggle = style.isGroupedWell ? (hasPayload || entry.isRunning) : (hasPayload || !entry.isReadFileTool)
        let showsChevron = style.isGroupedWell ? hasPayload : (hasPayload || !entry.isReadFileTool)
        let tooltip: String? = {
            guard showsChevron else { return nil }
            if style.isGroupedWell {
                return expanded
                    ? L("Hide tool parameters and output", "收起工具入参与输出")
                    : L("Show tool parameters and output", "查看工具入参与输出")
            }
            return expanded
                ? L("Collapse tool details", "收起工具输入输出详情")
                : L("Expand tool details", "展开查看工具输入输出详情")
        }()

        let coreContent = VStack(alignment: .leading, spacing: style.isGroupedWell ? 5 : 0) {
            Button {
                guard canToggle else { return }
                withAnimation(.almaDisclosureSpring) {
                    expanded.toggle()
                }
                userPinnedOpen = expanded
            } label: {
                HStack(spacing: style.isGroupedWell ? 6 : 8) {
                    Image(systemName: almaToolSymbol(kind: entry.displayKind, title: entry.displayTitle))
                        .font(.ui(size: style.isGroupedWell ? 10 : 11, weight: .semibold))
                        .foregroundStyle(iconTint)

                    Group {
                        if entry.isRunning {
                            AlmaShimmerText(
                                text: shortenedTitle,
                                isActive: true,
                                font: AgentBubbleTypography.toolOutputFont(
                                    size: (style.isGroupedWell ? 11 : 11.5) * UI.scale,
                                    weight: .medium
                                ),
                                activeColor: .difText,
                                inactiveColor: .difText,
                                lineLimit: 1,
                                truncationMode: .middle
                            )
                        } else {
                            Text(shortenedTitle)
                                .font(AgentBubbleTypography.toolOutputFont(
                                    size: (style.isGroupedWell ? 11 : 11.5) * UI.scale,
                                    weight: .medium
                                ))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    if let kind = entry.displayKind, !kind.isEmpty {
                        Text(kind)
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .almaGlassChip(cornerRadius: 4)
                    }

                    Spacer(minLength: style.isGroupedWell ? 4 : 6)

                    AlmaToolDurationView(
                        durationMs: entry.durationMs,
                        createdAt: entry.createdAt,
                        isRunning: entry.isRunning,
                        isCommandTool: entry.isCommandExecutionPanelTool,
                        fontSize: style.isGroupedWell ? 9.5 : 10
                    )

                    AlmaToolStatusBadge(status: entry.status, exitCode: entry.nonZeroExitCode)

                    if showsChevron {
                        if style.isGroupedWell {
                            AlmaCollapsibleChevron(isExpanded: expanded, size: 8.5)
                        } else {
                            AlmaCollapsibleChevron(isExpanded: expanded)
                        }
                    }
                }
                .padding(.horizontal, style.isGroupedWell ? 8 : 10)
                .padding(.vertical, style.isGroupedWell ? 5 : (style.isMultiRowPanel ? 6 : 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(tooltip)

            AlmaCollapsibleContent(isExpanded: expanded && hasPayload) {
                VStack(alignment: .leading, spacing: 0) {
                    switch style {
                    case .panelRow:
                        Rectangle()
                            .fill(Color.difHairline.opacity(0.5))
                            .frame(height: 0.5)
                            .padding(.horizontal, 10)
                    case .standaloneCard:
                        Rectangle()
                            .fill(Color.difHairline)
                            .frame(height: 0.75)
                    case .groupedWellRow:
                        EmptyView()
                    }

                    ScrollViewReader { proxy in
                        ScrollView {
                            payloadView
                                .background(
                                    AlmaEmbeddedScrollUserGuard(isFollowingBottom: $isFollowingEmbeddedBottom)
                                )
                            Color.clear
                                .frame(height: 1)
                                .id("tool-call-bottom")
                        }
                        .frame(maxHeight: 220)
                        .onAppear {
                            if entry.isRunning && showOutput && isFollowingEmbeddedBottom {
                                proxy.scrollTo("tool-call-bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: entry.output) { _, _ in
                            if entry.isRunning && showOutput && isFollowingEmbeddedBottom {
                                withAnimation(.easeOut(duration: 0.08)) {
                                    proxy.scrollTo("tool-call-bottom", anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: entry.input) { _, _ in
                            if !style.isGroupedWell && entry.isRunning && isFollowingEmbeddedBottom {
                                withAnimation(.easeOut(duration: 0.08)) {
                                    proxy.scrollTo("tool-call-bottom", anchor: .bottom)
                                }
                            }
                        }
                    }
                }
            }
        }

        styledContainer(coreContent)
            .onAppear {
                let mode = Settings.shared.agentToolDisclosureMode
                switch style {
                case .panelRow:
                    if !userPinnedOpen {
                        expanded = Self.defaultExpanded(
                            for: entry,
                            mode: mode,
                            keepExpandedWhileActive: keepExpandedWhileActive,
                            style: style
                        )
                    }
                case .standaloneCard:
                    if mode == .minimal {
                        if !userPinnedOpen { expanded = false }
                    } else if entry.isReadFileTool {
                        if !userPinnedOpen { expanded = (mode == .expanded) && entry.hasOutput }
                    } else {
                        expanded = shouldStayOpen
                        if shouldStayOpen { userPinnedOpen = false }
                    }
                case .groupedWellRow:
                    if !userPinnedOpen {
                        expanded = entry.initialDetailExpanded(disclosureMode: mode)
                    }
                }
                if !userToggledOutput {
                    showOutput = entry.initialOutputExpanded(disclosureMode: mode)
                }
            }
            .onChange(of: shouldStayOpen) { _, keepOpen in
                guard !style.isGroupedWell else { return }
                guard !entry.isReadFileTool, Settings.shared.agentToolDisclosureMode != .minimal else { return }
                let duration: Double = (style == .standaloneCard) ? 0.22 : 0.20
                if keepOpen {
                    userPinnedOpen = false
                    withAnimation(.almaEaseOut(duration: duration)) {
                        expanded = true
                    }
                } else if !userPinnedOpen {
                    withAnimation(.almaEaseOut(duration: duration)) {
                        expanded = false
                    }
                }
            }
            .onChange(of: entry.isRunning) { _, running in
                guard style.isGroupedWell else { return }
                let mode = Settings.shared.agentToolDisclosureMode
                if running && mode != .minimal {
                    userPinnedOpen = false
                    withAnimation(.almaEaseOut(duration: 0.22)) {
                        expanded = true
                    }
                } else if !userPinnedOpen {
                    let keepOpenForOutput = entry.initialDetailExpanded(disclosureMode: mode)
                    withAnimation(.almaEaseOut(duration: 0.22)) {
                        expanded = keepOpenForOutput
                    }
                }
            }
            .onChange(of: entry.hasOutput) { _, hasOutput in
                guard !style.isGroupedWell, entry.isReadFileTool, !userPinnedOpen else { return }
                let target = (Settings.shared.agentToolDisclosureMode == .expanded) && hasOutput
                if expanded != target {
                    withAnimation(.almaEaseOut(duration: 0.18)) {
                        expanded = target
                    }
                }
            }
            .onChange(of: Settings.shared.agentToolDisclosureMode) { _, newMode in
                if !userPinnedOpen {
                    let shouldUpdate: Bool
                    let target: Bool
                    switch style {
                    case .panelRow:
                        shouldUpdate = true
                        target = Self.defaultExpanded(
                            for: entry,
                            mode: newMode,
                            keepExpandedWhileActive: keepExpandedWhileActive,
                            style: style
                        )
                    case .standaloneCard:
                        shouldUpdate = true
                        target = switch newMode {
                        case .minimal: false
                        case .collapsed, .expanded:
                            entry.isReadFileTool
                                ? (newMode == .expanded && entry.hasOutput)
                                : (entry.isRunning || keepExpandedWhileActive)
                        }
                    case .groupedWellRow:
                        shouldUpdate = (newMode == .minimal || !entry.isRunning || entry.isReadFileTool)
                        target = entry.initialDetailExpanded(disclosureMode: newMode)
                    }
                    if shouldUpdate && expanded != target {
                        withAnimation(.almaEaseOut(duration: 0.18)) {
                            expanded = target
                        }
                    }
                }
                guard entry.isCommandTool, !userToggledOutput else { return }
                let targetOutput = (newMode == .expanded)
                if showOutput != targetOutput {
                    withAnimation(.almaEaseOut(duration: 0.18)) {
                        showOutput = targetOutput
                    }
                }
            }
    }

    @ViewBuilder
    private var payloadView: some View {
        let sections = AlmaToolPayloadSectionsView(
            input: shortenedInput,
            output: shortenedOutput,
            isCommandTool: entry.isCommandTool,
            isFailedOutput: isFailedOutput,
            wellCornerRadius: style == .standaloneCard ? 7 : 6,
            showOutput: $showOutput,
            onUserToggleOutput: { userToggledOutput = true }
        )
        switch style {
        case .panelRow:
            sections
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
        case .standaloneCard:
            sections
                .padding(8)
        case .groupedWellRow:
            sections
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func rowStatusHighlight<Content: View>(_ content: Content) -> some View {
        content
            .background(entry.status.almaRowBackgroundTint(isDark: colorScheme == .dark))
            .overlay(alignment: .leading) {
                if let accent = entry.status.almaRowAccentEdgeColor {
                    Rectangle()
                        .fill(accent)
                        .frame(width: 2.5)
                }
            }
    }

    @ViewBuilder
    private func styledContainer<Content: View>(_ content: Content) -> some View {
        switch style {
        case .panelRow:
            rowStatusHighlight(content)
        case .standaloneCard:
            rowStatusHighlight(content)
                .almaGlassPanel(.toolCall, cornerRadius: 10)
        case .groupedWellRow:
            content
                .almaGlassWell(entry.status.almaWellRole, cornerRadius: 8)
        }
    }
}

struct AlmaActiveOperationCard: View, Equatable {
    let entry: AlmaTimelineSegment.ToolCallEntry
    var repoRootPath: String? = nil
    var keepExpandedWhileActive: Bool = false

    nonisolated static func == (lhs: AlmaActiveOperationCard, rhs: AlmaActiveOperationCard) -> Bool {
        lhs.entry == rhs.entry
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.keepExpandedWhileActive == rhs.keepExpandedWhileActive
    }

    var body: some View {
        AlmaUnifiedToolCallView(
            entry: entry,
            repoRootPath: repoRootPath,
            keepExpandedWhileActive: keepExpandedWhileActive,
            style: .standaloneCard
        )
        .equatable()
    }
}

// MARK: - Grouped Tool-Call Card

/// Collapsible card aggregating consecutive tool calls with Alma status badges.
struct AlmaToolGroupView: View, Equatable {
    let entries: [AlmaTimelineSegment.ToolCallEntry]
    var repoRootPath: String? = nil

    nonisolated static func == (lhs: AlmaToolGroupView, rhs: AlmaToolGroupView) -> Bool {
        lhs.entries == rhs.entries && lhs.repoRootPath == rhs.repoRootPath
    }

    @State private var expanded: Bool

    @MainActor
    init(entries: [AlmaTimelineSegment.ToolCallEntry], repoRootPath: String? = nil) {
        self.entries = entries
        self.repoRootPath = repoRootPath
        let mode = Settings.shared.agentToolDisclosureMode
        let autoExpandSingleCommand = entries.count == 1 && entries[0].initialDetailExpanded(disclosureMode: mode)
        _expanded = State(initialValue: autoExpandSingleCommand)
    }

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
            return AlmaPathFormatter.shortenPaths(in: first.displayTitle, repoRootPath: repoRootPath)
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
                withAnimation(.almaDisclosureSpring) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: entries.count == 1 ? almaToolSymbol(kind: entries[0].displayKind, title: entries[0].displayTitle) : "wrench.and.screwdriver")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)

                    if aggregateStatus == .inputStreaming || aggregateStatus == .inputAvailable {
                        AlmaShimmerText(
                            text: summaryTitle,
                            isActive: true,
                            font: .ui(size: 11.5, weight: .medium),
                            activeColor: .difText,
                            inactiveColor: .difText,
                            lineLimit: 1,
                            truncationMode: .tail
                        )
                    } else {
                        Text(summaryTitle)
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if entries.count > 1 {
                        Text("\(entries.count)")
                            .font(.code(10, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .almaGlassChip()
                    }

                    Spacer(minLength: 6)

                    if let ms = totalDurationMs {
                        Text(formatDurationMs(ms))
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                    } else if let runningStart = entries.filter({ $0.isRunning && $0.isCommandExecutionPanelTool }).map(\.createdAt).min() {
                        AlmaToolDurationView(
                            durationMs: nil,
                            createdAt: runningStart,
                            isRunning: true,
                            isCommandTool: true,
                            fontSize: 10
                        )
                    }

                    AlmaToolStatusBadge(
                        status: aggregateStatus,
                        exitCode: entries.count == 1 ? entries[0].nonZeroExitCode : nil
                    )

                    AlmaCollapsibleChevron(isExpanded: expanded)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(expanded ? L("Collapse grouped tool calls", "收起工具调用详情") : L("Expand \(entries.count) grouped tool calls", "展开查看 \(entries.count) 次工具调用"))

            AlmaCollapsibleContent(isExpanded: expanded) {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 0.75)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(entries) { entry in
                            AlmaUnifiedToolCallView(
                                entry: entry,
                                repoRootPath: repoRootPath,
                                keepExpandedWhileActive: false,
                                style: .groupedWellRow
                            )
                            .equatable()
                        }
                    }
                    .padding(8)
                }
            }
        }
        .almaGlassPanel(.toolCall, cornerRadius: 10)
    }
}

struct AlmaToolPayloadSectionsView: View {
    let input: String?
    let output: String?
    let isCommandTool: Bool
    let isFailedOutput: Bool
    let wellCornerRadius: CGFloat
    @Binding var showOutput: Bool
    var onUserToggleOutput: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let input {
                Text(L("Input", "输入"))
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
                Text(input)
                    .font(AgentBubbleTypography.toolOutputFont(size: 10.5 * UI.scale))
                    .lineSpacing(AgentBubbleTypography.codeLineSpacing)
                    .foregroundStyle(Color.difText2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
                    .almaGlassWell(.toolInput, cornerRadius: wellCornerRadius)
            }
            if let output {
                if isCommandTool {
                    Button {
                        withAnimation(.almaDisclosureSpring) {
                            showOutput.toggle()
                        }
                        onUserToggleOutput?()
                    } label: {
                        HStack(spacing: 5) {
                            Text(L("Output", "输出"))
                                .font(.ui(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.difText3)
                            if !showOutput {
                                Text(collapsedOutputHint(output))
                                    .font(.code(9.5))
                                    .foregroundStyle(Color.difText3.opacity(0.85))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            AlmaCollapsibleChevron(isExpanded: showOutput, size: 7.5)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .difHelp(showOutput ? L("Collapse command output", "收起命令输出") : L("Expand command output", "展开命令输出"))

                    AlmaCollapsibleContent(isExpanded: showOutput) {
                        outputBox(output)
                    }
                } else {
                    Text(L("Output", "输出"))
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                    outputBox(output)
                }
            }
        }
    }

    private func outputBox(_ output: String) -> some View {
        Text(output)
            .font(AgentBubbleTypography.toolOutputFont(size: 10.5 * UI.scale))
            .lineSpacing(AgentBubbleTypography.codeLineSpacing)
            .foregroundStyle(Color.difText)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(7)
            .almaGlassWell(isFailedOutput ? .toolErrorOutput : .toolOutput, cornerRadius: wellCornerRadius)
    }

    private func collapsedOutputHint(_ text: String) -> String {
        var newlines = 0
        for byte in text.utf8 where byte == 0x0A {
            newlines &+= 1
        }
        let count = max(1, newlines + 1)
        return count == 1 ? L("1 line", "1 行") : L("\(count) lines", "\(count) 行")
    }
}

/// Displays either live elapsed seconds for long-running active tools (>= 1s, or > 5s for command panels) or final duration once completed.
private struct AlmaToolDurationView: View {
    let durationMs: Int?
    let createdAt: Date
    let isRunning: Bool
    var isCommandTool: Bool = false
    var fontSize: CGFloat = 10

    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible: Bool = true

    private func meetsLiveThreshold(_ elapsedMs: Int) -> Bool {
        isCommandTool ? (elapsedMs > 5000) : (elapsedMs >= 1000)
    }

    var body: some View {
        if let ms = durationMs {
            durationLabel(ms: ms, isLive: false)
        } else if isRunning {
            let isPaused = animationsPaused || !isHostVisible
            Group {
                if isPaused {
                    let elapsedMs = max(0, Int(Date().timeIntervalSince(createdAt) * 1000))
                    if meetsLiveThreshold(elapsedMs) {
                        durationLabel(ms: elapsedMs, isLive: true)
                    }
                } else {
                    TimelineView(.periodic(from: createdAt, by: 1.0)) { context in
                        let elapsedMs = max(0, Int(context.date.timeIntervalSince(createdAt) * 1000))
                        if meetsLiveThreshold(elapsedMs) {
                            durationLabel(ms: elapsedMs, isLive: true)
                        }
                    }
                }
            }
            .almaTrackAnimationVisibility(active: true, isVisible: $isHostVisible)
        }
    }

    @ViewBuilder
    private func durationLabel(ms: Int, isLive: Bool) -> some View {
        if isLive {
            let sec = max(1, ms / 1000)
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.ui(size: max(8.5, fontSize - 1), weight: .medium))
                Text(formatElapsedSeconds(sec))
                    .font(.code(fontSize, weight: .medium))
            }
            .foregroundStyle(Color.orange.opacity(0.9))
        } else if ms >= 1000 {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.ui(size: max(8.5, fontSize - 1), weight: .medium))
                Text(formatDurationMs(ms))
                    .font(.code(fontSize, weight: ms >= 5000 ? .medium : .regular))
            }
            .foregroundStyle(ms >= 5000 ? Color.difText2 : Color.difText3)
        } else {
            Text(formatDurationMs(ms))
                .font(.code(fontSize))
                .foregroundStyle(Color.difText3)
        }
    }
}

/// Visual badge matching Alma tool-call status states.
struct AlmaToolStatusBadge: View {
    let status: ToolCallStatus
    var exitCode: Int? = nil

    var body: some View {
        switch status {
        case .inputStreaming, .inputAvailable:
            HStack(spacing: 4) {
                AlmaWorkingDotGrid(
                    phase: status == .inputStreaming ? .analyzingMorph : .triangleMorph,
                    size: 11.5,
                    tint: .orange
                )
                AlmaShimmerText(
                    text: status == .inputStreaming ? L("Pending", "准备中") : L("Running", "运行中"),
                    isActive: true,
                    font: .ui(size: 10, weight: .medium),
                    activeColor: .orange,
                    inactiveColor: .orange
                )
            }

        case .outputAvailable, .approvalResponded:
            Image(systemName: "checkmark.circle.fill")
                .font(.ui(size: 11))
                .foregroundStyle(Color.difAdded)

        case .outputError, .outputDenied, .permissionDenied:
            HStack(spacing: 3) {
                Image(systemName: "xmark.circle.fill")
                    .font(.ui(size: 11))
                if let exitCode, exitCode != 0 {
                    Text(L("exit \(exitCode)", "退出码 \(exitCode)"))
                        .font(.code(9.5, weight: .semibold))
                }
            }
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
    var isFloatingOverlay: Bool = false
    var initialDraft: RuntimeRequestDraft? = nil
    var onDraftChange: ((RuntimeRequestDraft) -> Void)? = nil
    let onResolve: (RuntimeRequestResolution) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaTimelineRowStateStore) private var rowStateStore

    @State private var selectedOptions: [String: Set<String>]
    @State private var freeTextAnswers: [String: String]
    @State private var activeCustomOtherIDs: Set<String>
    @State private var currentQuestionIndex: Int
    @State private var expandedResolved = false
    @State private var syncedRequestID: String? = nil
    @State private var hasResolvedInView = false

    init(
        requestID: String,
        title: String,
        detail: String?,
        questions: [UserInputQuestion],
        resolution: RuntimeRequestResolution?,
        repoRootPath: String? = nil,
        isFloatingOverlay: Bool = false,
        initialDraft: RuntimeRequestDraft? = nil,
        onDraftChange: ((RuntimeRequestDraft) -> Void)? = nil,
        onResolve: @escaping (RuntimeRequestResolution) -> Void
    ) {
        self.requestID = requestID
        self.title = title
        self.detail = detail
        self.questions = questions
        self.resolution = resolution
        self.repoRootPath = repoRootPath
        self.isFloatingOverlay = isFloatingOverlay
        self.initialDraft = initialDraft
        self.onDraftChange = onDraftChange
        self.onResolve = onResolve
        _selectedOptions = State(initialValue: initialDraft?.selectedOptions.mapValues { Set($0) } ?? [:])
        _freeTextAnswers = State(initialValue: initialDraft?.freeTextAnswers ?? [:])
        _activeCustomOtherIDs = State(initialValue: Set(initialDraft?.activeCustomOtherIDs ?? []))
        let rawIndex = initialDraft?.currentQuestionIndex ?? 0
        let clampedIndex = questions.isEmpty ? 0 : min(max(0, rawIndex), questions.count - 1)
        _currentQuestionIndex = State(initialValue: clampedIndex)
    }

    private var currentDraftSnapshot: RuntimeRequestDraft {
        var normalizedOptions: [String: [String]] = [:]
        for (qID, optionIDs) in selectedOptions where !optionIDs.isEmpty {
            normalizedOptions[qID] = Array(optionIDs).sorted()
        }
        var normalizedFreeText: [String: String] = [:]
        for (qID, text) in freeTextAnswers where !text.isEmpty {
            normalizedFreeText[qID] = text
        }
        return RuntimeRequestDraft(
            selectedOptions: normalizedOptions,
            freeTextAnswers: normalizedFreeText,
            activeCustomOtherIDs: Array(activeCustomOtherIDs).sorted(),
            currentQuestionIndex: safeQuestionIndex
        )
    }

    nonisolated static func shouldAutoAdvanceAfterOptionTap(
        question: UserInputQuestion,
        wasAlreadySelected: Bool,
        currentIndex: Int,
        totalQuestions: Int
    ) -> Bool {
        !question.isMultiSelect
            && !wasAlreadySelected
            && currentIndex + 1 < totalQuestions
    }

    nonisolated static func isQuestionAnswered(
        _ question: UserInputQuestion,
        selectedOptions: [String: Set<String>],
        freeTextAnswers: [String: String]
    ) -> Bool {
        let selectedCount = selectedOptions[question.id, default: []].count
        let custom = (freeTextAnswers[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return selectedCount > 0 || !custom.isEmpty
    }

    private var normalizedTitle: String {
        AlmaPathFormatter.shortenPaths(in: title, repoRootPath: repoRootPath)
    }

    private var normalizedDetail: String? {
        guard let detail, !detail.isEmpty else { return nil }
        return AlmaPathFormatter.shortenPaths(in: detail, repoRootPath: repoRootPath)
    }

    var body: some View {
        Group {
            if let resolution {
                resolvedCompactCard(resolution)
            } else {
                pendingExpandedCard
            }
        }
        .onAppear {
            restoreResolvedExpandedState(for: requestID, resetOnMissing: false)
        }
        .onChange(of: requestID) { _, newRequestID in
            restoreResolvedExpandedState(for: newRequestID, resetOnMissing: true)
        }
        .onChange(of: currentDraftSnapshot) { _, newDraft in
            guard resolution == nil, !hasResolvedInView, !questions.isEmpty else { return }
            onDraftChange?(newDraft)
        }
    }

    private func restoreResolvedExpandedState(for targetRequestID: String, resetOnMissing: Bool) {
        if let saved = rowStateStore?.runtimeRequestExpandedByID[targetRequestID] {
            expandedResolved = saved
        } else if resetOnMissing || (rowStateStore != nil && syncedRequestID != targetRequestID) {
            expandedResolved = false
        }
        if resetOnMissing {
            hasResolvedInView = false
        }
        syncedRequestID = targetRequestID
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
                    .almaGlassWell(.toolInput, cornerRadius: 7)
            }

            if questions.isEmpty {
                GlassGroup(spacing: 8) {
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
                        .difHelp(L("Allow this tool call once", "仅本次允许执行"))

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
                        .difHelp(L("Always allow similar tool calls in this session", "本次会话中始终自动允许同类操作"))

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
                        .difHelp(L("Deny this tool request", "拒绝本次操作请求"))
                    }
                }
            } else {
                questionForm
            }
        }
        .padding(isFloatingOverlay ? 14 : 11)
        .modifier(AlmaFloatingQuestionGlassModifier(isFloatingOverlay: isFloatingOverlay, colorScheme: colorScheme))
    }

    private struct AlmaFloatingQuestionGlassModifier: ViewModifier {
        @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
        let isFloatingOverlay: Bool
        let colorScheme: ColorScheme

        func body(content: Content) -> some View {
            if isFloatingOverlay {
                let dark = colorScheme == .dark
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                let tint = dark
                    ? Color(NSColor(hex: 0x211D18, alpha: 0.44))
                    : Color(NSColor(hex: 0xFFFCF6, alpha: 0.68))
                let solidFill = dark
                    ? Color(NSColor(hex: 0x29241E))
                    : Color(NSColor(hex: 0xFFFCF6))
                let border = LinearGradient(
                    colors: [
                        Color.white.opacity(dark ? 0.28 : 0.78),
                        Color.orange.opacity(dark ? 0.36 : 0.30),
                        Color.white.opacity(dark ? 0.10 : 0.28),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                if !panelLiquidGlass {
                    content
                        .background(shape.fill(solidFill))
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(Color.orange.opacity(dark ? 0.42 : 0.32), lineWidth: 1))
                        .shadow(color: Color.black.opacity(dark ? 0.28 : 0.10), radius: 14, y: 6)
                } else if #available(macOS 26.0, *) {
                    content
                        .clipShape(shape)
                        .glassEffect(.regular.tint(tint), in: shape)
                        .overlay(shape.strokeBorder(border, lineWidth: 1))
                        .glassExteriorShadow(
                            in: shape,
                            color: Color.black.opacity(dark ? 0.36 : 0.14),
                            radius: 18,
                            y: 8
                        )
                } else {
                    content
                        .background(shape.fill(.ultraThinMaterial).overlay(shape.fill(tint)))
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(border, lineWidth: 1))
                        .shadow(color: Color.black.opacity(dark ? 0.32 : 0.12), radius: 16, y: 6)
                }
            } else {
                content
                    .almaGlassPanel(.approvalPending, cornerRadius: 10)
            }
        }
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

        let isSynced = syncedRequestID == requestID
        let effectiveExpandedResolved = isSynced
            ? expandedResolved
            : (rowStateStore?.runtimeRequestExpandedByID[requestID] ?? false)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasExpandableContent else { return }
                let next = !effectiveExpandedResolved
                syncedRequestID = requestID
                withAnimation(.almaDisclosureSpring) {
                    expandedResolved = next
                }
                rowStateStore?.runtimeRequestExpandedByID[requestID] = next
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
                        AlmaCollapsibleChevron(isExpanded: effectiveExpandedResolved, size: 8.5)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(hasExpandableContent ? (effectiveExpandedResolved ? L("Collapse resolved details", "收起处理详情") : L("Expand resolved details", "展开查看处理详情")) : nil)

            AlmaCollapsibleContent(isExpanded: effectiveExpandedResolved && hasExpandableContent) {
                VStack(alignment: .leading, spacing: 0) {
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
                            .almaGlassWell(.toolInput, cornerRadius: 6)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .almaGlassPanel(.approvalResolved, cornerRadius: 10)
    }

    private var safeQuestionIndex: Int {
        guard !questions.isEmpty else { return 0 }
        return min(max(0, currentQuestionIndex), questions.count - 1)
    }

    private func isAnswered(_ question: UserInputQuestion) -> Bool {
        Self.isQuestionAnswered(question, selectedOptions: selectedOptions, freeTextAnswers: freeTextAnswers)
    }

    private var questionForm: some View {
        let activeIdx = safeQuestionIndex
        let activeQuestion = questions[activeIdx]

        return VStack(alignment: .leading, spacing: 10) {
            if questions.count > 1 {
                HStack(spacing: 6) {
                    Button {
                        withAnimation(.almaEaseOut(duration: 0.16)) {
                            currentQuestionIndex = max(0, activeIdx - 1)
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.ui(size: 10, weight: .bold))
                            .foregroundStyle(activeIdx > 0 ? Color.difText : Color.difText3)
                            .frame(width: UI.s(22), height: UI.s(22))
                            .almaGlassChip()
                    }
                    .buttonStyle(.plain)
                    .disabled(activeIdx <= 0)
                    .opacity(activeIdx > 0 ? 1 : 0.45)
                    .difHelp(L("Previous question", "上一题"))

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(questions.enumerated()), id: \.element.id) { idx, q in
                                let isCurrent = idx == activeIdx
                                let answered = isAnswered(q)
                                Button {
                                    withAnimation(.almaEaseOut(duration: 0.16)) {
                                        currentQuestionIndex = idx
                                    }
                                } label: {
                                    HStack(spacing: 3) {
                                        Text("\(idx + 1)")
                                            .font(.code(10, weight: isCurrent ? .bold : .medium))
                                        if answered {
                                            Image(systemName: "checkmark")
                                                .font(.ui(size: 8, weight: .bold))
                                        }
                                    }
                                    .foregroundStyle(
                                        isCurrent
                                            ? Color.difAccent
                                            : (answered ? Color.difAdded : Color.difText3)
                                    )
                                    .padding(.horizontal, 7)
                                    .frame(height: UI.s(20))
                                    .almaGlassChip(tint: isCurrent ? .difAccent : (answered ? .difAdded : nil))
                                }
                                .buttonStyle(.plain)
                                .difHelp(q.header ?? q.question)
                            }
                        }
                    }

                    Text("\(activeIdx + 1)/\(questions.count)")
                        .font(.code(10, weight: .semibold))
                        .foregroundStyle(Color.difText3)

                    Button {
                        withAnimation(.almaEaseOut(duration: 0.16)) {
                            currentQuestionIndex = min(questions.count - 1, activeIdx + 1)
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 10, weight: .bold))
                            .foregroundStyle(activeIdx + 1 < questions.count ? Color.difText : Color.difText3)
                            .frame(width: UI.s(22), height: UI.s(22))
                            .almaGlassChip()
                    }
                    .buttonStyle(.plain)
                    .disabled(activeIdx + 1 >= questions.count)
                    .opacity(activeIdx + 1 < questions.count ? 1 : 0.45)
                    .difHelp(L("Next question", "下一题"))
                }
            }

            questionBody(for: activeQuestion, index: activeIdx)
                .id(activeQuestion.id)

            HStack(spacing: 8) {
                if questions.count > 1 && activeIdx > 0 {
                    Button {
                        withAnimation(.almaEaseOut(duration: 0.16)) {
                            currentQuestionIndex = max(0, activeIdx - 1)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.ui(size: 9.5, weight: .semibold))
                            Text(L("Prev", "上一题"))
                        }
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 9)
                        .frame(height: UI.s(26))
                        .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Go to previous question", "切换到上一题"))
                }

                if questions.count > 1 && activeIdx + 1 < questions.count {
                    Button {
                        withAnimation(.almaEaseOut(duration: 0.16)) {
                            currentQuestionIndex = min(questions.count - 1, activeIdx + 1)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(L("Next", "下一题"))
                            Image(systemName: "chevron.right")
                                .font(.ui(size: 9.5, weight: .semibold))
                        }
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(activeQuestion.isMultiSelect && isAnswered(activeQuestion) ? Color.difAccent : Color.difText)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(26))
                        .liquidGlassControl(
                            activeQuestion.isMultiSelect && isAnswered(activeQuestion) ? .accent : .neutral,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Go to next question", "切换到下一题"))
                }

                Button {
                    submitQuestions()
                } label: {
                    Text(L("Submit Answers", "提交回答"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(canSubmitQuestions ? Color.difAccent : Color.difText3)
                        .padding(.horizontal, 12)
                        .frame(height: UI.s(26))
                        .liquidGlassControl(canSubmitQuestions ? .accent : .neutral, in: Capsule(), interactive: canSubmitQuestions)
                }
                .buttonStyle(.plain)
                .disabled(!canSubmitQuestions)
                .opacity(canSubmitQuestions ? 1 : 0.55)
                .difHelp(canSubmitQuestions ? L("Submit all answered questions", "提交所有回答") : L("Answer or provide custom text for all required questions first", "请先完成必填问题或填写自定义回答"))

                Spacer(minLength: 4)

                Button {
                    hasResolvedInView = true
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
                .difHelp(L("Cancel prompt without submitting", "取消本次提问"))
            }
        }
    }

    @ViewBuilder
    private func questionBody(for question: UserInputQuestion, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let header = question.header, !header.isEmpty {
                            Text(header.uppercased())
                                .font(.ui(size: 9.5, weight: .bold))
                                .kerning(0.5)
                                .foregroundStyle(Color.difText3)
                        }
                        if !question.options.isEmpty {
                            Text(question.isMultiSelect ? L("Multi-select", "多选") : L("Single choice", "单选"))
                                .font(.ui(size: 9.5, weight: .semibold))
                                .foregroundStyle(question.isMultiSelect ? Color.difAccent : Color.difText2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .almaGlassChip(tint: question.isMultiSelect ? .difAccent : nil)
                        }
                    }

                    Text(question.question)
                        .font(.ui(size: 12, weight: .medium))
                        .foregroundStyle(Color.difText)

                    if !question.options.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(question.options) { option in
                                let chosen = selectedOptions[question.id, default: []].contains(option.id)
                                Button {
                                    toggleOption(option, for: question, at: index)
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
                                                .multilineTextAlignment(.leading)
                                            if let desc = option.description, !desc.isEmpty, desc != option.label {
                                                Text(desc)
                                                    .font(.ui(size: 10.5))
                                                    .foregroundStyle(Color.difText2)
                                                    .multilineTextAlignment(.leading)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .almaGlassWell(chosen ? .selectedOption : .toolRow, cornerRadius: 7, borderOverride: chosen ? Color.difAccent.opacity(0.6) : nil)
                                }
                                .buttonStyle(.plain)
                                .difHelp(option.description?.isEmpty == false ? option.description : (question.isMultiSelect ? L("Toggle this option", "勾选或取消该选项") : (index + 1 < questions.count ? L("Select this option and jump to next question", "选中后自动跳到下一题") : L("Select this option", "选择该选项"))))
                            }
                        }
                    }

                    if question.allowCustomAnswer || question.options.isEmpty {
                        let customTrimmed = (freeTextAnswers[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let hasCustomText = !customTrimmed.isEmpty
                        let isCustomSelected = !question.options.isEmpty && (hasCustomText || activeCustomOtherIDs.contains(question.id)) && (question.isMultiSelect || selectedOptions[question.id, default: []].isEmpty)

                        let binding = Binding<String>(
                            get: { freeTextAnswers[question.id] ?? "" },
                            set: { nextValue in
                                freeTextAnswers[question.id] = nextValue
                                let nextTrimmed = nextValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !nextTrimmed.isEmpty {
                                    activeCustomOtherIDs.insert(question.id)
                                    if !question.isMultiSelect {
                                        selectedOptions[question.id] = []
                                    }
                                }
                            }
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            if !question.options.isEmpty {
                                Button {
                                    if question.isMultiSelect {
                                        if activeCustomOtherIDs.contains(question.id) && !hasCustomText {
                                            activeCustomOtherIDs.remove(question.id)
                                        } else {
                                            activeCustomOtherIDs.insert(question.id)
                                        }
                                    } else {
                                        selectedOptions[question.id] = []
                                        if activeCustomOtherIDs.contains(question.id) && !hasCustomText {
                                            activeCustomOtherIDs.remove(question.id)
                                        } else {
                                            activeCustomOtherIDs.insert(question.id)
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: question.isMultiSelect
                                              ? (hasCustomText ? "checkmark.square.fill" : "square")
                                              : (isCustomSelected ? "largecircle.fill.circle" : "circle"))
                                            .font(.ui(size: 12))
                                            .foregroundStyle(isCustomSelected ? Color.difAccent : Color.difText3)
                                        Text(question.isMultiSelect
                                             ? L("Other answer (optional — can leave presets unchecked)", "其他回答（可选，可全不选预设项直接填写）")
                                             : L("Other answer (deselects preset choice)", "其他回答（不选上方预设，自定义输入）"))
                                            .font(.ui(size: 11, weight: isCustomSelected ? .semibold : .medium))
                                            .foregroundStyle(isCustomSelected ? Color.difAccent : Color.difText2)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .difHelp(L("Leave preset choices unselected and write your own answer", "不选预设项，自定义填写其他回答"))
                            }

                            Group {
                                if question.isSecret {
                                    SecureField(L("Enter secret value…", "输入敏感值…"), text: binding)
                                } else {
                                    TextField(
                                        question.options.isEmpty
                                            ? L("Type your answer…", "输入回答…")
                                            : (question.isMultiSelect
                                                ? L("Or enter a custom answer without picking options…", "不选预设选项或补充说明，可在此输入…")
                                                : L("Or type a custom answer instead of choosing above…", "都不选时，可直接在此输入其他回答…")),
                                        text: binding
                                    )
                                }
                            }
                            .textFieldStyle(.plain)
                            .font(.ui(size: 11.5))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .almaGlassWell(.codeWell, cornerRadius: 7, borderOverride: isCustomSelected ? Color.difAccent.opacity(0.45) : nil)
                        }
                        .padding(question.options.isEmpty ? 0 : 7)
                        .background(
                            Group {
                                if !question.options.isEmpty {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isCustomSelected ? Color.difAccent.opacity(0.06) : Color.difChip.opacity(0.28))
                                }
                            }
                        )
                    }
        }
    }

    private var canSubmitQuestions: Bool {
        var hasAnyAnswer = false
        for question in questions {
            let answered = isAnswered(question)
            if answered {
                hasAnyAnswer = true
            }
            if question.isRequired && !answered {
                return false
            }
        }
        return hasAnyAnswer || !questions.contains(where: \.isRequired)
    }

    private func toggleOption(_ option: UserInputQuestion.Option, for question: UserInputQuestion, at index: Int) {
        if question.isMultiSelect {
            var set = selectedOptions[question.id, default: []]
            if set.contains(option.id) {
                set.remove(option.id)
            } else {
                set.insert(option.id)
            }
            selectedOptions[question.id] = set
        } else {
            let current = selectedOptions[question.id, default: []]
            let wasSelected = current.contains(option.id)
            if wasSelected {
                // Allow deselecting in single-choice so user can leave all preset options unselected.
                selectedOptions[question.id] = []
            } else {
                selectedOptions[question.id] = [option.id]
                freeTextAnswers[question.id] = ""
                activeCustomOtherIDs.remove(question.id)
                if Self.shouldAutoAdvanceAfterOptionTap(
                    question: question,
                    wasAlreadySelected: false,
                    currentIndex: index,
                    totalQuestions: questions.count
                ) {
                    withAnimation(.almaEaseOut(duration: 0.16)) {
                        currentQuestionIndex = min(questions.count - 1, index + 1)
                    }
                }
            }
        }
    }

    private func submitQuestions() {
        guard canSubmitQuestions else { return }
        var answers: [String: [String]] = [:]
        for question in questions {
            var values: [String] = []
            let selectedIDs = selectedOptions[question.id, default: []]
            for option in question.options where selectedIDs.contains(option.id) {
                values.append(option.id)
            }
            let custom = (freeTextAnswers[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty {
                if !question.isMultiSelect {
                    values = [custom]
                } else {
                    values.append(custom)
                }
            }
            if !values.isEmpty {
                answers[question.id] = values
            }
        }
        hasResolvedInView = true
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
                        let rendered = ans.map { raw in
                            question.options.first(where: { $0.id == raw })?.label ?? raw
                        }
                        Text("\(question.header ?? question.question): \(question.isSecret ? "••••••" : rendered.joined(separator: ", "))")
                            .font(.code(10.5))
                            .foregroundStyle(Color.difText2)
                    }
                }
            }
        }
    }
}

// MARK: - Message Trace & Token Footer

/// Isolated observable pin state for the active turn's floating trace footer so scrolling away from or back
/// to the bottom toggles only `.opacity` on the inline footer without re-evaluating `AgentTimelineScrollBody` or `AlmaThreadTurnView`.
@Observable
@MainActor
final class AlmaActiveFooterPinState {
    var pinnedTurnID: UUID? = nil
}

private struct AlmaActiveFooterPinStateKey: EnvironmentKey {
    static let defaultValue: AlmaActiveFooterPinState? = nil
}

extension EnvironmentValues {
    var almaActiveFooterPinState: AlmaActiveFooterPinState? {
        get { self[AlmaActiveFooterPinStateKey.self] }
        set { self[AlmaActiveFooterPinStateKey.self] = newValue }
    }
}

/// Compact collapsible trace bar displaying status, completion time, tokens, cache hit %, TTFT, tool count, and duration.
struct AlmaMessageTraceFooter: View {
    var turnID: UUID? = nil
    let status: AgentTurnStatus
    let trace: MessageTraceUsage?
    let startedAt: Date
    let finishedAt: Date?
    var activeDotPhase: AlmaDotIndicatorPhase = .circleOrbit
    var isPinnedOverlay: Bool = false

    @Environment(\.almaActiveFooterPinState) private var activeFooterPinState
    @State private var expanded = false

    private var computedDurationMs: Int? {
        if let ms = trace?.durationMs, ms > 0 { return ms }
        if let finishedAt {
            return max(0, Int(finishedAt.timeIntervalSince(startedAt) * 1000))
        }
        return nil
    }

    static func formatCacheHitPercentage(_ hitRate: Double) -> String {
        String(format: "%.2f%%", hitRate * 100)
    }

    var cacheDisplayValue: String? {
        guard let trace else { return nil }
        if let hitRate = trace.cacheHitRate, (trace.cachedInputTokens ?? 0) > 0 {
            return Self.formatCacheHitPercentage(hitRate)
        }
        if let cached = trace.cachedInputTokens, cached > 0 {
            return formatTokenCount(cached)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard trace != nil else { return }
                withAnimation(.almaDisclosureSpring) {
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
                            if let credits = trace.creditsUsed {
                                let tint: Color = (credits == 0 && (trace.originalCredits ?? 0) > 0) ? .difAdded : .difText2
                                metricPill(label: L("credits", "积分"), value: ProviderUsageParser.formatCredits(credits), tint: tint)
                            } else if let orig = trace.originalCredits, orig > 0 {
                                metricPill(label: L("credits", "积分"), value: ProviderUsageParser.formatCredits(orig))
                            }
                        }

                        if let ms = computedDurationMs {
                            metricPill(label: "time", value: formatDurationMs(ms))
                        }
                    }

                    Spacer(minLength: 4)

                    if status.isActive {
                        AlmaActiveElapsedTimerPill(startedAt: startedAt)
                    }

                    if trace != nil {
                        AlmaCollapsibleChevron(isExpanded: expanded, size: 8.5)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let trace {
                AlmaCollapsibleContent(isExpanded: expanded) {
                    VStack(alignment: .leading, spacing: 0) {
                        Rectangle()
                            .fill(Color.difHairline)
                            .frame(height: 0.75)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), alignment: .leading)], spacing: 6) {
                            if let v = trace.inputTokens { detailCell("Input Tokens", formatTokenCount(v)) }
                            if let v = trace.cachedInputTokens {
                                let pct = trace.cacheHitRate.map { " (\(Self.formatCacheHitPercentage($0)))" } ?? ""
                                detailCell("Cached Input", "\(formatTokenCount(v))\(pct)")
                            }
                            if !trace.resolvedInputIncludesCachedTokens,
                               let totalInput = trace.totalInputTokensForCacheRate,
                               let rawInput = trace.inputTokens,
                               totalInput > rawInput {
                                detailCell("Total Input", formatTokenCount(totalInput))
                            }
                            if let v = trace.cacheWriteInputTokens { detailCell("Cache Write", formatTokenCount(v)) }
                            if let v = trace.outputTokens { detailCell("Output Tokens", formatTokenCount(v)) }
                            if let v = trace.reasoningTokens { detailCell("Reasoning Tokens", formatTokenCount(v)) }
                            if let v = trace.totalTokens { detailCell("Total Tokens", formatTokenCount(v)) }
                            if let credits = trace.creditsUsed {
                                detailCell(L("Credits Used", "消耗积分"), ProviderUsageParser.formatCredits(credits))
                            }
                            if let orig = trace.originalCredits, orig > (trace.creditsUsed ?? -1) + 0.0001 {
                                detailCell(L("Original Credits", "原价积分"), ProviderUsageParser.formatCredits(orig))
                            }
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
                        .padding(9)
                    }
                }
            }
        }
        .almaGlassPanel(.trace, cornerRadius: 9)
        .opacity(isHiddenBehindPinnedOverlay ? 0 : 1)
        .allowsHitTesting(!isHiddenBehindPinnedOverlay)
        .environment(\.almaAnimationsPaused, isHiddenBehindPinnedOverlay)
    }

    private var isHiddenBehindPinnedOverlay: Bool {
        !isPinnedOverlay
            && status.isActive
            && turnID != nil
            && activeFooterPinState?.pinnedTurnID == turnID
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
            if status == .running {
                AlmaWorkingDotGrid(phase: activeDotPhase, size: 11, tint: color)
            } else if status == .waitingApproval {
                AlmaPendingInputStatusIcon(kind: .approval, size: 10)
            } else {
                Circle().fill(color).frame(width: 5.5, height: 5.5)
            }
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

/// Live per-second elapsed timer pill rendered on the trailing side of active running strips.
struct AlmaActiveElapsedTimerPill: View {
    let startedAt: Date

    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible: Bool = true

    var body: some View {
        let isPaused = animationsPaused || !isHostVisible
        Group {
            if isPaused {
                pillContent(elapsed: max(0, Int(Date().timeIntervalSince(startedAt))))
            } else {
                TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                    pillContent(elapsed: max(0, Int(context.date.timeIntervalSince(startedAt))))
                }
            }
        }
        .almaTrackAnimationVisibility(active: true, isVisible: $isHostVisible)
    }

    private func pillContent(elapsed: Int) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: "timer")
                .font(.ui(size: 9, weight: .semibold))
                .foregroundStyle(Color.difText3)
            Text(Self.formatElapsed(seconds: elapsed))
                .font(.code(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Color.difText2)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.difText3.opacity(0.10)))
        .fixedSize()
    }

    nonisolated static func formatElapsed(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped)s"
        }
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let remSeconds = clamped % 60
        if hours > 0 {
            return String(format: "%dh %02dm %02ds", hours, minutes, remSeconds)
        }
        return String(format: "%dm %02ds", minutes, remSeconds)
    }
}

// MARK: - Wrapping Flow Layout

/// Lightweight flow layout wrapping telemetry pills and changed-file chips cleanly in narrow panes.
struct AlmaWrapLayout: Layout {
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

// MARK: - Unified Conversation Liquid Glass Panels & Wells

/// Semantic panel roles for top-level conversation cards so each card type shares Liquid Glass optics
/// with a distinct, scannable base tint.
enum AlmaGlassPanelRole: CaseIterable, Sendable {
    case userBubble
    case thinking
    case activitySummary
    case toolRunning
    case toolCall
    case toolError
    case mermaid
    case codeBlock
    case diffBlock
    case table
    case blockquote
    case changedFiles
    case approvalPending
    case approvalResolved
    case subagentRunning
    case subagent
    case trace
    case statusNote

    struct Appearance: Sendable {
        let tint: Color
        let fallbackFill: Color
        let border: Color
        let headerFill: Color
        let innerBodyTint: Color
    }

    func appearance(isDark: Bool) -> Appearance {
        switch self {
        case .userBubble:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x24426E, alpha: 0.52)) : Color(NSColor(hex: 0xD6E8FF, alpha: 0.76)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1F385E, alpha: 0.68)) : Color(NSColor(hex: 0xDFECFF, alpha: 0.86)),
                border: isDark ? Color(NSColor(hex: 0x6AA8FF, alpha: 0.34)) : Color(NSColor(hex: 0x3A82F6, alpha: 0.30)),
                headerFill: isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.28),
                innerBodyTint: .clear
            )
        case .thinking:
            return Appearance(
                tint: isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04),
                fallbackFill: Color.difChip.opacity(0.55),
                border: Color.difHairline,
                headerFill: Color.difChip.opacity(0.6),
                innerBodyTint: Color.difChip.opacity(0.5)
            )
        case .activitySummary:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x202634, alpha: 0.46)) : Color(NSColor(hex: 0xEFF3FA, alpha: 0.74)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1D222E, alpha: 0.66)) : Color(NSColor(hex: 0xF1F5FB, alpha: 0.84)),
                border: isDark ? Color(NSColor(hex: 0x91ACD8, alpha: 0.20)) : Color(NSColor(hex: 0x4A6FA5, alpha: 0.18)),
                headerFill: isDark ? Color.white.opacity(0.045) : Color.white.opacity(0.32),
                innerBodyTint: .clear
            )
        case .toolRunning:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x352516, alpha: 0.50)) : Color(NSColor(hex: 0xFFF3E2, alpha: 0.78)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x2D2014, alpha: 0.70)) : Color(NSColor(hex: 0xFFF5E6, alpha: 0.88)),
                border: Color.orange.opacity(isDark ? 0.42 : 0.36),
                headerFill: Color.orange.opacity(isDark ? 0.12 : 0.10),
                innerBodyTint: .clear
            )
        case .toolCall:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x182A31, alpha: 0.48)) : Color(NSColor(hex: 0xEAF5F8, alpha: 0.76)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x16252B, alpha: 0.68)) : Color(NSColor(hex: 0xEDF7FA, alpha: 0.86)),
                border: isDark ? Color(NSColor(hex: 0x52BCD0, alpha: 0.24)) : Color(NSColor(hex: 0x2B95AA, alpha: 0.22)),
                headerFill: isDark ? Color(NSColor(hex: 0x3AAEC4, alpha: 0.09)) : Color(NSColor(hex: 0x2B95AA, alpha: 0.07)),
                innerBodyTint: .clear
            )
        case .toolError:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x381D23, alpha: 0.50)) : Color(NSColor(hex: 0xFFECEF, alpha: 0.78)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x30191E, alpha: 0.70)) : Color(NSColor(hex: 0xFFF0F2, alpha: 0.88)),
                border: Color.difRemoved.opacity(isDark ? 0.40 : 0.34),
                headerFill: Color.difRemoved.opacity(isDark ? 0.12 : 0.09),
                innerBodyTint: .clear
            )
        case .mermaid:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x182132, alpha: 0.50)) : Color(NSColor(hex: 0xEBF3FD, alpha: 0.78)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x171F2E, alpha: 0.72)) : Color(NSColor(hex: 0xEFF5FD, alpha: 0.88)),
                border: isDark ? Color(NSColor(hex: 0x6298EE, alpha: 0.26)) : Color(NSColor(hex: 0x3B7DDD, alpha: 0.22)),
                headerFill: isDark ? Color(NSColor(hex: 0x4E86E4, alpha: 0.11)) : Color(NSColor(hex: 0x3B7DDD, alpha: 0.08)),
                innerBodyTint: isDark ? Color(NSColor(hex: 0x101622, alpha: 0.22)) : Color(NSColor(hex: 0xF7FAFF, alpha: 0.36))
            )
        case .codeBlock:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x171920, alpha: 0.52)) : Color(NSColor(hex: 0xF4F6FA, alpha: 0.78)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x16181F, alpha: 0.74)) : Color(NSColor(hex: 0xF5F7FA, alpha: 0.88)),
                border: isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09),
                headerFill: isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.04),
                innerBodyTint: isDark ? Color.black.opacity(0.16) : Color.white.opacity(0.28)
            )
        case .diffBlock:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x192722, alpha: 0.48)) : Color(NSColor(hex: 0xECF8F2, alpha: 0.76)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x17231F, alpha: 0.70)) : Color(NSColor(hex: 0xEFF9F4, alpha: 0.86)),
                border: isDark ? Color(NSColor(hex: 0x4EB988, alpha: 0.24)) : Color(NSColor(hex: 0x2F9A69, alpha: 0.22)),
                headerFill: isDark ? Color(NSColor(hex: 0x3FB47E, alpha: 0.10)) : Color(NSColor(hex: 0x2F9A69, alpha: 0.08)),
                innerBodyTint: isDark ? Color.black.opacity(0.14) : Color.white.opacity(0.26)
            )
        case .table:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x1D212B, alpha: 0.48)) : Color(NSColor(hex: 0xF5F7FA, alpha: 0.76)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1B1E27, alpha: 0.70)) : Color(NSColor(hex: 0xF6F8FB, alpha: 0.86)),
                border: isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09),
                headerFill: isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045),
                innerBodyTint: .clear
            )
        case .blockquote:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x1D2A3A, alpha: 0.42)) : Color(NSColor(hex: 0xEEF5FF, alpha: 0.72)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1B2634, alpha: 0.62)) : Color(NSColor(hex: 0xF0F6FE, alpha: 0.84)),
                border: Color.difAccent.opacity(isDark ? 0.24 : 0.20),
                headerFill: Color.clear,
                innerBodyTint: .clear
            )
        case .changedFiles:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x182822, alpha: 0.46)) : Color(NSColor(hex: 0xEAF7F0, alpha: 0.75)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x16241E, alpha: 0.66)) : Color(NSColor(hex: 0xEDF8F2, alpha: 0.85)),
                border: Color.difAdded.opacity(isDark ? 0.28 : 0.24),
                headerFill: Color.difAdded.opacity(isDark ? 0.08 : 0.06),
                innerBodyTint: .clear
            )
        case .approvalPending:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x332414, alpha: 0.52)) : Color(NSColor(hex: 0xFFF4E3, alpha: 0.78)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x2C1F12, alpha: 0.72)) : Color(NSColor(hex: 0xFFF6E8, alpha: 0.88)),
                border: Color.orange.opacity(isDark ? 0.46 : 0.38),
                headerFill: Color.orange.opacity(isDark ? 0.12 : 0.09),
                innerBodyTint: .clear
            )
        case .approvalResolved:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x1E2625, alpha: 0.44)) : Color(NSColor(hex: 0xEFF5F3, alpha: 0.72)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1B2221, alpha: 0.64)) : Color(NSColor(hex: 0xF2F7F5, alpha: 0.84)),
                border: isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09),
                headerFill: Color.clear,
                innerBodyTint: .clear
            )
        case .subagentRunning:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x252046, alpha: 0.54)) : Color(NSColor(hex: 0xEDE9FE, alpha: 0.78)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x201C3D, alpha: 0.72)) : Color(NSColor(hex: 0xF1EEFE, alpha: 0.88)),
                border: isDark ? Color(NSColor(hex: 0x8F84FF, alpha: 0.42)) : Color(NSColor(hex: 0x6D5CE7, alpha: 0.34)),
                headerFill: isDark ? Color(NSColor(hex: 0x8F84FF, alpha: 0.10)) : Color(NSColor(hex: 0x6D5CE7, alpha: 0.08)),
                innerBodyTint: .clear
            )
        case .subagent:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x1E2136, alpha: 0.48)) : Color(NSColor(hex: 0xF0F1FE, alpha: 0.76)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1B1E30, alpha: 0.68)) : Color(NSColor(hex: 0xF3F4FE, alpha: 0.86)),
                border: isDark ? Color(NSColor(hex: 0x7A88E8, alpha: 0.28)) : Color(NSColor(hex: 0x5B6CE1, alpha: 0.24)),
                headerFill: isDark ? Color(NSColor(hex: 0x7A88E8, alpha: 0.08)) : Color(NSColor(hex: 0x5B6CE1, alpha: 0.06)),
                innerBodyTint: .clear
            )
        case .trace:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x1C1E26, alpha: 0.38)) : Color(NSColor(hex: 0xF2F4F8, alpha: 0.68)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1A1C23, alpha: 0.58)) : Color(NSColor(hex: 0xF3F5F9, alpha: 0.82)),
                border: isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.08),
                headerFill: Color.clear,
                innerBodyTint: .clear
            )
        case .statusNote:
            return Appearance(
                tint: isDark ? Color(NSColor(hex: 0x20232C, alpha: 0.42)) : Color(NSColor(hex: 0xF3F5F8, alpha: 0.72)),
                fallbackFill: isDark ? Color(NSColor(hex: 0x1D2028, alpha: 0.62)) : Color(NSColor(hex: 0xF4F6F9, alpha: 0.82)),
                border: isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.08),
                headerFill: Color.clear,
                innerBodyTint: .clear
            )
        }
    }
}

/// Nested inner well styles used inside glass cards (tool inputs, outputs, thinking body, nested rows).
enum AlmaGlassWellRole: CaseIterable, Sendable {
    case toolRow
    case toolRunningRow
    case toolErrorRow
    case toolInput
    case toolOutput
    case toolErrorOutput
    case thinkingBody
    case codeWell
    case selectedOption

    func colors(isDark: Bool) -> (fill: Color, border: Color, usesMaterial: Bool) {
        switch self {
        case .toolRow:
            return (
                fill: isDark ? Color.white.opacity(0.055) : Color.white.opacity(0.50),
                border: isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08),
                usesMaterial: false
            )
        case .toolRunningRow:
            return (
                fill: isDark ? Color(NSColor(hex: 0xF5B82E, alpha: 0.075)) : Color(NSColor(hex: 0xEAB308, alpha: 0.065)),
                border: Color.orange.opacity(isDark ? 0.26 : 0.22),
                usesMaterial: false
            )
        case .toolErrorRow:
            return (
                fill: Color.difRemoved.opacity(isDark ? 0.085 : 0.065),
                border: Color.difRemoved.opacity(isDark ? 0.28 : 0.24),
                usesMaterial: false
            )
        case .toolInput:
            return (
                fill: isDark ? Color(NSColor(hex: 0x101622, alpha: 0.44)) : Color(NSColor(hex: 0xE9EEF7, alpha: 0.72)),
                border: isDark ? Color(NSColor(hex: 0x7A9AD0, alpha: 0.18)) : Color(NSColor(hex: 0x4A6FA5, alpha: 0.16)),
                usesMaterial: false
            )
        case .toolOutput:
            return (
                fill: isDark ? Color(NSColor(hex: 0x0F1E1C, alpha: 0.44)) : Color(NSColor(hex: 0xEBF7F2, alpha: 0.76)),
                border: isDark ? Color(NSColor(hex: 0x4EB994, alpha: 0.22)) : Color(NSColor(hex: 0x2F9A6E, alpha: 0.18)),
                usesMaterial: false
            )
        case .toolErrorOutput:
            return (
                fill: isDark ? Color(NSColor(hex: 0x2C1419, alpha: 0.48)) : Color(NSColor(hex: 0xFDECEF, alpha: 0.78)),
                border: Color.difRemoved.opacity(isDark ? 0.34 : 0.28),
                usesMaterial: false
            )
        case .thinkingBody:
            return (
                fill: Color.difChip.opacity(0.5),
                border: Color.difHairline,
                usesMaterial: false
            )
        case .codeWell:
            return (
                fill: isDark ? Color.black.opacity(0.28) : Color.black.opacity(0.05),
                border: isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08),
                usesMaterial: false
            )
        case .selectedOption:
            return (
                fill: Color.difSelection.opacity(isDark ? 0.56 : 0.72),
                border: Color.difAccent.opacity(0.55),
                usesMaterial: false
            )
        }
    }
}

extension ToolCallStatus {
    /// Per-row background tint for tool panels so only the matching row reflects error/running/success status.
    func almaRowBackgroundTint(isDark: Bool) -> Color {
        switch self {
        case .outputError, .outputDenied, .permissionDenied:
            return Color.difRemoved.opacity(isDark ? 0.085 : 0.065)
        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested:
            return isDark
                ? Color(NSColor(hex: 0xF5B82E, alpha: 0.075))
                : Color(NSColor(hex: 0xEAB308, alpha: 0.065))
        case .outputAvailable, .approvalResponded, .cancelled:
            return .clear
        }
    }

    /// Leading edge accent color for uncollapsed tool panel rows so status highlights stay scoped to the matching row.
    var almaRowAccentEdgeColor: Color? {
        switch self {
        case .outputError, .outputDenied, .permissionDenied:
            return Color.difRemoved.opacity(0.78)
        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested:
            return Color.orange.opacity(0.78)
        case .outputAvailable, .approvalResponded, .cancelled:
            return nil
        }
    }

    var almaWellRole: AlmaGlassWellRole {
        switch self {
        case .outputError, .outputDenied, .permissionDenied:
            return .toolErrorRow
        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested:
            return .toolRunningRow
        case .outputAvailable, .approvalResponded, .cancelled:
            return .toolRow
        }
    }
}

/// Lightweight AppKit scroll probe for nested 220pt streaming wells (thinking / tool output) that yields
/// auto-scroll immediately when the user scrolls upward and only re-arms when scrolled back to the bottom.
struct AlmaEmbeddedScrollUserGuard: NSViewRepresentable {
    @Binding var isFollowingBottom: Bool

    @MainActor
    final class Coordinator {
        var isFollowingBottom: Binding<Bool>
        weak var scrollView: NSScrollView?
        var isUserLiveScrolling = false
        nonisolated(unsafe) var liveStartObserver: NSObjectProtocol?
        nonisolated(unsafe) var liveEndObserver: NSObjectProtocol?
        nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
        nonisolated(unsafe) var wheelMonitor: Any?

        init(isFollowingBottom: Binding<Bool>) {
            self.isFollowingBottom = isFollowingBottom
        }

        private final class MonitorCleanupBox: @unchecked Sendable {
            let monitor: Any
            init(_ monitor: Any) { self.monitor = monitor }
            func remove() { NSEvent.removeMonitor(monitor) }
        }

        deinit {
            if let obs = liveStartObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = liveEndObserver { NotificationCenter.default.removeObserver(obs) }
            if let obs = boundsObserver { NotificationCenter.default.removeObserver(obs) }
            if let monitor = wheelMonitor {
                let box = MonitorCleanupBox(monitor)
                if Thread.isMainThread {
                    box.remove()
                } else {
                    DispatchQueue.main.async { box.remove() }
                }
            }
        }

        func detach() {
            if let obs = liveStartObserver { NotificationCenter.default.removeObserver(obs); liveStartObserver = nil }
            if let obs = liveEndObserver { NotificationCenter.default.removeObserver(obs); liveEndObserver = nil }
            if let obs = boundsObserver { NotificationCenter.default.removeObserver(obs); boundsObserver = nil }
            if let monitor = wheelMonitor { NSEvent.removeMonitor(monitor); wheelMonitor = nil }
            scrollView = nil
            isUserLiveScrolling = false
        }

        func attachIfNeeded(to candidate: NSScrollView?) {
            guard let candidate, candidate !== scrollView else { return }
            detach()
            scrollView = candidate
            let clipView = candidate.contentView
            clipView.postsBoundsChangedNotifications = true
            liveStartObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: candidate,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.isUserLiveScrolling = true }
            }
            liveEndObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: candidate,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isUserLiveScrolling = false
                    self.syncBottomState(userInitiated: true)
                }
            }
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isUserLiveScrolling else { return }
                    self.syncBottomState(userInitiated: true)
                }
            }
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
                guard let self,
                      let sv = self.scrollView,
                      !sv.isHiddenOrHasHiddenAncestor,
                      let window = sv.window,
                      event.window === window else { return event }
                let pt = sv.convert(event.locationInWindow, from: nil)
                if sv.bounds.contains(pt) {
                    let isDirectScroll = (event.momentumPhase == [])
                    if isDirectScroll && (event.scrollingDeltaY > 0.05 || (!event.hasPreciseScrollingDeltas && event.deltaY > 0.01)) {
                        if self.isFollowingBottom.wrappedValue {
                            self.isFollowingBottom.wrappedValue = false
                        }
                    } else if isDirectScroll && (event.scrollingDeltaY < -0.05 || (!event.hasPreciseScrollingDeltas && event.deltaY < -0.01)) {
                        DispatchQueue.main.async { [weak self] in
                            self?.syncBottomState(userInitiated: true)
                        }
                    }
                }
                return event
            }
        }

        private func syncBottomState(userInitiated: Bool) {
            guard userInitiated, let sv = scrollView, let docView = sv.documentView else { return }
            let clipView = sv.contentView
            let docBounds = docView.bounds
            let targetY = docView.isFlipped
                ? max(docBounds.minY - clipView.contentInsets.top, docBounds.maxY + clipView.contentInsets.bottom - clipView.bounds.height)
                : docBounds.minY - clipView.contentInsets.bottom
            let dist = docView.isFlipped ? (targetY - clipView.bounds.origin.y) : (clipView.bounds.origin.y - targetY)
            if dist <= 6.0 {
                if !isFollowingBottom.wrappedValue {
                    isFollowingBottom.wrappedValue = true
                }
            } else if isFollowingBottom.wrappedValue {
                isFollowingBottom.wrappedValue = false
            }
        }
    }

    final class ProbeView: NSView {
        weak var coordinator: Coordinator?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attachIfNeeded(to: enclosingScrollView)
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            coordinator?.attachIfNeeded(to: enclosingScrollView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isFollowingBottom: $isFollowingBottom)
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        context.coordinator.isFollowingBottom = $isFollowingBottom
        context.coordinator.attachIfNeeded(to: nsView.enclosingScrollView)
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

private struct AlmaGlassPanelModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    @Environment(\.almaLiquidGlassEnabled) private var liquidGlassEnabled
    let role: AlmaGlassPanelRole
    let shape: S
    var borderOverride: Color? = nil

    func body(content: Content) -> some View {
        let shouldUseFlat = useFlatSurface
            && role != .table
            && role != .mermaid
            && role != .subagent
            && role != .subagentRunning
        if shouldUseFlat {
            let border = borderOverride ?? Color.difHairline
            content
                .background(shape.fill(Color.difPanel))
                .clipShape(shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.75))
        } else {
            let dark = colorScheme == .dark
            let spec = role.appearance(isDark: dark)
            let border = borderOverride ?? spec.border
            let borderStroke = shape.strokeBorder(
                LinearGradient(
                    colors: [border, border.opacity(0.40)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.85
            )

            if #available(macOS 26.0, *), liquidGlassEnabled, !isSnapshotRender {
                content
                    .clipShape(shape)
                    .glassEffect(.regular.tint(spec.tint), in: shape)
                    .overlay(borderStroke)
            } else {
                content
                    .background(shape.fill(spec.fallbackFill))
                    .clipShape(shape)
                    .overlay(borderStroke)
                    .shadow(color: Color.black.opacity(dark ? 0.16 : 0.05), radius: 4, y: 1.5)
            }
        }
    }
}

private struct AlmaGlassWellModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    @Environment(\.almaLiquidGlassEnabled) private var liquidGlassEnabled
    let role: AlmaGlassWellRole
    let shape: S
    var borderOverride: Color? = nil

    func body(content: Content) -> some View {
        if useFlatSurface {
            let border = borderOverride ?? Color.difHairline
            content
                .background(shape.fill(Color.difWindow.opacity(0.65)))
                .clipShape(shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.75))
        } else {
            let dark = colorScheme == .dark
            let spec = role.colors(isDark: dark)
            let border = borderOverride ?? spec.border
            content
                .background {
                    if spec.usesMaterial && liquidGlassEnabled && !isSnapshotRender {
                        shape
                            .fill(.ultraThinMaterial)
                            .overlay(shape.fill(spec.fill))
                    } else {
                        shape.fill(spec.fill)
                    }
                }
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [border, border.opacity(0.45)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
                )
        }
    }
}

private struct AlmaGlassChipModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    let tint: Color?
    let shape: S

    func body(content: Content) -> some View {
        if useFlatSurface {
            let fill = tint?.opacity(0.12) ?? Color.difChip
            let rim = tint?.opacity(0.28) ?? Color.difHairline
            content
                .background(shape.fill(fill))
                .overlay(shape.strokeBorder(rim, lineWidth: 0.7))
        } else {
            let dark = colorScheme == .dark
            let baseFill = tint?.opacity(dark ? 0.18 : 0.14)
                ?? (dark ? Color.white.opacity(0.08) : Color.white.opacity(0.62))
            let rim = tint?.opacity(dark ? 0.36 : 0.28)
                ?? (dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09))
            content
                .background(shape.fill(baseFill))
                .overlay(shape.strokeBorder(rim, lineWidth: 0.7))
        }
    }
}

extension View {
    func almaGlassPanel(
        _ role: AlmaGlassPanelRole,
        cornerRadius: CGFloat = 10,
        borderOverride: Color? = nil
    ) -> some View {
        modifier(AlmaGlassPanelModifier(
            role: role,
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            borderOverride: borderOverride
        ))
    }

    func almaGlassPanel<S: InsettableShape>(
        _ role: AlmaGlassPanelRole,
        customShape: S,
        borderOverride: Color? = nil
    ) -> some View {
        modifier(AlmaGlassPanelModifier(role: role, shape: customShape, borderOverride: borderOverride))
    }

    func almaGlassWell(
        _ role: AlmaGlassWellRole,
        cornerRadius: CGFloat = 7,
        borderOverride: Color? = nil
    ) -> some View {
        modifier(AlmaGlassWellModifier(
            role: role,
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            borderOverride: borderOverride
        ))
    }

    func almaGlassChip(tint: Color? = nil) -> some View {
        modifier(AlmaGlassChipModifier(tint: tint, shape: Capsule()))
    }

    func almaGlassChip(tint: Color? = nil, cornerRadius: CGFloat) -> some View {
        modifier(AlmaGlassChipModifier(
            tint: tint,
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ))
    }
}

// MARK: - Alma Motion Curves, Collapsible Helpers & User Entry Animation

extension Animation {
    /// Alma `cubic-bezier(0.22, 1, 0.36, 1)` ease-out curve for crisp message float-in and collapse settle.
    static func almaEaseOut(duration: Double = 0.22) -> Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: duration)
    }

    /// Damped ease-in-out spring with smooth acceleration, deceleration, and gentle viscous damping
    /// shared across automatic post-reply collapses and manual tool/thinking disclosures.
    static var almaDisclosureSpring: Animation {
        .spring(response: 0.36, dampingFraction: 0.88, blendDuration: 0.08)
    }
}

/// Shared rotating disclosure chevron matched to `AlmaCollapsibleContent`.
struct AlmaCollapsibleChevron: View {
    let isExpanded: Bool
    var size: CGFloat = 9

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.ui(size: size, weight: .bold))
            .foregroundStyle(Color.difText3)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(.almaDisclosureSpring, value: isExpanded)
    }
}

/// Shared clipped vertical collapse/expand container interpolating real measured height (`0 <-> H`)
/// with explicit numeric start-height locking so SwiftUI never drops frames on `nil <-> 0` transitions.
struct AlmaCollapsibleContent<Content: View>: View {
    private static var heightAnimation: Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: 0.20)
    }
    private static var opacityAnimation: Animation {
        .timingCurve(0.25, 0.1, 0.25, 1.0, duration: 0.14)
    }

    let isExpanded: Bool
    var fillWidth: Bool = true
    var onFirstHeightMeasured: ((CGFloat) -> Void)? = nil
    @ViewBuilder let content: () -> Content

    @State private var shouldRender: Bool
    @State private var usesExplicitHeight: Bool
    @State private var revealProgress: CGFloat
    @State private var opacityProgress: Double
    @State private var measuredHeight: CGFloat = 0
    @State private var didNotifyFirstHeight = false
    @State private var transitionGeneration: Int = 0

    init(
        isExpanded: Bool,
        fillWidth: Bool = true,
        onFirstHeightMeasured: ((CGFloat) -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.fillWidth = fillWidth
        self.onFirstHeightMeasured = onFirstHeightMeasured
        self.content = content
        _shouldRender = State(initialValue: isExpanded)
        _usesExplicitHeight = State(initialValue: !isExpanded)
        _revealProgress = State(initialValue: isExpanded ? 1 : 0)
        _opacityProgress = State(initialValue: isExpanded ? 1 : 0)
    }

    var body: some View {
        let targetHeight: CGFloat? = usesExplicitHeight ? max(0, measuredHeight * revealProgress) : nil
        let liftOffsetY: CGFloat = usesExplicitHeight ? (-2.0 * (1.0 - revealProgress)) : 0

        VStack(alignment: .leading, spacing: 0) {
            if shouldRender {
                content()
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        if newHeight > 0, abs(measuredHeight - newHeight) > 0.5 {
                            measuredHeight = newHeight
                        }
                        if newHeight > 0, !didNotifyFirstHeight {
                            didNotifyFirstHeight = true
                            onFirstHeightMeasured?(newHeight)
                        }
                    }
                    .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
                    .offset(y: liftOffsetY)
            }
        }
        .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
        .frame(height: targetHeight, alignment: .top)
        .opacity(shouldRender ? opacityProgress : 0)
        .geometryGroup()
        .clipped()
        .onChange(of: isExpanded) { _, expand in
            transitionGeneration &+= 1
            let gen = transitionGeneration
            if expand {
                shouldRender = true
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    revealProgress = 1
                    opacityProgress = 1
                    usesExplicitHeight = false
                } else if measuredHeight > 0 {
                    usesExplicitHeight = true
                    withAnimation(Self.opacityAnimation) {
                        opacityProgress = 1
                    }
                    withAnimation(Self.heightAnimation, completionCriteria: .removed) {
                        revealProgress = 1
                    } completion: {
                        if isExpanded, transitionGeneration == gen {
                            usesExplicitHeight = false
                        }
                    }
                } else {
                    usesExplicitHeight = true
                    Task { @MainActor in
                        await Task.yield()
                        guard isExpanded, transitionGeneration == gen else { return }
                        withAnimation(Self.opacityAnimation) {
                            opacityProgress = 1
                        }
                        withAnimation(Self.heightAnimation, completionCriteria: .removed) {
                            revealProgress = 1
                        } completion: {
                            if isExpanded, transitionGeneration == gen {
                                usesExplicitHeight = false
                            }
                        }
                    }
                }
            } else {
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    usesExplicitHeight = true
                    revealProgress = 0
                    opacityProgress = 0
                    shouldRender = false
                } else {
                    // Frame 1: lock height from `nil` to concrete `measuredHeight * 1.0` without animation
                    // so SwiftUI has an exact numeric origin before interpolating smoothly down to 0.
                    usesExplicitHeight = true
                    revealProgress = 1
                    Task { @MainActor in
                        await Task.yield()
                        guard !isExpanded, transitionGeneration == gen else { return }
                        withAnimation(Self.opacityAnimation) {
                            opacityProgress = 0
                        }
                        withAnimation(Self.heightAnimation, completionCriteria: .removed) {
                            revealProgress = 0
                        } completion: {
                            if !isExpanded, transitionGeneration == gen {
                                shouldRender = false
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Lightweight entrance reveal for newly inserted streaming cards.
/// Streaming text/thinking growth and inner `AlmaCollapsibleContent` disclosures are intentionally left
/// unconstrained so outer `TimelineDampedScroller` and inner collapse animations never fight a second height spring.
struct AlmaStreamingCardReveal<Content: View>: View {
    nonisolated static var usesLiveHeightLockingSpring: Bool { false }

    let animateInsertion: Bool
    var isActiveStreaming: Bool = false
    var animateStreamingHeight: Bool? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var revealOpacity: Double
    @State private var revealScale: CGFloat
    @State private var revealOffsetY: CGFloat
    @State private var hasTriggered = false

    init(
        animateInsertion: Bool,
        isActiveStreaming: Bool = false,
        animateStreamingHeight: Bool? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.animateInsertion = animateInsertion
        self.isActiveStreaming = isActiveStreaming
        self.animateStreamingHeight = animateStreamingHeight
        self.content = content
        _revealOpacity = State(initialValue: animateInsertion ? 0 : 1)
        _revealScale = State(initialValue: animateInsertion ? 0.988 : 1)
        _revealOffsetY = State(initialValue: animateInsertion ? 4 : 0)
    }

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(revealOpacity)
            .scaleEffect(revealScale, anchor: .top)
            .offset(y: revealOffsetY)
            .onAppear {
                guard animateInsertion, !hasTriggered else { return }
                hasTriggered = true
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || animationsPaused {
                    revealOpacity = 1
                    revealScale = 1
                    revealOffsetY = 0
                } else {
                    withAnimation(.almaEaseOut(duration: 0.2)) {
                        revealOpacity = 1
                        revealScale = 1
                        revealOffsetY = 0
                    }
                }
            }
    }
}

/// Reproduces Alma's `userMessageFloatIn` overshoot (+16pt -> -3pt -> 0) and `userMessageSheen` sweep on newly sent messages.
struct AlmaUserMessageEntryModifier<S: Shape & Sendable>: ViewModifier {
    let shouldAnimate: Bool
    let bubbleShape: S
    var useExteriorShadow: Bool = true

    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    @State private var phase: Int
    @State private var sheenProgress: CGFloat

    init(shouldAnimate: Bool, bubbleShape: S, useExteriorShadow: Bool = true) {
        self.shouldAnimate = shouldAnimate
        self.bubbleShape = bubbleShape
        self.useExteriorShadow = useExteriorShadow
        _phase = State(initialValue: shouldAnimate ? 0 : 2)
        _sheenProgress = State(initialValue: shouldAnimate ? -1.2 : 1.5)
    }

    func body(content: Content) -> some View {
        let yOffset: CGFloat = switch phase {
        case 0: useFlatSurface ? 22 : 16
        case 1: useFlatSurface ? 0 : -3
        default: 0
        }
        let scale: CGFloat = switch phase {
        case 0: useFlatSurface ? 0.97 : 0.95
        case 1: useFlatSurface ? 1.0 : 1.015
        default: 1.0
        }
        let shadowAlpha: Double = switch phase {
        case 0: 0.16
        case 1: useFlatSurface ? 0 : 0.08
        default: 0
        }

        content
            .overlay {
                if !useFlatSurface && sheenProgress < 1.35 {
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(0.32), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: max(44, geo.size.width * 0.42), height: geo.size.height * 1.6)
                        .rotationEffect(.degrees(-12))
                        .offset(x: sheenProgress * geo.size.width, y: -geo.size.height * 0.25)
                        .allowsHitTesting(false)
                    }
                    .clipShape(bubbleShape)
                    .allowsHitTesting(false)
                }
            }
            .glassExteriorShadow(
                in: bubbleShape,
                color: Color.black.opacity(shadowAlpha),
                radius: 14,
                y: 8,
                isVisible: useExteriorShadow && shadowAlpha > 0
            )
            .scaleEffect(scale, anchor: .bottomTrailing)
            .offset(y: yOffset)
            .opacity(phase == 0 ? 0.02 : 1)
            .onAppear {
                guard shouldAnimate, phase == 0 else { return }
                if useFlatSurface {
                    withAnimation(.timingCurve(0.32, 0.72, 0, 1, duration: 0.44)) {
                        phase = 2
                    }
                    return
                }
                withAnimation(.almaEaseOut(duration: 0.28)) {
                    phase = 1
                }
                withAnimation(.easeOut(duration: 0.78).delay(0.08)) {
                    sheenProgress = 1.45
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(270))
                    withAnimation(.easeOut(duration: 0.18)) {
                        phase = 2
                    }
                }
            }
    }
}

// MARK: - Shared Indicators, Morphing Dot Matrix & Formatting

/// Semantic animation shapes for Alma's dot-matrix indicator across agent execution states.
enum AlmaDotIndicatorPhase: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Dotted ring chase used while following the thread or streaming plain output.
    case circleOrbit
    /// 3D Fibonacci particle sphere used while reasoning / thinking.
    case particleSphere
    /// Morphing & rotating dotted triangle used while running tools or coordinating subagents.
    case triangleMorph
    /// Morphing polygon used while initially analyzing an empty waiting turn.
    case analyzingMorph

    /// Unified 3D particle orb state matching the web timeline's procedural particle orb engine.
    var orbState: AlmaOrbState {
        switch self {
        case .circleOrbit: return .working
        case .particleSphere: return .solving
        case .triangleMorph: return .working
        case .analyzingMorph: return .shaping
        }
    }

    /// Resolves the indicator shape from the active state of a thread.
    static func resolve(for thread: AgentThreadRecord) -> AlmaDotIndicatorPhase {
        guard let activeTurn = thread.turns.last(where: { $0.status.isActive }) ?? thread.turns.last else {
            return thread.isRunning ? .analyzingMorph : .circleOrbit
        }
        if !activeTurn.status.isActive && thread.isRunning {
            return .circleOrbit
        }
        return resolve(for: activeTurn)
    }

    /// Resolves the indicator shape from an individual turn's live items and streams.
    static func resolve(for turn: AgentTurnRecord) -> AlmaDotIndicatorPhase {
        guard turn.status.isActive else { return .circleOrbit }

        var hasStructuredThinking = false
        for item in turn.items.reversed() {
            switch item.kind {
            case let .subagent(_, _, _, _, _, status, _, _, _, _, _, _, _):
                if status.isActive { return .triangleMorph }
            case let .toolCall(_, _, _, _, _, status, _, _):
                if status == .inputStreaming || status == .inputAvailable {
                    return .triangleMorph
                }
            case let .thinking(_, isStreaming, _):
                hasStructuredThinking = true
                if isStreaming { return .particleSphere }
            default:
                break
            }
        }

        let hasMarkdownStream = !turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || turn.items.contains {
                if case .markdown = $0.kind { return true }
                return false
            }
        let hasFallbackThinking = !hasStructuredThinking
            && !turn.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasFallbackThinking && !hasMarkdownStream {
            return .particleSphere
        }
        if turn.items.isEmpty && !hasMarkdownStream && !hasFallbackThinking {
            return .analyzingMorph
        }
        return .circleOrbit
    }
}

/// Pure, deterministic dot-matrix geometry generator supporting smooth morphing between Alma phases.
enum AlmaDotMatrixLayout {
    struct DotSample: Equatable, Sendable {
        var x: Double
        var y: Double
        var radiusScale: Double
        var opacity: Double
    }

    static let dotCount = 18

    private static let spherePoints: [(x: Double, y: Double, z: Double)] = {
        let count = dotCount
        let goldenAngle = Double.pi * (3.0 - sqrt(5.0))
        return (0..<count).map { idx in
            let y = 1.0 - (Double(idx) / Double(max(1, count - 1))) * 2.0
            let radius = sqrt(max(0.0, 1.0 - y * y))
            let theta = goldenAngle * Double(idx)
            let x = cos(theta) * radius
            let z = sin(theta) * radius
            return (x, y, z)
        }
    }()

    /// Evaluates all dot samples for `to` phase, smoothly interpolating from `from` when `morphProgress < 1`.
    static func samples(
        from: AlmaDotIndicatorPhase,
        to: AlmaDotIndicatorPhase,
        morphProgress: Double,
        time: TimeInterval
    ) -> [DotSample] {
        let clamped = max(0.0, min(1.0, morphProgress))
        if from == to || clamped >= 0.999 {
            return (0..<dotCount).map { sample(index: $0, phase: to, time: time) }
        }
        let eased = clamped * clamped * (3.0 - 2.0 * clamped)
        return (0..<dotCount).map { idx in
            let a = sample(index: idx, phase: from, time: time)
            let b = sample(index: idx, phase: to, time: time)
            return DotSample(
                x: a.x + (b.x - a.x) * eased,
                y: a.y + (b.y - a.y) * eased,
                radiusScale: a.radiusScale + (b.radiusScale - a.radiusScale) * eased,
                opacity: a.opacity + (b.opacity - a.opacity) * eased
            )
        }
    }

    static func sample(index: Int, phase: AlmaDotIndicatorPhase, time: TimeInterval) -> DotSample {
        let i = ((index % dotCount) + dotCount) % dotCount
        switch phase {
        case .circleOrbit:
            let fraction = Double(i) / Double(dotCount)
            let angle = fraction * (.pi * 2.0) - .pi * 0.5
            let wave = 0.5 + 0.5 * cos(angle - time * 3.8)
            let radius = 0.80 + 0.08 * wave
            return DotSample(
                x: cos(angle) * radius,
                y: sin(angle) * radius,
                radiusScale: 0.52 + 0.78 * pow(wave, 1.5),
                opacity: 0.24 + 0.76 * pow(wave, 1.35)
            )

        case .particleSphere:
            let base = spherePoints[i]
            let yaw = time * 0.92
            let pitch = 0.44 + 0.34 * sin(time * 0.62)

            let cosY = cos(yaw), sinY = sin(yaw)
            let x1 = base.x * cosY + base.z * sinY
            let z1 = -base.x * sinY + base.z * cosY

            let cosP = cos(pitch), sinP = sin(pitch)
            let y2 = base.y * cosP - z1 * sinP
            let z2 = base.y * sinP + z1 * cosP

            let breath = 0.84 + 0.14 * sin(time * 2.3 + Double(i) * 1.41)
            let depth = max(0.0, min(1.0, (z2 + 1.0) * 0.5))
            return DotSample(
                x: x1 * 0.88 * breath,
                y: y2 * 0.88 * breath,
                radiusScale: 0.42 + 0.96 * depth,
                opacity: 0.16 + 0.84 * depth
            )

        case .triangleMorph:
            // 18 dots distributed evenly along 3 edges of an equilateral triangle with morphing inversion & edge chase.
            let perEdge = dotCount / 3
            let edge = i / perEdge
            let localT = Double(i % perEdge) / Double(perEdge)

            let morph = 0.5 - 0.5 * cos(time * 1.85)
            let rotation = time * 0.72 + morph * (.pi / 3.0)
            let triRadius = 0.90 - 0.08 * sin(time * 2.4)

            let v0Angle = -Double.pi * 0.5 + Double(edge) * (2.0 * .pi / 3.0) + rotation
            let v1Angle = -Double.pi * 0.5 + Double((edge + 1) % 3) * (2.0 * .pi / 3.0) + rotation

            let ax = cos(v0Angle) * triRadius, ay = sin(v0Angle) * triRadius
            let bx = cos(v1Angle) * triRadius, by = sin(v1Angle) * triRadius

            // Gentle outward bow at edge midpoint during morph peak so the triangle visibly breathes.
            let midAngle = (v0Angle + v1Angle) * 0.5
            let bow = 0.14 * morph * sin(localT * .pi)
            let px = ax + (bx - ax) * localT + cos(midAngle) * bow
            let py = ay + (by - ay) * localT + sin(midAngle) * bow

            let perimeterPhase = Double(i) / Double(dotCount)
            let chase = pow(0.5 + 0.5 * cos((perimeterPhase - time * 0.75) * .pi * 2.0), 2.0)
            let isVertex = (i % perEdge == 0)
            return DotSample(
                x: px,
                y: py,
                radiusScale: (isVertex ? 0.78 : 0.54) + 0.68 * chase,
                opacity: 0.28 + 0.72 * chase
            )

        case .analyzingMorph:
            let perEdge = max(1, dotCount / 3)
            let fraction = Double(i) / Double(dotCount)
            let circleAngle = fraction * (.pi * 2.0) - .pi * 0.5
            let cx = cos(circleAngle) * 0.82
            let cy = sin(circleAngle) * 0.82

            let edge = min(2, i / perEdge)
            let localT = Double(i % perEdge) / Double(perEdge)
            let v0Angle = -Double.pi * 0.5 + Double(edge) * (2.0 * .pi / 3.0)
            let v1Angle = -Double.pi * 0.5 + Double((edge + 1) % 3) * (2.0 * .pi / 3.0)
            let tx = (cos(v0Angle) + (cos(v1Angle) - cos(v0Angle)) * localT) * 0.86
            let ty = (sin(v0Angle) + (sin(v1Angle) - sin(v0Angle)) * localT) * 0.86

            let morph = 0.5 - 0.5 * cos(time * 2.1)
            let wave = 0.5 + 0.5 * cos(circleAngle - time * 3.2)
            return DotSample(
                x: cx + (tx - cx) * morph,
                y: cy + (ty - cy) * morph,
                radiusScale: 0.55 + 0.65 * pow(wave, 1.4),
                opacity: 0.28 + 0.72 * pow(wave, 1.3)
            )
        }
    }
}

private struct AlmaAnimationsPausedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    /// Signals descendant dot-matrix indicators, shimmers, flow borders, and live elapsed timers to pause.
    var almaAnimationsPaused: Bool {
        get { self[AlmaAnimationsPausedKey.self] }
        set { self[AlmaAnimationsPausedKey.self] = newValue }
    }
}

extension Notification.Name {
    static let difWindowGlassAppearanceDidChange = Notification.Name("dif.windowGlassAppearanceDidChange")
}

/// Pure visibility helper shared by `AlmaHostVisibilityProbe` and unit tests.
enum AlmaHostVisibilityPolicy: Sendable {
    static func isHostVisible(
        appIsRunning: Bool,
        appIsActive: Bool,
        appIsHidden: Bool,
        viewIsHiddenOrHasHiddenAncestor: Bool,
        hasWindow: Bool,
        hasBeenAttachedToWindow: Bool,
        windowIsVisible: Bool,
        pauseWhenAppInactive: Bool = true
    ) -> Bool {
        let appActive = !pauseWhenAppInactive || !appIsRunning || appIsActive
        if hasWindow {
            return !appIsHidden && appActive && !viewIsHiddenOrHasHiddenAncestor && windowIsVisible
        } else if hasBeenAttachedToWindow {
            return false
        } else {
            return !appIsHidden && appActive && !viewIsHiddenOrHasHiddenAncestor
        }
    }
}

/// Zero-size AppKit probe detecting ancestor `isHidden = true` (pooled inactive timeline hosts),
/// window detachment, window occlusion, and app deactivation so hidden/background views stop
/// 25–60fps animations and 1Hz timers immediately.
private struct AlmaHostVisibilityProbe: NSViewRepresentable {
    let onVisibilityChange: (Bool) -> Void

    final class SensorView: NSView {
        var onVisibilityChange: ((Bool) -> Void)?
        private var lastReportedVisible: Bool?
        private var hasBeenAttachedToWindow = false
        private var isDismantled = false
        private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?
        private nonisolated(unsafe) var appHideObserver: NSObjectProtocol?
        private nonisolated(unsafe) var appUnhideObserver: NSObjectProtocol?
        private nonisolated(unsafe) var appBecomeActiveObserver: NSObjectProtocol?
        private nonisolated(unsafe) var appResignActiveObserver: NSObjectProtocol?
        private nonisolated(unsafe) var glassAppearanceObserver: NSObjectProtocol?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func markDismantled() {
            isDismantled = true
            onVisibilityChange = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !isDismantled else { return }
            installOcclusionObserver(for: window)
            installAppVisibilityObserversIfNeeded()
            if window != nil {
                hasBeenAttachedToWindow = true
            }
            reportVisibilityIfNeeded()
        }

        override func viewDidHide() {
            super.viewDidHide()
            guard !isDismantled else { return }
            reportVisibilityIfNeeded()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            guard !isDismantled else { return }
            reportVisibilityIfNeeded()
        }

        private func installAppVisibilityObserversIfNeeded() {
            if appHideObserver == nil {
                appHideObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didHideNotification,
                    object: NSApp,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reportVisibilityIfNeeded()
                    }
                }
            }
            if appUnhideObserver == nil {
                appUnhideObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didUnhideNotification,
                    object: NSApp,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reportVisibilityIfNeeded()
                    }
                }
            }
            if appBecomeActiveObserver == nil {
                appBecomeActiveObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didBecomeActiveNotification,
                    object: NSApp,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reportVisibilityIfNeeded()
                    }
                }
            }
            if appResignActiveObserver == nil {
                appResignActiveObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didResignActiveNotification,
                    object: NSApp,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reportVisibilityIfNeeded()
                    }
                }
            }
            if glassAppearanceObserver == nil {
                glassAppearanceObserver = NotificationCenter.default.addObserver(
                    forName: .difWindowGlassAppearanceDidChange,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reportVisibilityIfNeeded()
                    }
                }
            }
        }

        private func installOcclusionObserver(for targetWindow: NSWindow?) {
            if let existing = occlusionObserver {
                NotificationCenter.default.removeObserver(existing)
                occlusionObserver = nil
            }
            guard let targetWindow else { return }
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: targetWindow,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reportVisibilityIfNeeded()
                }
            }
        }

        func reportVisibilityIfNeeded() {
            guard !isDismantled else { return }
            let windowVisible: Bool
            if let window {
                windowVisible = NSApp.isRunning
                    ? window.occlusionState.contains(.visible)
                    : !window.isMiniaturized
            } else {
                windowVisible = false
            }
            let keepGlassActive = (window as? TitlebarWindow)?.keepActiveGlassAppearance
                ?? (Settings.shared.panelLiquidGlass && Settings.shared.keepGlassWhenInactive)
            let visible = AlmaHostVisibilityPolicy.isHostVisible(
                appIsRunning: NSApp.isRunning,
                appIsActive: NSApp.isActive,
                appIsHidden: NSApp.isHidden,
                viewIsHiddenOrHasHiddenAncestor: isHiddenOrHasHiddenAncestor,
                hasWindow: window != nil,
                hasBeenAttachedToWindow: hasBeenAttachedToWindow,
                windowIsVisible: windowVisible,
                pauseWhenAppInactive: !keepGlassActive
            )
            guard lastReportedVisible != visible else { return }
            lastReportedVisible = visible
            let callback = onVisibilityChange
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                callback?(visible)
            }
        }

        deinit {
            if let existing = occlusionObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            if let existing = appHideObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            if let existing = appUnhideObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            if let existing = appBecomeActiveObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            if let existing = appResignActiveObserver {
                NotificationCenter.default.removeObserver(existing)
            }
            if let existing = glassAppearanceObserver {
                NotificationCenter.default.removeObserver(existing)
            }
        }
    }

    func makeNSView(context: Context) -> SensorView {
        let view = SensorView(frame: .zero)
        view.onVisibilityChange = onVisibilityChange
        return view
    }

    func updateNSView(_ nsView: SensorView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
        nsView.reportVisibilityIfNeeded()
    }

    static func dismantleNSView(_ nsView: SensorView, coordinator: ()) {
        nsView.markDismantled()
    }
}

extension View {
    func almaTrackAnimationVisibility(active: Bool, isVisible: Binding<Bool>) -> some View {
        // Keep the wrapped view's structural identity identical regardless of `active` so toggling
        // between active streaming and settled rest never remounts `Text` views or glitches layout.
        background {
            if active {
                AlmaHostVisibilityProbe { visible in
                    if isVisible.wrappedValue != visible {
                        isVisible.wrappedValue = visible
                    }
                }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
        }
        .onChange(of: active) { _, nowActive in
            if !nowActive && !isVisible.wrappedValue {
                isVisible.wrappedValue = true
            }
        }
    }
}

/// Morphing multi-dot Alma indicator supporting circle orbit, thinking particle sphere, and triangle morph.
struct AlmaWorkingDotGrid: View {
    var phase: AlmaDotIndicatorPhase = .circleOrbit
    var size: CGFloat = 13
    var tint: Color? = nil

    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var fromPhase: AlmaDotIndicatorPhase
    @State private var toPhase: AlmaDotIndicatorPhase
    @State private var phaseChangedAt: TimeInterval = 0
    @State private var isHostVisible: Bool = true

    init(
        phase: AlmaDotIndicatorPhase = .circleOrbit,
        size: CGFloat = 13,
        tint: Color? = nil
    ) {
        self.phase = phase
        self.size = size
        self.tint = tint
        _fromPhase = State(initialValue: phase)
        _toPhase = State(initialValue: phase)
    }

    private var resolvedTint: Color {
        tint ?? .difAccent
    }

    var body: some View {
        let _ = (fromPhase, toPhase, phaseChangedAt)
        AlmaParticleOrbView(
            state: phase.orbState,
            size: max(12, UI.s(size)),
            tint: resolvedTint
        )
        .frame(width: UI.s(size), height: UI.s(size))
        .onChange(of: phase) { oldValue, newValue in
            guard oldValue != newValue else { return }
            fromPhase = toPhase
            toPhase = newValue
            phaseChangedAt = Date.timeIntervalSinceReferenceDate
        }
    }
}

/// Reusable horizontal light-sweep shimmer overlay matching Alma's `shimmerTextSweep` keyframes.
/// Driven by `TimelineView` inside `if shouldAnimate` rather than `withAnimation(.repeatForever)` so
/// shimmer motion stops instantaneously on deactivation and can never leak a repeating SwiftUI
/// transaction animation onto sibling or newly inserted tool rows.
struct AlmaShimmerText: View {
    let text: String
    let isActive: Bool
    var font: Font = .ui(size: 11.5, weight: .medium)
    var activeColor: Color = .difText
    var inactiveColor: Color = .difText2
    var highlightColor: Color? = nil
    var lineLimit: Int? = nil
    var truncationMode: Text.TruncationMode = .tail

    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible: Bool = true

    private static let cycleDuration: TimeInterval = 1.65

    var body: some View {
        let shouldAnimate = isActive
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !isSnapshotRender
            && !animationsPaused
            && isHostVisible
        let baseColor = isActive
            ? (shouldAnimate ? activeColor.opacity(0.52) : activeColor)
            : inactiveColor
        let peakColor = highlightColor ?? activeColor

        Text(text)
            .font(font)
            .lineLimit(lineLimit)
            .truncationMode(truncationMode)
            .foregroundStyle(baseColor)
            .overlay {
                if shouldAnimate {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                        let raw = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: Self.cycleDuration) / Self.cycleDuration
                        let progress = CGFloat(raw < 0 ? raw + 1.0 : raw)
                        GeometryReader { geo in
                            let w = max(24, geo.size.width)
                            let bandW = max(56, w * 0.45)
                            let startX = -bandW
                            let endX = w + bandW * 0.25
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: peakColor, location: 0.42),
                                    .init(color: peakColor, location: 0.58),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: bandW, height: geo.size.height)
                            .offset(x: startX + (endX - startX) * progress)
                        }
                    }
                    .mask(
                        Text(text)
                            .font(font)
                            .lineLimit(lineLimit)
                            .truncationMode(truncationMode)
                    )
                    .allowsHitTesting(false)
                }
            }
            .almaTrackAnimationVisibility(active: isActive, isVisible: $isHostVisible)
    }
}

/// Visual state driving the flowing perimeter animation on Alma's composer wells.
enum AlmaComposerFlowState: Equatable, Sendable {
    case idle
    case focused
    case dropTargeted
    case running
    case waitingInput

    static func resolve(
        isRunning: Bool,
        pendingInputKind: AgentThreadPendingInputKind?,
        isFocused: Bool,
        isDropTargeted: Bool
    ) -> AlmaComposerFlowState {
        if isDropTargeted { return .dropTargeted }
        if pendingInputKind != nil { return .waitingInput }
        if isRunning { return .running }
        if isFocused { return .focused }
        return .idle
    }
}

/// Pure geometric helper mapping normalized perimeter arc-length progress `u` (`0..<1`)
/// to polar angles relative to the center of a rounded rectangle so flowing border highlights
/// glide at uniform linear speed around wide and compact composers alike.
enum AlmaComposerFlowPerimeter: Sendable {
    static func totalLength(size: CGSize, cornerRadius: CGFloat) -> Double {
        let w = max(1.0, Double(size.width))
        let h = max(1.0, Double(size.height))
        let r = max(0.0, min(Double(cornerRadius), min(w, h) * 0.5))
        let sw = max(0.0, w - 2.0 * r)
        let sh = max(0.0, h - 2.0 * r)
        let arc = 0.5 * Double.pi * r
        return 2.0 * sw + 2.0 * sh + 4.0 * arc
    }

    /// Returns the point relative to the rectangle's center `(0, 0)` at normalized clockwise
    /// arc-length progress `progress` (wrapped into `0..<1`, starting at the top edge after the top-left corner).
    static func pointRelativeToCenter(
        progress: Double,
        size: CGSize,
        cornerRadius: CGFloat
    ) -> CGPoint {
        let w = max(1.0, Double(size.width))
        let h = max(1.0, Double(size.height))
        let hw = w * 0.5
        let hh = h * 0.5
        let r = max(0.0, min(Double(cornerRadius), min(hw, hh)))
        let sw = max(0.0, w - 2.0 * r)
        let sh = max(0.0, h - 2.0 * r)
        let arc = 0.5 * Double.pi * r
        let total = 2.0 * sw + 2.0 * sh + 4.0 * arc
        guard total > 0 else { return .zero }

        let u = progress - floor(progress)
        let d = u * total

        let s1 = sw
        let s2 = s1 + arc
        let s3 = s2 + sh
        let s4 = s3 + arc
        let s5 = s4 + sw
        let s6 = s5 + arc
        let s7 = s6 + sh

        let x: Double
        let y: Double
        if d < s1 {
            x = (-hw + r) + d
            y = -hh
        } else if d < s2, r > 0 {
            let theta = -0.5 * Double.pi + (d - s1) / r
            x = (hw - r) + r * cos(theta)
            y = (-hh + r) + r * sin(theta)
        } else if d < s3 {
            x = hw
            y = (-hh + r) + (d - s2)
        } else if d < s4, r > 0 {
            let theta = (d - s3) / r
            x = (hw - r) + r * cos(theta)
            y = (hh - r) + r * sin(theta)
        } else if d < s5 {
            x = (hw - r) - (d - s4)
            y = hh
        } else if d < s6, r > 0 {
            let theta = 0.5 * Double.pi + (d - s5) / r
            x = (-hw + r) + r * cos(theta)
            y = (hh - r) + r * sin(theta)
        } else if d < s7 {
            x = -hw
            y = (hh - r) - (d - s6)
        } else if r > 0 {
            let a = min(0.5 * Double.pi, (d - s7) / r)
            let theta = Double.pi + a
            x = (-hw + r) + r * cos(theta)
            y = (-hh + r) + r * sin(theta)
        } else {
            x = -hw
            y = -hh
        }
        return CGPoint(x: x, y: y)
    }

    static func polarAngleRadians(
        progress: Double,
        size: CGSize,
        cornerRadius: CGFloat
    ) -> Double {
        let p = pointRelativeToCenter(progress: progress, size: size, cornerRadius: cornerRadius)
        return atan2(Double(p.y), Double(p.x))
    }

    static func unitSpacePolarAngleRadians(
        progress: Double,
        size: CGSize,
        cornerRadius: CGFloat
    ) -> Double {
        let w = max(1.0, Double(size.width))
        let h = max(1.0, Double(size.height))
        let p = pointRelativeToCenter(progress: progress, size: size, cornerRadius: cornerRadius)
        return atan2(Double(p.y) / h, Double(p.x) / w)
    }

    /// Computes monotonically increasing `AngularGradient` stop locations (`0..<1`) corresponding to
    /// arc-length `offsets` relative to `tailStartProgress`, keeping ribbon length & speed uniform along the border.
    static func gradientStopLocations(
        tailStartProgress: Double,
        arcOffsets: [Double],
        size: CGSize,
        cornerRadius: CGFloat
    ) -> (startAngleRadians: Double, locations: [Double]) {
        gradientStopLocations(
            tailStartProgress: tailStartProgress,
            arcOffsets: arcOffsets,
            size: size,
            cornerRadius: cornerRadius,
            angleForProgress: polarAngleRadians
        )
    }

    /// Computes unit-space `[0, 1] x [0, 1]` conic gradient stop locations for `CAGradientLayer(type: .conic)`
    /// so non-square bounding boxes preserve uniform perimeter speed without aspect-ratio distortion.
    static func unitSpaceGradientStopLocations(
        tailStartProgress: Double,
        arcOffsets: [Double],
        size: CGSize,
        cornerRadius: CGFloat
    ) -> (startAngleRadians: Double, locations: [Double]) {
        gradientStopLocations(
            tailStartProgress: tailStartProgress,
            arcOffsets: arcOffsets,
            size: size,
            cornerRadius: cornerRadius,
            angleForProgress: unitSpacePolarAngleRadians
        )
    }

    private static func gradientStopLocations(
        tailStartProgress: Double,
        arcOffsets: [Double],
        size: CGSize,
        cornerRadius: CGFloat,
        angleForProgress: (Double, CGSize, CGFloat) -> Double
    ) -> (startAngleRadians: Double, locations: [Double]) {
        let startAngle = angleForProgress(tailStartProgress, size, cornerRadius)
        var locations: [Double] = []
        locations.reserveCapacity(arcOffsets.count)
        var previousLocation = 0.0
        for offset in arcOffsets {
            let angle = angleForProgress(tailStartProgress + offset, size, cornerRadius)
            var delta = (angle - startAngle).truncatingRemainder(dividingBy: 2.0 * Double.pi)
            if delta < 0 { delta += 2.0 * Double.pi }
            let rawLocation = delta / (2.0 * Double.pi)
            let clamped = min(0.999, max(previousLocation + 0.0005, rawLocation))
            locations.append(clamped)
            previousLocation = clamped
        }
        return (startAngle, locations)
    }
}

/// Animated flowing light-ribbon border + subtle rim glow for active Alma composers.
private struct AlmaComposerFlowBorderModifier: ViewModifier {
    let state: AlmaComposerFlowState
    let cornerRadius: CGFloat
    var idleBorderColor: Color = .clear

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible: Bool = true

    private var dark: Bool { colorScheme == .dark }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || isSnapshotRender
        let isFlowing = (state == .running || state == .waitingInput)
        let isPaused = reduceMotion || animationsPaused || !isHostVisible

        content
            .overlay {
                switch state {
                case .idle, .focused:
                    shape.strokeBorder(idleBorderColor, lineWidth: 1)
                case .dropTargeted:
                    shape.strokeBorder(Color.difAccent, lineWidth: 1.5)
                case .waitingInput:
                    // Stationary waiting-for-input state: render a crisp warm amber double-rim at 0 FPS
                    // instead of spinning a 30fps blurred gradient over the composer's Liquid Glass layers.
                    ZStack {
                        shape
                            .strokeBorder(Color.orange.opacity(dark ? 0.24 : 0.18), lineWidth: 3.0)
                        shape
                            .strokeBorder(Color.orange.opacity(dark ? 0.82 : 0.76), lineWidth: 1.35)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                case .running:
                    if isSnapshotRender {
                        let accent: Color = .difAccent
                        ZStack {
                            shape
                                .strokeBorder(accent.opacity(dark ? 0.28 : 0.22), lineWidth: 3.4)
                            shape
                                .strokeBorder(accent.opacity(dark ? 0.78 : 0.72), lineWidth: 1.35)
                        }
                        .allowsHitTesting(false)
                    } else {
                        AlmaConicFlowBorderView(
                            cornerRadius: cornerRadius,
                            isDark: dark,
                            isPaused: isPaused
                        )
                        .allowsHitTesting(false)
                        .almaTrackAnimationVisibility(active: !reduceMotion, isVisible: $isHostVisible)
                        .transition(.opacity)
                    }
                }
            }
            .animation(.almaEaseOut(duration: 0.22), value: isFlowing)
    }
}

/// GPU-composited `CAGradientLayer(type: .conic)` + `CAShapeLayer` mask replacing SwiftUI's
/// CPU-rasterized `AngularGradient` stroke so active composer flow borders run without
/// per-frame CoreGraphics `rgba64_shade_conic_RGB` shading on the main thread.
struct AlmaConicFlowBorderView: NSViewRepresentable {
    let cornerRadius: CGFloat
    let isDark: Bool
    let isPaused: Bool

    final class ConicBorderNSView: NSView {
        private let haloLayer = CAGradientLayer()
        private let haloMask = CAShapeLayer()
        private let rimLayer = CAGradientLayer()
        private let rimMask = CAShapeLayer()

        private var cornerRadius: CGFloat = 10
        private var isDark: Bool = true
        private var isPaused: Bool = false
        private nonisolated(unsafe) var timer: Timer?
        private var currentTimerInterval: TimeInterval = 0
        private var lastRenderedPaused: Bool?
        private var lastRenderedSize: CGSize = .zero
        private var lastRenderedCornerRadius: CGFloat = -1
        private var lastRenderedIsDark: Bool?

        private static let arcOffsets: [Double] = [0.09, 0.17, 0.24, 0.285, 0.36]
        private static let lapsPerSecond: Double = 0.32
        private static let haloLineWidth: CGFloat = 3.4
        private static let rimLineWidth: CGFloat = 1.35

        private final class CleanupBox: @unchecked Sendable {
            let timer: Timer?
            init(timer: Timer?) {
                self.timer = timer
            }
            @MainActor
            func cleanup() {
                timer?.invalidate()
            }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            let rootLayer = CALayer()
            rootLayer.masksToBounds = false
            layer = rootLayer

            configure(gradientLayer: haloLayer, maskLayer: haloMask, lineWidth: Self.haloLineWidth)
            configure(gradientLayer: rimLayer, maskLayer: rimMask, lineWidth: Self.rimLineWidth)
            rootLayer.addSublayer(haloLayer)
            rootLayer.addSublayer(rimLayer)
            updateContentsScale()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            let box = CleanupBox(timer: timer)
            timer = nil
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    box.cleanup()
                }
            } else {
                DispatchQueue.main.async {
                    box.cleanup()
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func configure(gradientLayer: CAGradientLayer, maskLayer: CAShapeLayer, lineWidth: CGFloat) {
            gradientLayer.type = .conic
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
            // Flip vertically so CAGradientLayer's conic direction matches SwiftUI's clockwise screen angle.
            gradientLayer.transform = CATransform3DMakeScale(1, -1, 1)
            maskLayer.fillColor = nil
            maskLayer.strokeColor = NSColor.white.cgColor
            maskLayer.lineWidth = lineWidth
            gradientLayer.mask = maskLayer
        }

        func apply(cornerRadius: CGFloat, isDark: Bool, isPaused: Bool) {
            let appearanceChanged = lastRenderedIsDark != isDark
            let geometryChanged = abs(lastRenderedCornerRadius - cornerRadius) > 0.25
            self.cornerRadius = cornerRadius
            self.isDark = isDark
            self.isPaused = isPaused

            if appearanceChanged {
                updateColors()
            }
            if geometryChanged {
                updateLayerFramesAndMasks()
            }
            if appearanceChanged || geometryChanged || lastRenderedPaused != isPaused {
                renderFrame(at: isPaused ? 0.45 : Date.timeIntervalSinceReferenceDate)
                lastRenderedPaused = isPaused
            }
            syncTimerState()
        }

        override func layout() {
            super.layout()
            updateLayerFramesAndMasks()
            if bounds.width > Self.haloLineWidth && bounds.height > Self.haloLineWidth {
                renderFrame(at: isPaused ? 0.45 : Date.timeIntervalSinceReferenceDate)
            }
            syncTimerState()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateContentsScale()
            syncTimerState()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateContentsScale()
        }

        override func viewDidHide() {
            super.viewDidHide()
            syncTimerState()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            syncTimerState()
        }

        func dismantle() {
            stopTimer()
        }

        private func updateContentsScale() {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = scale
            haloLayer.contentsScale = scale
            rimLayer.contentsScale = scale
            haloMask.contentsScale = scale
            rimMask.contentsScale = scale
            CATransaction.commit()
        }

        private func updateColors() {
            lastRenderedIsDark = isDark
            let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            let accentColor: NSColor = {
                var resolved = Palette.accent
                appearance?.performAsCurrentDrawingAppearance {
                    resolved = Palette.accent.usingColorSpace(.sRGB) ?? Palette.accent
                }
                return resolved
            }()
            let secondary = NSColor(hex: isDark ? 0x7A9EFF : 0x4F6EF7)
            let baseDim = accentColor.withAlphaComponent(0.10).cgColor
            let peakWhite = NSColor.white.withAlphaComponent(isDark ? 0.78 : 0.92).cgColor
            let colors: [CGColor] = [
                baseDim,
                accentColor.withAlphaComponent(0.28).cgColor,
                secondary.withAlphaComponent(0.86).cgColor,
                peakWhite,
                accentColor.withAlphaComponent(0.90).cgColor,
                baseDim,
                baseDim
            ]

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            haloLayer.opacity = isDark ? 0.32 : 0.24
            haloLayer.colors = colors
            rimLayer.colors = colors
            CATransaction.commit()
        }

        private func updateLayerFramesAndMasks() {
            let size = bounds.size
            guard size.width > Self.haloLineWidth, size.height > Self.haloLineWidth else { return }
            if abs(lastRenderedSize.width - size.width) < 0.25,
               abs(lastRenderedSize.height - size.height) < 0.25,
               abs(lastRenderedCornerRadius - cornerRadius) < 0.25 {
                return
            }
            lastRenderedSize = size
            lastRenderedCornerRadius = cornerRadius

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            haloLayer.bounds = bounds
            haloLayer.position = center
            rimLayer.bounds = bounds
            rimLayer.position = center
            haloMask.frame = bounds
            rimMask.frame = bounds
            haloMask.path = makeStrokeBorderPath(in: bounds, lineWidth: Self.haloLineWidth, cornerRadius: cornerRadius)
            rimMask.path = makeStrokeBorderPath(in: bounds, lineWidth: Self.rimLineWidth, cornerRadius: cornerRadius)
            CATransaction.commit()
        }

        private func makeStrokeBorderPath(in rect: CGRect, lineWidth: CGFloat, cornerRadius: CGFloat) -> CGPath? {
            let inset = lineWidth * 0.5
            let insetRect = rect.insetBy(dx: inset, dy: inset)
            guard !insetRect.isNull, insetRect.width > 0, insetRect.height > 0 else { return nil }
            let maxRadius = min(insetRect.width, insetRect.height) * 0.5
            let radius = max(0, min(maxRadius, cornerRadius - inset))
            return CGPath(roundedRect: insetRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }

        private func renderFrame(at time: TimeInterval) {
            let size = bounds.size
            let boxSize = (size.width > 1 && size.height > 1) ? size : CGSize(width: 400, height: 80)
            let headProgress = time * Self.lapsPerSecond
            let tailStart = headProgress - 0.24
            let (startAngleRadians, locs) = AlmaComposerFlowPerimeter.unitSpaceGradientStopLocations(
                tailStartProgress: tailStart,
                arcOffsets: Self.arcOffsets,
                size: boxSize,
                cornerRadius: cornerRadius
            )
            let endPoint = CGPoint(
                x: 0.5 + 0.5 * cos(startAngleRadians),
                y: 0.5 + 0.5 * sin(startAngleRadians)
            )
            let locations: [NSNumber] = [
                0.0,
                NSNumber(value: locs[0]),
                NSNumber(value: locs[1]),
                NSNumber(value: locs[2]),
                NSNumber(value: locs[3]),
                NSNumber(value: locs[4]),
                1.0
            ]

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            haloLayer.endPoint = endPoint
            haloLayer.locations = locations
            rimLayer.endPoint = endPoint
            rimLayer.locations = locations
            CATransaction.commit()
        }

        private func syncTimerState() {
            let canTick = !isPaused
                && window != nil
                && !isHiddenOrHasHiddenAncestor
                && bounds.width > Self.haloLineWidth
                && bounds.height > Self.haloLineWidth
            guard canTick else {
                stopTimer()
                return
            }
            let desiredInterval: TimeInterval = 1.0 / 24.0
            if timer != nil && abs(currentTimerInterval - desiredInterval) < 0.001 {
                return
            }
            stopTimer()
            currentTimerInterval = desiredInterval
            let newTimer = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          !self.isPaused,
                          self.window != nil,
                          !self.isHiddenOrHasHiddenAncestor else {
                        self?.stopTimer()
                        return
                    }
                    self.renderFrame(at: Date.timeIntervalSinceReferenceDate)
                }
            }
            RunLoop.main.add(newTimer, forMode: .common)
            timer = newTimer
        }

        private func stopTimer() {
            timer?.invalidate()
            timer = nil
            currentTimerInterval = 0
        }
    }

    func makeNSView(context: Context) -> ConicBorderNSView {
        let view = ConicBorderNSView(frame: .zero)
        view.apply(cornerRadius: cornerRadius, isDark: isDark, isPaused: isPaused)
        return view
    }

    func updateNSView(_ nsView: ConicBorderNSView, context: Context) {
        nsView.apply(cornerRadius: cornerRadius, isDark: isDark, isPaused: isPaused)
    }

    static func dismantleNSView(_ nsView: ConicBorderNSView, coordinator: ()) {
        nsView.dismantle()
    }
}

extension View {
    func almaComposerFlowBorder(
        state: AlmaComposerFlowState,
        cornerRadius: CGFloat = 10,
        idleBorderColor: Color = .clear
    ) -> some View {
        modifier(AlmaComposerFlowBorderModifier(
            state: state,
            cornerRadius: cornerRadius,
            idleBorderColor: idleBorderColor
        ))
    }
}

/// Shared orange status glyph matching the floating question/approval card (`questionmark.bubble.fill` / `hand.raised.fill`).
struct AlmaPendingInputStatusIcon: View {
    let kind: AgentThreadPendingInputKind
    var size: CGFloat = 11

    var body: some View {
        Image(systemName: kind == .question ? "questionmark.bubble.fill" : "hand.raised.fill")
            .font(.ui(size: size, weight: .semibold))
            .foregroundStyle(Color.orange)
    }
}

func formatClockTime(_ date: Date) -> String {
    let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
    return String(format: "%02d:%02d:%02d", comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0)
}

func formatFullDateTime(_ date: Date) -> String {
    let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    return String(
        format: "%04d-%02d-%02d %02d:%02d:%02d",
        comps.year ?? 0, comps.month ?? 0, comps.day ?? 0,
        comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0
    )
}

func formatLatencySeconds(_ ms: Int) -> String {
    if ms >= 60_000 {
        return formatDurationMs(ms)
    }
    return String(format: "%.2fs", Double(ms) / 1000.0)
}

func formatDurationMs(_ ms: Int) -> String {
    if ms < 1000 { return "\(ms)ms" }
    let seconds = Double(ms) / 1000.0
    if seconds < 60 { return String(format: "%.1fs", seconds) }
    let mins = Int(seconds) / 60
    let rem = Int(seconds) % 60
    return "\(mins)m \(rem)s"
}

func formatElapsedSeconds(_ totalSeconds: Int) -> String {
    if totalSeconds < 60 { return "\(totalSeconds)s" }
    let mins = totalSeconds / 60
    let rem = totalSeconds % 60
    return "\(mins)m \(rem)s"
}

func formatTokenCount(_ count: Int) -> String {
    if count >= 1_000_000 {
        return String(format: "%.2fM", Double(count) / 1_000_000.0)
    }
    if count >= 1_000 {
        return String(format: "%.1fk", Double(count) / 1_000.0)
    }
    return "\(count)"
}

// MARK: - Subagent Live Activity & Cards (Liquid Glass)

/// Semantic live activity derived from an active subagent's current turn items and status.
enum AlmaSubagentLiveActivity: Equatable, Hashable, Sendable {
    case starting
    case thinking
    case tool(symbol: String, kindLabel: String, title: String)
    case responding
    case waiting

    var dotPhase: AlmaDotIndicatorPhase {
        switch self {
        case .starting: return .triangleMorph
        case .thinking: return .particleSphere
        case .responding: return .analyzingMorph
        case .tool, .waiting: return .triangleMorph
        }
    }

    var compactLabel: String {
        switch self {
        case .starting: return L("Starting", "启动中")
        case .thinking: return L("Thinking", "思考中")
        case .tool(_, let kindLabel, _): return kindLabel
        case .responding: return L("Writing", "输出中")
        case .waiting: return L("Waiting", "等待中")
        }
    }

    var detailDescription: String {
        switch self {
        case .starting:
            return L("Starting", "正在启动")
        case .thinking:
            return L("Thinking", "正在思考")
        case .tool(_, let kindLabel, let title):
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleanTitle.isEmpty ? kindLabel : "\(kindLabel)：\(cleanTitle)"
        case .responding:
            return L("Writing response", "正在生成回复")
        case .waiting:
            return L("Waiting for reply or approval", "等待唤醒或确认")
        }
    }

    static func resolve(
        status: AgentSubagentStatus,
        childThread: AgentThreadRecord?
    ) -> AlmaSubagentLiveActivity {
        if status == .waiting {
            return .waiting
        }
        guard let childThread else {
            return .starting
        }
        let activeTurn = childThread.turns.last(where: { $0.status.isActive }) ?? childThread.turns.last
        guard let activeTurn else {
            return .starting
        }

        for item in activeTurn.items.reversed() {
            switch item.kind {
            case let .toolCall(_, title, kind, _, _, toolStatus, _, _):
                if toolStatus == .inputStreaming
                    || toolStatus == .inputAvailable
                    || toolStatus == .permissionRequested
                    || toolStatus == .approvalRequested
                    || toolStatus == .approvalResponded {
                    let symbol = almaToolSymbol(kind: kind, title: title)
                    let label = localizedToolKindLabel(kind: kind, symbol: symbol)
                    return .tool(symbol: symbol, kindLabel: label, title: title)
                }
            case let .thinking(_, isStreaming, _):
                if isStreaming {
                    return .thinking
                }
            case let .runtimeRequest(_, _, _, _, resolution):
                if resolution == nil {
                    return .waiting
                }
            default:
                break
            }
        }

        if let lastMeaningful = activeTurn.items.last(where: {
            if case .statusNote = $0.kind { return false }
            return true
        }) {
            switch lastMeaningful.kind {
            case .markdown:
                return .responding
            case .thinking, .toolCall:
                return .thinking
            case .runtimeRequest(_, _, _, _, let resolution) where resolution == nil:
                return .waiting
            default:
                break
            }
        }

        let hasMarkdown = !activeTurn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasMarkdown {
            return .responding
        }
        if !activeTurn.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .thinking
        }
        return status == .pending ? .starting : .thinking
    }

    private static func localizedToolKindLabel(kind: String?, symbol: String) -> String {
        switch symbol {
        case "terminal": return L("Running cmd", "执行命令")
        case "doc.text": return L("Reading", "读取文件")
        case "pencil.line": return L("Editing", "编辑文件")
        case "magnifyingglass": return L("Searching", "搜索代码")
        case "globe": return L("Fetching", "网页请求")
        default:
            let lower = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if lower == "subagent" { return L("Delegating", "调度子代理") }
            return L("Running tool", "运行工具")
        }
    }
}

/// Shared status icon for subagent pills, cards, banners, and overlays that adapts to the active step.
struct AlmaSubagentStatusIcon: View {
    let status: AgentSubagentStatus
    var liveActivity: AlmaSubagentLiveActivity = .starting
    var size: CGFloat = 11

    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @State private var isHostVisible = true

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || isSnapshotRender
        let isWaitingPulseActive = status.isActive
            && liveActivity == .waiting
            && !reduceMotion
            && !animationsPaused
            && isHostVisible

        if !status.isActive {
            Image(systemName: status == .completed
                ? "checkmark.circle.fill"
                : (status == .failed ? "exclamationmark.triangle.fill" : "slash.circle"))
                .font(.ui(size: max(9, size - 1.5), weight: .semibold))
                .foregroundStyle(status == .completed ? Color.difAdded : (status == .failed ? Color.difRemoved : Color.difText3))
                .frame(width: UI.s(size), height: UI.s(size))
        } else {
            switch liveActivity {
            case .starting:
                AlmaParticleOrbView(state: .working, size: max(12, size), tint: .indigo)
            case .thinking:
                AlmaParticleOrbView(state: .solving, size: max(12, size), tint: .indigo)
            case .responding:
                AlmaParticleOrbView(state: .shaping, size: max(12, size), tint: .indigo)
            case .waiting:
                Image(systemName: "clock.fill")
                    .font(.ui(size: max(9, size - 1.5), weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .symbolEffect(.pulse.byLayer, options: .repeating, isActive: isWaitingPulseActive)
                    .frame(width: UI.s(size), height: UI.s(size))
                    .almaTrackAnimationVisibility(active: !reduceMotion, isVisible: $isHostVisible)
            case .tool(let symbol, _, _):
                let toolOrbState: AlmaOrbState = switch symbol {
                case "globe", "magnifyingglass", "doc.text": .searching
                case "pencil.line": .connecting
                default: .working
                }
                AlmaParticleOrbView(state: toolOrbState, size: max(12, size), tint: .indigo)
            }
        }
    }
}

/// Compact Liquid Glass group wrapping one or more subagent sessions launched in a turn.
struct AlmaSubagentGroupView: View, Equatable {
    let entries: [AlmaTimelineSegment.SubagentEntry]
    var liveActivitiesBySubagentID: [String: AlmaSubagentLiveActivity] = [:]
    nonisolated(unsafe) var onOpenSubagent: ((UUID?, String) -> Void)? = nil
    nonisolated(unsafe) var onPreviewSubagentSession: ((AlmaTimelineSegment.SubagentEntry) -> Void)? = nil
    nonisolated(unsafe) var onPreviewSubagentResult: ((AlmaTimelineSegment.SubagentEntry) -> Void)? = nil

    nonisolated static func == (lhs: AlmaSubagentGroupView, rhs: AlmaSubagentGroupView) -> Bool {
        lhs.entries == rhs.entries
            && lhs.liveActivitiesBySubagentID == rhs.liveActivitiesBySubagentID
            && (lhs.onOpenSubagent != nil) == (rhs.onOpenSubagent != nil)
            && (lhs.onPreviewSubagentSession != nil) == (rhs.onPreviewSubagentSession != nil)
            && (lhs.onPreviewSubagentResult != nil) == (rhs.onPreviewSubagentResult != nil)
    }

    var body: some View {
        if entries.count == 1, let entry = entries.first {
            AlmaSubagentCardView(
                entry: entry,
                liveActivity: liveActivitiesBySubagentID[entry.subagentID] ?? .resolve(status: entry.status, childThread: nil),
                onOpenSubagent: onOpenSubagent,
                onPreviewSubagentSession: onPreviewSubagentSession,
                onPreviewSubagentResult: onPreviewSubagentResult
            )
        } else {
            let liveCount = entries.filter(\.status.isActive).count
            let settledCount = entries.filter(\.status.isTerminal).count
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    if liveCount > 0 {
                        AlmaParticleOrbView(state: .working, size: 13, tint: .indigo)
                    } else {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.indigo)
                    }
                    Text(L(
                        "\(entries.count) Subagents · \(settledCount)/\(entries.count) completed",
                        "\(entries.count) 个 Subagent 会话 · 已完成 \(settledCount)/\(entries.count)"
                    ))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText)

                    Spacer(minLength: 4)

                    Text(liveCount > 0
                        ? L("Running \(liveCount)", "运行中 \(liveCount)")
                        : L("Click to preview", "点击预览详情"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText3)
                }

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entries) { entry in
                        AlmaSubagentCardView(
                            entry: entry,
                            isEmbeddedInGroup: true,
                            liveActivity: liveActivitiesBySubagentID[entry.subagentID] ?? .resolve(status: entry.status, childThread: nil),
                            onOpenSubagent: onOpenSubagent,
                            onPreviewSubagentSession: onPreviewSubagentSession,
                            onPreviewSubagentResult: onPreviewSubagentResult
                        )
                    }
                }
            }
            .padding(10)
            .almaGlassPanel(liveCount > 0 ? .subagentRunning : .subagent, cornerRadius: 12)
            .environment(\.almaUseFlatSurface, false)
        }
    }
}

/// Interactive Liquid Glass card representing an individual native provider subagent / swarm worker.
/// Clicking the title row or its trailing blank space previews the subagent session; clicking the
/// reply snippet below previews the returned result rendered as Markdown.
struct AlmaSubagentCardView: View {
    let entry: AlmaTimelineSegment.SubagentEntry
    var isEmbeddedInGroup: Bool = false
    var liveActivity: AlmaSubagentLiveActivity = .starting
    var onOpenSubagent: ((UUID?, String) -> Void)? = nil
    var onPreviewSubagentSession: ((AlmaTimelineSegment.SubagentEntry) -> Void)? = nil
    var onPreviewSubagentResult: ((AlmaTimelineSegment.SubagentEntry) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoveringHeader = false
    @State private var isHoveringResult = false

    private var statusColor: Color {
        switch entry.status {
        case .pending, .running: return Color.indigo
        case .waiting: return Color.orange
        case .completed: return Color.difAdded
        case .failed: return Color.difRemoved
        case .cancelled: return Color.difText3
        }
    }

    private var statusLabel: String {
        switch entry.status {
        case .pending, .running: return liveActivity.compactLabel
        case .waiting: return L("Waiting", "等待中")
        case .completed: return L("Completed", "已完成")
        case .failed: return L("Failed", "失败")
        case .cancelled: return L("Cancelled", "已取消")
        }
    }

    private var effectiveDurationMs: Int? {
        entry.durationMs ?? entry.usage?.durationMs
    }

    /// Extracts at most `maxChars` collapsed single-line preview characters without scanning or allocating
    /// a 50KB single-line string (which would stall CoreText paragraph BiDi/line-breaking inside `Text.lineLimit(2)`).
    private static func boundedPreviewSnippet(from raw: String?, maxChars: Int = 320) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(min(raw.count, maxChars + 4))
        var lastWasSpace = true
        var count = 0
        for ch in raw {
            if ch.isWhitespace || ch.isNewline {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                    count += 1
                }
            } else {
                out.append(ch)
                lastWasSpace = false
                count += 1
            }
            if count >= maxChars {
                out.append("…")
                break
            }
        }
        if lastWasSpace, out.last == " " {
            out.removeLast()
        }
        return out.isEmpty ? nil : out
    }

    private var previewText: String? {
        if entry.status == .failed, let snippet = Self.boundedPreviewSnippet(from: entry.errorMessage) {
            return snippet
        }
        if let snippet = Self.boundedPreviewSnippet(from: entry.resultText) {
            return snippet
        }
        if let snippet = Self.boundedPreviewSnippet(from: entry.prompt) {
            return snippet
        }
        return nil
    }

    var body: some View {
        let resolvedPreview = previewText
        let hasReplyPreview = resolvedPreview != nil
        let hasPreviewableContent = entry.childThreadID != nil
            || !(entry.childSessionID ?? "").isEmpty
            || hasReplyPreview
        let canOpenSession = (onPreviewSubagentSession != nil && hasPreviewableContent)
            || (onOpenSubagent != nil && (entry.childThreadID != nil || !(entry.childSessionID ?? "").isEmpty))
        let canPreviewResult = hasReplyPreview && (onPreviewSubagentResult != nil || canOpenSession)
        let dark = colorScheme == .dark

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if let onPreviewSubagentSession {
                    onPreviewSubagentSession(entry)
                } else {
                    onOpenSubagent?(entry.childThreadID, entry.subagentID)
                }
            } label: {
                HStack(spacing: 7) {
                    AlmaSubagentStatusIcon(
                        status: entry.status,
                        liveActivity: liveActivity,
                        size: 13
                    )

                    Text(entry.title)
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let role = entry.role?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !role.isEmpty,
                       role != entry.title {
                        badgePill(role, tint: Color.indigo)
                    } else if let type = entry.agentType?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !type.isEmpty,
                              type != entry.title {
                        badgePill(type, tint: Color.indigo)
                    }

                    if let modelID = entry.modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !modelID.isEmpty {
                        badgePill(modelID, tint: Color.difAccent)
                    }

                    Spacer(minLength: 4)

                    if let tokens = entry.usage?.totalTokens ?? entry.usage?.effectiveUsedContextTokens, tokens > 0 {
                        Text(formatTokenCount(tokens))
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText3)
                    }

                    if let ms = effectiveDurationMs {
                        Text(formatDurationMs(ms))
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText3)
                    }

                    Text(statusLabel)
                        .font(.ui(size: 10, weight: .semibold))
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(statusColor.opacity(0.14)))

                    if canOpenSession {
                        HStack(spacing: 2) {
                            Text(L("Preview", "预览"))
                                .font(.ui(size: 10.5, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.ui(size: 9.5, weight: .bold))
                        }
                        .foregroundStyle(isHoveringHeader ? Color.difAccent : Color.difText2)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.top, 9)
                .padding(.bottom, hasReplyPreview ? 6 : 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canOpenSession)
            .almaScrollGatedHover { hovering in
                if isHoveringHeader != hovering {
                    isHoveringHeader = hovering
                }
            }
            .difHelp(canOpenSession
                ? L("Preview subagent conversation", "点击预览 Subagent 完整会话")
                : (entry.childSessionID ?? entry.subagentID))

            if let previewText = resolvedPreview {
                Button {
                    if let onPreviewSubagentResult {
                        onPreviewSubagentResult(entry)
                    } else if let onPreviewSubagentSession {
                        onPreviewSubagentSession(entry)
                    } else {
                        onOpenSubagent?(entry.childThreadID, entry.subagentID)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Text(previewText)
                            .font(.ui(size: 11))
                            .foregroundStyle(entry.status == .failed ? Color.difRemoved : Color.difText2)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if canPreviewResult && isHoveringResult {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.ui(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.top, 1)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                isHoveringResult && canPreviewResult
                                    ? Color.difAccent.opacity(dark ? 0.13 : 0.08)
                                    : Color.primary.opacity(dark ? 0.035 : 0.025)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isHoveringResult && canPreviewResult
                                    ? Color.difAccent.opacity(0.36)
                                    : Color.clear,
                                lineWidth: 0.75
                            )
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canPreviewResult)
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
                .almaScrollGatedHover { hovering in
                    if isHoveringResult != hovering {
                        isHoveringResult = hovering
                    }
                }
                .difHelp(L("Preview returned result (Markdown)", "点击弹窗预览返回结果（Markdown 渲染）"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(AlmaSubagentCardSurfaceModifier(
            isEmbeddedInGroup: isEmbeddedInGroup,
            isActive: entry.status.isActive
        ))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isHoveringHeader && canOpenSession ? Color.difAccent.opacity(0.45) : Color.clear,
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        )
        .onChange(of: entry.id) { _, _ in
            if isHoveringHeader { isHoveringHeader = false }
            if isHoveringResult { isHoveringResult = false }
        }
        .onDisappear {
            if isHoveringHeader { isHoveringHeader = false }
            if isHoveringResult { isHoveringResult = false }
        }
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.code(9.5))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(tint.opacity(0.13)))
            .lineLimit(1)
    }
}

private struct AlmaSubagentCardSurfaceModifier: ViewModifier {
    let isEmbeddedInGroup: Bool
    let isActive: Bool

    func body(content: Content) -> some View {
        Group {
            if isEmbeddedInGroup {
                content.almaGlassWell(isActive ? .toolOutput : .toolRow, cornerRadius: 10)
            } else {
                content.almaGlassPanel(isActive ? .subagentRunning : .subagent, cornerRadius: 11)
            }
        }
        .environment(\.almaUseFlatSurface, false)
    }
}

// MARK: - iMessage-Style Composer Send Flight Animation

enum AgentMessageFlightSpace {
    static let name = "agentSendFlightSpace"
}

/// Coordinates the iMessage-style upward launch of an outgoing user bubble from the composer into the timeline.
@MainActor
@Observable
final class AgentMessageFlightCoordinator {
    struct Flight: Identifiable {
        let id: UUID
        let text: String
        let attachments: [ChatAttachment]
        let maxBubbleWidth: CGFloat
        let sourceRect: CGRect
        var targetTurnID: UUID?
        var targetRect: CGRect?
        var isLaunched: Bool = false
        var isWaitingForSpaceClearance: Bool = false
        var isFadingOutFallback: Bool = false
    }

    struct FlightGeometry: Equatable, Sendable {
        let startCenter: CGPoint
        let dx: CGFloat
        let dy: CGFloat
    }

    static func resolvedFlightGeometry(
        sourceRect: CGRect,
        effectiveTarget: CGRect,
        bubbleWidth: CGFloat,
        isLaunched: Bool
    ) -> FlightGeometry {
        let resolvedWidth = bubbleWidth > 1 ? bubbleWidth : effectiveTarget.width
        // User bubbles are right-aligned in the timeline column; aligning the flight preview's
        // trailing edge to `effectiveTarget.maxX` absorbs minor CoreText vs WebKit glyph-width
        // deltas so the bubble never shifts horizontally on handoff.
        let targetCenterX: CGFloat = (bubbleWidth > 1 && abs(bubbleWidth - effectiveTarget.width) <= 48)
            ? (effectiveTarget.maxX - bubbleWidth * 0.5)
            : effectiveTarget.midX
        let startCenterX = min(targetCenterX, sourceRect.minX + resolvedWidth * 0.5 + 10)
        let startCenterY = sourceRect.midY
        let dx = isLaunched ? (targetCenterX - startCenterX) : 0
        let dy = isLaunched ? (effectiveTarget.midY - startCenterY) : 0
        return FlightGeometry(
            startCenter: CGPoint(x: startCenterX, y: startCenterY),
            dx: dx,
            dy: dy
        )
    }

    var activeFlight: Flight?
    var hiddenTurnIDs: Set<UUID> = []
    var flightHandledTurnIDs: Set<UUID> = []
    @ObservationIgnored weak var overlayHostView: NSView?
    @ObservationIgnored private weak var activeTargetProbeView: NSView?
    @ObservationIgnored private var activeTargetProbeTurnID: UUID?
    @ObservationIgnored private var composerEditorLocalRect: CGRect = .zero
    @ObservationIgnored private var composerEditorGlobalRect: CGRect = .zero
    @ObservationIgnored private var overlaySpaceOrigin: CGPoint = .zero
    @ObservationIgnored private var overlayGlobalOrigin: CGPoint = .zero
    @ObservationIgnored private var containerSize: CGSize = .zero
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var fallbackTask: Task<Void, Never>?
    @ObservationIgnored private var turnFlightArrivedHandlers: [ObjectIdentifier: (UUID) -> Void] = [:]
    @ObservationIgnored private var turnFlightEndedHandlers: [ObjectIdentifier: (UUID) -> Void] = [:]

    func registerTurnFlightHandlers(
        owner: AnyObject,
        onArrived: @escaping (UUID) -> Void,
        onEnded: @escaping (UUID) -> Void
    ) {
        let id = ObjectIdentifier(owner)
        turnFlightArrivedHandlers[id] = onArrived
        turnFlightEndedHandlers[id] = onEnded
    }

    func unregisterTurnFlightHandlers(owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        turnFlightArrivedHandlers.removeValue(forKey: id)
        turnFlightEndedHandlers.removeValue(forKey: id)
    }

    private func notifyTurnFlightArrived(_ turnID: UUID) {
        for handler in turnFlightArrivedHandlers.values {
            handler(turnID)
        }
    }

    private func notifyTurnFlightEnded(_ turnID: UUID) {
        for handler in turnFlightEndedHandlers.values {
            handler(turnID)
        }
    }

    func updateOverlaySpaceOrigin(_ origin: CGPoint) {
        guard origin.x.isFinite, origin.y.isFinite else { return }
        overlaySpaceOrigin = origin
    }

    func updateOverlayGlobalOrigin(_ origin: CGPoint) {
        guard origin.x.isFinite, origin.y.isFinite else { return }
        overlayGlobalOrigin = origin
    }

    func updateComposerEditorRect(_ rect: CGRect) {
        guard rect.width > 1, rect.height > 1 else { return }
        composerEditorLocalRect = rect
    }

    func updateComposerEditorGlobalRect(_ globalRect: CGRect) {
        guard globalRect.width > 1, globalRect.height > 1 else { return }
        composerEditorGlobalRect = globalRect
    }

    func updateContainerSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        containerSize = size
    }

    private func localRect(fromGlobal globalRect: CGRect) -> CGRect {
        CGRect(
            x: globalRect.minX - overlayGlobalOrigin.x,
            y: globalRect.minY - overlayGlobalOrigin.y,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    func resolvedSourceRect() -> CGRect? {
        if composerEditorLocalRect.width > 1, composerEditorLocalRect.height > 1 {
            return CGRect(
                x: composerEditorLocalRect.minX - overlaySpaceOrigin.x,
                y: composerEditorLocalRect.minY - overlaySpaceOrigin.y,
                width: composerEditorLocalRect.width,
                height: composerEditorLocalRect.height
            )
        }
        if composerEditorGlobalRect.width > 1, composerEditorGlobalRect.height > 1 {
            return localRect(fromGlobal: composerEditorGlobalRect)
        }
        if containerSize.width > 1, containerSize.height > 1 {
            let w = min(640, max(160, containerSize.width - 48))
            let x = max(16, (containerSize.width - w) * 0.5)
            let y = max(40, containerSize.height - 86)
            return CGRect(x: x, y: y, width: w, height: 42)
        }
        return nil
    }

    func beginOutgoingFlight(text: String, attachments: [ChatAttachment], maxBubbleWidth: CGFloat? = nil) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        guard let sourceRect = resolvedSourceRect() else { return }
        launchTask?.cancel()
        launchTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        activeTargetProbeView = nil
        activeTargetProbeTurnID = nil
        hiddenTurnIDs.removeAll()
        let resolvedMaxWidth = maxBubbleWidth ?? max(120, sourceRect.width - 24)
        activeFlight = Flight(
            id: UUID(),
            text: text,
            attachments: attachments,
            maxBubbleWidth: max(120, min(640, resolvedMaxWidth)),
            sourceRect: sourceRect
        )
    }

    func bindOptimisticTurnID(_ turnID: UUID?) {
        guard var flight = activeFlight else { return }
        if let turnID {
            flight.targetTurnID = turnID
            activeFlight = flight
            hiddenTurnIDs.insert(turnID)
            flightHandledTurnIDs.insert(turnID)

            let flightID = flight.id
            armSafetyFallback(flightID: flightID, turnID: turnID, delayMs: 1200)
            cleanupTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(3400))
                guard !Task.isCancelled, let self, self.activeFlight?.id == flightID else { return }
                self.finishFlight(id: flightID, turnID: turnID)
            }
        } else {
            let flightID = flight.id
            launchTask?.cancel()
            launchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled, let self, self.activeFlight?.id == flightID else { return }
                withAnimation(.timingCurve(0.20, 0.90, 0.25, 1.0, duration: 0.28)) {
                    self.activeFlight?.isLaunched = true
                }
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, self.activeFlight?.id == flightID else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    self.activeFlight?.isFadingOutFallback = true
                }
                try? await Task.sleep(for: .milliseconds(170))
                guard !Task.isCancelled, self.activeFlight?.id == flightID else { return }
                self.finishFlight(id: flightID, turnID: nil)
            }
        }
    }

    private func armSafetyFallback(flightID: UUID, turnID: UUID, delayMs: Int) {
        fallbackTask?.cancel()
        fallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.activeFlight?.id == flightID, self.activeFlight?.isLaunched == false else { return }
            self.flightHandledTurnIDs.remove(turnID)
            self.finishFlight(id: flightID, turnID: turnID)
        }
    }

    /// Holds the bubble launch until the timeline finishes scrolling older content up to make room,
    /// guaranteeing zero contention between scrolling and the GPU bubble flight animation.
    func beginWaitingForSpaceClearance(for turnID: UUID? = nil) {
        guard var flight = activeFlight, !flight.isLaunched else { return }
        if let turnID, let expected = flight.targetTurnID, expected != turnID { return }
        flight.isWaitingForSpaceClearance = true
        activeFlight = flight
        launchTask?.cancel()
        launchTask = nil
        if let resolvedTurnID = turnID ?? flight.targetTurnID {
            // Allow long scroll-to-bottom glides from middle/top up to ~1.2s before launching flight.
            armSafetyFallback(flightID: flight.id, turnID: resolvedTurnID, delayMs: 2800)
        }
    }

    /// Called as soon as the timeline either already has empty space for the new bubble
    /// or has finished scrolling older content upward to clear space. Computes/locks the final
    /// settled target rect and launches the clean GPU bubble flight.
    func notifySpaceReadyAndLaunch(for turnID: UUID? = nil) {
        guard var flight = activeFlight, !flight.isLaunched else { return }
        let resolvedTurnID = turnID ?? flight.targetTurnID
        guard let resolvedTurnID else { return }
        if let expected = flight.targetTurnID, expected != resolvedTurnID { return }

        // Refresh window-converted coordinates from the active AppKit probe after scroll settlement
        // because NSClipView scrolling updates window coordinates without triggering child layout().
        if let probeView = activeTargetProbeView,
           activeTargetProbeTurnID == resolvedTurnID,
           let converted = convertedTargetRect(from: probeView),
           converted.minY >= -40,
           converted.midY < flight.sourceRect.midY - 8 {
            flight.targetRect = converted
        }

        flight.isWaitingForSpaceClearance = false
        activeFlight = flight

        if let settledRect = flight.targetRect,
           settledRect.minY >= -40,
           settledRect.midY < flight.sourceRect.midY - 8 {
            startDirectLaunch(for: flight, turnID: resolvedTurnID, initialRenderDelayMs: 16)
        } else {
            armSafetyFallback(flightID: flight.id, turnID: resolvedTurnID, delayMs: 420)
        }
    }

    func registerTargetProbeView(_ view: NSView, for turnID: UUID) {
        if activeFlight?.targetTurnID == turnID {
            activeTargetProbeView = view
            activeTargetProbeTurnID = turnID
        }
    }

    func unregisterTargetProbeView(_ view: NSView) {
        if activeTargetProbeView === view {
            activeTargetProbeView = nil
            activeTargetProbeTurnID = nil
        }
    }

    private func convertedTargetRect(from view: NSView) -> CGRect? {
        guard let overlay = overlayHostView,
              view.window != nil,
              overlay.window === view.window,
              !view.bounds.isEmpty else { return nil }
        var converted = overlay.convert(view.bounds, from: view)
        if !overlay.isFlipped {
            converted.origin.y = overlay.bounds.height - converted.maxY
        }
        guard converted.origin.x.isFinite,
              converted.origin.y.isFinite,
              converted.width.isFinite,
              converted.height.isFinite,
              converted.width > 1,
              converted.height > 1 else { return nil }
        return converted
    }

    func reportTargetRect(in sourceView: NSView, rect rectInSourceView: CGRect, for turnID: UUID) {
        guard let overlay = overlayHostView,
              sourceView.window != nil,
              overlay.window === sourceView.window,
              rectInSourceView.width > 1,
              rectInSourceView.height > 1 else { return }
        var converted = overlay.convert(rectInSourceView, from: sourceView)
        if !overlay.isFlipped {
            converted.origin.y = overlay.bounds.height - converted.maxY
        }
        guard converted.origin.x.isFinite,
              converted.origin.y.isFinite,
              converted.width.isFinite,
              converted.height.isFinite,
              converted.width > 1,
              converted.height > 1 else { return }
        reportTargetRect(converted, for: turnID)
    }

    func reportTargetViewInWindow(_ view: NSView, for turnID: UUID) {
        registerTargetProbeView(view, for: turnID)
        guard let converted = convertedTargetRect(from: view) else { return }
        reportTargetRect(converted, for: turnID)
    }

    func reportTargetGlobalRect(_ globalRect: CGRect, for turnID: UUID) {
        guard globalRect.width > 1, globalRect.height > 1 else { return }
        reportTargetRect(localRect(fromGlobal: globalRect), for: turnID)
    }

    func reportTargetRect(_ rect: CGRect, for turnID: UUID) {
        guard rect.width > 1, rect.height > 1 else { return }
        guard var flight = activeFlight, flight.targetTurnID == turnID else { return }

        let isVisibleAboveComposer = rect.minY >= -40 && rect.midY < flight.sourceRect.midY - 8
        guard isVisibleAboveComposer else { return }

        if !flight.isLaunched {
            flight.targetRect = rect
            activeFlight = flight
            if flight.isWaitingForSpaceClearance {
                // Keep recording the latest post-scroll rect silently until space clearance settles.
                return
            }
            fallbackTask?.cancel()
            fallbackTask = nil
            startDirectLaunch(for: flight, turnID: turnID, initialRenderDelayMs: 20)
        }
    }

    private func startDirectLaunch(for flight: Flight, turnID: UUID, initialRenderDelayMs: Int) {
        fallbackTask?.cancel()
        fallbackTask = nil
        let target = flight.targetRect ?? flight.sourceRect
        let startGeometry = Self.resolvedFlightGeometry(
            sourceRect: flight.sourceRect,
            effectiveTarget: target,
            bubbleWidth: min(flight.maxBubbleWidth, target.width),
            isLaunched: false
        )
        let distance = hypot(target.midX - startGeometry.startCenter.x, target.midY - startGeometry.startCenter.y)
        let duration = min(0.36, max(0.24, 0.23 + Double(distance) / 3600.0))
        let flightID = flight.id

        launchTask?.cancel()
        launchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(initialRenderDelayMs))
            guard !Task.isCancelled,
                  let self,
                  let current = self.activeFlight,
                  current.id == flightID,
                  !current.isLaunched,
                  !current.isWaitingForSpaceClearance else { return }
            withAnimation(.timingCurve(0.20, 0.90, 0.25, 1.0, duration: duration)) {
                self.activeFlight?.isLaunched = true
            }
            self.cleanupTask?.cancel()
            self.cleanupTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int((duration * 1000.0) + 8.0)))
                guard !Task.isCancelled, let self, self.activeFlight?.id == flightID else { return }
                self.notifyTurnFlightArrived(turnID)
                try? await Task.sleep(for: .milliseconds(34))
                guard !Task.isCancelled, self.activeFlight?.id == flightID else { return }
                self.finishFlight(id: flightID, turnID: turnID)
            }
        }
    }

    func cancelFlight(for turnID: UUID) {
        guard let flight = activeFlight, flight.targetTurnID == turnID else {
            if hiddenTurnIDs.remove(turnID) != nil {
                notifyTurnFlightEnded(turnID)
            }
            return
        }
        finishFlight(id: flight.id, turnID: turnID)
    }

    func finishFlight(id: UUID, turnID: UUID?) {
        if let turnID {
            hiddenTurnIDs.remove(turnID)
            notifyTurnFlightEnded(turnID)
        }
        guard activeFlight == nil || activeFlight?.id == id else { return }
        activeFlight = nil
        launchTask?.cancel()
        launchTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        activeTargetProbeView = nil
        activeTargetProbeTurnID = nil
    }
}

private struct AgentMessageFlightCoordinatorKey: EnvironmentKey {
    static let defaultValue: AgentMessageFlightCoordinator? = nil
}

extension EnvironmentValues {
    var agentMessageFlightCoordinator: AgentMessageFlightCoordinator? {
        get { self[AgentMessageFlightCoordinatorKey.self] }
        set { self[AgentMessageFlightCoordinatorKey.self] = newValue }
    }
}

/// Passive flipped AppKit anchor mounted behind `AgentMessageFlightOverlay` so
/// cross-`NSHostingView` virtual timeline cells can convert their target bubble bounds
/// accurately into the overlay's top-left coordinate space without intercepting events.
private struct AgentMessageFlightOverlayHostAnchor: NSViewRepresentable {
    let coordinator: AgentMessageFlightCoordinator

    final class PassiveFlippedHostView: NSView {
        weak var flightCoordinator: AgentMessageFlightCoordinator?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> PassiveFlippedHostView {
        let view = PassiveFlippedHostView()
        view.flightCoordinator = coordinator
        coordinator.overlayHostView = view
        return view
    }

    func updateNSView(_ nsView: PassiveFlippedHostView, context: Context) {
        nsView.flightCoordinator = coordinator
        if coordinator.overlayHostView !== nsView {
            coordinator.overlayHostView = nsView
        }
    }

    static func dismantleNSView(_ nsView: PassiveFlippedHostView, coordinator: ()) {
        if nsView.flightCoordinator?.overlayHostView === nsView {
            nsView.flightCoordinator?.overlayHostView = nil
        }
        nsView.flightCoordinator = nil
    }
}

/// Overlay layer rendering the flying Liquid Glass user bubble across the shared timeline/composer coordinate space.
struct AgentMessageFlightOverlay: View {
    let coordinator: AgentMessageFlightCoordinator

    var body: some View {
        GeometryReader { proxy in
            let spaceOrigin = proxy.frame(in: .named(AgentMessageFlightSpace.name)).origin
            let globalOrigin = proxy.frame(in: .global).origin
            Color.clear
                .background(AgentMessageFlightOverlayHostAnchor(coordinator: coordinator))
                .onAppear {
                    coordinator.updateContainerSize(proxy.size)
                    coordinator.updateOverlaySpaceOrigin(spaceOrigin)
                    coordinator.updateOverlayGlobalOrigin(globalOrigin)
                }
                .onChange(of: proxy.size) { _, newSize in
                    coordinator.updateContainerSize(newSize)
                }
                .onChange(of: spaceOrigin) { _, newOrigin in
                    coordinator.updateOverlaySpaceOrigin(newOrigin)
                }
                .onChange(of: globalOrigin) { _, newOrigin in
                    coordinator.updateOverlayGlobalOrigin(newOrigin)
                }

            if let flight = coordinator.activeFlight {
                AgentMessageFlightBubbleCanvas(flight: flight)
                    .id(flight.id)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Per-flight GPU-composited canvas so the outgoing bubble glides smoothly without mid-flight layout thrashing.
private struct AgentMessageFlightBubbleCanvas: View {
    let flight: AgentMessageFlightCoordinator.Flight
    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    @State private var bubbleSize: CGSize = .zero

    var body: some View {
        let hasResolvedTarget = flight.targetRect != nil && !flight.isWaitingForSpaceClearance
        let effectiveTarget: CGRect = flight.targetRect ?? {
            let w = bubbleSize.width > 1 ? bubbleSize.width : min(flight.maxBubbleWidth, max(120, flight.sourceRect.width * 0.6))
            let h = bubbleSize.height > 1 ? bubbleSize.height : 36
            return CGRect(
                x: flight.sourceRect.maxX - w,
                y: max(20, flight.sourceRect.minY - 88 - h),
                width: w,
                height: h
            )
        }()
        let geometry = AgentMessageFlightCoordinator.resolvedFlightGeometry(
            sourceRect: flight.sourceRect,
            effectiveTarget: effectiveTarget,
            bubbleWidth: bubbleSize.width,
            isLaunched: flight.isLaunched
        )
        let startCenterX = geometry.startCenter.x
        let startCenterY = geometry.startCenter.y
        let dx = geometry.dx
        let dy = geometry.dy
        let scale: CGFloat = flight.isLaunched ? 1.0 : (useFlatSurface ? 0.94 : 0.88)
        let isReadyToShow = hasResolvedTarget || flight.targetTurnID == nil || flight.isLaunched
        let alpha: Double = flight.isFadingOutFallback ? 0.0 : (isReadyToShow ? (flight.isLaunched ? 1.0 : (useFlatSurface ? 0.90 : 1.0)) : 0.0)

        AlmaUserBubbleFlightPreview(
            text: flight.text,
            attachments: flight.attachments,
            maxBubbleWidth: flight.maxBubbleWidth
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if newSize.width > 1 && newSize.height > 1 && !flight.isLaunched {
                bubbleSize = newSize
            }
        }
        .scaleEffect(scale, anchor: .center)
        .position(x: startCenterX, y: startCenterY)
        .offset(x: dx, y: dy)
        .opacity(alpha)
    }
}
