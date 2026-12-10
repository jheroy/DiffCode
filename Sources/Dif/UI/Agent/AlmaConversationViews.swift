import AppKit
import SwiftUI

// MARK: - Alma Activity Phase & Tool Row Presentation

enum AlmaActivityPhaseKind: String, Hashable, Sendable {
    case thinking
    case exploring
    case making
    case running
    case generic

    var iconSymbol: String {
        switch self {
        case .thinking: return "brain"
        case .exploring: return "magnifyingglass"
        case .making: return "pencil.line"
        case .running: return "terminal"
        case .generic: return "wrench.and.screwdriver"
        }
    }

    var orbKind: AlmaOrbActivityKind {
        switch self {
        case .thinking: return .thinking
        case .exploring: return .searchingMemory
        case .making: return .choosingTools
        case .running: return .followingThread
        case .generic: return .choosingTools
        }
    }

    static func classify(toolKind: String?, title: String) -> AlmaActivityPhaseKind {
        let kind = toolKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch kind {
        case "read", "view", "search", "grep", "glob", "find", "fetch", "web", "browser":
            return .exploring
        case "edit", "write", "delete", "move", "patch":
            return .making
        case "execute", "bash", "shell", "command", "run", "commandexecution", "command_execution":
            return .running
        default:
            break
        }
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("read ") || lower.hasPrefix("view ") || lower.contains("read_file")
            || lower.hasPrefix("grep") || lower.hasPrefix("search") || lower.hasPrefix("find")
            || lower.hasPrefix("glob") || lower.hasPrefix("fetch") || lower.hasPrefix("web") {
            return .exploring
        }
        if lower.hasPrefix("edit") || lower.hasPrefix("write") || lower.hasPrefix("create ")
            || lower.hasPrefix("delete ") || lower.hasPrefix("patch") {
            return .making
        }
        if lower.hasPrefix("bash") || lower.hasPrefix("run ") || lower.hasPrefix("exec")
            || lower.contains("command") || lower.hasPrefix("sh ") {
            return .running
        }
        return .generic
    }
}

struct AlmaFlatActivityPhase: Identifiable, Equatable, Sendable {
    let id: String
    let kind: AlmaActivityPhaseKind
    var steps: [AlmaTimelineSegment.ActivityStep]

    var isActive: Bool {
        steps.contains { step in
            switch step {
            case .toolCall(let entry):
                return entry.isRunning
            case .thinking:
                return false
            case .permissionDecision:
                return false
            }
        }
    }

    var thinkingSeconds: TimeInterval {
        var total: TimeInterval = 0
        for step in steps {
            if case .thinking(_, _, let dur) = step, let dur {
                total += dur
            }
        }
        return total
    }

    func headerCopy(isLive: Bool, fallbackThinkingDuration: TimeInterval?) -> (verb: String, rest: String) {
        let count = steps.count
        switch kind {
        case .thinking:
            if isLive {
                return (L("Thinking", "思考中"), "")
            }
            let rawSec = thinkingSeconds > 0 ? thinkingSeconds : (fallbackThinkingDuration ?? 0)
            if rawSec >= 0.5 {
                let sec = max(1, Int(rawSec.rounded()))
                return (L("Thought", "已思考"), L("for \(sec)s", "\(sec) 秒"))
            }
            return (L("Thought", "已思考"), "")

        case .exploring:
            let allRead = steps.allSatisfy { step in
                if case .toolCall(let entry) = step {
                    return entry.isReadFileTool
                }
                return false
            }
            let target = allRead
                ? (count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件"))
                : (count == 1 ? L("1 place", "1 处") : L("\(count) places", "\(count) 处"))
            return (isLive ? L("Exploring", "探索中") : L("Explored", "已探索"), target)

        case .making:
            var writes = 0
            var edits = 0
            for step in steps {
                if case .toolCall(let entry) = step {
                    let k = entry.displayKind?.lowercased() ?? ""
                    let t = entry.displayTitle.lowercased()
                    if k == "write" || t.hasPrefix("write") || t.hasPrefix("create") {
                        writes += 1
                    } else {
                        edits += 1
                    }
                }
            }
            var parts: [String] = []
            if writes > 0 {
                parts.append(writes == 1 ? L("1 create", "新建 1 项") : L("\(writes) creates", "新建 \(writes) 项"))
            }
            if edits > 0 {
                parts.append(edits == 1 ? L("1 edit", "编辑 1 项") : L("\(edits) edits", "编辑 \(edits) 项"))
            }
            return (isLive ? L("Making", "修改中") : L("Made", "已修改"), parts.joined(separator: ", "))

        case .running:
            let target = count == 1 ? L("1 command", "1 条命令") : L("\(count) commands", "\(count) 条命令")
            return (isLive ? L("Running", "执行中") : L("Ran", "已执行"), target)

        case .generic:
            let target = count == 1 ? L("1 tool", "1 个工具") : L("\(count) tools", "\(count) 个工具")
            return (isLive ? L("Working", "处理中") : L("Used", "已使用"), target)
        }
    }

    private static let completedPhaseGroupCache = BoundedLRUCache<[AlmaTimelineSegment.ActivityStep], [AlmaFlatActivityPhase]>(
        maxEntries: 256,
        maxBytes: 2 * 1024 * 1024,
        clearOnMainActor: true
    )

    @MainActor
    static func cachedGroup(
        steps: [AlmaTimelineSegment.ActivityStep],
        streamingThinkingIDs: Set<UUID> = []
    ) -> [AlmaFlatActivityPhase] {
        guard streamingThinkingIDs.isEmpty,
              !steps.contains(where: {
                  if case .toolCall(let entry) = $0 { return entry.isRunning }
                  return false
              }) else {
            return group(steps: steps, streamingThinkingIDs: streamingThinkingIDs)
        }
        if let hit = completedPhaseGroupCache.get(steps) {
            return hit
        }
        let built = group(steps: steps, streamingThinkingIDs: streamingThinkingIDs)
        completedPhaseGroupCache.set(built, for: steps, cost: max(128, steps.count * 128))
        return built
    }

    static func group(
        steps: [AlmaTimelineSegment.ActivityStep],
        streamingThinkingIDs: Set<UUID> = []
    ) -> [AlmaFlatActivityPhase] {
        var result: [AlmaFlatActivityPhase] = []
        for step in steps {
            let kind: AlmaActivityPhaseKind = switch step {
            case .thinking:
                .thinking
            case .toolCall(let entry):
                AlmaActivityPhaseKind.classify(toolKind: entry.displayKind, title: entry.displayTitle)
            case .permissionDecision:
                .generic
            }
            if var last = result.last, last.kind == kind {
                last.steps.append(step)
                result[result.count - 1] = last
            } else {
                result.append(AlmaFlatActivityPhase(
                    id: "phase-\(result.count)-\(step.id)",
                    kind: kind,
                    steps: [step]
                ))
            }
        }
        _ = streamingThinkingIDs
        return result
    }
}

/// Parses a `ToolCallEntry` into Alma's compact `verb + object + (+/- diff)` row representation.
struct AlmaToolRowPresentation: Equatable, Sendable {
    let verb: String
    let object: String
    let plusLines: Int?
    let minusLines: Int?
    let isRunning: Bool
    let isError: Bool

