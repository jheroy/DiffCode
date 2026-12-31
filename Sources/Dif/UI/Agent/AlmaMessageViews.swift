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

        var isFileWriteTool: Bool {
            if isCommandTool { return false }
            if SessionFileAttribution.isEditTool(kind: displayKind, title: displayTitle)
                || SessionFileAttribution.isEditTool(kind: kind, title: title) {
                return true
            }
            if let input, !input.isEmpty,
               SessionFileAttribution.looksLikeEditInput(.string(input)) {
                return true
            }
            return false
        }

        /// True for file read/write/edit tools whose parameters remain collapsed even while running in `.collapsed` disclosure mode.
        var isFileReadWriteTool: Bool {
            if isReadFileTool || isFileWriteTool { return true }
            let normalizedKind = displayKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return normalizedKind == "read" || normalizedKind == "view"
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
                if isFileReadWriteTool { return false }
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

/// Static turn-analysis helpers shared by the WebKit timeline and turn grouping logic.
enum AlmaThreadTurnView {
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

}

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
/// Static user-prompt extraction helpers shared by the WebKit timeline and send-recoil preview.
enum AlmaUserBubbleBlock {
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
        let cleaned = Self.trimOuterBlankLinesPreservingLeadingIndent(
            T3ComposerContextCodec.displayTextForDesktop(joined, hasAttachments: hasAttachments)
        )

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
        return didStrip ? Self.trimOuterBlankLinesPreservingLeadingIndent(lines.joined(separator: "\n")) : text
    }

    /// Trims leading/trailing empty lines and trailing whitespace on the last line
    /// while preserving leading indentation spaces on the first visible line.
    private static func trimOuterBlankLinesPreservingLeadingIndent(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty else { return "" }
        if var last = lines.last {
            while last.last == " " || last.last == "\t" {
                last.removeLast()
            }
            lines[lines.count - 1] = last
        }
        return lines.joined(separator: "\n")
    }

    private static func parseBodySegments(from text: String) -> [AlmaUserBubbleBodySegment] {
        let trimmed = Self.trimOuterBlankLinesPreservingLeadingIndent(text)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.contains("```") && trimmed.contains("@") else { return [.text(trimmed)] }

        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var segments: [AlmaUserBubbleBodySegment] = []
        var textBuffer: [String] = []
        var codeCount = 0

        func flushTextBuffer() {
            let chunk = Self.trimOuterBlankLinesPreservingLeadingIndent(textBuffer.joined(separator: "\n"))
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

            // Leave standard fenced code blocks intact inside `.text` so the user-bubble
            // Markdown renderer formats them with full Markdown context (lists, quotes, diff, mermaid, copy).
            if let opener = parseFenceOpener(lines[idx]) {
                textBuffer.append(lines[idx])
                idx += 1
                while idx < lines.count {
                    textBuffer.append(lines[idx])
                    if isFenceCloser(lines[idx], minTicks: opener.tickCount) {
                        idx += 1
                        break
                    }
                    idx += 1
                }
                continue
            }

            textBuffer.append(lines[idx])
            idx += 1
        }

        flushTextBuffer()
        return segments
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

/// Static thinking-text normalization helper shared by the WebKit timeline.
enum AlmaThinkingBlockView {
    static func normalizedDisplayText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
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

/// Self-contained user message bubble entry choreography supporting all selectable send animation styles
/// (`floatSheen`, `handoffPush`, `pulseCondense`, `minimalFade`, `off`) with zero cross-view coordinate tracking.
struct AlmaUserMessageEntryModifier<S: Shape & Sendable>: ViewModifier {
    let shouldAnimate: Bool
    let bubbleShape: S
    var useExteriorShadow: Bool = true
    let style: Settings.AgentSendAnimationStyle

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaUseFlatSurface) private var useFlatSurface
    @State private var phase: Int
    @State private var sheenProgress: CGFloat
    @State private var showSheenOverlay: Bool
    @State private var condenseGlowOpacity: Double
    @State private var showCondenseGlow: Bool
    @State private var entryTask: Task<Void, Never>?

    init(
        shouldAnimate: Bool,
        bubbleShape: S,
        useExteriorShadow: Bool = true,
        style: Settings.AgentSendAnimationStyle = Settings.shared.agentSendAnimationStyle
    ) {
        let animate = shouldAnimate
            && style != .off
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        self.shouldAnimate = animate
        self.bubbleShape = bubbleShape
        self.useExteriorShadow = useExteriorShadow
        self.style = style
        _phase = State(initialValue: animate ? 0 : 2)
        _sheenProgress = State(initialValue: (animate && style == .floatSheen) ? -1.25 : 1.5)
        _showSheenOverlay = State(initialValue: animate && style == .floatSheen)
        _condenseGlowOpacity = State(initialValue: (animate && style == .pulseCondense) ? 0.42 : 0)
        _showCondenseGlow = State(initialValue: animate && style == .pulseCondense)
    }

    func body(content: Content) -> some View {
        let yOffset: CGFloat = switch style {
        case .floatSheen:
            switch phase {
            case 0: 14
            case 1: -2.5
            default: 0
            }
        case .handoffPush:
            phase == 0 ? 26 : 0
        case .pulseCondense:
            phase == 0 ? 4 : 0
        case .minimalFade:
            phase == 0 ? 7 : 0
        case .off:
            0
        }
        let scaleX: CGFloat = switch style {
        case .floatSheen:
            switch phase {
            case 0: 0.955
            case 1: 1.012
            default: 1.0
            }
        case .handoffPush:
            phase == 0 ? 0.985 : 1.0
        case .pulseCondense:
            switch phase {
            case 0: 0.925
            case 1: 1.01
            default: 1.0
            }
        case .minimalFade, .off:
            1.0
        }
        let scaleY: CGFloat = switch style {
        case .floatSheen:
            scaleX
        case .handoffPush:
            phase == 0 ? 0.92 : 1.0
        case .pulseCondense:
            scaleX
        case .minimalFade, .off:
            1.0
        }
        let anchor: UnitPoint = style == .handoffPush ? .bottom : .bottomTrailing
        let blurRadius: CGFloat = (style == .pulseCondense && phase == 0) ? 5.5 : 0
        let shadowAlpha: Double = switch style {
        case .floatSheen:
            switch phase {
            case 0: 0.14
            case 1: 0.06
            default: 0
            }
        default:
            0
        }
        let sheenPeakOpacity: Double = colorScheme == .dark
            ? (useFlatSurface ? 0.18 : 0.28)
            : (useFlatSurface ? 0.42 : 0.36)

        content
            .overlay {
                if style == .floatSheen && showSheenOverlay {
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(sheenPeakOpacity), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: max(48, geo.size.width * 0.44), height: geo.size.height * 1.7)
                        .rotationEffect(.degrees(-14))
                        .offset(x: sheenProgress * geo.size.width, y: -geo.size.height * 0.30)
                        .allowsHitTesting(false)
                    }
                    .clipShape(bubbleShape)
                    .allowsHitTesting(false)
                } else if style == .pulseCondense && showCondenseGlow {
                    bubbleShape
                        .stroke(Color.difAccent.opacity(condenseGlowOpacity), lineWidth: 2.4)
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
            .blur(radius: blurRadius)
            .scaleEffect(x: scaleX, y: scaleY, anchor: anchor)
            .offset(y: yOffset)
            .opacity(phase == 0 ? 0.02 : 1)
            .onAppear {
                guard shouldAnimate, phase == 0 else { return }
                entryTask?.cancel()
                switch style {
                case .floatSheen:
                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) {
                        phase = 1
                    }
                    withAnimation(.timingCurve(0.25, 0.8, 0.25, 1.0, duration: 0.62).delay(0.06)) {
                        sheenProgress = 1.5
                    }
                    entryTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            phase = 2
                        }
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled else { return }
                        showSheenOverlay = false
                    }
                case .handoffPush:
                    withAnimation(.timingCurve(0.16, 1.0, 0.30, 1.0, duration: 0.32).delay(0.05)) {
                        phase = 2
                    }
                case .pulseCondense:
                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) {
                        phase = 1
                    }
                    withAnimation(.easeOut(duration: 0.38).delay(0.06)) {
                        condenseGlowOpacity = 0
                    }
                    entryTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.14)) {
                            phase = 2
                        }
                        try? await Task.sleep(for: .milliseconds(260))
                        guard !Task.isCancelled else { return }
                        showCondenseGlow = false
                    }
                case .minimalFade:
                    withAnimation(.timingCurve(0.20, 0.80, 0.20, 1.0, duration: 0.17)) {
                        phase = 2
                    }
                case .off:
                    phase = 2
                }
            }
            .onDisappear {
                entryTask?.cancel()
                entryTask = nil
                showSheenOverlay = false
                showCondenseGlow = false
                if phase != 2 {
                    phase = 2
                }
            }
    }
}

