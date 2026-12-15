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

// MARK: - Turn Presentation Helpers

enum AlmaFlatTurnView {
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