    static func build(from entry: AlmaTimelineSegment.ToolCallEntry, repoRootPath: String?) -> AlmaToolRowPresentation {
        let rawTitle = AlmaPathFormatter.shortenPaths(in: entry.displayTitle, repoRootPath: repoRootPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = entry.displayKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isError = entry.status == .outputError || entry.status == .outputDenied || entry.status == .permissionDenied
        let isRunning = entry.isRunning

        func stripPrefix(_ source: String, prefixes: [String]) -> String {
            let lower = source.lowercased()
            for prefix in prefixes {
                if lower.hasPrefix(prefix) {
                    return String(source.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return source
        }

        let (plus, minus) = extractDiffLineCounts(from: entry.displayInput, kind: kind)

        if entry.isCommandTool || kind == "execute" || kind == "bash" || kind == "shell" || kind == "command" || kind == "run" {
            let cleaned = stripPrefix(rawTitle, prefixes: ["run ", "running ", "ran ", "exec ", "execute ", "bash "])
            let fallbackInput = entry.displayInput.map { rawInput in
                let firstLine = rawInput
                    .split(separator: "\n", maxSplits: 1)
                    .first
                    .map(String.init) ?? ""
                return firstLine.isEmpty ? "" : AlmaPathFormatter.shortenPaths(in: firstLine, repoRootPath: repoRootPath)
            } ?? ""
            let obj = cleaned.isEmpty ? fallbackInput : cleaned
            return AlmaToolRowPresentation(
                verb: L("Ran", "执行"),
                object: obj,
                plusLines: nil,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }

        if entry.isReadFileTool || kind == "read" || kind == "view" {
            let obj = enrichSkillReadObjectIfNeeded(
                stripPrefix(rawTitle, prefixes: ["read ", "view ", "read_file ", "view_file "]),
                output: entry.output
            )
            return AlmaToolRowPresentation(
                verb: L("Read", "读取"),
                object: obj.isEmpty ? "…" : obj,
                plusLines: nil,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }

        if kind == "search" || kind == "grep" || kind == "glob" || kind == "find" {
            let obj = stripPrefix(rawTitle, prefixes: ["search ", "searched ", "grep ", "glob ", "find "])
            let verb = (kind == "glob") ? L("Globbed", "匹配") : L("Searched", "搜索")
            return AlmaToolRowPresentation(
                verb: verb,
                object: obj.isEmpty ? rawTitle : obj,
                plusLines: nil,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }

        if kind == "fetch" || kind == "web" || kind == "browser" {
            let obj = stripPrefix(rawTitle, prefixes: ["fetch ", "fetched ", "web ", "search "])
            return AlmaToolRowPresentation(
                verb: L("Fetched", "获取"),
                object: obj.isEmpty ? rawTitle : obj,
                plusLines: nil,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }

        if kind == "write" {
            let obj = stripPrefix(rawTitle, prefixes: ["write ", "wrote ", "create ", "created ", "write_file "])
            return AlmaToolRowPresentation(
                verb: L("Wrote", "写入"),
                object: obj.isEmpty ? "…" : obj,
                plusLines: plus,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }

        if kind == "delete" {
            let obj = stripPrefix(rawTitle, prefixes: ["delete ", "deleted ", "remove ", "removed "])
            return AlmaToolRowPresentation(
                verb: L("Deleted", "删除"),
                object: obj.isEmpty ? "…" : obj,
                plusLines: nil,
                minusLines: minus,
                isRunning: isRunning,
                isError: isError
            )
        }

        if kind == "edit" || kind == "patch" || kind == "move" {
            let obj = stripPrefix(rawTitle, prefixes: ["edit ", "edited ", "patch ", "update ", "move "])
            return AlmaToolRowPresentation(
                verb: L("Edited", "编辑"),
                object: obj.isEmpty ? "…" : obj,
                plusLines: plus,
                minusLines: minus,
                isRunning: isRunning,
                isError: isError
            )
        }

        let lowerTitle = rawTitle.lowercased()
        if lowerTitle.hasPrefix("read ") || lowerTitle.hasPrefix("view ") {
            let obj = enrichSkillReadObjectIfNeeded(
                stripPrefix(rawTitle, prefixes: ["read ", "view "]),
                output: entry.output
            )
            return AlmaToolRowPresentation(
                verb: L("Read", "读取"),
                object: obj,
                plusLines: nil,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }
        if lowerTitle.hasPrefix("edit ") || lowerTitle.hasPrefix("edited ") {
            return AlmaToolRowPresentation(
                verb: L("Edited", "编辑"),
                object: stripPrefix(rawTitle, prefixes: ["edit ", "edited "]),
                plusLines: plus,
                minusLines: minus,
                isRunning: isRunning,
                isError: isError
            )
        }
        if lowerTitle.hasPrefix("write ") || lowerTitle.hasPrefix("wrote ") || lowerTitle.hasPrefix("create ") {
            return AlmaToolRowPresentation(
                verb: L("Wrote", "写入"),
                object: stripPrefix(rawTitle, prefixes: ["write ", "wrote ", "create "]),
                plusLines: plus,
                minusLines: nil,
                isRunning: isRunning,
                isError: isError
            )
        }

        let cleanVerb = kind.isEmpty
            ? rawTitle.replacingOccurrences(of: "_", with: " ")
            : kind.replacingOccurrences(of: "_", with: " ").capitalized
        let cleanObj = kind.isEmpty ? "" : rawTitle
        return AlmaToolRowPresentation(
            verb: cleanVerb,
            object: cleanObj,
            plusLines: plus,
            minusLines: minus,
            isRunning: isRunning,
            isError: isError
        )
    }

    /// Recovers `<skill-name>/SKILL.md` from frontmatter when a legacy read entry only stored bare `SKILL.md`.
    private static func enrichSkillReadObjectIfNeeded(_ object: String, output: String?) -> String {
        let trimmed = object.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              trimmed.lowercased().hasPrefix("skill.md"),
              let output,
              !output.isEmpty,
              let skillName = extractSkillNameFromReadOutput(output) else {
            return object
        }
        return "\(skillName)/\(trimmed)"
    }

    private static func extractSkillNameFromReadOutput(_ output: String) -> String? {
        let normalized = output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized
            .split(separator: "\n", maxSplits: 40, omittingEmptySubsequences: false)
            .map(String.init)
        if let first = lines.first,
           first.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("showing lines ") {
            lines.removeFirst()
        }
        guard !lines.isEmpty else { return nil }
        if let firstLine = lines.first,
           firstLine.range(of: #"^\s*\d+(?::\s?|→|\t)---\s*$"#, options: .regularExpression) != nil {
            lines = lines.map { line in
                line.replacingOccurrences(of: #"^\s*\d+(?::\s?|→|\t)"#, with: "", options: .regularExpression)
            }
        }
        let sample = lines.joined(separator: "\n")
        guard let rawName = SkillRegistry.parseFrontmatter(from: sample).name?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty,
              !rawName.contains("/"),
              !rawName.contains("\n"),
              rawName.count <= 120 else {
            return nil
        }
        return rawName
    }

    private static func extractDiffLineCounts(from input: String?, kind: String) -> (plus: Int?, minus: Int?) {
        guard let input, !input.isEmpty else { return (nil, nil) }
        guard kind == "edit" || kind == "write" || kind == "patch" || input.contains("\"old_string\"") || input.contains("\"Replacement\"") else {
            return (nil, nil)
        }
        guard let data = input.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        let oldStr = (obj["old_string"] as? String) ?? (obj["Target"] as? String)
        let newStr = (obj["new_string"] as? String) ?? (obj["Replacement"] as? String) ?? (obj["content"] as? String) ?? (obj["CodeContent"] as? String)
        let minusCount = oldStr.flatMap { $0.isEmpty ? nil : $0.split(separator: "\n", omittingEmptySubsequences: false).count }
        let plusCount = newStr.flatMap { $0.isEmpty ? nil : $0.split(separator: "\n", omittingEmptySubsequences: false).count }
        return (plusCount, minusCount)
    }
}

// MARK: - Turn Visual Coalescing (Alma Seamless Activity Flow)

enum AlmaFlatTurnBlock: Identifiable, Equatable, Sendable {
    case activityCluster(id: String, steps: [AlmaTimelineSegment.ActivityStep], activeThinkingIDs: Set<UUID>, isTrailingLive: Bool, hasFormalReplyAfter: Bool)
    case markdown(id: UUID, text: String, isStreaming: Bool)
    case userSteer(id: UUID, text: String, fullPrompt: String?, attachments: [ChatAttachment], timestamp: Date)
    case subagentGroup(id: String, entries: [AlmaTimelineSegment.SubagentEntry])
    case runtimeRequest(id: String, itemID: UUID, requestID: String, title: String, detail: String?, questions: [UserInputQuestion], resolution: RuntimeRequestResolution?)
    case statusNote(id: UUID, text: String, isError: Bool)
    case error(id: UUID, message: String)

    var id: String {
        switch self {
        case .activityCluster(let id, _, _, _, _): return id
        case .markdown(let id, _, _): return "md-\(id.uuidString)"
        case .userSteer(let id, _, _, _, _): return "steer-\(id.uuidString)"
        case .subagentGroup(let id, _): return id
        case .runtimeRequest(let id, _, _, _, _, _, _): return id
        case .statusNote(let id, _, _): return "note-\(id.uuidString)"
        case .error(let id, _): return "err-\(id.uuidString)"
        }
    }
}

struct AlmaFlatTurnLayoutResult: Equatable, Sendable {
    let blocks: [AlmaFlatTurnBlock]
    let structuredMarkdownPresent: Bool
    let fallbackMarkdownPresent: Bool
    let showsThinkingFallback: Bool
    let showsEmptyWaiting: Bool
    let hasReplyContent: Bool
}

@MainActor
private final class AlmaFlatTurnLayoutCache {
    static let shared = AlmaFlatTurnLayoutCache()

    private struct Key: Hashable {
        let turnID: UUID
        let itemCount: Int
        let firstItemID: UUID?
        let lastItemID: UUID?
        let itemsByteWeight: Int
        let assistantMarkdownBytes: Int
        let thinkingTextBytes: Int
        let toolDisclosureMode: Settings.AgentToolDisclosureMode
    }

    private var entries: [Key: AlmaFlatTurnLayoutResult] = [:]
    private var order: [Key] = []
    private let maxEntries = 256

    private static func makeKey(
        for turn: AgentTurnRecord,
        toolDisclosureMode: Settings.AgentToolDisclosureMode
    ) -> Key {
        var byteWeight = 0
        for item in turn.items {
            switch item.kind {
            case .markdown(let text), .statusNote(let text, _), .error(let text):
                byteWeight &+= text.utf8.count
            case .thinking(let text, _, _):
                byteWeight &+= text.utf8.count
            case .userSteerMessage(let text, _, let atts, _):
                byteWeight &+= text.utf8.count &+ atts.count * 31
            case .toolCall(_, let title, _, let input, let output, let st, _, _):
                byteWeight &+= title.utf8.count &+ (input?.utf8.count ?? 0) &+ (output?.utf8.count ?? 0) &+ st.rawValue.utf8.count
            case .runtimeRequest(_, let title, _, _, let res):
                byteWeight &+= title.utf8.count &+ (res?.decision.rawValue.utf8.count ?? 0)
            case .subagent(_, let title, _, _, _, let st, _, let res, let err, _, _, _, _):
                byteWeight &+= title.utf8.count &+ st.rawValue.utf8.count &+ (res?.utf8.count ?? 0) &+ (err?.utf8.count ?? 0)
            }
        }
        return Key(
            turnID: turn.id,
            itemCount: turn.items.count,
            firstItemID: turn.items.first?.id,
            lastItemID: turn.items.last?.id,
            itemsByteWeight: byteWeight,
            assistantMarkdownBytes: turn.assistantMarkdown.utf8.count,
            thinkingTextBytes: turn.thinkingText.utf8.count,
            toolDisclosureMode: toolDisclosureMode
        )
    }

    func get(for turn: AgentTurnRecord, toolDisclosureMode: Settings.AgentToolDisclosureMode) -> AlmaFlatTurnLayoutResult? {
        entries[Self.makeKey(for: turn, toolDisclosureMode: toolDisclosureMode)]
    }

    func set(_ result: AlmaFlatTurnLayoutResult, for turn: AgentTurnRecord, toolDisclosureMode: Settings.AgentToolDisclosureMode) {
        let key = Self.makeKey(for: turn, toolDisclosureMode: toolDisclosureMode)
        if entries[key] == nil {
            order.append(key)
            if order.count > maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        entries[key] = result
    }
}

enum AlmaFlatTurnLayoutBuilder {
    @MainActor
    static func resolve(
        for turn: AgentTurnRecord,
        toolDisclosureMode: Settings.AgentToolDisclosureMode
    ) -> AlmaFlatTurnLayoutResult {
        let isTurnActive = turn.status.isActive
        if !isTurnActive, let cached = AlmaFlatTurnLayoutCache.shared.get(for: turn, toolDisclosureMode: toolDisclosureMode) {
            return cached
        }
        let structuredMarkdownPresent = turn.items.contains {
            if case .markdown(let text) = $0.kind {
                return AlmaThreadTurnView.hasNonWhitespaceContent(text)
            }
            return false
        }
        let hasStructuredThinking = turn.items.contains {
            if case .thinking = $0.kind { return true }
            return false
        }
        let fallbackMarkdownPresent = !structuredMarkdownPresent
            && AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)
        let resolvedSegments = AlmaTimelineSegment.group(
            turn.items,
            isTurnActive: isTurnActive,
            hasAssistantMarkdownFallback: fallbackMarkdownPresent,
            toolDisclosureMode: toolDisclosureMode
        )
        let followedIDs: Set<UUID> = {
            guard isTurnActive else { return [] }
            var result = Set<UUID>()
            var sawFollowing = fallbackMarkdownPresent
            for item in turn.items.reversed() {
                if sawFollowing { result.insert(item.id) }
                switch item.kind {
                case .thinking, .toolCall, .runtimeRequest, .subagent, .userSteerMessage, .error:
                    sawFollowing = true
                case .markdown(let text), .statusNote(let text, _):
                    if AlmaThreadTurnView.hasNonWhitespaceContent(text) {
                        sawFollowing = true
                    }
                }
            }
            return result
        }()
        let flatBlocks = build(
            from: resolvedSegments,
            isTurnActive: isTurnActive,
            followedItemIDs: followedIDs,
            hasFallbackMarkdown: fallbackMarkdownPresent
        )
        let showsThinkingFallback = !hasStructuredThinking && AlmaThreadTurnView.hasNonWhitespaceContent(turn.thinkingText)
        let showsEmptyWaiting = isTurnActive
            && turn.items.isEmpty
            && !AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)
            && !showsThinkingFallback
        let hasReplyContent = structuredMarkdownPresent || fallbackMarkdownPresent
        let result = AlmaFlatTurnLayoutResult(
            blocks: flatBlocks,
            structuredMarkdownPresent: structuredMarkdownPresent,
            fallbackMarkdownPresent: fallbackMarkdownPresent,
            showsThinkingFallback: showsThinkingFallback,
            showsEmptyWaiting: showsEmptyWaiting,
            hasReplyContent: hasReplyContent
        )
        if !isTurnActive {
            AlmaFlatTurnLayoutCache.shared.set(result, for: turn, toolDisclosureMode: toolDisclosureMode)
        }
        return result
    }

    static func build(
        from segments: [AlmaTimelineSegment],
        isTurnActive: Bool,
        followedItemIDs: Set<UUID>,
        hasFallbackMarkdown: Bool
    ) -> [AlmaFlatTurnBlock] {
        var blocks: [AlmaFlatTurnBlock] = []
        var pendingSteps: [AlmaTimelineSegment.ActivityStep] = []
        var pendingThinkingIDs: Set<UUID> = []

        func flushActivity(isTrailing: Bool) {
            guard !pendingSteps.isEmpty else { return }
            let id = "alma-act-\(pendingSteps[0].id)"
            blocks.append(.activityCluster(
                id: id,
                steps: pendingSteps,
                activeThinkingIDs: pendingThinkingIDs,
                isTrailingLive: isTurnActive && isTrailing,
                hasFormalReplyAfter: false
            ))
            pendingSteps.removeAll(keepingCapacity: true)
            pendingThinkingIDs.removeAll(keepingCapacity: true)
        }

        for segment in segments {
            switch segment {
            case .activityGroup(_, let steps):
                pendingSteps.append(contentsOf: steps)
                if isTurnActive {
                    for step in steps {
                        if case .thinking(let itemID, _, _) = step, !followedItemIDs.contains(itemID) {
                            pendingThinkingIDs.insert(itemID)
                        }
                    }
                }
            case .toolGroup(_, let entries):
                for entry in entries {
                    pendingSteps.append(.toolCall(entry))
                }
            case .subagentGroup(let id, let entries):
                flushActivity(isTrailing: false)
                blocks.append(.subagentGroup(id: id, entries: entries))
            case .item(let item):
                switch item.kind {
                case let .thinking(text, _, durationSeconds):
                    pendingSteps.append(.thinking(itemID: item.id, text: text, durationSeconds: durationSeconds))
                    if isTurnActive && !followedItemIDs.contains(item.id) {
                        pendingThinkingIDs.insert(item.id)
                    }
                case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs):
                    pendingSteps.append(.toolCall(AlmaTimelineSegment.ToolCallEntry(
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
                    )))
                case let .runtimeRequest(requestID, title, detail, questions, resolution):
                    if let resolution {
                        pendingSteps.append(.permissionDecision(
                            itemID: item.id,
                            requestID: requestID,
                            title: title,
                            detail: detail,
                            questions: questions,
                            resolution: resolution
                        ))
                    } else {
                        flushActivity(isTrailing: false)
                        blocks.append(.runtimeRequest(
                            id: "req-\(item.id.uuidString)",
                            itemID: item.id,
                            requestID: requestID,
                            title: title,
                            detail: detail,
                            questions: questions,
                            resolution: nil
                        ))
                    }
                case let .markdown(text):
                    guard AlmaThreadTurnView.hasNonWhitespaceContent(text) else { continue }
                    flushActivity(isTrailing: false)
                    let mdStreaming = isTurnActive && !followedItemIDs.contains(item.id)
                    blocks.append(.markdown(id: item.id, text: text, isStreaming: mdStreaming))
                case let .userSteerMessage(text, fullPrompt, attachments, timestamp):
                    flushActivity(isTrailing: false)
                    blocks.append(.userSteer(id: item.id, text: text, fullPrompt: fullPrompt, attachments: attachments, timestamp: timestamp))
                case let .statusNote(text, isError):
                    flushActivity(isTrailing: false)
                    blocks.append(.statusNote(id: item.id, text: text, isError: isError))
                case let .error(message):
                    flushActivity(isTrailing: false)
                    blocks.append(.error(id: item.id, message: message))
                case .subagent(let id, let title, let role, let agentType, let modelID, let status, let prompt, let resultText, let errorMessage, let childThreadID, let childSessionID, let usage, let durationMs):
                    flushActivity(isTrailing: false)
                    let entry = AlmaTimelineSegment.SubagentEntry(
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
                    )
                    blocks.append(.subagentGroup(id: "sub-\(item.id.uuidString)", entries: [entry]))
                }
            }
        }

        flushActivity(isTrailing: !hasFallbackMarkdown)

        var seenFormalReply = hasFallbackMarkdown
        for index in blocks.indices.reversed() {
            switch blocks[index] {
            case .markdown:
                seenFormalReply = true
            case let .activityCluster(id, steps, activeThinkingIDs, isTrailingLive, _):
                blocks[index] = .activityCluster(
                    id: id,
                    steps: steps,
                    activeThinkingIDs: activeThinkingIDs,
                    isTrailingLive: isTrailingLive,
                    hasFormalReplyAfter: seenFormalReply
                )
            default:
                break
            }
        }
        return blocks
    }
}

// MARK: - 1:1 Alma Flat Turn View

struct AlmaFlatTurnView: View, Equatable {
    nonisolated static func == (lhs: AlmaFlatTurnView, rhs: AlmaFlatTurnView) -> Bool {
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
            && (lhs.onShowRollbackSheet != nil) == (rhs.onShowRollbackSheet != nil)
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
    nonisolated(unsafe) var onShowRollbackSheet: ((Bool) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @State private var assistantHoverRelay = AlmaHoverRelay()
    @State private var copiedAssistantReply = false
    @State private var changedFilesExpanded = false
    @State private var changedFilesShowAllRows = false
    @State private var showTracePopover = false

    private var hasStructuredMarkdown: Bool {
        turn.items.contains {
            if case .markdown(let text) = $0.kind {
                return AlmaThreadTurnView.hasNonWhitespaceContent(text)
            }
            return false
        }
    }

    private var hasStructuredThinking: Bool {
        turn.items.contains {
            if case .thinking = $0.kind { return true }
            return false
        }
    }

    private var itemsFollowedBySubsequentOperation: Set<UUID> {
        let fallbackPresent = !hasStructuredMarkdown && AlmaThreadTurnView.hasNonWhitespaceContent(turn.assistantMarkdown)
        var result = Set<UUID>()
        var sawFollowing = fallbackPresent
        for item in turn.items.reversed() {
            if sawFollowing { result.insert(item.id) }
            switch item.kind {
            case .thinking, .toolCall, .runtimeRequest, .subagent, .userSteerMessage, .error:
                sawFollowing = true
            case .markdown(let text), .statusNote(let text, _):
                if AlmaThreadTurnView.hasNonWhitespaceContent(text) {
                    sawFollowing = true
                }
            }
        }
        return result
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

    static func workedDurationLabel(for turn: AgentTurnRecord) -> String? {
        guard !turn.status.isActive else { return nil }
        let hasToolWork = turn.items.contains {
            if case .toolCall = $0.kind { return true }
            return false
        }
        guard hasToolWork else { return nil }
        let totalSeconds: Int = {
            if let ms = turn.trace?.durationMs, ms >= 1000 {
                return Int((Double(ms) / 1000.0).rounded())
            }
            if let finishedAt = turn.finishedAt {
                return max(0, Int(finishedAt.timeIntervalSince(turn.startedAt).rounded()))
            }
            return 0
        }()
        guard totalSeconds >= 1 else { return nil }
        if totalSeconds < 60 { return "\(totalSeconds)s" }
        return "\(totalSeconds / 60)m \(totalSeconds % 60)s"
    }

    private var workedDurationLabel: String? {
        Self.workedDurationLabel(for: turn)
    }

    var body: some View {
        let isTurnActive = turn.status.isActive
        let layout = AlmaFlatTurnLayoutBuilder.resolve(for: turn, toolDisclosureMode: toolDisclosureMode)
        let flatBlocks = layout.blocks
        let fallbackMarkdownPresent = layout.fallbackMarkdownPresent
        let showsThinkingFallback = layout.showsThinkingFallback
        let showsEmptyWaiting = layout.showsEmptyWaiting
        let hasReplyContent = layout.hasReplyContent

        VStack(alignment: .leading, spacing: 14) {
            if let handover {
                AlmaTimelineHandoverDivider(handover: handover)
            }

            userBubbleRow

            VStack(alignment: .leading, spacing: 10) {
                if showsThinkingFallback {
                    let fallbackStep = AlmaTimelineSegment.ActivityStep.thinking(
                        itemID: turn.id,
                        text: turn.thinkingText,
                        durationSeconds: turn.thinkingDurationSeconds
                    )
                    AlmaFlatActivityView(
                        clusterID: "fallback-think-\(turn.id.uuidString)",
                        steps: [fallbackStep],
                        activeThinkingIDs: isTurnActive && !fallbackMarkdownPresent ? [turn.id] : [],
                        isTurnActive: isTurnActive,
                        isTrailingLive: isTurnActive && !fallbackMarkdownPresent,
                        hasFormalReplyAfter: fallbackMarkdownPresent,
                        repoRootPath: repoRootPath,
                        fallbackThinkingDuration: turn.thinkingDurationSeconds,
                        toolDisclosureMode: toolDisclosureMode
                    )
                    .equatable()
                }

                ForEach(flatBlocks) { block in
                    renderBlock(block, isTurnActive: isTurnActive)
                }

                if fallbackMarkdownPresent {
                    AlmaMarkdownView(
                        markdown: turn.assistantMarkdown,
                        repoRootPath: repoRootPath,
                        isStreaming: isTurnActive,
                        useLazyLayout: AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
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

                if showsEmptyWaiting {
                    AlmaActivityOrbRow(
                        kind: .analyzing,
                        label: L("Analyzing…", "正在分析…"),
                        delayAppear: false
                    )
                }

                if case .failed(let errorMessage) = turn.status, !errorMessage.isEmpty {
                    AlmaFlatErrorBannerView(message: errorMessage).equatable()
                }

                let showInlineTrace = !suppressInlineTraceFooter && (workedDurationLabel != nil || turn.trace != nil)
                if !isTurnActive && (!turn.changedFiles.isEmpty || hasReplyContent || showInlineTrace) {
                    AlmaFlatAssistantFooterView(
                        turn: turn,
                        turnNumber: turnNumber,
                        repoRootPath: repoRootPath,
                        availableContentWidth: availableContentWidth,
                        suppressInlineTraceFooter: suppressInlineTraceFooter,
                        hasReplyContent: hasReplyContent,
                        hoverRelay: assistantHoverRelay,
                        isChangedFilesExpanded: changedFilesExpanded,
                        onToggleChangedFiles: {
                            withAnimation(.almaEaseOut(duration: 0.18)) {
                                changedFilesExpanded.toggle()
                            }
                        },
                        onOpenChangedFileDiff: onOpenChangedFileDiff,
                        onAskSelectionInCurrentThread: onAskSelectionInCurrentThread,
                        onCiteSelectionInCurrentThread: onCiteSelectionInCurrentThread,
                        onOpenSelectionInSideChat: onOpenSelectionInSideChat
                    )
                    .equatable()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .almaScrollGatedHover { hovering in
                if assistantHoverRelay.isHovering != hovering {
                    assistantHoverRelay.isHovering = hovering
                }
            }
        }
    }

    @ViewBuilder
    private func renderBlock(_ block: AlmaFlatTurnBlock, isTurnActive: Bool) -> some View {
        switch block {
        case let .activityCluster(id, steps, activeThinkingIDs, isTrailingLive, hasFormalReplyAfter):
            AlmaFlatActivityView(
                clusterID: id,
                steps: steps,
                activeThinkingIDs: activeThinkingIDs,
                isTurnActive: isTurnActive,
                isTrailingLive: isTrailingLive,
                hasFormalReplyAfter: hasFormalReplyAfter,
                repoRootPath: repoRootPath,
                fallbackThinkingDuration: turn.thinkingDurationSeconds,
                toolDisclosureMode: toolDisclosureMode
            )
            .equatable()

        case let .markdown(_, text, isStreaming):
            AlmaMarkdownView(
                markdown: text,
                repoRootPath: repoRootPath,
                isStreaming: isStreaming,
                useLazyLayout: AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                    markdownByteCount: text.utf8.count,
                    isTurnActive: isTurnActive,
                    isSegmentStreaming: isStreaming,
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

        case let .userSteer(itemID, text, fullPrompt, attachments, timestamp):
            AlmaFlatUserBubbleView(
                persistenceKey: "steer-\(itemID.uuidString)",
                text: text,
                fullPrompt: fullPrompt,
                attachments: attachments,
                timestamp: timestamp,
                turnNumber: nil,
                animateEntry: animatedSteerItemIDs.contains(itemID),
                onPreviewImage: onPreviewImage,
                onNavigateToCitation: onNavigateToCitation,
                onOpenThreadReference: onOpenReferencedThread,
                onOpenSessionReference: onOpenSessionReference,
                onOpenQuotedCodeLocation: onOpenQuotedCodeLocation
            )
            .equatable()

        case let .subagentGroup(_, entries):
            AlmaSubagentGroupView(
                entries: entries,
                liveActivitiesBySubagentID: subagentLiveActivitiesByID,
                onOpenSubagent: onOpenSubagent,
                onPreviewSubagentSession: onPreviewSubagentSession,
                onPreviewSubagentResult: onPreviewSubagentResult
            )
            .equatable()

        case let .runtimeRequest(_, _, requestID, title, detail, questions, resolution):
            AlmaFlatRuntimeRequestBlockView(
                requestID: requestID,
                title: title,
                detail: detail,
                questions: questions,
                resolution: resolution,
                hidePendingInteractiveQuestions: hidePendingInteractiveQuestions,
                repoRootPath: repoRootPath,
                initialDraft: questionDraftsByRequestID[requestID],
                onDraftChange: { draft in
                    onUpdateQuestionDraft?(requestID, draft)
                },
                onResolve: { res in
                    onResolveRuntimeRequest?(requestID, res)
                }
            )

        case let .statusNote(_, text, isError):
            AlmaFlatStatusNoteView(
                text: text,
                isError: isError,
                repoRootPath: repoRootPath
            )
            .equatable()

        case let .error(_, message):
            AlmaFlatErrorBannerView(message: message).equatable()
        }
    }

    private var userBubbleRow: some View {
        let rollbackAction: ((Bool) -> Void)? = canOfferFileRollback ? { rollbackConversationToo in
            if let onRequestRollbackFiles {
                onRequestRollbackFiles(turn, turnNumber, rollbackConversationToo)
            } else {
                onShowRollbackSheet?(rollbackConversationToo)
            }
        } : nil
        let rewindAction: (() -> Void)? = onRewindConversation.map { callback in
            { callback(turn.id) }
        }
        return AlmaFlatUserBubbleView(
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

    nonisolated static func estimatedChangedFileChipWidth(
        for file: TurnChangedFile,
        scale: CGFloat = 1.0
    ) -> CGFloat {
        let name = URL(fileURLWithPath: file.path).lastPathComponent
        let statusCount = max(1, file.statusCode.count)
        let statusWidth = CGFloat(statusCount) * 6.0 * scale
        var nameWidth: CGFloat = 0
        for scalar in name.unicodeScalars {
            nameWidth += (scalar.isASCII ? 6.45 : 10.5) * scale
        }
        var contentWidth = statusWidth + 5.0 + nameWidth
        if file.additions > 0 {
            let addText = "+\(file.additions)"
            contentWidth += 5.0 + CGFloat(addText.count) * 5.9 * scale
        }
        if file.deletions > 0 {
            let delText = "-\(file.deletions)"
            contentWidth += 5.0 + CGFloat(delText.count) * 5.9 * scale
        }
        return ceil(contentWidth + 17.0)
    }

    nonisolated static func changedFilesThreeRowLimit(
        files: [TurnChangedFile],
        availableWidth: CGFloat?,
        scale: CGFloat = 1.0,
        maxRows: Int = 3
    ) -> Int {
        guard !files.isEmpty else { return 0 }
        let innerWidth = max(180, availableWidth ?? 720)
        let spacing: CGFloat = 6

        var row = 1
        var rowWidth: CGFloat = 0

        for (index, file) in files.enumerated() {
            let chipWidth = min(innerWidth, estimatedChangedFileChipWidth(for: file, scale: scale))
            if rowWidth > 0 && rowWidth + spacing + chipWidth > innerWidth {
                row += 1
                if row > maxRows {
                    return index
                }
                rowWidth = chipWidth
            } else {
                rowWidth = rowWidth == 0 ? chipWidth : rowWidth + spacing + chipWidth
            }
        }
        return files.count
    }
}

struct AlmaFlatErrorBannerView: View, Equatable {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.ui(size: 12))
                .foregroundStyle(Color.difRemoved)
                .padding(.top, 1)
            Text(message)
                .font(.ui(size: 12))
                .foregroundStyle(Color.difText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difRemoved.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difRemoved.opacity(0.32), lineWidth: 0.75))
    }
}

struct AlmaFlatStatusNoteView: View, Equatable {
    let text: String
    let isError: Bool
    let repoRootPath: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.ui(size: 11))
                .foregroundStyle(isError ? Color.difRemoved : Color.difText3)
            Text(AlmaPathFormatter.shortenPaths(in: text, repoRootPath: repoRootPath))
                .font(.code(11))
                .foregroundStyle(isError ? Color.difRemoved : Color.difText2)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isError ? Color.difRemoved.opacity(0.08) : Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(isError ? Color.difRemoved.opacity(0.28) : Color.difHairline, lineWidth: 0.75))
    }
}

struct AlmaFlatRuntimeRequestBlockView: View {
    let requestID: String
    let title: String
    let detail: String?
    let questions: [UserInputQuestion]
    let resolution: RuntimeRequestResolution?
    let hidePendingInteractiveQuestions: Bool
    let repoRootPath: String?
    let initialDraft: RuntimeRequestDraft?
    let onDraftChange: (RuntimeRequestDraft) -> Void
    let onResolve: (RuntimeRequestResolution) -> Void

    var body: some View {
        if hidePendingInteractiveQuestions && resolution == nil && !questions.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difAccent)
                Text(L("Waiting for your selection in the interactive prompt below…", "请在下方弹出的选择卡片中作答…"))
                    .font(.ui(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
        } else {
            AlmaRuntimeRequestCard(
                requestID: requestID,
                title: title,
                detail: detail,
                questions: questions,
                resolution: resolution,
                repoRootPath: repoRootPath,
                initialDraft: initialDraft,
                onDraftChange: onDraftChange,
                onResolve: onResolve
            )
        }
    }
}

struct AlmaFlatAssistantFooterView: View, Equatable {
    nonisolated static func == (lhs: AlmaFlatAssistantFooterView, rhs: AlmaFlatAssistantFooterView) -> Bool {
        turnsEqualFast(lhs.turn, rhs.turn)
            && lhs.turnNumber == rhs.turnNumber
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.availableContentWidth == rhs.availableContentWidth
            && lhs.suppressInlineTraceFooter == rhs.suppressInlineTraceFooter
            && lhs.hasReplyContent == rhs.hasReplyContent
            && lhs.hoverRelay === rhs.hoverRelay
            && lhs.isChangedFilesExpanded == rhs.isChangedFilesExpanded
            && (lhs.onOpenChangedFileDiff != nil) == (rhs.onOpenChangedFileDiff != nil)
            && (lhs.onAskSelectionInCurrentThread != nil) == (rhs.onAskSelectionInCurrentThread != nil)
            && (lhs.onCiteSelectionInCurrentThread != nil) == (rhs.onCiteSelectionInCurrentThread != nil)
            && (lhs.onOpenSelectionInSideChat != nil) == (rhs.onOpenSelectionInSideChat != nil)
    }

    let turn: AgentTurnRecord
    let turnNumber: Int
    let repoRootPath: String?
    let availableContentWidth: CGFloat?
    let suppressInlineTraceFooter: Bool
    let hasReplyContent: Bool
    let hoverRelay: AlmaHoverRelay
    let isChangedFilesExpanded: Bool
    let onToggleChangedFiles: () -> Void
    nonisolated(unsafe) var onOpenChangedFileDiff: ((TurnChangedFile) -> Void)? = nil
    nonisolated(unsafe) var onAskSelectionInCurrentThread: ((String) -> Void)? = nil
    nonisolated(unsafe) var onCiteSelectionInCurrentThread: ((UUID, String, String?, String?, String?) -> Void)? = nil
    nonisolated(unsafe) var onOpenSelectionInSideChat: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.almaTimelineRowStateStore) private var rowStateStore
    @State private var copiedAssistantReply = false
    @State private var changedFilesShowAllRows = false
    @State private var showTracePopover = false
    @State private var syncedTurnID: UUID? = nil
    @State private var copiedResetTask: Task<Void, Never>?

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
        let isSynced = syncedTurnID == turn.id
        let effectiveCopiedAssistantReply = isSynced ? copiedAssistantReply : false
        let effectiveShowTracePopover = isSynced ? showTracePopover : false
        let totalAdd = turn.changedFiles.reduce(0) { $0 + $1.additions }
        let totalDel = turn.changedFiles.reduce(0) { $0 + $1.deletions }
        let workedDurationLabel = AlmaFlatTurnView.workedDurationLabel(for: turn)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if !suppressInlineTraceFooter, let worked = workedDurationLabel {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                            .font(.ui(size: 11))
                        Text(L("Worked for \(worked)", "耗时 \(worked)"))
                            .font(.ui(size: 11.5))
                    }
                    .foregroundStyle(Color.difText3)
                }

                if !turn.changedFiles.isEmpty {
                    Button(action: onToggleChangedFiles) {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.badge.gearshape")
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difAdded)
                            Text(L("\(turn.changedFiles.count) files", "\(turn.changedFiles.count) 个文件"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText2)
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
                            AlmaCollapsibleChevron(isExpanded: isChangedFilesExpanded, size: 8)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.difPanel))
                        .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .difHelp(isChangedFilesExpanded ? L("Collapse changed files", "收起变更文件列表") : L("Expand changed files", "展开变更文件列表"))
                }

                AlmaHoverGatedContent(relay: hoverRelay) { isHovering in
                    let showActions = isHovering || effectiveCopiedAssistantReply || effectiveShowTracePopover
                    HStack(spacing: 4) {
                        if hasReplyContent {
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
                                flatActionLabel(
                                    icon: effectiveCopiedAssistantReply ? "checkmark" : "doc.on.doc",
                                    title: effectiveCopiedAssistantReply ? L("Copied", "已复制") : L("Copy", "复制"),
                                    tint: effectiveCopiedAssistantReply ? .difAdded : .difText2
                                )
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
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
                                    flatActionLabel(icon: "quote.bubble", title: L("Quote", "引用"), tint: .difText2)
                                }
                                .buttonStyle(.plain)
                                .difHelp(L("Quote this reply into the current composer", "引用本条回复内容到当前输入框"))
                            }

                            if let onOpenSelectionInSideChat {
                                Button {
                                    onOpenSelectionInSideChat(selectionExcerpt())
                                } label: {
                                    flatActionLabel(icon: "bubble.left.and.bubble.right", title: L("Side Chat", "旁聊"), tint: .difAccent)
                                }
                                .buttonStyle(.plain)
                                .difHelp(L("Open this reply in side chat", "在旁聊中围绕本条回复继续追问"))
                            }
                        }

                        if !suppressInlineTraceFooter, turn.trace != nil {
                            Button {
                                if syncedTurnID != turn.id {
                                    restoreFooterState(for: turn.id, resetOnMissing: true)
                                }
                                showTracePopover.toggle()
                            } label: {
                                flatActionLabel(icon: "info.circle", title: nil, tint: .difText3)
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Inspect token usage and latency", "查看 Token 用量与耗时详情"))
                            .popover(isPresented: $showTracePopover, arrowEdge: .bottom) {
                                tracePopoverContent
                            }
                        }
                    }
                    .opacity(showActions ? 1 : 0)
                    .allowsHitTesting(showActions)
                    .animation(.easeOut(duration: 0.15), value: showActions)
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            if !turn.changedFiles.isEmpty && isChangedFilesExpanded {
                changedFilesGrid
            }
        }
        .onAppear {
            restoreFooterState(for: turn.id, resetOnMissing: false)
        }
        .onChange(of: turn.id) { _, newTurnID in
            restoreFooterState(for: newTurnID, resetOnMissing: true)
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
    }

    private func restoreFooterState(for targetTurnID: UUID, resetOnMissing: Bool) {
        copiedResetTask?.cancel()
        copiedResetTask = nil
        copiedAssistantReply = false
        showTracePopover = false
        if let saved = rowStateStore?.changedFilesShowAllByTurnID[targetTurnID] {
            changedFilesShowAllRows = saved
        } else if resetOnMissing || (rowStateStore != nil && syncedTurnID != targetTurnID) {
            changedFilesShowAllRows = false
        }
        syncedTurnID = targetTurnID
    }

    private func flatActionLabel(icon: String, title: String?, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.ui(size: 11, weight: .medium))
            if let title {
                Text(title)
                    .font(.ui(size: 11, weight: .medium))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, title == nil ? 5 : 7)
        .padding(.vertical, 3.5)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difHover.opacity(0.65)))
    }

    @ViewBuilder
    private var changedFilesGrid: some View {
        let isSynced = syncedTurnID == turn.id
        let effectiveShowAllRows = isSynced
            ? changedFilesShowAllRows
            : (rowStateStore?.changedFilesShowAllByTurnID[turn.id] ?? false)
        let visibleLimit = AlmaFlatTurnView.changedFilesThreeRowLimit(
            files: turn.changedFiles,
            availableWidth: availableContentWidth ?? envMaxWidth,
            scale: UI.scale
        )
        let hasOverflowRows = visibleLimit < turn.changedFiles.count
        let displayedFiles = (hasOverflowRows && !effectiveShowAllRows)
            ? Array(turn.changedFiles.prefix(visibleLimit))
            : turn.changedFiles
        let hiddenCount = max(0, turn.changedFiles.count - visibleLimit)

        VStack(alignment: .leading, spacing: 6) {
            AlmaWrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(displayedFiles) { file in
                    changedFileChip(file)
                }
            }

            if hasOverflowRows {
                Button {
                    let next = !effectiveShowAllRows
                    if syncedTurnID != turn.id {
                        restoreFooterState(for: turn.id, resetOnMissing: true)
                    }
                    withAnimation(.almaEaseOut(duration: 0.18)) {
                        changedFilesShowAllRows = next
                    }
                    rowStateStore?.changedFilesShowAllByTurnID[turn.id] = next
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: effectiveShowAllRows ? "chevron.up" : "chevron.down")
                            .font(.ui(size: 9.5, weight: .semibold))
                        Text(
                            effectiveShowAllRows
                                ? L("Collapse to 3 rows", "收起为前 3 行")
                                : (hiddenCount == 1
                                    ? L("Show 1 more file", "展开其余 1 个文件")
                                    : L("Show \(hiddenCount) more files", "展开其余 \(hiddenCount) 个文件"))
                        )
                        .font(.ui(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difPanel))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 2)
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
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.7))
        }
        .buttonStyle(.plain)
        .difHelp(file.path)
    }

    @ViewBuilder
    private var tracePopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Message Metrics", "回复指标"))
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText)

            if let trace = turn.trace {
                VStack(alignment: .leading, spacing: 5) {
                    if let input = trace.inputTokens {
                        traceRow(L("Input tokens", "输入 Token"), formatTokenCount(input))
                    }
                    if let output = trace.outputTokens {
                        traceRow(L("Output tokens", "输出 Token"), formatTokenCount(output))
                    }
                    if let reasoning = trace.reasoningTokens, reasoning > 0 {
                        traceRow(L("Reasoning tokens", "思考 Token"), formatTokenCount(reasoning))
                    }
                    if let cached = trace.cachedInputTokens, cached > 0 {
                        let cacheStr: String = if let rate = trace.cacheHitRate {
                            "\(formatTokenCount(cached)) (\(AlmaMessageTraceFooter.formatCacheHitPercentage(rate)))"
                        } else {
                            formatTokenCount(cached)
                        }
                        traceRow(L("Cache read", "缓存命中"), cacheStr, valueColor: .difAdded)
                    }
                    if let total = trace.totalTokens {
                        traceRow(L("Total tokens", "总 Token"), formatTokenCount(total))
                    }
                    if let credits = trace.creditsUsed {
                        traceRow(L("Credits used", "消耗积分"), ProviderUsageParser.formatCredits(credits))
                    }
                    if let orig = trace.originalCredits, orig > (trace.creditsUsed ?? -1) + 0.0001 {
                        traceRow(L("Original credits", "原价积分"), ProviderUsageParser.formatCredits(orig))
                    }
                    if let ttft = trace.firstTokenLatencyMs, ttft >= 0 {
                        traceRow(L("TTFT", "首字延迟"), formatLatencySeconds(ttft))
                    }
                    if let dur = trace.durationMs, dur > 0 {
                        traceRow(L("Duration", "总耗时"), formatDurationMs(dur))
                    }
                    if let stop = trace.stopReason, !stop.isEmpty {
                        traceRow(L("Stop reason", "结束原因"), stop)
                    }
                    if let finishedAt = turn.finishedAt {
                        traceRow(L("Finished", "完成时间"), formatClockTime(finishedAt))
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 210)
    }

    private func traceRow(_ label: String, _ value: String, valueColor: Color = .difText) -> some View {
        HStack {
            Text(label)
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText2)
            Spacer(minLength: 16)
            Text(value)
                .font(.code(11, weight: .medium))
                .foregroundStyle(valueColor)
        }
    }

    private func selectionExcerpt() -> String {
        let trimmed = assistantPlainTextForActions.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 280 { return trimmed }
        return String(trimmed.prefix(280)) + "…"
    }

    private func flashAssistantCopied() {
        if syncedTurnID != turn.id {
            restoreFooterState(for: turn.id, resetOnMissing: true)
        }
        copiedResetTask?.cancel()
        copiedAssistantReply = true
        let targetTurnID = turn.id
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            guard !Task.isCancelled, turn.id == targetTurnID else { return }
            copiedAssistantReply = false
            copiedResetTask = nil
        }
    }
}

// MARK: - 1:1 Alma User Bubble (Flat Theme Fill + Asymmetric Corners)

struct AlmaFlatUserBubbleView: View, Equatable {
    nonisolated static func == (lhs: AlmaFlatUserBubbleView, rhs: AlmaFlatUserBubbleView) -> Bool {
        lhs.turnID == rhs.turnID
            && lhs.persistenceKey == rhs.persistenceKey
            && lhs.text == rhs.text
            && lhs.fullPrompt == rhs.fullPrompt
            && lhs.attachments == rhs.attachments
            && lhs.timestamp == rhs.timestamp
            && lhs.turnNumber == rhs.turnNumber
            && lhs.guestSenderName == rhs.guestSenderName
            && lhs.animateEntry == rhs.animateEntry
            && (lhs.onPreviewImage != nil) == (rhs.onPreviewImage != nil)
            && (lhs.onRewind != nil) == (rhs.onRewind != nil)
            && (lhs.onRollbackFiles != nil) == (rhs.onRollbackFiles != nil)
            && (lhs.onNavigateToCitation != nil) == (rhs.onNavigateToCitation != nil)
            && (lhs.onOpenThreadReference != nil) == (rhs.onOpenThreadReference != nil)
            && (lhs.onOpenSessionReference != nil) == (rhs.onOpenSessionReference != nil)
            && (lhs.onOpenQuotedCodeLocation != nil) == (rhs.onOpenQuotedCodeLocation != nil)
    }