/// Synchronized subtle entry animation for user image attachments matching the active send animation style.
struct AlmaUserAttachmentEntryModifier: ViewModifier {
    let shouldAnimate: Bool
    let style: Settings.AgentSendAnimationStyle
    @State private var settled: Bool

    init(
        shouldAnimate: Bool,
        style: Settings.AgentSendAnimationStyle = Settings.shared.agentSendAnimationStyle
    ) {
        let animate = shouldAnimate
            && style != .off
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        self.shouldAnimate = animate
        self.style = style
        _settled = State(initialValue: !animate)
    }

    func body(content: Content) -> some View {
        let startOffsetY: CGFloat = switch style {
        case .floatSheen: 12
        case .handoffPush: 22
        case .pulseCondense: 4
        case .minimalFade: 6
        case .off: 0
        }
        let startScale: CGFloat = switch style {
        case .floatSheen: 0.965
        case .handoffPush: 0.97
        case .pulseCondense: 0.94
        case .minimalFade, .off: 1.0
        }
        let startBlur: CGFloat = style == .pulseCondense ? 4.5 : 0

        content
            .blur(radius: settled ? 0 : startBlur)
            .scaleEffect(settled ? 1.0 : startScale, anchor: .bottomTrailing)
            .offset(y: settled ? 0 : startOffsetY)
            .opacity(settled ? 1 : 0.02)
            .onAppear {
                guard shouldAnimate, !settled else { return }
                let animation: Animation = switch style {
                case .floatSheen: .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.32)
                case .handoffPush: .timingCurve(0.16, 1.0, 0.30, 1.0, duration: 0.30).delay(0.05)
                case .pulseCondense: .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.32)
                case .minimalFade: .timingCurve(0.20, 0.80, 0.20, 1.0, duration: 0.17)
                case .off: .linear(duration: 0)
                }
                withAnimation(animation) {
                    settled = true
                }
            }
    }
}