    var turnID: UUID? = nil
    var persistenceKey: String? = nil
    let text: String
    var fullPrompt: String? = nil
    var attachments: [ChatAttachment] = []
    let timestamp: Date
    var turnNumber: Int? = nil
    var guestSenderName: String? = nil
    var animateEntry: Bool = false
    nonisolated(unsafe) var onPreviewImage: (([ChatAttachment], UUID) -> Void)? = nil
    nonisolated(unsafe) var onRewind: (() -> Void)? = nil
    nonisolated(unsafe) var onRollbackFiles: ((_ rollbackConversationToo: Bool) -> Void)? = nil
    nonisolated(unsafe) var onNavigateToCitation: ((AssistantCitation) -> Void)? = nil
    nonisolated(unsafe) var onOpenThreadReference: ((AssistantCitationCodec.ThreadLinkReference) -> Void)? = nil
    nonisolated(unsafe) var onOpenSessionReference: ((SessionReference) -> Void)? = nil
    nonisolated(unsafe) var onOpenQuotedCodeLocation: ((AlmaUserQuotedCodeBlock) -> Void)? = nil

    @Environment(\.almaMarkdownMaxWidth) private var envMaxWidth
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentMessageFlightCoordinator) private var flightCoordinator
    @Environment(\.almaTimelineRowStateStore) private var rowStateStore
    @State private var hoverRelay = AlmaHoverRelay()
    @State private var showFullPrompt = false
    @State private var isLongTextExpanded = false
    @State private var copiedPrompt = false
    @State private var syncedPersistenceKey: String? = nil
    @State private var hasSyncedPersistenceState = false
    @State private var copiedResetTask: Task<Void, Never>?

    private var resolvedPersistenceKey: String? {
        persistenceKey ?? turnID?.uuidString
    }

    var body: some View {
        let resolvedKey = resolvedPersistenceKey
        let isSynced = hasSyncedPersistenceState && syncedPersistenceKey == resolvedKey
        let savedState: AlmaTimelineRowStateStore.UserBubbleState? = (!isSynced ? resolvedKey.flatMap { rowStateStore?.userBubbleStatesByKey[$0] } : nil)
        let effectiveShowFullPrompt = isSynced ? showFullPrompt : (savedState?.showFullPrompt ?? false)
        let effectiveIsLongTextExpanded = isSynced ? isLongTextExpanded : (savedState?.isLongTextExpanded ?? false)
        let effectiveCopiedPrompt = isSynced ? copiedPrompt : false

        let imageAttachments = attachments.filter { $0.kind == .image }
        let fileAttachments = attachments.filter { $0.kind != .image }
        let extracted = AlmaUserBubbleBlock.extractBubbleContent(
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
        let showTextBubble = hasProse || hasQuotedCode || hasStructuredRefs || !fileAttachments.isEmpty || (hasExpandablePrompt && effectiveShowFullPrompt)
        // 1:1 Alma `rounded-[24px_4px_24px_24px]` asymmetric chat bubble silhouette.
        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 22,
            bottomLeadingRadius: 22,
            bottomTrailingRadius: 22,
            topTrailingRadius: 5,
            style: .continuous
        )
        let maxBubbleWidth = envMaxWidth.map { min(640, max(120, $0 * 0.80)) } ?? 640
        let userFontSize = CGFloat(Settings.shared.markdownFontSize)
        let measurementText = AlmaUserBubbleLayoutPolicy.displayMeasurementText(for: proseText)
        let isLongTextCollapsible = hasProse && AlmaUserBubbleLayoutPolicy.shouldCollapseLongText(
            measurementText,
            maxBubbleWidth: maxBubbleWidth,
            fontSize: userFontSize
        )
        let collapsedLineLimit = AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
            for: proseText,
            maxBubbleWidth: maxBubbleWidth,
            fontSize: userFontSize,
            isExpanded: effectiveIsLongTextExpanded
        )
        let isHiddenForFlight = turnID.map { flightCoordinator?.hiddenTurnIDs.contains($0) ?? false } ?? false
        let handledByFlight = turnID.map { flightCoordinator?.flightHandledTurnIDs.contains($0) ?? false } ?? false
        let isAwaitingFlightTarget = turnID != nil && flightCoordinator?.activeFlight?.targetTurnID == turnID
        let dark = colorScheme == .dark
        let trimmedGuestName = guestSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedGuestName = (trimmedGuestName?.isEmpty == false) ? trimmedGuestName : nil
        let bubbleFill = resolvedGuestName != nil
            ? Color.purple.opacity(dark ? 0.16 : 0.08)
            : (dark ? Color.difElevated : Color.difPanel)
        let bubbleBorder = resolvedGuestName != nil
            ? Color.purple.opacity(dark ? 0.42 : 0.30)
            : (dark ? Color.difHairline : Color.difBorder.opacity(0.75))

        VStack(alignment: .trailing, spacing: 4) {
            if !imageAttachments.isEmpty || showTextBubble {
                HStack {
                    Spacer(minLength: 44)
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
                            .background(Capsule().fill(Color.purple.opacity(dark ? 0.18 : 0.11)))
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
                                    .background(Capsule().fill(Color.purple.opacity(dark ? 0.18 : 0.11)))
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
                                    isDark: dark,
                                    collapsedLineLimit: collapsedLineLimit,
                                    onNavigateToCitation: onNavigateToCitation,
                                    onOpenThreadReference: onOpenThreadReference,
                                    onOpenSessionReference: onOpenSessionReference,
                                    onOpenQuotedCodeLocation: onOpenQuotedCodeLocation
                                )

                                if isLongTextCollapsible {
                                    Button {
                                        let next = !effectiveIsLongTextExpanded
                                        if !hasSyncedPersistenceState || syncedPersistenceKey != resolvedKey {
                                            restoreBubbleState(for: resolvedKey, resetOnMissing: true)
                                        }
                                        withAnimation(.timingCurve(0.30, 0.0, 0.20, 1.0, duration: 0.24)) {
                                            isLongTextExpanded = next
                                        }
                                        persistBubbleState(
                                            for: resolvedKey,
                                            showFullPrompt: showFullPrompt,
                                            isLongTextExpanded: next
                                        )
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(effectiveIsLongTextExpanded ? L("Show less", "收起") : L("Show more", "展开全部"))
                                                .font(.ui(size: 11, weight: .medium))
                                            Image(systemName: effectiveIsLongTextExpanded ? "chevron.up" : "chevron.down")
                                                .font(.ui(size: 9, weight: .semibold))
                                        }
                                        .foregroundStyle(Color.difAccent)
                                        .padding(.top, 5)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .difHelp(effectiveIsLongTextExpanded ? L("Collapse long message", "收起长消息") : L("Expand full message", "展开查看完整消息"))
                                }

                                if hasExpandablePrompt && effectiveShowFullPrompt, let full = fullPrompt {
                                    ScrollView {
                                        Text(full)
                                            .font(.code(10.5))
                                            .foregroundStyle(Color.difText2)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .frame(maxHeight: 180)
                                    .padding(8)
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difWindow.opacity(0.6)))
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.7))
                                    .padding(.top, (hasText || !fileAttachments.isEmpty) ? 8 : 0)
                                }
                            }
                            .padding(.horizontal, 15)
                            .padding(.vertical, 10)
                            .background(bubbleShape.fill(bubbleFill))
                            .clipShape(bubbleShape)
                            .overlay(bubbleShape.strokeBorder(bubbleBorder, lineWidth: 0.75))
                            .modifier(AlmaUserMessageEntryModifier(
                                shouldAnimate: animateEntry && !handledByFlight,
                                bubbleShape: bubbleShape,
                                useExteriorShadow: false
                            ))
                            .frame(maxWidth: maxBubbleWidth, alignment: .trailing)
                        }
                    }
                    .opacity(isHiddenForFlight ? 0 : 1)
                    .modifier(OptionalFlightTargetMeasurer(
                        isActive: isAwaitingFlightTarget,
                        turnID: turnID,
                        coordinator: flightCoordinator
                    ))
                }
            }

            HStack(spacing: 5) {
                Spacer()
                AlmaHoverGatedContent(relay: hoverRelay) { isHovering in
                    let showTools = isHovering || effectiveCopiedPrompt || effectiveShowFullPrompt
                    HStack(spacing: 4) {
                        if let full = fullPrompt, full != text {
                            Button {
                                let next = !effectiveShowFullPrompt
                                if !hasSyncedPersistenceState || syncedPersistenceKey != resolvedKey {
                                    restoreBubbleState(for: resolvedKey, resetOnMissing: true)
                                }
                                withAnimation(.almaEaseOut(duration: 0.18)) {
                                    showFullPrompt = next
                                }
                                persistBubbleState(
                                    for: resolvedKey,
                                    showFullPrompt: next,
                                    isLongTextExpanded: isLongTextExpanded
                                )
                            } label: {
                                bubbleFooterIcon(effectiveShowFullPrompt ? "chevron.down" : "text.alignleft", tint: .difText2)
                            }
                            .buttonStyle(.plain)
                            .difHelp(effectiveShowFullPrompt ? L("Hide Full Context", "收起完整上下文") : L("Show Full Context", "查看完整上下文"))
                        }

                        if hasText || !attachments.isEmpty {
                            Button {
                                AgentSnapshotClipboard.copyUserMessage(text: trimmedText, attachments: attachments)
                                flashCopied()
                            } label: {
                                bubbleFooterIcon(effectiveCopiedPrompt ? "checkmark" : "doc.on.doc", tint: effectiveCopiedPrompt ? .difAdded : .difText2)
                            }
                            .buttonStyle(.plain)
                            .difHelp(effectiveCopiedPrompt ? L("Copied", "已复制") : L("Copy message", "复制"))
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
                                bubbleFooterIcon("arrow.uturn.backward", tint: .difText2)
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .difHelp(L("Rollback conversation or files…", "回滚会话或文件…"))
                        }
                    }
                    .opacity(showTools ? 1 : 0)
                    .allowsHitTesting(showTools)
                    .animation(.easeOut(duration: 0.14), value: showTools)
                }

                let footerLabel = turnNumber.map { "#\($0) · \(formatClockTime(timestamp))" } ?? formatClockTime(timestamp)
                Text(footerLabel)
                    .font(.code(10))
                    .foregroundStyle(Color.difText3)
                    .difHelp(formatFullDateTime(timestamp))
            }
            .frame(height: 20)
            .padding(.trailing, 4)
            .opacity(isHiddenForFlight ? 0 : 1)
        }
        .almaScrollGatedHover { hovering in
            if hoverRelay.isHovering != hovering {
                hoverRelay.isHovering = hovering
            }
        }
        .onAppear {
            restoreBubbleState(for: resolvedKey, resetOnMissing: false)
        }
        .onChange(of: resolvedKey) { _, newKey in
            restoreBubbleState(for: newKey, resetOnMissing: true)
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
            hoverRelay.clearAllHover()
        }
    }

    private func restoreBubbleState(for key: String?, resetOnMissing: Bool) {
        copiedResetTask?.cancel()
        copiedResetTask = nil
        copiedPrompt = false
        hoverRelay.clearAllHover()
        if let key, let saved = rowStateStore?.userBubbleStatesByKey[key] {
            showFullPrompt = saved.showFullPrompt
            isLongTextExpanded = saved.isLongTextExpanded
        } else if resetOnMissing || (rowStateStore != nil && (!hasSyncedPersistenceState || syncedPersistenceKey != key)) {
            showFullPrompt = false
            isLongTextExpanded = false
        }
        syncedPersistenceKey = key
        hasSyncedPersistenceState = true
    }

    private func persistBubbleState(for key: String?, showFullPrompt: Bool, isLongTextExpanded: Bool) {
        guard let rowStateStore, let key else { return }
        rowStateStore.userBubbleStatesByKey[key] = AlmaTimelineRowStateStore.UserBubbleState(
            showFullPrompt: showFullPrompt,
            isLongTextExpanded: isLongTextExpanded
        )
    }

    private func bubbleFooterIcon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.ui(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 22, height: 20)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difHover.opacity(0.65)))
    }

    private func flashCopied() {
        let key = resolvedPersistenceKey
        if !hasSyncedPersistenceState || syncedPersistenceKey != key {
            restoreBubbleState(for: key, resetOnMissing: true)
        }
        copiedResetTask?.cancel()
        copiedPrompt = true
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            guard !Task.isCancelled, resolvedPersistenceKey == key else { return }
            copiedPrompt = false
            copiedResetTask = nil
        }
    }
}

private struct OptionalFlightTargetMeasurer: ViewModifier {
    let isActive: Bool
    let turnID: UUID?
    let coordinator: AgentMessageFlightCoordinator?

    func body(content: Content) -> some View {
        if isActive, let turnID {
            content
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(AgentMessageFlightSpace.name))
                } action: { rect in
                    // In pure SwiftUI / headless contexts without an AppKit overlay host view,
                    // fall back to the named SwiftUI coordinate space. When an AppKit overlay
                    // host view is mounted in an NSWindow, rely on `FlightTargetWindowProbe`
                    // so isolated cell NSHostingViews never report cell-local coordinates.
                    if coordinator?.overlayHostView?.window == nil {
                        coordinator?.reportTargetRect(rect, for: turnID)
                    }
                }
                .background(
                    FlightTargetWindowProbe(turnID: turnID, coordinator: coordinator)
                        .allowsHitTesting(false)
                )
        } else {
            content
        }
    }
}

/// Ephemeral AppKit window probe mounted ONLY on the single outgoing user bubble during the ~300ms
/// send-flight window, converting its bounds across independent `NSHostingView` cells via the shared NSWindow.
private struct FlightTargetWindowProbe: NSViewRepresentable {
    let turnID: UUID
    let coordinator: AgentMessageFlightCoordinator?