/// Soft delayed fade-in for the user bubble footer timestamp matching the active send animation style.
struct AlmaUserFooterEntryModifier: ViewModifier {
    let shouldAnimate: Bool
    let style: Settings.AgentSendAnimationStyle
    @State private var visible: Bool

    init(
        shouldAnimate: Bool,
        style: Settings.AgentSendAnimationStyle = Settings.shared.agentSendAnimationStyle
    ) {
        let animate = shouldAnimate
            && style != .off
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        self.shouldAnimate = animate
        self.style = style
        _visible = State(initialValue: !animate)
    }

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible ? 0 : (style == .minimalFade ? 2 : 4))
            .onAppear {
                guard shouldAnimate, !visible else { return }
                let delay: Double = switch style {
                case .floatSheen: 0.10
                case .handoffPush: 0.14
                case .pulseCondense: 0.12
                case .minimalFade: 0.04
                case .off: 0
                }
                let duration: Double = style == .minimalFade ? 0.14 : 0.20
                withAnimation(.easeOut(duration: duration).delay(delay)) {
                    visible = true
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
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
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

/// Self-contained composer send feedback supporting all selectable animation styles
/// (`floatSheen` recoil + rim glow, `handoffPush` local upward text push-out, `pulseCondense` top-edge pulse wave,
/// `minimalFade` subtle tap, and `off`).
struct AlmaComposerSendRecoilModifier: ViewModifier {
    let trigger: Int
    let style: Settings.AgentSendAnimationStyle
    let cornerRadius: CGFloat
    var sentPreviewText: String = ""

    /// Extracts a clean, single-line human-readable preview for `.handoffPush` so raw citations,
    /// context envelopes, or inline reference tokens never leak into the upward push ghost.
    static func cleanPreviewText(from rawText: String, hasAttachments: Bool) -> String {
        let extracted = AlmaUserBubbleBlock.extractBubbleContent(
            from: rawText,
            hasAttachments: hasAttachments
        )
        let display = AlmaUserBubbleLayoutPolicy.displayMeasurementText(for: extracted.proseText)
        let collapsed = display
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        return String(collapsed.prefix(120))
    }

    @State private var recoilOffsetY: CGFloat = 0
    @State private var recoilScale: CGFloat = 1.0
    @State private var showRimGlow = false
    @State private var rimGlowOpacity: Double = 0
    @State private var showTopPulse = false
    @State private var topPulseScaleX: CGFloat = 0.16
    @State private var topPulseOpacity: Double = 0
    @State private var topPulseOffsetY: CGFloat = 0
    @State private var showHandoffGhost = false
    @State private var handoffGhostText: String = ""
    @State private var handoffGhostOpacity: Double = 0
    @State private var handoffGhostOffsetY: CGFloat = 0
    @State private var resetTask: Task<Void, Never>?

    private func resetTransientState() {
        var tx = Transaction(animation: nil)
        tx.disablesAnimations = true
        withTransaction(tx) {
            recoilOffsetY = 0
            recoilScale = 1.0
            showRimGlow = false
            rimGlowOpacity = 0
            showTopPulse = false
            topPulseScaleX = 0.16
            topPulseOpacity = 0
            topPulseOffsetY = 0
            showHandoffGhost = false
            handoffGhostText = ""
            handoffGhostOpacity = 0
            handoffGhostOffsetY = 0
        }
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .overlay(alignment: .topLeading) {
                if showHandoffGhost && !handoffGhostText.isEmpty {
                    Text(handoffGhostText)
                        .font(.ui(size: 13))
                        .foregroundStyle(Color.difText.opacity(0.82))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 19)
                        .padding(.top, 14)
                        .offset(y: handoffGhostOffsetY)
                        .opacity(handoffGhostOpacity)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if showTopPulse {
                    ZStack(alignment: .top) {
                        LinearGradient(
                            colors: [.clear, Color.difAccent.opacity(0.95), Color.white.opacity(0.85), Color.difAccent.opacity(0.95), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(height: 2.2)
                        .scaleEffect(x: topPulseScaleX, y: 1.0, anchor: .center)

                        LinearGradient(
                            colors: [Color.difAccent.opacity(0.28), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 22)
                        .scaleEffect(x: topPulseScaleX, y: 1.0, anchor: .center)
                    }
                    .offset(y: topPulseOffsetY)
                    .opacity(topPulseOpacity)
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                if showRimGlow {
                    shape
                        .strokeBorder(Color.difAccent.opacity(rimGlowOpacity), lineWidth: 1.2)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(recoilScale, anchor: .bottom)
            .offset(y: recoilOffsetY)
            .onChange(of: trigger) { _, newValue in
                resetTask?.cancel()
                resetTask = nil
                resetTransientState()
                guard newValue > 0,
                      style != .off,
                      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                switch style {
                case .floatSheen:
                    showRimGlow = true
                    withAnimation(.timingCurve(0.20, 0.90, 0.30, 1.0, duration: 0.09)) {
                        recoilOffsetY = -2.0
                        recoilScale = 0.992
                        rimGlowOpacity = 0.38
                    }
                    resetTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(85))
                        guard !Task.isCancelled else { return }
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                            recoilOffsetY = 0
                            recoilScale = 1.0
                        }
                        withAnimation(.easeOut(duration: 0.28)) {
                            rimGlowOpacity = 0
                        }
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled else { return }
                        showRimGlow = false
                    }

                case .handoffPush:
                    let singleLine = sentPreviewText
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let hasGhost = !singleLine.isEmpty
                    if hasGhost {
                        var frame0Tx = Transaction(animation: nil)
                        frame0Tx.disablesAnimations = true
                        withTransaction(frame0Tx) {
                            handoffGhostText = String(singleLine.prefix(120))
                            handoffGhostOffsetY = 0
                            handoffGhostOpacity = 0.78
                            showHandoffGhost = true
                        }
                    }
                    withAnimation(.timingCurve(0.20, 0.90, 0.30, 1.0, duration: 0.11)) {
                        recoilOffsetY = -3.0
                        recoilScale = 0.995
                    }
                    resetTask = Task { @MainActor in
                        if hasGhost {
                            // Yield one frame so SwiftUI commits Frame 0 before animating the ghost upward.
                            try? await Task.sleep(for: .milliseconds(16))
                            guard !Task.isCancelled else { return }
                            withAnimation(.timingCurve(0.18, 0.85, 0.30, 1.0, duration: 0.22)) {
                                handoffGhostOffsetY = -22
                                handoffGhostOpacity = 0
                            }
                            try? await Task.sleep(for: .milliseconds(90))
                        } else {
                            try? await Task.sleep(for: .milliseconds(105))
                        }
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.22)) {
                            recoilOffsetY = 0
                            recoilScale = 1.0
                        }
                        if hasGhost {
                            try? await Task.sleep(for: .milliseconds(150))
                            guard !Task.isCancelled else { return }
                            showHandoffGhost = false
                            handoffGhostText = ""
                        }
                    }

                case .pulseCondense:
                    var frame0Tx = Transaction(animation: nil)
                    frame0Tx.disablesAnimations = true
                    withTransaction(frame0Tx) {
                        topPulseScaleX = 0.16
                        topPulseOffsetY = 0
                        topPulseOpacity = 0.90
                        showTopPulse = true
                    }
                    withAnimation(.timingCurve(0.20, 0.90, 0.30, 1.0, duration: 0.09)) {
                        recoilScale = 0.995
                        recoilOffsetY = -1.0
                    }
                    resetTask = Task { @MainActor in
                        // Yield one frame so SwiftUI commits the initial collapsed pulse bar before expanding it.
                        try? await Task.sleep(for: .milliseconds(16))
                        guard !Task.isCancelled else { return }
                        withAnimation(.timingCurve(0.16, 1.0, 0.30, 1.0, duration: 0.38)) {
                            topPulseScaleX = 1.05
                            topPulseOffsetY = -3.0
                            topPulseOpacity = 0
                        }
                        try? await Task.sleep(for: .milliseconds(75))
                        guard !Task.isCancelled else { return }
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.78)) {
                            recoilScale = 1.0
                            recoilOffsetY = 0
                        }
                        try? await Task.sleep(for: .milliseconds(330))
                        guard !Task.isCancelled else { return }
                        showTopPulse = false
                    }

                case .minimalFade:
                    withAnimation(.easeOut(duration: 0.07)) {
                        recoilScale = 0.997
                        recoilOffsetY = 0
                    }
                    resetTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(70))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.14)) {
                            recoilScale = 1.0
                        }
                    }

                case .off:
                    break
                }
            }
            .onChange(of: style) { _, _ in
                resetTask?.cancel()
                resetTask = nil
                resetTransientState()
            }
            .onDisappear {
                resetTask?.cancel()
                resetTask = nil
                resetTransientState()
            }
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

    func almaComposerSendRecoil(
        trigger: Int,
        style: Settings.AgentSendAnimationStyle = Settings.shared.agentSendAnimationStyle,
        cornerRadius: CGFloat = 16,
        sentPreviewText: String = ""
    ) -> some View {
        modifier(AlmaComposerSendRecoilModifier(
            trigger: trigger,
            style: style,
            cornerRadius: cornerRadius,
            sentPreviewText: sentPreviewText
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