    final class ProbeNSView: NSView {
        var turnID: UUID
        weak var flightCoordinator: AgentMessageFlightCoordinator?
        private weak var observedClipView: NSClipView?
        nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?
        private var reportScheduled = false

        init(turnID: UUID, coordinator: AgentMessageFlightCoordinator?) {
            self.turnID = turnID
            self.flightCoordinator = coordinator
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            if let obs = boundsObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                detachClipObserver()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                flightCoordinator?.registerTargetProbeView(self, for: turnID)
                attachClipObserverIfNeeded()
                scheduleReport()
            }
        }

        override func layout() {
            super.layout()
            if window != nil {
                flightCoordinator?.registerTargetProbeView(self, for: turnID)
                attachClipObserverIfNeeded()
                scheduleReport()
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if window != nil {
                scheduleReport()
            }
        }

        func detachClipObserver() {
            if let obs = boundsObserver {
                NotificationCenter.default.removeObserver(obs)
                boundsObserver = nil
            }
            observedClipView = nil
        }

        private func attachClipObserverIfNeeded() {
            guard window != nil, let clipView = enclosingScrollView?.contentView else { return }
            guard clipView !== observedClipView else { return }
            detachClipObserver()
            observedClipView = clipView
            clipView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleReport()
                }
            }
        }

        func scheduleReport() {
            guard window != nil else { return }
            guard !reportScheduled else { return }
            reportScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reportScheduled = false
                guard self.window != nil, !self.bounds.isEmpty else { return }
                self.flightCoordinator?.reportTargetViewInWindow(self, for: self.turnID)
            }
        }
    }

    func makeNSView(context: Context) -> ProbeNSView {
        let view = ProbeNSView(turnID: turnID, coordinator: coordinator)
        coordinator?.registerTargetProbeView(view, for: turnID)
        return view
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        nsView.turnID = turnID
        nsView.flightCoordinator = coordinator
        coordinator?.registerTargetProbeView(nsView, for: turnID)
        nsView.scheduleReport()
    }

    static func dismantleNSView(_ nsView: ProbeNSView, coordinator: ()) {
        nsView.detachClipObserver()
        nsView.flightCoordinator?.unregisterTargetProbeView(nsView)
        nsView.flightCoordinator = nil
    }
}

// MARK: - 1:1 Alma Activity Header, Overlapping Fan-out Badges & Tool Rows

private struct AlmaFlatActivityLifecycleSnapshot: Equatable, Sendable {
    let clusterID: String
    let isLive: Bool
    let hasFormalReplyAfter: Bool
    let isTurnActive: Bool
}

private struct AlmaFlatActivityExpandedSnapshot: Equatable, Sendable {
    let isExpanded: Bool
    let showTimeline: Bool
    let activePhaseIdx: Int?
}

struct AlmaFlatActivityView: View, Equatable {
    nonisolated static func == (lhs: AlmaFlatActivityView, rhs: AlmaFlatActivityView) -> Bool {
        lhs.clusterID == rhs.clusterID
            && lhs.steps == rhs.steps
            && lhs.activeThinkingIDs == rhs.activeThinkingIDs
            && lhs.isTurnActive == rhs.isTurnActive
            && lhs.isTrailingLive == rhs.isTrailingLive
            && lhs.hasFormalReplyAfter == rhs.hasFormalReplyAfter
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.fallbackThinkingDuration == rhs.fallbackThinkingDuration
            && lhs.toolDisclosureMode == rhs.toolDisclosureMode
    }

    let clusterID: String
    let steps: [AlmaTimelineSegment.ActivityStep]
    let activeThinkingIDs: Set<UUID>
    let isTurnActive: Bool
    let isTrailingLive: Bool
    let hasFormalReplyAfter: Bool
    let repoRootPath: String?
    let fallbackThinkingDuration: TimeInterval?
    var toolDisclosureMode: Settings.AgentToolDisclosureMode = Settings.shared.agentToolDisclosureMode

    private static let maxVisibleBadges = 8

    @Environment(\.almaTimelineRowStateStore) private var rowStateStore
    @Environment(\.almaTimelineCollapseCoordinator) private var collapseCoordinator
    @Environment(\.almaTimelineCellRowKey) private var cellRowKey

    private func notifyCollapseIntent(
        isUserInitiated: Bool,
        headerLocalMinY: CGFloat = 0,
        windowSeconds: CFTimeInterval = 0.85
    ) {
        collapseCoordinator?.noteWillCollapse(
            clusterID: clusterID,
            rowKey: cellRowKey,
            headerLocalMinY: headerLocalMinY,
            isUserInitiated: isUserInitiated,
            windowSeconds: windowSeconds
        )
    }

    @State private var selectedPhaseIndex: Int? = nil
    @State private var showTimelineView: Bool = false
    @State private var userInteracted: Bool = false
    @State private var overflowHovered: Bool = false
    @State private var overflowPinned: Bool = false
    @State private var headerHovered: Bool = false
    @State private var toggledToolIDs: [String: Bool] = [:]
    @State private var userCollapsedDuringHold: Bool = false
    @State private var isAwaitingAutoCollapse: Bool = false
    @State private var autoCollapseTask: Task<Void, Never>?
    @State private var syncedClusterID: String? = nil
    @State private var lastExpandedShowTimeline: Bool = true
    @State private var lastExpandedPhaseIndex: Int? = nil

    private var phases: [AlmaFlatActivityPhase] {
        AlmaFlatActivityPhase.cachedGroup(steps: steps, streamingThinkingIDs: activeThinkingIDs)
    }

    private var isLive: Bool {
        isTurnActive && (steps.contains(where: {
            if case .toolCall(let e) = $0 { return e.isRunning }
            if case .thinking(let id, _, _) = $0 { return activeThinkingIDs.contains(id) }
            return false
        }) || isTrailingLive)
    }

    private var hasRunningStep: Bool {
        steps.contains { step in
            switch step {
            case .toolCall(let e): return e.isRunning
            case .thinking(let id, _, _): return activeThinkingIDs.contains(id)
            case .permissionDecision: return false
            }
        }
    }

    private var isIdleAfterLastPhase: Bool {
        isLive && !hasRunningStep && isTrailingLive
    }

    private var shouldHoldExpandedBeforeReply: Bool {
        isTurnActive && !hasFormalReplyAfter
    }

    private func syncAutoCollapse(isOnlyThinking: Bool, transitionedFromActiveOrHold: Bool) {
        if shouldHoldExpandedBeforeReply || isLive {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            isAwaitingAutoCollapse = false
            return
        }
        guard !userInteracted else {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            return
        }
        let keepOpenBySetting = (toolDisclosureMode == .expanded) || (toolDisclosureMode == .minimal && isOnlyThinking)
        if keepOpenBySetting {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            isAwaitingAutoCollapse = false
            showTimelineView = true
            return
        }
        if isAwaitingAutoCollapse && autoCollapseTask != nil {
            if isOnlyThinking && hasFormalReplyAfter {
                autoCollapseTask?.cancel()
                autoCollapseTask = nil
                notifyCollapseIntent(isUserInitiated: false)
                lastExpandedShowTimeline = true
                lastExpandedPhaseIndex = nil
                isAwaitingAutoCollapse = false
                selectedPhaseIndex = nil
                showTimelineView = false
            }
            return
        }
        guard transitionedFromActiveOrHold else { return }
        autoCollapseTask?.cancel()
        if isOnlyThinking && hasFormalReplyAfter {
            autoCollapseTask = nil
            notifyCollapseIntent(isUserInitiated: false)
            lastExpandedShowTimeline = true
            lastExpandedPhaseIndex = nil
            isAwaitingAutoCollapse = false
            selectedPhaseIndex = nil
            showTimelineView = false
            return
        }
        isAwaitingAutoCollapse = true
        let scheduledClusterID = clusterID
        let delayMs = hasFormalReplyAfter ? 120 : 380
        autoCollapseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled,
                  clusterID == scheduledClusterID,
                  !shouldHoldExpandedBeforeReply,
                  !isLive,
                  !userInteracted else { return }
            notifyCollapseIntent(isUserInitiated: false)
            lastExpandedShowTimeline = true
            lastExpandedPhaseIndex = nil
            withAnimation(.almaEaseOut(duration: 0.18)) {
                isAwaitingAutoCollapse = false
                selectedPhaseIndex = nil
                showTimelineView = false
            }
            autoCollapseTask = nil
        }
    }

    private func restoreClusterState(
        for targetID: String,
        isOnlyThinking: Bool,
        resetTransientForReuse: Bool
    ) {
        if resetTransientForReuse {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            headerHovered = false
            overflowHovered = false
            isAwaitingAutoCollapse = false
            lastExpandedShowTimeline = true
            lastExpandedPhaseIndex = nil
        }
        if let saved = rowStateStore?.activityStatesByClusterID[targetID] {
            selectedPhaseIndex = saved.selectedPhaseIndex
            showTimelineView = saved.showTimelineView
            userInteracted = saved.userInteracted
            overflowPinned = saved.overflowPinned
            toggledToolIDs = saved.toggledToolIDs
            userCollapsedDuringHold = saved.userCollapsedDuringHold
        } else {
            if resetTransientForReuse || (rowStateStore != nil && syncedClusterID != targetID) {
                selectedPhaseIndex = nil
                showTimelineView = false
                userInteracted = false
                overflowPinned = false
                toggledToolIDs = [:]
                userCollapsedDuringHold = false
            }
            let keepOpenBySetting = (toolDisclosureMode == .expanded) || (toolDisclosureMode == .minimal && isOnlyThinking)
            if !shouldHoldExpandedBeforeReply && !isLive && keepOpenBySetting && !userInteracted {
                showTimelineView = true
            }
        }
        syncedClusterID = targetID
    }

    private func persistClusterState(for targetID: String? = nil) {
        guard let rowStateStore else { return }
        let resolvedID = targetID ?? clusterID
        var state = rowStateStore.activityStatesByClusterID[resolvedID] ?? AlmaTimelineRowStateStore.ActivityClusterState()
        state.selectedPhaseIndex = selectedPhaseIndex
        state.showTimelineView = showTimelineView
        state.userInteracted = userInteracted
        state.overflowPinned = overflowPinned
        state.toggledToolIDs = toggledToolIDs
        state.userCollapsedDuringHold = userCollapsedDuringHold
        rowStateStore.activityStatesByClusterID[resolvedID] = state
    }

    private func ensureSyncedBeforeUserMutation(isOnlyThinking: Bool) {
        if syncedClusterID != clusterID {
            restoreClusterState(for: clusterID, isOnlyThinking: isOnlyThinking, resetTransientForReuse: false)
        }
    }

    var body: some View {
        let phaseList = phases
        if phaseList.isEmpty {
            EmptyView()
        } else {
            let overflowCount = max(0, phaseList.count - Self.maxVisibleBadges)
            let lastIndex = phaseList.count - 1
            let isOnlyThinking = phaseList.allSatisfy { $0.kind == .thinking }
            let keepOpenBySetting = (toolDisclosureMode == .expanded) || (toolDisclosureMode == .minimal && isOnlyThinking)
            let isSynced = syncedClusterID == clusterID
            let savedState = isSynced ? nil : rowStateStore?.activityStatesByClusterID[clusterID]
            let effectiveSelectedPhaseIndex: Int? = isSynced ? selectedPhaseIndex : savedState?.selectedPhaseIndex
            let effectiveShowTimelineView: Bool = if isSynced {
                showTimelineView
            } else if let savedState {
                savedState.showTimelineView
            } else {
                !shouldHoldExpandedBeforeReply && !isLive && keepOpenBySetting
            }
            let effectiveOverflowPinned: Bool = isSynced ? overflowPinned : (savedState?.overflowPinned ?? false)
            let effectiveUserCollapsedDuringHold: Bool = isSynced ? userCollapsedDuringHold : (savedState?.userCollapsedDuringHold ?? false)
            let effectiveHeaderHovered: Bool = isSynced ? headerHovered : false
            let effectiveOverflowHovered: Bool = isSynced ? overflowHovered : false
            let effectiveIsAwaitingAutoCollapse: Bool = isSynced ? isAwaitingAutoCollapse : false

            let activePhaseIdx: Int? = isLive ? lastIndex : effectiveSelectedPhaseIndex
            let activePhase: AlmaFlatActivityPhase? = activePhaseIdx.flatMap {
                phaseList.indices.contains($0) ? phaseList[$0] : nil
            }
            let totalTools = steps.reduce(0) { acc, step in
                if case .toolCall = step { return acc + 1 }
                return acc
            }
            let totalPermissions = steps.reduce(0) { acc, step in
                if case .permissionDecision = step { return acc + 1 }
                return acc
            }
            let activeHoldExpanded = shouldHoldExpandedBeforeReply && !effectiveUserCollapsedDuringHold
            let isExpanded = activeHoldExpanded
                || (isLive && activePhase != nil && !isIdleAfterLastPhase)
                || effectiveIsAwaitingAutoCollapse
                || effectiveShowTimelineView
                || effectiveSelectedPhaseIndex != nil
            let showTimeline = effectiveShowTimelineView || activeHoldExpanded || effectiveIsAwaitingAutoCollapse

            VStack(alignment: .leading, spacing: 0) {
                headerRow(
                    phaseList: phaseList,
                    overflowCount: overflowCount,
                    activePhaseIdx: activePhaseIdx,
                    activePhase: activePhase,
                    isOnlyThinking: isOnlyThinking,
                    totalTools: totalTools,
                    totalPermissions: totalPermissions,
                    isExpanded: isExpanded,
                    isShowingTimeline: showTimeline,
                    effectiveSelectedPhaseIndex: effectiveSelectedPhaseIndex,
                    effectiveOverflowPinned: effectiveOverflowPinned,
                    effectiveOverflowHovered: effectiveOverflowHovered,
                    effectiveHeaderHovered: effectiveHeaderHovered
                )

                let effectiveRenderTimeline = isExpanded ? showTimeline : lastExpandedShowTimeline
                let effectiveRenderPhaseIdx: Int? = isExpanded ? activePhaseIdx : lastExpandedPhaseIndex
                let effectiveRenderPhase: AlmaFlatActivityPhase? = isExpanded
                    ? activePhase
                    : (effectiveRenderPhaseIdx.flatMap { phaseList.indices.contains($0) ? phaseList[$0] : nil } ?? phaseList.last)

                AlmaFlatCollapsibleSection(
                    isExpanded: isExpanded,
                    resetKey: clusterID,
                    duration: (isOnlyThinking && hasFormalReplyAfter) ? 0.12 : 0.24,
                    onWillCollapse: {
                        notifyCollapseIntent(isUserInitiated: false)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        if effectiveRenderTimeline {
                            ForEach(Array(phaseList.enumerated()), id: \.element.id) { idx, phase in
                                let phaseIsActive = isLive && idx == lastIndex && hasRunningStep
                                VStack(alignment: .leading, spacing: 4) {
                                    if phase.kind == .thinking && !isOnlyThinking && !phaseIsActive {
                                        let copy = phase.headerCopy(isLive: false, fallbackThinkingDuration: fallbackThinkingDuration)
                                        HStack(spacing: 4) {
                                            Text(copy.verb)
                                                .font(.ui(size: 12, weight: .medium))
                                                .foregroundStyle(Color.difText)
                                            if !copy.rest.isEmpty {
                                                Text(copy.rest)
                                                    .font(.ui(size: 12))
                                                    .foregroundStyle(Color.difText2)
                                            }
                                        }
                                    }
                                    renderPhaseSteps(phase, isLivePhase: phaseIsActive)
                                }
                            }
                        } else if let effectiveRenderPhase {
                            let phaseIsActive = isLive && (effectiveRenderPhaseIdx == lastIndex) && hasRunningStep
                            if !isLive && !isOnlyThinking && effectiveRenderPhase.kind == .thinking {
                                let copy = effectiveRenderPhase.headerCopy(isLive: false, fallbackThinkingDuration: fallbackThinkingDuration)
                                HStack(spacing: 4) {
                                    Text(copy.verb)
                                        .font(.ui(size: 12, weight: .medium))
                                        .foregroundStyle(Color.difText)
                                    if !copy.rest.isEmpty {
                                        Text(copy.rest)
                                            .font(.ui(size: 12))
                                            .foregroundStyle(Color.difText2)
                                    }
                                }
                            }
                            renderPhaseSteps(effectiveRenderPhase, isLivePhase: phaseIsActive)
                        }
                    }
                    .padding(.leading, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 2)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color.difText3.opacity(0.18))
                            .frame(width: 1)
                            .padding(.leading, 11)
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }

                if isLive && isIdleAfterLastPhase {
                    AlmaActivityOrbRow(
                        kind: .followingThread,
                        label: L("Following the thread", "正在跟进…"),
                        delayAppear: true,
                        topPadding: 2
                    )
                }
            }
            .coordinateSpace(name: "almaActivityCell")
            .onAppear {
                restoreClusterState(
                    for: clusterID,
                    isOnlyThinking: isOnlyThinking,
                    resetTransientForReuse: false
                )
                if isExpanded {
                    lastExpandedShowTimeline = showTimeline
                    lastExpandedPhaseIndex = activePhaseIdx
                }
            }
            .onChange(of: AlmaFlatActivityExpandedSnapshot(
                isExpanded: isExpanded,
                showTimeline: showTimeline,
                activePhaseIdx: activePhaseIdx
            )) { _, snap in
                if snap.isExpanded {
                    lastExpandedShowTimeline = snap.showTimeline
                    lastExpandedPhaseIndex = snap.activePhaseIdx
                }
            }
            .onChange(of: AlmaFlatActivityLifecycleSnapshot(
                clusterID: clusterID,
                isLive: isLive,
                hasFormalReplyAfter: hasFormalReplyAfter,
                isTurnActive: isTurnActive
            )) { old, new in
                if old.clusterID != new.clusterID {
                    restoreClusterState(
                        for: new.clusterID,
                        isOnlyThinking: isOnlyThinking,
                        resetTransientForReuse: true
                    )
                    return
                }
                if old.isLive != new.isLive {
                    syncAutoCollapse(
                        isOnlyThinking: isOnlyThinking,
                        transitionedFromActiveOrHold: old.isLive && !new.isLive
                    )
                }
                if old.hasFormalReplyAfter != new.hasFormalReplyAfter {
                    let wasHoldingExpanded = !userCollapsedDuringHold
                    if new.hasFormalReplyAfter && userCollapsedDuringHold {
                        userCollapsedDuringHold = false
                        if rowStateStore?.activityStatesByClusterID[new.clusterID] != nil {
                            persistClusterState(for: new.clusterID)
                        }
                    }
                    syncAutoCollapse(
                        isOnlyThinking: isOnlyThinking,
                        transitionedFromActiveOrHold: !old.hasFormalReplyAfter && new.hasFormalReplyAfter && wasHoldingExpanded
                    )
                }
                if old.isTurnActive != new.isTurnActive {
                    let wasHoldingExpanded = !userCollapsedDuringHold
                    if !new.isTurnActive && userCollapsedDuringHold {
                        userCollapsedDuringHold = false
                        if rowStateStore?.activityStatesByClusterID[new.clusterID] != nil {
                            persistClusterState(for: new.clusterID)
                        }
                    }
                    // Once formal reply content already appeared earlier in the turn, the cluster already exited
                    // its pre-reply hold (either collapsed or counting down); never re-expand it on turn finish.
                    syncAutoCollapse(
                        isOnlyThinking: isOnlyThinking,
                        transitionedFromActiveOrHold: old.isTurnActive && !new.isTurnActive && !new.hasFormalReplyAfter && wasHoldingExpanded
                    )
                }
            }
            .onDisappear {
                autoCollapseTask?.cancel()
                autoCollapseTask = nil
                isAwaitingAutoCollapse = false
                headerHovered = false
                overflowHovered = false
            }
        }
    }

    @ViewBuilder
    private func headerRow(
        phaseList: [AlmaFlatActivityPhase],
        overflowCount: Int,
        activePhaseIdx: Int?,
        activePhase: AlmaFlatActivityPhase?,
        isOnlyThinking: Bool,
        totalTools: Int,
        totalPermissions: Int,
        isExpanded: Bool,
        isShowingTimeline: Bool,
        effectiveSelectedPhaseIndex: Int?,
        effectiveOverflowPinned: Bool,
        effectiveOverflowHovered: Bool,
        effectiveHeaderHovered: Bool
    ) -> some View {
        let isOverflowOpen = effectiveOverflowHovered || effectiveOverflowPinned || (effectiveSelectedPhaseIndex != nil && (effectiveSelectedPhaseIndex ?? 0) < overflowCount)
        let ringColor = (!isLive && effectiveHeaderHovered) ? Color.difPanel : Color.difWindow

        HStack(spacing: 10) {
            // Overlapping circular phase badges + fan-out overflow pill (1:1 Alma `group/ahdr`)
            HStack(spacing: 0) {
                if overflowCount > 0 {
                    let hiddenSelected = effectiveSelectedPhaseIndex != nil && (effectiveSelectedPhaseIndex ?? 0) < overflowCount
                    HStack(spacing: 0) {
                        if !isOverflowOpen {
                            Button {
                                guard !isLive else { return }
                                ensureSyncedBeforeUserMutation(isOnlyThinking: isOnlyThinking)
                                userInteracted = true
                                autoCollapseTask?.cancel()
                                autoCollapseTask = nil
                                isAwaitingAutoCollapse = false
                                withAnimation(.almaEaseOut(duration: 0.24)) {
                                    overflowPinned = true
                                    showTimelineView = true
                                    selectedPhaseIndex = nil
                                }
                                persistClusterState()
                            } label: {
                                Text("+\(overflowCount)")
                                    .font(.code(10, weight: .semibold))
                                    .foregroundStyle(hiddenSelected ? Color.difText : Color.difText2)
                                    .padding(.horizontal, 7)
                                    .frame(height: 24)
                                    .background(Capsule().fill(Color.difWindow))
                                    .overlay(Capsule().strokeBorder(hiddenSelected ? Color.difText.opacity(0.32) : Color.difText.opacity(0.16), lineWidth: 1))
                                    .padding(1.5)
                                    .background(Capsule().fill(ringColor))
                            }
                            .buttonStyle(.plain)
                            .disabled(isLive)
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        } else {
                            let hiddenOverlap: CGFloat = overflowCount > 12 ? -17 : -11
                            let fanOutBadges = HStack(spacing: hiddenOverlap) {
                                ForEach(0..<overflowCount, id: \.self) { idx in
                                    let phase = phaseList[idx]
                                    AlmaActivityBadgeButton(
                                        kind: phase.kind,
                                        isSelected: activePhaseIdx == idx,
                                        isAlive: false,
                                        isDisabled: isLive,
                                        ringColor: ringColor,
                                        zOrder: activePhaseIdx == idx ? 50 : Double(idx + 1)
                                    ) {
                                        ensureSyncedBeforeUserMutation(isOnlyThinking: isOnlyThinking)
                                        if isExpanded {
                                            lastExpandedShowTimeline = isShowingTimeline
                                            lastExpandedPhaseIndex = effectiveSelectedPhaseIndex
                                            notifyCollapseIntent(isUserInitiated: true)
                                        }
                                        userInteracted = true
                                        autoCollapseTask?.cancel()
                                        autoCollapseTask = nil
                                        isAwaitingAutoCollapse = false
                                        overflowPinned = false
                                        showTimelineView = false
                                        if shouldHoldExpandedBeforeReply {
                                            userCollapsedDuringHold = true
                                        }
                                        withAnimation(.almaEaseOut(duration: 0.18)) {
                                            selectedPhaseIndex = (effectiveSelectedPhaseIndex == idx) ? nil : idx
                                        }
                                        persistClusterState()
                                    }
                                }
                            }
                            .padding(.trailing, 4)

                            if overflowCount > 6 {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    fanOutBadges
                                        .padding(.vertical, 2)
                                }
                                .frame(maxWidth: 160)
                                .frame(height: 32)
                                .transition(.opacity.combined(with: .move(edge: .leading)))
                            } else {
                                fanOutBadges
                                    .transition(.opacity.combined(with: .move(edge: .leading)))
                            }
                        }
                    }
                    .almaScrollGatedHover { hovering in
                        if !hovering {
                            if overflowHovered {
                                withAnimation(.almaEaseOut(duration: 0.22)) {
                                    overflowHovered = false
                                }
                            }
                            return
                        }
                        guard !isLive else { return }
                        if !overflowHovered {
                            withAnimation(.almaEaseOut(duration: 0.22)) {
                                overflowHovered = true
                            }
                        }
                    }
                }

                let visibleSlice = Array(phaseList.dropFirst(overflowCount).enumerated())
                let trailingOverlap: CGFloat = phaseList.count > 1 ? -11 : 0
                HStack(spacing: trailingOverlap) {
                    ForEach(visibleSlice, id: \.element.id) { localIdx, phase in
                        let realIdx = overflowCount + localIdx
                        let isSelected = activePhaseIdx == realIdx
                        let isAlive = isLive && realIdx == phaseList.count - 1 && !isIdleAfterLastPhase
                        AlmaActivityBadgeButton(
                            kind: phase.kind,
                            isSelected: isSelected,
                            isAlive: isAlive,
                            isDisabled: isLive,
                            ringColor: ringColor,
                            zOrder: (isSelected || isAlive) ? 50 : Double(localIdx + 1)
                        ) {
                            ensureSyncedBeforeUserMutation(isOnlyThinking: isOnlyThinking)
                            if isExpanded {
                                lastExpandedShowTimeline = isShowingTimeline
                                lastExpandedPhaseIndex = effectiveSelectedPhaseIndex
                                notifyCollapseIntent(isUserInitiated: true)
                            }
                            userInteracted = true
                            autoCollapseTask?.cancel()
                            autoCollapseTask = nil
                            isAwaitingAutoCollapse = false
                            overflowPinned = false
                            showTimelineView = false
                            if shouldHoldExpandedBeforeReply {
                                userCollapsedDuringHold = true
                            }
                            withAnimation(.almaEaseOut(duration: 0.18)) {
                                selectedPhaseIndex = (effectiveSelectedPhaseIndex == realIdx) ? nil : realIdx
                            }
                            persistClusterState()
                        }
                    }
                }
            }

            // Status / Summary Label
            if isLive, let activePhase, !isIdleAfterLastPhase {
                let copy = activePhase.headerCopy(isLive: true, fallbackThinkingDuration: fallbackThinkingDuration)
                HStack(spacing: 7) {
                    AlmaParticleOrbView(kind: activePhase.kind.orbKind, size: 17)
                    AlmaShimmerText(
                        text: copy.rest.isEmpty ? copy.verb : "\(copy.verb) \(copy.rest)",
                        isActive: true,
                        font: .ui(size: 12.5, weight: .medium),
                        activeColor: .difText,
                        inactiveColor: .difText2
                    )
                }
                Spacer(minLength: 4)
            } else {
                Button {
                    ensureSyncedBeforeUserMutation(isOnlyThinking: isOnlyThinking)
                    autoCollapseTask?.cancel()
                    autoCollapseTask = nil
                    isAwaitingAutoCollapse = false
                    if shouldHoldExpandedBeforeReply {
                        let nextCollapsed = isExpanded
                        if nextCollapsed {
                            lastExpandedShowTimeline = isShowingTimeline
                            lastExpandedPhaseIndex = effectiveSelectedPhaseIndex
                            notifyCollapseIntent(isUserInitiated: true)
                        }
                        withAnimation(.almaEaseOut(duration: 0.18)) {
                            userCollapsedDuringHold = nextCollapsed
                            if nextCollapsed {
                                showTimelineView = false
                                selectedPhaseIndex = nil
                            }
                        }
                        persistClusterState()
                        return
                    }
                    userInteracted = true
                    overflowPinned = false
                    if isExpanded {
                        lastExpandedShowTimeline = isShowingTimeline
                        lastExpandedPhaseIndex = effectiveSelectedPhaseIndex
                        notifyCollapseIntent(isUserInitiated: true)
                    }
                    withAnimation(.almaEaseOut(duration: 0.18)) {
                        if isExpanded {
                            showTimelineView = false
                            selectedPhaseIndex = nil
                        } else {
                            showTimelineView = true
                            selectedPhaseIndex = nil
                        }
                    }
                    persistClusterState()
                } label: {
                    HStack(spacing: 6) {
                        summaryLabel(
                            phaseList: phaseList,
                            isOnlyThinking: isOnlyThinking,
                            totalTools: totalTools,
                            totalPermissions: totalPermissions
                        )
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                            .opacity(isExpanded || effectiveHeaderHovered ? 0.9 : 0)
                            .animation(.easeOut(duration: 0.15), value: isExpanded)
                            .animation(.easeOut(duration: 0.15), value: effectiveHeaderHovered)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !isOnlyThinking && phaseList.count > 1 && isExpanded && !isLive {
                    Button {
                        ensureSyncedBeforeUserMutation(isOnlyThinking: isOnlyThinking)
                        autoCollapseTask?.cancel()
                        autoCollapseTask = nil
                        isAwaitingAutoCollapse = false
                        let next = !isShowingTimeline
                        if !next {
                            notifyCollapseIntent(isUserInitiated: true)
                        }
                        if shouldHoldExpandedBeforeReply {
                            withAnimation(.almaEaseOut(duration: 0.18)) {
                                userCollapsedDuringHold = !next
                                showTimelineView = next
                                selectedPhaseIndex = next ? nil : (phaseList.count - 1)
                            }
                            persistClusterState()
                            return
                        }
                        userInteracted = true
                        withAnimation(.almaEaseOut(duration: 0.18)) {
                            showTimelineView = next
                            selectedPhaseIndex = next ? nil : (phaseList.count - 1)
                        }
                        persistClusterState()
                    } label: {
                        Image(systemName: "list.bullet.indent")
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(isShowingTimeline ? Color.difText : Color.difText3)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(isShowingTimeline ? Color.difChip : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Toggle chronological timeline view", "切换完整时间线视图"))
                }
            }
        }
        .frame(height: 32)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(!isLive && effectiveHeaderHovered ? Color.difHover : Color.clear)
        )
        .padding(.horizontal, -6)
        .almaScrollGatedHover { hovering in
            if headerHovered != hovering {
                headerHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func summaryLabel(
        phaseList: [AlmaFlatActivityPhase],
        isOnlyThinking: Bool,
        totalTools: Int,
        totalPermissions: Int
    ) -> some View {
        if isOnlyThinking {
            let totalSec = phaseList.reduce(0.0) { $0 + $1.thinkingSeconds }
            let resolvedSec = totalSec > 0 ? totalSec : (fallbackThinkingDuration ?? 0)
            HStack(spacing: 4) {
                Text(L("Thought", "已思考"))
                    .font(.ui(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.difText)
                if resolvedSec >= 0.5 {
                    let sec = max(1, Int(resolvedSec.rounded()))
                    Text(L("for \(sec)s", "\(sec) 秒"))
                        .font(.ui(size: 12.5))
                        .foregroundStyle(Color.difText2)
                }
            }
        } else if totalTools > 0 && totalPermissions > 0 {
            let toolsPart = totalTools == 1
                ? L("Used 1 tool", "使用了 1 个工具")
                : L("Used \(totalTools) tools", "使用了 \(totalTools) 个工具")
            let permPart = totalPermissions == 1
                ? L("1 approval", "1 项审批")
                : L("\(totalPermissions) approvals", "\(totalPermissions) 项审批")
            Text("\(toolsPart) · \(permPart)")
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
        } else if totalTools > 0 {
            let text = totalTools == 1
                ? L("Used 1 tool", "使用了 1 个工具")
                : L("Used \(totalTools) tools", "使用了 \(totalTools) 个工具")
            Text(text)
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
        } else if totalPermissions > 0 {
            let text = totalPermissions == 1
                ? L("Handled 1 approval", "已处理 1 项审批")
                : L("Handled \(totalPermissions) approvals", "已处理 \(totalPermissions) 项审批")
            Text(text)
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
        } else {
            Text(L("Completed activity", "已完成处理"))
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func renderPhaseSteps(_ phase: AlmaFlatActivityPhase, isLivePhase: Bool) -> some View {
        if phase.kind == .thinking {
            let firstCacheID: UUID? = phase.steps.lazy.compactMap { step -> UUID? in
                if case .thinking(let itemID, _, _) = step { return itemID }
                return nil
            }.first
            let combined = phase.steps.compactMap { step -> String? in
                if case .thinking(_, let text, _) = step {
                    let trimmed = AlmaThinkingBlockView.normalizedDisplayText(text)
                    return trimmed.isEmpty ? nil : trimmed
                }
                return nil
            }.joined(separator: "\n\n")
            if !combined.isEmpty {
                AlmaFlatThinkingStreamView(
                    cacheID: firstCacheID,
                    text: combined,
                    isStreaming: isLivePhase,
                    shouldFinishImmediately: !isTurnActive || !isLivePhase,
                    showsLeadingAccentBar: true,
                    isLiveAccent: isLivePhase
                )
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(phase.steps) { step in
                    switch step {
                    case .thinking(let itemID, let text, _):
                        let trimmed = AlmaThinkingBlockView.normalizedDisplayText(text)
                        if !trimmed.isEmpty {
                            let stepStreaming = isLivePhase && activeThinkingIDs.contains(itemID)
                            AlmaFlatThinkingStreamView(
                                cacheID: itemID,
                                text: trimmed,
                                isStreaming: stepStreaming,
                                shouldFinishImmediately: !isTurnActive || !stepStreaming
                            )
                        }
                    case .toolCall(let entry):
                        let rowID = "\(clusterID)-\(entry.id)"
                        AlmaFlatToolRowView(
                            clusterID: clusterID,
                            entry: entry,
                            isTurnActive: isTurnActive,
                            repoRootPath: repoRootPath,
                            rowID: rowID,
                            toggledToolIDs: $toggledToolIDs,
                            toolDisclosureMode: toolDisclosureMode,
                            onUserInteract: markUserInteractedFromToolRow
                        )
                        .equatable()
                        .modifier(AlmaFlatToolRowRevealModifier(itemID: entry.itemID, isTurnActive: isTurnActive))
                        .transition(.identity)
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
        }
    }

    private func markUserInteractedFromToolRow() {
        syncedClusterID = clusterID
        userInteracted = true
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
        if isAwaitingAutoCollapse {
            isAwaitingAutoCollapse = false
            if selectedPhaseIndex == nil {
                showTimelineView = true
            }
        }
        persistClusterState()
    }
}

private struct AlmaActivityBadgeButton: View {
    let kind: AlmaActivityPhaseKind
    let isSelected: Bool
    let isAlive: Bool
    let isDisabled: Bool
    let ringColor: Color
    let zOrder: Double
    let action: () -> Void

    @State private var isHovered = false
    @State private var flipAngle: Double = 0

    var body: some View {
        Button(action: action) {
            Image(systemName: kind.iconSymbol)
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(isSelected || isHovered ? Color.difText : Color.difText2)
                .frame(width: 24, height: 24)
                .background(Circle().fill(isSelected ? Color.difPanel : Color.difWindow))
                .overlay(
                    Circle().strokeBorder(
                        isSelected ? Color.difText.opacity(0.36) : (isHovered ? Color.difText.opacity(0.28) : Color.difText.opacity(0.16)),
                        lineWidth: 1
                    )
                )
                .padding(1.5)
                .background(Circle().fill(ringColor))
                .overlay {
                    if isAlive {
                        AlmaActivityAlivePulseRing()
                    }
                }
                .rotation3DEffect(
                    .degrees(flipAngle),
                    axis: (x: 0, y: 1, z: 0),
                    perspective: 0.45
                )
                .scaleEffect(isHovered && !isDisabled ? 1.06 : 1.0)
                .animation(.almaEaseOut(duration: 0.18), value: isHovered)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .zIndex(isHovered ? 60 : zOrder)
        .almaScrollGatedHover { hovering in
            let nextHover = hovering && !AlmaScrollInteractionGate.isAnyTimelineScrolling
            if isHovered != nextHover {
                isHovered = nextHover
                if nextHover && !isDisabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    flipAngle = -45
                    withAnimation(.timingCurve(0.25, 0.6, 0.3, 1.0, duration: 0.22)) {
                        flipAngle = 0
                    }
                } else {
                    flipAngle = 0
                }
            }
        }
        .onDisappear {
            if isHovered { isHovered = false }
            if flipAngle != 0 { flipAngle = 0 }
        }
    }
}

/// Self-contained `TimelineView` breathing ring for active phase badges (zero `withAnimation(.repeatForever)`).
private struct AlmaActivityAlivePulseRing: View {
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible: Bool = true

    var body: some View {
        let reduceMotion = isSnapshotRender || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let paused = animationsPaused || reduceMotion || !isHostVisible
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused)) { context in
            let phase: Double = paused
                ? 0.0
                : 0.5 - 0.5 * cos(context.date.timeIntervalSinceReferenceDate * .pi / 1.6)
            Circle()
                .strokeBorder(
                    Color.difText3.opacity(0.45 - 0.30 * phase),
                    lineWidth: 1.5 + 2.0 * phase
                )
                .scaleEffect(1.0 + 0.15 * phase)
                .allowsHitTesting(false)
        }
        .almaTrackAnimationVisibility(active: !reduceMotion, isVisible: $isHostVisible)
    }
}

@MainActor
private enum AlmaToolRowRevealCache {
    private static var revealedItemIDs: Set<UUID> = []
    private static var order: [UUID] = []
    private static let maxEntries = 512

    static func contains(_ itemID: UUID) -> Bool {
        revealedItemIDs.contains(itemID)
    }

    static func markRevealed(_ itemID: UUID) {
        guard revealedItemIDs.insert(itemID).inserted else { return }
        order.append(itemID)
        if order.count > maxEntries {
            let evicted = order.removeFirst()
            revealedItemIDs.remove(evicted)
        }
    }
}

private struct AlmaFlatToolRowRevealModifier: ViewModifier {
    let itemID: UUID
    let isTurnActive: Bool

    @State private var revealed: Bool

    init(itemID: UUID, isTurnActive: Bool) {
        self.itemID = itemID
        self.isTurnActive = isTurnActive
        let shouldAnimate = isTurnActive
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !MainActor.assumeIsolated { AlmaToolRowRevealCache.contains(itemID) }
        _revealed = State(initialValue: !shouldAnimate)
    }

    func body(content: Content) -> some View {
        let isVisible = revealed || !isTurnActive
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        content
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible ? 0 : 4)
            .animation(
                (!reduceMotion && isVisible) ? .timingCurve(0.22, 1, 0.36, 1, duration: 0.18) : nil,
                value: isVisible
            )
            .onAppear {
                AlmaToolRowRevealCache.markRevealed(itemID)
                if !revealed {
                    revealed = true
                }
            }
            .task(id: itemID) {
                AlmaToolRowRevealCache.markRevealed(itemID)
                if !revealed {
                    revealed = true
                }
            }
            .onChange(of: isTurnActive) { _, active in
                if !active && !revealed {
                    AlmaToolRowRevealCache.markRevealed(itemID)
                    revealed = true
                }
            }
    }
}

private struct AlmaFlatToolRowView: View, Equatable {
    nonisolated static func == (lhs: AlmaFlatToolRowView, rhs: AlmaFlatToolRowView) -> Bool {
        lhs.clusterID == rhs.clusterID
            && lhs.entry == rhs.entry
            && lhs.isTurnActive == rhs.isTurnActive
            && lhs.repoRootPath == rhs.repoRootPath
            && lhs.rowID == rhs.rowID
            && lhs.toolDisclosureMode == rhs.toolDisclosureMode
    }

    let clusterID: String
    let entry: AlmaTimelineSegment.ToolCallEntry
    let isTurnActive: Bool
    let repoRootPath: String?
    let rowID: String
    @Binding var toggledToolIDs: [String: Bool]
    let toolDisclosureMode: Settings.AgentToolDisclosureMode
    let onUserInteract: () -> Void

    @Environment(\.almaTimelineRowStateStore) private var rowStateStore
    @Environment(\.almaTimelineCollapseCoordinator) private var collapseCoordinator
    @Environment(\.almaTimelineCellRowKey) private var cellRowKey
    @State private var isHovered = false
    @State private var showOutput: Bool
    @State private var syncedRowID: String? = nil
    @State private var isFollowingEmbeddedBottom = true
    @State private var headerLocalMinY: CGFloat = 0

    init(
        clusterID: String,
        entry: AlmaTimelineSegment.ToolCallEntry,
        isTurnActive: Bool,
        repoRootPath: String?,
        rowID: String,
        toggledToolIDs: Binding<[String: Bool]>,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        onUserInteract: @escaping () -> Void
    ) {
        self.clusterID = clusterID
        self.entry = entry
        self.isTurnActive = isTurnActive
        self.repoRootPath = repoRootPath
        self.rowID = rowID
        self._toggledToolIDs = toggledToolIDs
        self.toolDisclosureMode = toolDisclosureMode
        self.onUserInteract = onUserInteract
        let hasDisplayInput = !(entry.displayInput?.isEmpty ?? true)
        _showOutput = State(initialValue: entry.initialOutputExpanded(disclosureMode: toolDisclosureMode) || !hasDisplayInput)
    }

    private var defaultShowOutput: Bool {
        let hasDisplayInput = !(entry.displayInput?.isEmpty ?? true)
        return entry.initialOutputExpanded(disclosureMode: toolDisclosureMode) || !hasDisplayInput
    }

    var body: some View {
        let isSynced = syncedRowID == rowID
        let effectiveHovered = isSynced ? isHovered : false
        let effectiveShowOutput = isSynced
            ? showOutput
            : (rowStateStore?.activityStatesByClusterID[clusterID]?.toolShowOutputByRowID[rowID] ?? defaultShowOutput)
        let pres = AlmaToolRowPresentation.build(from: entry, repoRootPath: repoRootPath)
        let effectiveRunning = pres.isRunning && isTurnActive
        let hasInput = !(entry.displayInput?.isEmpty ?? true)
        let hasOutput = !(entry.displayOutput?.isEmpty ?? true)
        let hasPayload = hasInput || hasOutput
        let defaultOpen = (toolDisclosureMode == .expanded)
        let isOpen = toggledToolIDs[rowID]
            ?? rowStateStore?.activityStatesByClusterID[clusterID]?.toggledToolIDs[rowID]
            ?? defaultOpen

        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard hasPayload else { return }
                if isOpen {
                    collapseCoordinator?.noteWillCollapse(
                        clusterID: clusterID,
                        rowKey: cellRowKey,
                        headerLocalMinY: headerLocalMinY,
                        isUserInitiated: true,
                        windowSeconds: 0.65
                    )
                }
                toggledToolIDs[rowID] = !isOpen
                onUserInteract()
            } label: {
                HStack(spacing: 6) {
                    if effectiveRunning {
                        AlmaRunningAmberDot()
                    } else if pres.isError {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difRemoved)
                    }

                    AlmaShimmerText(
                        text: pres.verb,
                        isActive: effectiveRunning,
                        font: .ui(size: 12.5, weight: .medium),
                        activeColor: .difText,
                        inactiveColor: pres.isError ? Color.difRemoved : Color.difText.opacity(0.9),
                        highlightColor: .difText
                    )
                    .fixedSize()

                    if !pres.object.isEmpty {
                        AlmaShimmerText(
                            text: pres.object,
                            isActive: effectiveRunning,
                            font: .ui(size: 12.5),
                            activeColor: .difText2,
                            inactiveColor: .difText2,
                            highlightColor: .difText,
                            lineLimit: 1,
                            truncationMode: .middle
                        )
                    }

                    Spacer(minLength: 4)

                    if pres.plusLines != nil || pres.minusLines != nil {
                        HStack(spacing: 4) {
                            if let p = pres.plusLines, p > 0 {
                                Text("+\(p)")
                                    .foregroundStyle(Color.difAdded)
                            }
                            if let m = pres.minusLines, m > 0 {
                                Text("-\(m)")
                                    .foregroundStyle(Color.difRemoved)
                            }
                        }
                        .font(.code(11, weight: .medium))
                    }

                    if hasPayload {
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                            .opacity(isOpen || effectiveHovered ? 0.9 : 0)
                            .animation(.easeOut(duration: 0.14), value: isOpen)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hasPayload && effectiveHovered ? Color.difHover : Color.clear)
                )
                .padding(.horizontal, -6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background {
                if isOpen {
                    Color.clear
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .named("almaActivityCell")).minY
                        } action: { newMinY in
                            if newMinY.isFinite {
                                headerLocalMinY = max(0, newMinY)
                            }
                        }
                }
            }
            .almaScrollGatedHover { hovering in
                if isHovered != hovering {
                    isHovered = hovering
                }
            }

            AlmaFlatCollapsibleSection(
                isExpanded: isOpen && hasPayload,
                resetKey: rowID,
                duration: 0.22
            ) {
                if hasPayload {
                    // Only shorten paths when the detail drawer is actually open and the section is visible.
                    let shortenedInput = entry.displayInput.flatMap {
                        $0.isEmpty ? nil : AlmaPathFormatter.shortenPaths(in: $0, repoRootPath: repoRootPath)
                    }
                    let resolvedOutput: String? = entry.displayOutput.flatMap { rawOutput in
                        guard !rawOutput.isEmpty else { return nil }
                        if entry.isCommandTool && !effectiveShowOutput && shortenedInput != nil {
                            return rawOutput
                        }
                        return AlmaPathFormatter.shortenPaths(in: rawOutput, repoRootPath: repoRootPath)
                    }
                    let showOutputBinding = Binding<Bool>(
                        get: { effectiveShowOutput },
                        set: { newValue in
                            if effectiveShowOutput && !newValue {
                                collapseCoordinator?.noteWillCollapse(
                                    clusterID: clusterID,
                                    rowKey: cellRowKey,
                                    headerLocalMinY: headerLocalMinY,
                                    isUserInitiated: true,
                                    windowSeconds: 0.65
                                )
                            }
                            if syncedRowID != rowID {
                                restoreToolRowState(for: rowID, resetTransient: true)
                            }
                            showOutput = newValue
                            persistShowOutput(newValue)
                        }
                    )
                    ScrollViewReader { proxy in
                        ScrollView {
                            AlmaToolPayloadSectionsView(
                                input: shortenedInput,
                                output: resolvedOutput,
                                isCommandTool: entry.isCommandTool,
                                isFailedOutput: pres.isError,
                                wellCornerRadius: 6,
                                showOutput: showOutputBinding
                            )
                            .padding(8)
                            .background(
                                AlmaEmbeddedScrollUserGuard(isFollowingBottom: $isFollowingEmbeddedBottom)
                            )
                            Color.clear
                                .frame(height: 1)
                                .id("flat-tool-bottom")
                        }
                        .frame(maxHeight: 240)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
                        .onAppear {
                            if effectiveRunning && effectiveShowOutput && isFollowingEmbeddedBottom {
                                proxy.scrollTo("flat-tool-bottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: entry.output) { _, _ in
                            if effectiveRunning && effectiveShowOutput && isFollowingEmbeddedBottom {
                                proxy.scrollTo("flat-tool-bottom", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            restoreToolRowState(for: rowID, resetTransient: false)
        }
        .onChange(of: rowID) { _, newRowID in
            restoreToolRowState(for: newRowID, resetTransient: true)
        }
        .onDisappear {
            if isHovered {
                isHovered = false
            }
        }
    }

    private func restoreToolRowState(for targetRowID: String, resetTransient: Bool) {
        if resetTransient {
            isHovered = false
            isFollowingEmbeddedBottom = true
        }
        if let saved = rowStateStore?.activityStatesByClusterID[clusterID]?.toolShowOutputByRowID[targetRowID] {
            showOutput = saved
        } else if resetTransient || (rowStateStore != nil && syncedRowID != targetRowID) {
            showOutput = defaultShowOutput
        }
        syncedRowID = targetRowID
    }

    private func persistShowOutput(_ value: Bool) {
        guard let rowStateStore else { return }
        var state = rowStateStore.activityStatesByClusterID[clusterID] ?? AlmaTimelineRowStateStore.ActivityClusterState()
        state.toolShowOutputByRowID[rowID] = value
        rowStateStore.activityStatesByClusterID[clusterID] = state
    }
}

private struct AlmaRunningAmberDot: View {
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible: Bool = true

    var body: some View {
        let reduceMotion = isSnapshotRender || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let paused = animationsPaused || reduceMotion || !isHostVisible
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused)) { context in
            let phase: Double = paused
                ? 1.0
                : 0.5 - 0.5 * cos(context.date.timeIntervalSinceReferenceDate * .pi / 0.85)
            Circle()
                .fill(Color.orange.opacity(0.45 + 0.45 * phase))
                .frame(width: 6, height: 6)
        }
        .almaTrackAnimationVisibility(active: !reduceMotion, isVisible: $isHostVisible)
    }
}

/// Drives smooth 60–120Hz vertical height and opacity collapse/expand transitions inside
/// AppKit-hosted virtual timeline cells so rows below glide upward frame-by-frame while
/// idle expanded sections remain height-unconstrained for live streaming growth.
@Observable
@MainActor
private final class AlmaFlatCollapsibleAnimator {
    var syncedResetKey: String
    var isRendered: Bool
    var explicitHeight: CGFloat?
    var contentOpacity: Double

    @ObservationIgnored var measuredHeight: CGFloat = 0
    @ObservationIgnored private var targetExpanded: Bool
    @ObservationIgnored private var awaitingMeasureForExpand: Bool = false
    @ObservationIgnored private var pendingMaxVisibleHeight: CGFloat? = nil
    @ObservationIgnored private var pendingDuration: CFTimeInterval = 0.24
    @ObservationIgnored private var fromHeight: CGFloat = 0
    @ObservationIgnored private var toHeight: CGFloat = 0
    @ObservationIgnored private var startTime: CFTimeInterval = 0
    @ObservationIgnored private var activeDuration: CFTimeInterval = 0.24
    @ObservationIgnored nonisolated(unsafe) private var frameTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var expandMeasureFallbackWork: DispatchWorkItem?

    init(resetKey: String, isExpanded: Bool) {
        self.syncedResetKey = resetKey
        self.targetExpanded = isExpanded
        self.isRendered = isExpanded
        self.explicitHeight = nil
        self.contentOpacity = isExpanded ? 1.0 : 0.0
    }

    deinit {
        frameTimer?.invalidate()
        expandMeasureFallbackWork?.cancel()
    }

    func snap(to isExpanded: Bool, resetKey: String) {
        stopTimers()
        syncedResetKey = resetKey
        targetExpanded = isExpanded
        awaitingMeasureForExpand = false
        measuredHeight = 0
        isRendered = isExpanded
        explicitHeight = nil
        contentOpacity = isExpanded ? 1.0 : 0.0
    }

    func stopAndSettle(to isExpanded: Bool) {
        stopTimers()
        targetExpanded = isExpanded
        awaitingMeasureForExpand = false
        isRendered = isExpanded
        explicitHeight = nil
        contentOpacity = isExpanded ? 1.0 : 0.0
    }

    func noteMeasuredHeight(_ height: CGFloat) {
        guard height.isFinite, height > 0.5 else { return }
        measuredHeight = height
        guard awaitingMeasureForExpand, targetExpanded else { return }
        awaitingMeasureForExpand = false
        expandMeasureFallbackWork?.cancel()
        expandMeasureFallbackWork = nil
        let startH = explicitHeight ?? 0
        let endH = cappedHeight(height, maxVisible: pendingMaxVisibleHeight)
        let fullSpan = max(1, endH)
        let remainingRatio = min(1.0, max(0.25, Double(abs(endH - startH) / fullSpan)))
        startAnimation(from: startH, to: endH, duration: pendingDuration * remainingRatio)
    }

    func transition(to expanded: Bool, maxVisibleHeight: CGFloat?, duration: CFTimeInterval) {
        if targetExpanded == expanded,
           explicitHeight == nil,
           isRendered == expanded,
           !awaitingMeasureForExpand,
           frameTimer == nil {
            return
        }
        targetExpanded = expanded
        pendingMaxVisibleHeight = maxVisibleHeight
        pendingDuration = max(0.08, duration)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopAndSettle(to: expanded)
            return
        }

        if expanded {
            isRendered = true
            let currentH = explicitHeight ?? 0
            if measuredHeight > 1 {
                awaitingMeasureForExpand = false
                expandMeasureFallbackWork?.cancel()
                expandMeasureFallbackWork = nil
                let endH = cappedHeight(measuredHeight, maxVisible: maxVisibleHeight)
                let fullSpan = max(1, endH)
                let remainingRatio = min(1.0, max(0.25, Double(abs(endH - currentH) / fullSpan)))
                startAnimation(from: currentH, to: endH, duration: pendingDuration * remainingRatio)
            } else {
                stopTimers()
                explicitHeight = currentH
                contentOpacity = currentH > 1 ? contentOpacity : 0.0
                awaitingMeasureForExpand = true
                let fallback = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.awaitingMeasureForExpand, self.targetExpanded else { return }
                        self.awaitingMeasureForExpand = false
                        self.expandMeasureFallbackWork = nil
                        self.explicitHeight = nil
                        self.contentOpacity = 1.0
                    }
                }
                expandMeasureFallbackWork = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: fallback)
            }
        } else {
            awaitingMeasureForExpand = false
            expandMeasureFallbackWork?.cancel()
            expandMeasureFallbackWork = nil
            let startH: CGFloat
            if let currentH = explicitHeight {
                startH = currentH
            } else if measuredHeight > 1 {
                startH = cappedHeight(measuredHeight, maxVisible: maxVisibleHeight)
            } else {
                startH = 0
            }
            guard startH > 1 else {
                stopAndSettle(to: false)
                return
            }
            isRendered = true
            let fullSpan = max(1, cappedHeight(max(measuredHeight, startH), maxVisible: maxVisibleHeight))
            let remainingRatio = min(1.0, max(0.25, Double(startH / fullSpan)))
            startAnimation(from: startH, to: 0, duration: pendingDuration * remainingRatio)
        }
    }

    private func cappedHeight(_ raw: CGFloat, maxVisible: CGFloat?) -> CGFloat {
        guard let maxVisible, maxVisible > 120 else { return raw }
        return min(raw, max(120, maxVisible - 44))
    }

    private func quantizeHalfPt(_ value: CGFloat) -> CGFloat {
        max(0, (value * 2.0).rounded() / 2.0)
    }

    private func startAnimation(from: CGFloat, to: CGFloat, duration: CFTimeInterval) {
        stopTimers()
        fromHeight = max(0, from)
        toHeight = max(0, to)
        activeDuration = max(0.08, duration)
        startTime = CACurrentMediaTime()
        explicitHeight = quantizeHalfPt(fromHeight)
        if toHeight == 0 {
            contentOpacity = fromHeight > 1 ? max(0.25, contentOpacity) : 1.0
        } else {
            contentOpacity = fromHeight > 1 ? contentOpacity : 0.0
        }

        let screenFPS = NSScreen.main?.maximumFramesPerSecond ?? 60
        let clampedFPS = min(max(screenFPS, 60), 120)
        let interval = 1.0 / Double(clampedFPS)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        frameTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        let elapsed = CACurrentMediaTime() - startTime
        let u = min(1.0, max(0.0, elapsed / activeDuration))
        if u >= 1.0 {
            stopAndSettle(to: targetExpanded)
            return
        }
        let eased = 1.0 - pow(1.0 - u, 3.0)
        let nextH = fromHeight + (toHeight - fromHeight) * CGFloat(eased)
        let quantized = quantizeHalfPt(nextH)
        if explicitHeight != quantized {
            explicitHeight = quantized
        }
        let nextOpacity: Double = (toHeight == 0)
            ? max(0.0, 1.0 - pow(u, 1.45))
            : min(1.0, u * 1.65)
        if abs(contentOpacity - nextOpacity) > 0.01 {
            contentOpacity = nextOpacity
        }
    }

    private func stopTimers() {
        frameTimer?.invalidate()
        frameTimer = nil
        expandMeasureFallbackWork?.cancel()
        expandMeasureFallbackWork = nil
    }
}

private struct AlmaFlatCollapsibleSection<Content: View>: View {
    let isExpanded: Bool
    let resetKey: String
    var duration: CFTimeInterval = 0.24
    var onWillCollapse: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.almaTimelineViewportHeight) private var viewportHeight
    @State private var animator: AlmaFlatCollapsibleAnimator

    init(
        isExpanded: Bool,
        resetKey: String,
        duration: CFTimeInterval = 0.24,
        onWillCollapse: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.resetKey = resetKey
        self.duration = duration
        self.onWillCollapse = onWillCollapse
        self.content = content
        _animator = State(initialValue: AlmaFlatCollapsibleAnimator(resetKey: resetKey, isExpanded: isExpanded))
    }

    var body: some View {
        let isSynced = animator.syncedResetKey == resetKey
        let shouldRender = isSynced ? animator.isRendered : isExpanded
        let activeExplicitHeight: CGFloat? = isSynced ? animator.explicitHeight : nil
        let activeOpacity: Double = isSynced ? animator.contentOpacity : (isExpanded ? 1.0 : 0.0)

        VStack(alignment: .leading, spacing: 0) {
            if shouldRender {
                content()
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        animator.noteMeasuredHeight(newHeight)
                    }
                    .opacity(activeOpacity)
                    .padding(.horizontal, 8)
                    .frame(height: activeExplicitHeight, alignment: .top)
                    .clipped()
                    .padding(.horizontal, -8)
                    .animation(nil, value: activeExplicitHeight)
                    .animation(nil, value: activeOpacity)
            }
        }
        .onChange(of: resetKey) { _, newKey in
            animator.snap(to: isExpanded, resetKey: newKey)
        }
        .onChange(of: isExpanded) { _, nowExpanded in
            guard animator.syncedResetKey == resetKey else {
                animator.snap(to: nowExpanded, resetKey: resetKey)
                return
            }
            if !nowExpanded {
                onWillCollapse?()
            }
            animator.transition(
                to: nowExpanded,
                maxVisibleHeight: viewportHeight,
                duration: duration
            )
        }
        .onDisappear {
            animator.stopAndSettle(to: isExpanded)
        }
    }
}

private struct AlmaFlatThinkingStreamView: View {
    let cacheID: UUID?
    let text: String
    let isStreaming: Bool
    let shouldFinishImmediately: Bool
    var showsLeadingAccentBar: Bool = false
    var isLiveAccent: Bool = false

    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var revealedUTF8Count: Int = 0
    @State private var revealTask: Task<Void, Never>?
    @State private var revealGeneration: UInt64 = 0
    @State private var isHostVisible: Bool = true
    @State private var latestText: String = ""
    @State private var latestShouldFinishImmediately: Bool = false
    @State private var latestAnimationsPaused: Bool = false

    private var effectiveUTF8Count: Int {
        let total = text.utf8.count
        if shouldFinishImmediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            return total
        }
        return min(revealedUTF8Count, total)
    }

    private var visibleText: String {
        let total = text.utf8.count
        let target = effectiveUTF8Count
        if target >= total {
            return text
        }
        return AlmaSmoothStreamingHelper.alignedPrefixString(in: text, targetUTF8Bytes: target).text
    }

    var body: some View {
        // Keep a concrete `VStack` outer container (never `Group`) and gate placeholder reservation on
        // `isStreaming && !shouldFinishImmediately` rather than `effectiveUTF8Count < totalUTF8Count`.
        // This guarantees paragraph-1 -> paragraph-2 transitions NEVER swap SwiftUI conditional branches,
        // NEVER trigger a spurious `onDisappear` that cancels the reveal task, and NEVER dismantle the
        // visibility probe between paragraphs.
        let reserveFullChunkHeight = isStreaming
            && !shouldFinishImmediately
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let trackVisibility = isStreaming && !shouldFinishImmediately

        VStack(alignment: .leading, spacing: 0) {
            if reserveFullChunkHeight {
                // Reserve the full arrived thinking paragraph/chunk height immediately so the timeline
                // glides upward ONCE by the paragraph height, while revealed characters stream progressively
                // inside the top-leading overlay without triggering per-line scroll steps.
                thinkingTextView(text, selectable: false)
                    .padding(.leading, showsLeadingAccentBar ? 10 : 0)
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .overlay(alignment: .topLeading) {
                        if !visibleText.isEmpty {
                            thinkingTextView(visibleText, selectable: true)
                                .padding(.leading, showsLeadingAccentBar ? 10 : 0)
                                .overlay(alignment: .leading) {
                                    if showsLeadingAccentBar {
                                        Rectangle()
                                            .fill(Color.difText3.opacity(isLiveAccent ? 0.34 : 0.22))
                                            .frame(width: 1.5)
                                    }
                                }
                        }
                    }
            } else {
                thinkingTextView(text, selectable: true)
                    .padding(.leading, showsLeadingAccentBar ? 10 : 0)
                    .overlay(alignment: .leading) {
                        if showsLeadingAccentBar {
                            Rectangle()
                                .fill(Color.difText3.opacity(isLiveAccent ? 0.34 : 0.22))
                                .frame(width: 1.5)
                        }
                    }
            }
        }
        .almaTrackAnimationVisibility(active: trackVisibility, isVisible: $isHostVisible)
        .onAppear {
            initializeRevealState()
        }
        .onDisappear {
            cancelRevealTask()
        }
        .onChange(of: cacheID) { _, _ in
            initializeRevealState()
        }
        .onChange(of: text) { _, newValue in
            latestText = newValue
            latestShouldFinishImmediately = shouldFinishImmediately
            let newTotal = newValue.utf8.count
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || shouldFinishImmediately {
                finishRevealImmediately()
                return
            }
            if revealedUTF8Count > newTotal {
                revealedUTF8Count = newTotal
                storeRevealProgress(revealedUTF8Count)
            }
            if isStreaming || revealedUTF8Count < newTotal {
                scheduleRevealIfNeeded()
            }
        }
        .onChange(of: isStreaming) { _, streaming in
            if streaming && !shouldFinishImmediately && effectiveUTF8Count < text.utf8.count {
                scheduleRevealIfNeeded()
            }
        }
        .onChange(of: shouldFinishImmediately) { _, finish in
            latestShouldFinishImmediately = finish
            if finish {
                finishRevealImmediately()
            } else if effectiveUTF8Count < text.utf8.count {
                scheduleRevealIfNeeded()
            }
        }
        .onChange(of: isHostVisible) { _, visible in
            if visible && !shouldFinishImmediately && effectiveUTF8Count < text.utf8.count {
                scheduleRevealIfNeeded()
            }
        }
        .onChange(of: animationsPaused) { _, paused in
            latestAnimationsPaused = paused
            if !paused && isHostVisible && !shouldFinishImmediately && effectiveUTF8Count < text.utf8.count {
                scheduleRevealIfNeeded()
            }
        }
    }

    @ViewBuilder
    private func thinkingTextView(_ displayText: String, selectable: Bool) -> some View {
        let fauxBold = AgentBubbleTypography.needsFauxBold(for: .thinking)
        let base = Text(displayText)
            .font(AgentBubbleTypography.readingFont(
                for: .thinking,
                size: max(11, CGFloat(Settings.shared.markdownFontSize) - 1.0)
            ))
            .lineSpacing(AgentBubbleTypography.readingLineSpacing * 0.85)
            .foregroundStyle(Color.difText2)
            .shadow(
                color: fauxBold ? Color.difText2.opacity(0.85) : .clear,
                radius: 0,
                x: fauxBold ? AgentBubbleTypography.fauxBoldShadowOffset : 0,
                y: 0
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        if selectable {
            base.textSelection(.enabled)
        } else {
            base
        }
    }

    @MainActor
    private func cancelRevealTask() {
        revealGeneration &+= 1
        revealTask?.cancel()
        revealTask = nil
    }

    @MainActor
    private func initializeRevealState() {
        cancelRevealTask()
        latestText = text
        latestShouldFinishImmediately = shouldFinishImmediately
        latestAnimationsPaused = animationsPaused
        let total = text.utf8.count
        if shouldFinishImmediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finishRevealImmediately()
            return
        }
        if let cacheID, let cached = AlmaThinkingRevealCache.shared.get(cacheID) {
            revealedUTF8Count = min(cached, total)
        } else if isStreaming {
            let initialCount = total > 0
                ? AlmaSmoothStreamingHelper.nextRevealUTF8Count(current: 0, target: total)
                : 0
            revealedUTF8Count = initialCount
            storeRevealProgress(initialCount)
        } else {
            revealedUTF8Count = total
            storeRevealProgress(total)
        }
        if isStreaming && revealedUTF8Count < total {
            scheduleRevealIfNeeded()
        }
    }

    @MainActor
    private func finishRevealImmediately() {
        cancelRevealTask()
        latestText = text
        latestShouldFinishImmediately = true
        let total = text.utf8.count
        revealedUTF8Count = total
        storeRevealProgress(total)
    }

    @MainActor
    private func scheduleRevealIfNeeded() {
        latestText = text
        latestShouldFinishImmediately = shouldFinishImmediately
        latestAnimationsPaused = animationsPaused
        guard !latestShouldFinishImmediately, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishRevealImmediately()
            return
        }
        let total = latestText.utf8.count
        guard revealedUTF8Count < total else {
            storeRevealProgress(revealedUTF8Count)
            cancelRevealTask()
            return
        }
        guard !latestAnimationsPaused, isHostVisible else { return }
        guard revealTask == nil else { return }
        revealGeneration &+= 1
        let activeGeneration = revealGeneration
        revealTask = Task { @MainActor in
            while !Task.isCancelled && revealGeneration == activeGeneration && !latestShouldFinishImmediately && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                if latestAnimationsPaused || !isHostVisible {
                    break
                }
                let activeText = latestText
                let currentTotal = activeText.utf8.count
                guard revealedUTF8Count < currentTotal else { break }
                let nextTarget = AlmaSmoothStreamingHelper.nextRevealUTF8Count(
                    current: revealedUTF8Count,
                    target: currentTotal
                )
                let aligned = AlmaSmoothStreamingHelper.alignedPrefixString(
                    in: activeText,
                    targetUTF8Bytes: nextTarget
                ).advancedUTF8Bytes
                revealedUTF8Count = max(nextTarget, aligned)
                storeRevealProgress(revealedUTF8Count)
                if revealedUTF8Count >= currentTotal {
                    break
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            let finalTotal = latestText.utf8.count
            if revealGeneration == activeGeneration
                && (latestShouldFinishImmediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
                && revealedUTF8Count < finalTotal {
                revealedUTF8Count = finalTotal
                storeRevealProgress(finalTotal)
            }
            if revealGeneration == activeGeneration {
                revealTask = nil
            }
        }
    }

    @MainActor
    private func storeRevealProgress(_ count: Int) {
        guard let cacheID else { return }
        AlmaThinkingRevealCache.shared.set(count, for: cacheID)
    }
}
