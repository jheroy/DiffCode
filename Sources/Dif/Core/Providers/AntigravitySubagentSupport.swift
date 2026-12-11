import Darwin
import Foundation

/// Parses and reconciles native Antigravity ACP subagent / swarm launches and on-disk brain transcripts.
enum AntigravitySubagentSupport: Sendable {
    private static let boardMentionRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])@([A-Za-z0-9_-]+)"#)
    private static let referencedSeqRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_&/])#(\d+)(?![A-Za-z0-9_])"#)
    private static let uuidRegex = try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#)

    struct FileFingerprint: Equatable, Hashable, Sendable {
        var inode: UInt64
        var size: UInt64
        var mtimeSec: Int
        var mtimeNsec: Int
    }

    struct IncrementalScanCache: Sendable {
        fileprivate struct CachedTranscript: Sendable {
            var fingerprint: FileFingerprint
            var launchPrompt: String?
            var finalize: Bool
            var parsed: ParsedChildTranscript
        }

        fileprivate struct CachedInboxFile: Sendable {
            var fingerprint: FileFingerprint
            var message: InboxMessage?
        }

        fileprivate struct CachedDetachedMeta: Sendable {
            var fingerprint: FileFingerprint
            var meta: DetachedSubagentMeta?
        }

        fileprivate struct SwarmBoardCompositeKey: Equatable, Sendable {
            var swarm: FileFingerprint?
            var members: FileFingerprint?
            var plan: FileFingerprint?
            var board: FileFingerprint?
            var finalize: Bool
        }

        fileprivate var transcriptsByChildID: [String: CachedTranscript] = [:]
        fileprivate var inboxFilesByPath: [String: CachedInboxFile] = [:]
        fileprivate var detachedMetaByChildID: [String: CachedDetachedMeta] = [:]
        fileprivate var swarmMembersFingerprint: FileFingerprint?
        fileprivate var swarmMembersCache: [String: SwarmMemberInfo] = [:]
        fileprivate var swarmBoardKey: SwarmBoardCompositeKey?
        fileprivate var swarmBoardCache: SwarmBoardState?
        fileprivate var rootTranscriptFingerprint: FileFingerprint?
        fileprivate var rootTranscriptStartOffset: UInt64 = 0
        fileprivate var rootTranscriptUsage: MessageTraceUsage?

        var transcriptCacheHits: Int = 0
        var transcriptCacheMisses: Int = 0
        var boardCacheHits: Int = 0
        var boardCacheMisses: Int = 0

        init() {}
    }
    private static let subagentLaunchTitles: Set<String> = [
        "running start_subagent",
        "run start_subagent?",
        "run start_subagent",
        "running invoke_subagent",
        "run invoke_subagent?",
        "run invoke_subagent",
        "invoke_subagent",
        "start_subagent",
    ]

    private static let swarmAddTitles: Set<String> = [
        "running swarm",
        "run swarm?",
        "run swarm",
        "swarm",
        "add swarm worker",
    ]

    private static let readToolNames: Set<String> = [
        "read_file", "view_file", "view_file_outline", "view_code_item", "list_dir",
    ]
    private static let editToolNames: Set<String> = [
        "edit_file", "write_file", "write_to_file", "replace_file_content", "multi_replace_file_content",
    ]
    private static let executeToolNames: Set<String> = [
        "run_command", "bash", "shell",
    ]
    private static let searchToolNames: Set<String> = [
        "grep_search", "find_by_name", "glob", "ripgrep", "search_web", "web_search",
    ]
    private static let fetchToolNames: Set<String> = [
        "read_url_content", "fetch_url",
    ]
    private static let nonToolResultStepTypes: Set<String> = [
        "PLANNER_RESPONSE", "SYSTEM_MESSAGE", "USER_INPUT", "CHECKPOINT", "ERROR_MESSAGE",
    ]

    private static let maxTranscriptReadBytes = 1024 * 1024
    private static let maxSwarmBoardReadBytes = 2 * 1024 * 1024
    private static let maxSwarmMetadataReadBytes = 512 * 1024
    private static let maxInboxFiles = 256
    private static let maxDetachedChildren = 64
    private static let maxSwarmLaunches = 64

    struct LaunchDescriptor: Equatable, Sendable {
        var subagentID: String
        var parentToolCallID: String
        var role: String?
        var agentType: String?
        var modelID: String?
        var prompt: String?
        var title: String?
        var childSessionID: String?
        var resultText: String?
        var isSwarm: Bool
    }

    struct ScannedSubagentSnapshot: Equatable, Sendable {
        var update: SubagentUpdatePayload
        var transcript: SubagentChildSnapshot
    }

    // MARK: - Live Tool Call Classification

    /// Extracts subagent launches when an ACP `tool_call` / `tool_call_update` starts or updates a native Antigravity subagent or swarm worker.
    /// Returns `nil` for ordinary tool calls and MCP lookalikes (`_meta.is_mcp_tool_call == true`).
    static func classifyToolCall(
        toolCallID: String,
        title: String,
        kind: String?,
        rawInput: JSONValue?,
        rawOutput: JSONValue?,
        meta: JSONValue?,
        status: ToolCallStatus
    ) -> [LaunchDescriptor]? {
        if let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !normalizedKind.isEmpty,
           normalizedKind != "other" {
            return nil
        }
        if meta?["is_mcp_tool_call"]?.boolValue == true {
            return nil
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerTitle = cleanTitle.lowercased()

        let swarmMeta = meta?["antigravity"]?["swarm"]
        let swarmMetaTool = swarmMeta?["tool"]?.stringValue?.lowercased()
        let swarmMetaAction = swarmMeta?["action"]?.stringValue?.lowercased()
        let inputAction = rawInput?["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let isSwarmAdd: Bool = {
            if swarmMetaTool == "swarm" {
                return (swarmMetaAction ?? inputAction) == "add"
            }
            if swarmAddTitles.contains(lowerTitle) || lowerTitle.hasPrefix("add swarm worker") || lowerTitle.hasPrefix("add ") && lowerTitle.contains("swarm worker") {
                return (swarmMetaAction ?? inputAction) == "add" || rawInput == nil
            }
            return false
        }()

        let isNativeInvoke = subagentLaunchTitles.contains(lowerTitle)
        guard isNativeInvoke || isSwarmAdd else {
            return nil
        }

        let outputInfo = parseOutputMetadata(rawOutput)

        if isSwarmAdd {
            return extractSwarmLaunches(
                toolCallID: toolCallID,
                rawInput: rawInput,
                rawOutput: rawOutput,
                outputInfo: outputInfo
            )
        }

        // Batch `invoke_subagent` (`Subagents: [...]`) vs flat `agy 1.5+` single launch (`Role`, `Prompt`, `TypeName`, `Model`).
        if let batch = rawInput?["Subagents"]?.arrayValue ?? rawInput?["subagents"]?.arrayValue, !batch.isEmpty {
            var launches: [LaunchDescriptor] = []
            for (index, entry) in batch.enumerated() {
                let role = stringValue(in: entry, keys: ["Role", "role"])
                let agentType = stringValue(in: entry, keys: ["TypeName", "typeName", "type_name"])
                let model = stringValue(in: entry, keys: ["Model", "model"])
                let prompt = stringValue(in: entry, keys: ["Prompt", "prompt"])
                let id = batch.count == 1 ? toolCallID : "\(toolCallID)#\(index)"
                let resolvedChildID = batch.count == 1 ? outputInfo.conversationID : nil
                let fallback = AgentThreadRecord.resolvedSubagentFallbackTitle(
                    title: nil,
                    role: role,
                    prompt: prompt,
                    agentType: agentType,
                    ordinal: index + 1
                ).title
                launches.append(LaunchDescriptor(
                    subagentID: id,
                    parentToolCallID: toolCallID,
                    role: role,
                    agentType: agentType,
                    modelID: model ?? outputInfo.modelID,
                    prompt: prompt,
                    title: fallback,
                    childSessionID: resolvedChildID,
                    resultText: status == .outputAvailable ? outputInfo.nonAckResultText : nil,
                    isSwarm: false
                ))
            }
            return launches
        }

        let role = stringValue(in: rawInput, keys: ["Role", "role"])
        let agentType = stringValue(in: rawInput, keys: ["TypeName", "typeName", "type_name"])
        let model = stringValue(in: rawInput, keys: ["Model", "model"]) ?? outputInfo.modelID
        let prompt = stringValue(in: rawInput, keys: ["Prompt", "prompt"])
        let fallback = AgentThreadRecord.resolvedSubagentFallbackTitle(
            title: nil,
            role: role,
            prompt: prompt,
            agentType: agentType,
            ordinal: 1
        ).title

        return [LaunchDescriptor(
            subagentID: toolCallID,
            parentToolCallID: toolCallID,
            role: role,
            agentType: agentType,
            modelID: model,
            prompt: prompt,
            title: role ?? fallback,
            childSessionID: outputInfo.conversationID,
            resultText: status == .outputAvailable ? outputInfo.nonAckResultText : nil,
            isSwarm: false
        )]
    }

    private static func extractSwarmLaunches(
        toolCallID: String,
        rawInput: JSONValue?,
        rawOutput: JSONValue?,
        outputInfo: (conversationID: String?, modelID: String?, nonAckResultText: String?)
    ) -> [LaunchDescriptor] {
        let rawName = stringValue(in: rawInput, keys: ["name"]) ?? ""
        let baseName = rawName.hasPrefix("@") ? String(rawName.dropFirst()) : rawName
        let roleVal = stringValue(in: rawInput, keys: ["role"])
        let roleSuffix = (roleVal != nil && roleVal != "worker") ? " (\(roleVal!))" : ""
        let brief = stringValue(in: rawInput, keys: ["brief"])
        let tasks = (rawInput?["tasks"]?.arrayValue ?? []).compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let requestedN = rawInput?["n"]?.intValue ?? 0
        let count = min(max(tasks.count, requestedN, 1), maxSwarmLaunches)
        let model = stringValue(in: rawInput, keys: ["model"]) ?? outputInfo.modelID

        var result: [LaunchDescriptor] = []
        for idx in 0..<count {
            let taskText = idx < tasks.count ? tasks[idx] : ""
            let combinedPrompt: String? = {
                switch (brief, taskText.isEmpty ? nil : taskText) {
                case let (b?, t?): return "\(b)\n\n\(t)"
                case let (b?, nil): return b
                case let (nil, t?): return t
                case (nil, nil): return nil
                }
            }()
            let handle: String = {
                if count == 1 {
                    return baseName.isEmpty ? "Swarm worker\(roleSuffix)" : "@\(baseName)\(roleSuffix)"
                }
                return baseName.isEmpty ? "Swarm worker \(idx + 1)\(roleSuffix)" : "@\(baseName)-\(idx + 1)\(roleSuffix)"
            }()
            let childID = count == 1 ? outputInfo.conversationID : nil
            result.append(LaunchDescriptor(
                subagentID: count == 1 ? toolCallID : "\(toolCallID):swarm:\(idx)",
                parentToolCallID: toolCallID,
                role: handle,
                agentType: "swarm",
                modelID: model,
                prompt: combinedPrompt,
                title: handle,
                childSessionID: childID,
                resultText: nil,
                isSwarm: true
            ))
        }
        return result
    }

    static func parseOutputMetadata(
        _ rawOutput: JSONValue?
    ) -> (conversationID: String?, modelID: String?, nonAckResultText: String?) {
        guard let rawOutput else { return (nil, nil, nil) }
        if let conv = stringValue(in: rawOutput, keys: ["conversationId", "conversation_id"]),
           isSafeSessionID(conv) {
            return (conv, stringValue(in: rawOutput, keys: ["model"]), nil)
        }

        guard let text = rawOutput.compactText()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return (nil, nil, nil)
        }

        // Handle "Created the following subagent:\n{ \"conversationId\": \"...\" }\n..."
        var conversationID: String?
        if let jsonStart = text.firstIndex(of: "{"),
           let jsonEnd = text.lastIndex(of: "}"),
           jsonStart < jsonEnd {
            let candidate = String(text[jsonStart...jsonEnd])
            if let data = candidate.data(using: .utf8),
               let parsed = try? JSONValue.decode(from: data) {
                if let cid = stringValue(in: parsed, keys: ["conversationId", "conversation_id"]),
                   isSafeSessionID(cid) {
                    conversationID = cid
                }
            }
        }
        if conversationID == nil {
            conversationID = extractFirstUUID(in: text)
        }

        let isLaunchAck = text.contains("Created the following subagent")
            || text.contains("The subagent will send you a message")
            || text.hasPrefix("Started agent")
        return (conversationID, nil, isLaunchAck ? nil : text)
    }

    // MARK: - Detached On-Disk Child Transcript & Inbox Scanner

    /// Records byte sizes of existing child `transcript.jsonl` files for `rootSessionID` right after resuming a session,
    /// so stalled subagents left behind by a previous process crash are never re-emitted as `.running` during a new turn.
    static func captureExistingChildTranscriptSizes(
        profileDirectory: URL,
        rootSessionID: String
    ) -> [String: Int64] {
        guard isSafeSessionID(rootSessionID) else { return [:] }
        let brainRoot = profileDirectory
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath()
        guard let rootDir = safeSubpath(brainRoot, components: [rootSessionID], expectingDirectory: true),
              let subagentsDir = safeSubpath(rootDir, components: [".system_generated", "subagents"], expectingDirectory: true),
              let items = try? FileManager.default.contentsOfDirectory(atPath: subagentsDir.path) else {
            return [:]
        }
        var sizes: [String: Int64] = [:]
        for item in items where item.hasSuffix(".json") {
            let childID = String(item.dropLast(5))
            guard isSafeSessionID(childID) else { continue }
            sizes[childID] = childTranscriptFileSize(brainRoot: brainRoot, childID: childID)
            if sizes.count >= maxDetachedChildren { break }
        }
        return sizes
    }

    /// Captures the current byte size of `<rootSessionID>/.system_generated/logs/transcript.jsonl`
    /// right before a turn starts so live root-turn usage polling only aggregates steps from the active turn.
    static func captureRootTranscriptByteOffset(
        profileDirectory: URL,
        rootSessionID: String
    ) -> UInt64 {
        guard isSafeSessionID(rootSessionID) else { return 0 }
        let brainRoot = profileDirectory
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath()
        return UInt64(max(0, childTranscriptFileSize(brainRoot: brainRoot, childID: rootSessionID)))
    }

    /// Incrementally parses `<rootSessionID>/.system_generated/logs/transcript.jsonl` from `startByteOffset`
    /// to compute live token and cache hit usage for the active Antigravity main-session turn.
    static func scanRootTurnUsage(
        profileDirectory: URL,
        rootSessionID: String,
        startByteOffset: UInt64,
        cache: inout IncrementalScanCache
    ) -> MessageTraceUsage? {
        guard isSafeSessionID(rootSessionID) else { return nil }
        let brainRoot = profileDirectory
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath()
        guard let transcriptURL = safeSubpath(
            brainRoot,
            components: [rootSessionID, ".system_generated", "logs", "transcript.jsonl"],
            expectingDirectory: false
        ) else {
            cache.rootTranscriptFingerprint = nil
            cache.rootTranscriptStartOffset = startByteOffset
            cache.rootTranscriptUsage = nil
            return nil
        }

        let fp = fileFingerprint(at: transcriptURL)
        if let fp,
           cache.rootTranscriptFingerprint == fp,
           cache.rootTranscriptStartOffset == startByteOffset {
            return cache.rootTranscriptUsage
        }

        guard let handle = try? FileHandle(forReadingFrom: transcriptURL) else {
            return nil
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else {
            cache.rootTranscriptFingerprint = fp
            cache.rootTranscriptStartOffset = startByteOffset
            cache.rootTranscriptUsage = nil
            return nil
        }
        let maxTurnReadBytes: UInt64 = 4 * 1024 * 1024
        var readOffset = fileSize >= startByteOffset ? startByteOffset : 0
        var trimmedFront = false
        if fileSize > readOffset, (fileSize - readOffset) > maxTurnReadBytes {
            readOffset = fileSize - maxTurnReadBytes
            trimmedFront = true
        }
        guard readOffset < fileSize else {
            cache.rootTranscriptFingerprint = fp
            cache.rootTranscriptStartOffset = startByteOffset
            cache.rootTranscriptUsage = nil
            return nil
        }
        try? handle.seek(toOffset: readOffset)
        let data = (try? handle.readToEnd()) ?? Data()
        guard !data.isEmpty else { return nil }

        var slice = data[...]
        if trimmedFront {
            if let firstNewline = slice.firstIndex(of: 0x0A) {
                slice = slice[slice.index(after: firstNewline)...]
            } else {
                while let first = slice.first, (first & 0xC0) == 0x80 {
                    slice = slice.dropFirst()
                }
            }
        }
        while let first = slice.first, (first & 0xC0) == 0x80 {
            slice = slice.dropFirst()
        }
        let rawText = String(decoding: slice, as: UTF8.self)

        struct StepUsage {
            var input: Int = 0
            var cachedRead: Int = 0
            var cacheWrite: Int = 0
            var output: Int = 0
        }

        var stepUsageByKey: [Int: StepUsage] = [:]
        var stepOrder: [Int] = []
        var sawTokenStats = false
        var fallbackKey = -1

        for line in rawText.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONValue.decode(from: lineData),
                  json["type"]?.stringValue == "PLANNER_RESPONSE" else {
                continue
            }
            let input = json["input_tokens"]?.intValue ?? json["inputTokens"]?.intValue
            let cachedRead = json["cache_read_tokens"]?.intValue
                ?? json["cached_read_tokens"]?.intValue
                ?? json["cacheReadTokens"]?.intValue
            let cacheWrite = json["cache_write_tokens"]?.intValue
                ?? json["cache_creation_input_tokens"]?.intValue
                ?? json["cacheWriteTokens"]?.intValue
            let output = json["output_tokens"]?.intValue ?? json["outputTokens"]?.intValue
            guard input != nil || cachedRead != nil || cacheWrite != nil || output != nil else {
                continue
            }
            sawTokenStats = true
            let key: Int = {
                if let idx = json["step_index"]?.intValue {
                    return idx
                }
                let k = fallbackKey
                fallbackKey -= 1
                return k
            }()
            if stepUsageByKey[key] == nil {
                stepOrder.append(key)
            }
            stepUsageByKey[key] = StepUsage(
                input: max(0, input ?? 0),
                cachedRead: max(0, cachedRead ?? 0),
                cacheWrite: max(0, cacheWrite ?? 0),
                output: max(0, output ?? 0)
            )
        }

        let usage: MessageTraceUsage?
        if sawTokenStats {
            var totalInput = 0
            var totalCachedRead = 0
            var totalCacheWrite = 0
            var totalOutput = 0
            for key in stepOrder {
                guard let st = stepUsageByKey[key] else { continue }
                totalInput += st.input
                totalCachedRead += st.cachedRead
                totalCacheWrite += st.cacheWrite
                totalOutput += st.output
            }
            let totalTokens = totalInput + totalCachedRead + totalCacheWrite + totalOutput
            usage = MessageTraceUsage(
                inputTokens: totalInput,
                outputTokens: totalOutput,
                cachedInputTokens: totalCachedRead,
                cacheWriteInputTokens: totalCacheWrite > 0 ? totalCacheWrite : nil,
                totalTokens: totalTokens > 0 ? totalTokens : nil,
                stepsCount: max(1, stepOrder.count),
                inputIncludesCachedTokens: false
            )
        } else {
            usage = nil
        }

        cache.rootTranscriptFingerprint = fp
        cache.rootTranscriptStartOffset = startByteOffset
        cache.rootTranscriptUsage = usage
        return usage
    }

    private static func childTranscriptFileSize(brainRoot: URL, childID: String) -> Int64 {
        guard let transcriptURL = safeSubpath(
            brainRoot,
            components: [childID, ".system_generated", "logs", "transcript.jsonl"],
            expectingDirectory: false
        ),
        let attrs = try? FileManager.default.attributesOfItem(atPath: transcriptURL.path),
        let number = attrs[.size] as? NSNumber else {
            return 0
        }
        return number.int64Value
    }

    /// Scans `antigravity-acp/brain/<rootSessionID>` for child subagents, matches each child to its launching tool call,
    /// parses `<childID>/.system_generated/logs/transcript.jsonl`, and checks `<rootSessionID>/.system_generated/messages/` for replies.
    static func scanSubagentSnapshots(
        profileDirectory: URL,
        rootSessionID: String,
        knownLaunchesBySubagentID: [String: LaunchDescriptor],
        finalize: Bool,
        parentTurnWasCancelled: Bool = false,
        parentTurnDidFail: Bool = false,
        preExistingChildTranscriptSizes: [String: Int64] = [:]
    ) -> [ScannedSubagentSnapshot] {
        var ephemeralCache = IncrementalScanCache()
        return scanSubagentSnapshots(
            profileDirectory: profileDirectory,
            rootSessionID: rootSessionID,
            knownLaunchesBySubagentID: knownLaunchesBySubagentID,
            finalize: finalize,
            parentTurnWasCancelled: parentTurnWasCancelled,
            parentTurnDidFail: parentTurnDidFail,
            preExistingChildTranscriptSizes: preExistingChildTranscriptSizes,
            cache: &ephemeralCache
        )
    }

    /// Incremental `(mtime, size)`-cached variant of `scanSubagentSnapshots` avoiding repeated full reads/JSON parses of unchanged files.
    static func scanSubagentSnapshots(
        profileDirectory: URL,
        rootSessionID: String,
        knownLaunchesBySubagentID: [String: LaunchDescriptor],
        finalize: Bool,
        parentTurnWasCancelled: Bool = false,
        parentTurnDidFail: Bool = false,
        preExistingChildTranscriptSizes: [String: Int64] = [:],
        cache: inout IncrementalScanCache
    ) -> [ScannedSubagentSnapshot] {
        guard isSafeSessionID(rootSessionID) else { return [] }
        let brainRoot = profileDirectory
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath()

        guard let rootDir = safeSubpath(brainRoot, components: [rootSessionID], expectingDirectory: true) else {
            return []
        }

        let subagentsDir = safeSubpath(rootDir, components: [".system_generated", "subagents"], expectingDirectory: true)
        let detachedChildIDs: [String] = {
            guard let subagentsDir,
                  let items = try? FileManager.default.contentsOfDirectory(atPath: subagentsDir.path) else {
                return []
            }
            return items
                .filter { $0.hasSuffix(".json") }
                .map { String($0.dropLast(5)) }
                .filter { isSafeSessionID($0) }
                .prefix(maxDetachedChildren)
                .map { $0 }
        }()

        // Gather all child IDs known either from `.system_generated/subagents/*.json` or direct launch ACKs.
        var orderedChildIDs: [String] = detachedChildIDs
        for launch in knownLaunchesBySubagentID.values {
            if let cid = launch.childSessionID, isSafeSessionID(cid), !orderedChildIDs.contains(cid) {
                orderedChildIDs.append(cid)
            }
        }
        guard !orderedChildIDs.isEmpty else { return [] }

        let parentInboxMessages = readInboxMessages(brainRoot: brainRoot, conversationID: rootSessionID, cache: &cache)
        var repliesBySender: [String: (text: String, timestamp: Date?)] = [:]
        for msg in parentInboxMessages {
            guard let sender = msg.sender, isSafeSessionID(sender),
                  let content = msg.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !content.isEmpty else {
                continue
            }
            if let existing = repliesBySender[sender] {
                if let ts = msg.timestamp, let oldTs = existing.timestamp, ts < oldTs {
                    continue
                }
            }
            repliesBySender[sender] = (content, msg.timestamp)
        }

        let swarmRoster = readSwarmMembers(rootDir: rootDir, cache: &cache)
        let boardState: SwarmBoardState? = swarmRoster.isEmpty
            ? nil
            : scanSwarmBoardState(
                profileDirectory: profileDirectory,
                rootSessionID: rootSessionID,
                finalize: finalize,
                cache: &cache
            )
        var latestBoardMessageByAgent: [String: SwarmBoardMessage] = [:]
        if let boardMessages = boardState?.messages {
            for msg in boardMessages {
                latestBoardMessageByAgent[msg.agent.lowercased()] = msg
            }
        }

        var snapshots: [ScannedSubagentSnapshot] = []
        for childID in orderedChildIDs {
            let detachedMeta = readDetachedSubagentRecord(subagentsDir: subagentsDir, childID: childID, cache: &cache)
            let swarmMember = swarmRoster[childID]
            let childInbox = readInboxMessages(brainRoot: brainRoot, conversationID: childID, cache: &cache)
            let launchMsg = childInbox.first {
                $0.sender == rootSessionID
                    && ($0.toolName == "invoke_subagent" || $0.toolName == "start_subagent" || $0.toolName == "swarm")
            }

            let parsedLaunchArgs = parseArgumentsJSON(launchMsg?.argumentsJSON)
            let matchingTracked = matchTrackedLaunch(
                childID: childID,
                launchToolCallID: launchMsg?.toolCallID,
                knownLaunches: knownLaunchesBySubagentID
            )

            // Skip historical subagents already present on disk before this session resumed unless they were
            // explicitly re-tracked in the current session or received new transcript output since resume.
            if let baselineSize = preExistingChildTranscriptSizes[childID], matchingTracked == nil {
                let currentSize = childTranscriptFileSize(brainRoot: brainRoot, childID: childID)
                if currentSize <= baselineSize {
                    continue
                }
            }

            let subagentID = matchingTracked?.subagentID
                ?? launchMsg?.toolCallID
                ?? "agy-child:\(childID)"
            let parentToolCallID = matchingTracked?.parentToolCallID ?? launchMsg?.toolCallID
            let role = matchingTracked?.role
                ?? stringValue(in: parsedLaunchArgs, keys: ["Role", "role"])
                ?? normalizedSwarmRole(detachedMeta?.role)
                ?? swarmMember?.role
            let agentType = matchingTracked?.agentType
                ?? detachedMeta?.typeName
                ?? stringValue(in: parsedLaunchArgs, keys: ["TypeName", "typeName", "type_name"])
            let prompt = matchingTracked?.prompt
                ?? stringValue(in: parsedLaunchArgs, keys: ["Prompt", "prompt", "brief"])
                ?? launchMsg?.content
            let requestedModel = matchingTracked?.modelID
                ?? stringValue(in: parsedLaunchArgs, keys: ["Model", "model"])

            let isSwarmChild = (swarmMember != nil)
                || (matchingTracked?.isSwarm == true)
                || (agentType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "swarm")
            let isKilled = (detachedMeta?.state == "SUBAGENT_STATE_KILLED") || (swarmMember?.killed == true)
            let effectiveFinalize = finalize || isKilled

            let transcriptParsed = parseChildTranscript(
                brainRoot: brainRoot,
                childID: childID,
                launchPrompt: prompt,
                finalize: effectiveFinalize,
                cache: &cache
            )

            let boardReply: SwarmBoardMessage? = swarmMember.flatMap {
                latestBoardMessageByAgent[$0.name.lowercased()]
            }
            let boardReplyText = boardReply?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let swarmPostText = (boardReplyText?.isEmpty == false ? boardReplyText : nil)
                ?? transcriptParsed.lastSwarmPostText
            let latestBoardTag = boardReply?.statusTag?.lowercased()
                ?? transcriptParsed.lastSwarmPostTag?.lowercased()
            let boardIndicatesFailure = (latestBoardTag == "error" || latestBoardTag == "failed")
            let boardIndicatesIncomplete = (latestBoardTag == "blocked"
                || latestBoardTag == "question"
                || latestBoardTag == "stall"
                || latestBoardTag == "waiting"
                || latestBoardTag == "cancelled"
                || latestBoardTag == "canceled")

            let replyEntry = repliesBySender[childID]
            let replyFromInbox = replyEntry?.text
            let assistantText = transcriptParsed.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            let deliveredResult = replyFromInbox
                ?? (isSwarmChild
                    ? (swarmPostText ?? (assistantText.isEmpty ? nil : assistantText))
                    : (assistantText.isEmpty ? nil : assistantText))

            let hasFreshInboxReply: Bool = {
                guard replyFromInbox != nil else { return false }
                if transcriptParsed.hasCompletedFinalResponse || transcriptParsed.items.isEmpty {
                    return true
                }
                if let replyTS = replyEntry?.timestamp, let lastStepTS = transcriptParsed.lastEffectiveStepAt {
                    return replyTS >= lastStepTS && !transcriptParsed.hasActiveToolOrPlanner
                }
                return false
            }()

            let hasSwarmCompletionEvidence = isSwarmChild
                && transcriptParsed.endedAtSwarmIdle
                && !boardIndicatesFailure
                && !boardIndicatesIncomplete
                && (swarmPostText != nil || !assistantText.isEmpty)

            let resolvedStatus: AgentSubagentStatus = {
                if transcriptParsed.hasUnrecoveredFatalError
                    || (isSwarmChild && boardIndicatesFailure) {
                    return .failed
                }
                if transcriptParsed.hasUnrecoveredCancellation || transcriptParsed.hasInterruptedToolOrPlanner {
                    return .cancelled
                }
                if isSwarmChild && boardIndicatesIncomplete && !transcriptParsed.hasCompletedFinalResponse && !transcriptParsed.hasActiveToolOrPlanner {
                    if isKilled {
                        return .cancelled
                    }
                    if finalize {
                        return parentTurnDidFail ? .failed : .cancelled
                    }
                    if !transcriptParsed.awaitingNextPlannerTurn
                        && (transcriptParsed.endedAtSwarmIdle || swarmMember?.parked == true) {
                        return .waiting
                    }
                }
                if hasFreshInboxReply && !transcriptParsed.hasActiveToolOrPlanner {
                    return .completed
                }
                if !transcriptParsed.isRunning && transcriptParsed.hasCompletedFinalResponse {
                    return .completed
                }
                if hasSwarmCompletionEvidence && !transcriptParsed.hasActiveToolOrPlanner {
                    return .completed
                }
                if isSwarmChild,
                   !isKilled,
                   swarmMember?.parked == true,
                   !transcriptParsed.hasActiveToolOrPlanner,
                   !transcriptParsed.awaitingNextPlannerTurn,
                   !boardIndicatesIncomplete,
                   deliveredResult != nil {
                    return .completed
                }
                if isKilled {
                    return .cancelled
                }
                if finalize && !transcriptParsed.hasActiveToolOrPlanner {
                    if parentTurnWasCancelled {
                        return .cancelled
                    }
                    if parentTurnDidFail {
                        return .failed
                    }
                    if transcriptParsed.awaitingNextPlannerTurn {
                        return .cancelled
                    }
                    return transcriptParsed.hasFatalError ? .failed : .completed
                }
                return .running
            }()

            let resolvedErrorMessage: String? = {
                if let err = transcriptParsed.errorMessage, !err.isEmpty {
                    return err
                }
                if resolvedStatus == .failed, isSwarmChild, boardIndicatesFailure {
                    return swarmPostText
                }
                return nil
            }()

            let resolvedTitle = matchingTracked?.title
                ?? AgentThreadRecord.resolvedSubagentFallbackTitle(
                    title: nil,
                    role: role,
                    prompt: prompt,
                    agentType: agentType
                ).title

            let durationMs: Int? = {
                if let start = transcriptParsed.startedAt, let end = transcriptParsed.finishedAt {
                    return max(0, Int(end.timeIntervalSince(start) * 1000))
                }
                return nil
            }()

            let effectiveModel = transcriptParsed.modelID ?? requestedModel
            let update = SubagentUpdatePayload(
                subagentID: subagentID,
                parentToolCallID: parentToolCallID,
                childSessionID: childID,
                title: resolvedTitle,
                role: role,
                agentType: agentType,
                modelID: effectiveModel,
                status: resolvedStatus,
                prompt: prompt,
                resultText: deliveredResult,
                errorMessage: resolvedErrorMessage,
                usage: transcriptParsed.usage,
                durationMs: durationMs
            )

            let snapshot = SubagentChildSnapshot(
                items: transcriptParsed.items,
                assistantMarkdown: transcriptParsed.assistantMarkdown,
                thinkingText: transcriptParsed.thinkingText,
                prompt: prompt,
                modelID: effectiveModel,
                usage: transcriptParsed.usage,
                statusOverride: resolvedStatus,
                resultText: deliveredResult,
                errorMessage: resolvedErrorMessage,
                startedAt: transcriptParsed.startedAt,
                finishedAt: resolvedStatus.isTerminal ? transcriptParsed.finishedAt : nil
            )
            snapshots.append(ScannedSubagentSnapshot(update: update, transcript: snapshot))
        }

        return snapshots
    }

    // MARK: - Swarm Board Scanner & Reply Attribution

    /// Scans `<profileDirectory>/antigravity-acp/brain/<rootSessionID>/.system_generated/swarm/`
    /// and returns the current `SwarmBoardState`, or `nil` when no swarm artifacts have been populated.
    static func scanSwarmBoardState(
        profileDirectory: URL,
        rootSessionID: String,
        finalize: Bool = false
    ) -> SwarmBoardState? {
        var ephemeralCache = IncrementalScanCache()
        return scanSwarmBoardState(
            profileDirectory: profileDirectory,
            rootSessionID: rootSessionID,
            finalize: finalize,
            cache: &ephemeralCache
        )
    }

    /// Incremental `(mtime, size)`-cached variant of `scanSwarmBoardState`.
    static func scanSwarmBoardState(
        profileDirectory: URL,
        rootSessionID: String,
        finalize: Bool = false,
        cache: inout IncrementalScanCache
    ) -> SwarmBoardState? {
        guard isSafeSessionID(rootSessionID) else { return nil }
        let brainRoot = profileDirectory
            .appendingPathComponent("antigravity-acp", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath()
        guard let rootDir = safeSubpath(brainRoot, components: [rootSessionID], expectingDirectory: true),
              let swarmDir = safeSubpath(rootDir, components: [".system_generated", "swarm"], expectingDirectory: true) else {
            return nil
        }

        let swarmURL = safeSubpath(swarmDir, components: ["swarm.json"], expectingDirectory: false)
        let membersURL = safeSubpath(swarmDir, components: ["members.json"], expectingDirectory: false)
        let planURL = safeSubpath(swarmDir, components: ["plan.json"], expectingDirectory: false)
        let boardURL = safeSubpath(swarmDir, components: ["board.jsonl"], expectingDirectory: false)

        let compositeKey = IncrementalScanCache.SwarmBoardCompositeKey(
            swarm: swarmURL.flatMap(fileFingerprint(at:)),
            members: membersURL.flatMap(fileFingerprint(at:)),
            plan: planURL.flatMap(fileFingerprint(at:)),
            board: boardURL.flatMap(fileFingerprint(at:)),
            finalize: finalize
        )
        if cache.swarmBoardKey == compositeKey {
            cache.boardCacheHits += 1
            return cache.swarmBoardCache
        }
        cache.boardCacheMisses += 1

        let swarmData = swarmURL.flatMap { readBoundedData(at: $0, maxBytes: maxSwarmMetadataReadBytes) }
        let membersData = membersURL.flatMap { readBoundedData(at: $0, maxBytes: maxSwarmMetadataReadBytes) }
        let planData = planURL.flatMap { readBoundedData(at: $0, maxBytes: maxSwarmMetadataReadBytes) }
        let boardText = boardURL.flatMap { readTailUTF8(at: $0, maxBytes: maxSwarmBoardReadBytes) }

        let state = parseSwarmBoard(
            swarmJSON: swarmData,
            membersJSON: membersData,
            planJSON: planData,
            boardJSONL: boardText,
            fallbackSwarmID: rootSessionID,
            finalize: finalize
        )
        cache.swarmBoardKey = compositeKey
        cache.swarmBoardCache = state
        return state
    }

    /// Parses raw Swarm metadata and `board.jsonl` content into a normalized `SwarmBoardState`.
    /// Returns `nil` if `members.json`, `plan.json`, and `board.jsonl` are all empty or absent.
    static func parseSwarmBoard(
        swarmJSON: Data?,
        membersJSON: Data?,
        planJSON: Data?,
        boardJSONL: String?,
        fallbackSwarmID: String,
        finalize: Bool = false
    ) -> SwarmBoardState? {
        let swarmRoot = swarmJSON.flatMap { try? JSONValue.decode(from: $0) }
        let swarmID = stringValue(in: swarmRoot, keys: ["swarm_id", "swarmId"]) ?? fallbackSwarmID
        let createdAt = stringValue(in: swarmRoot, keys: ["created_at", "createdAt"]).flatMap(parseSwarmTimestamp)

        let (title, members) = parseSwarmRoster(membersJSON: membersJSON)
        let plan = parseSwarmPlan(planJSON: planJSON)
        let (rawMessages, explicitReplySeqs) = parseBoardJSONL(boardJSONL)

        if members.isEmpty && plan == nil && rawMessages.isEmpty {
            return nil
        }

        let resolvedMessages = resolveBoardReplies(rawMessages, explicitReplySeqs: explicitReplySeqs)
        let state = SwarmBoardState(
            swarmID: swarmID,
            title: title,
            createdAt: createdAt,
            plan: plan,
            members: members,
            messages: resolvedMessages
        )
        return finalize ? state.finalizedForEndedSession() : state
    }

    /// Extracts `@mentions`, leading `[statusTag]`, valid `#seq` references, and multi-level `inferredParentSeq`
    /// links across an ordered list of swarm board messages.
    static func resolveBoardReplies(
        _ messages: [SwarmBoardMessage],
        explicitReplySeqs: [Int: Int] = [:]
    ) -> [SwarmBoardMessage] {
        guard !messages.isEmpty else { return [] }
        let sorted = messages.sorted { $0.seq < $1.seq }
        let existingSeqs = Set(sorted.map(\.seq))

        var resolved: [SwarmBoardMessage] = []
        resolved.reserveCapacity(sorted.count)
        var rootSeqBySeq: [Int: Int] = [:]
        var participantsByRootSeq: [Int: Set<String>] = [:]

        for var msg in sorted {
            let mentions = extractBoardMentions(from: msg.text)
            let statusTag = extractBoardStatusTag(from: msg.text, kind: msg.kind)
            let referencedSeqs = extractReferencedSeqs(
                from: msg.text,
                currentSeq: msg.seq,
                existingSeqs: existingSeqs
            )

            let inferredParentSeq = inferBoardParentSeq(
                msg: msg,
                mentions: mentions,
                referencedSeqs: referencedSeqs,
                explicitReplySeqs: explicitReplySeqs,
                existingSeqs: existingSeqs,
                priorResolved: resolved,
                rootSeqBySeq: rootSeqBySeq,
                participantsByRootSeq: participantsByRootSeq
            )

            msg.mentions = mentions
            msg.statusTag = statusTag
            msg.referencedSeqs = referencedSeqs
            msg.inferredParentSeq = inferredParentSeq
            resolved.append(msg)

            let rootSeq = inferredParentSeq.flatMap { rootSeqBySeq[$0] } ?? msg.seq
            rootSeqBySeq[msg.seq] = rootSeq
            var participants = participantsByRootSeq[rootSeq] ?? []
            participants.insert(msg.agent.lowercased())
            for mention in mentions where mention.lowercased() != "all" {
                participants.insert(mention.lowercased())
            }
            participantsByRootSeq[rootSeq] = participants
        }

        return resolved
    }

    private static func parseSwarmRoster(membersJSON: Data?) -> (title: String?, members: [SwarmMemberSnapshot]) {
        guard let membersJSON,
              let root = try? JSONValue.decode(from: membersJSON) else {
            return (nil, [])
        }
        let title = stringValue(in: root, keys: ["title"])
        guard let membersObj = root["members"]?.objectValue else {
            return (title, [])
        }

        var members: [SwarmMemberSnapshot] = []
        members.reserveCapacity(membersObj.count)
        for (name, entry) in membersObj {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { continue }
            let role = stringValue(in: entry, keys: ["role"]) ?? (trimmedName == "coordinator" ? "coordinator" : "worker")
            let phase = stringValue(in: entry, keys: ["phase"]) ?? ""
            let desiredState = stringValue(in: entry, keys: ["desired_state", "desiredState"]) ?? ""
            let model = stringValue(in: entry, keys: ["model", "applied_model", "desired_model", "appliedModel", "desiredModel"])
            let wakeMode = stringValue(in: entry, keys: ["wake_mode", "wakeMode"])
            let conversationID = stringValue(in: entry, keys: ["conversation_id", "conversationId"])
            let lastReadSeq = intValue(in: entry, keys: ["last_read_seq", "lastReadSeq"])
            let lastPostSeq = intValue(in: entry, keys: ["last_post_seq", "lastPostSeq"])
            let killed = entry["killed"]?.boolValue
                ?? (phase.uppercased() == "KILLED" || desiredState.uppercased() == "KILLED")

            members.append(SwarmMemberSnapshot(
                name: trimmedName,
                conversationID: conversationID,
                role: role,
                phase: phase,
                desiredState: desiredState,
                model: model,
                wakeMode: wakeMode,
                lastReadSeq: lastReadSeq,
                lastPostSeq: lastPostSeq,
                killed: killed
            ))
        }

        members.sort { lhs, rhs in
            let lCoord = lhs.role.lowercased() == "coordinator" || lhs.name.lowercased() == "coordinator"
            let rCoord = rhs.role.lowercased() == "coordinator" || rhs.name.lowercased() == "coordinator"
            if lCoord != rCoord { return lCoord }
            return lhs.name < rhs.name
        }
        return (title, members)
    }

    private static func parseSwarmPlan(planJSON: Data?) -> SwarmPlanSnapshot? {
        guard let planJSON,
              let root = try? JSONValue.decode(from: planJSON) else {
            return nil
        }
        let goalObj = root["goal"]
        let goalTitle = stringValue(in: goalObj, keys: ["title"])
        let goalLine = stringValue(in: goalObj, keys: ["line"])

        var tasks: [String: String] = [:]
        if let tasksObj = root["tasks"]?.objectValue {
            for (k, v) in tasksObj {
                let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty,
                      let val = v.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !val.isEmpty else {
                    continue
                }
                tasks[key] = val
            }
        }

        var threads: [SwarmPlanThread] = []
        if let rawThreads = root["threads"]?.arrayValue {
            threads.reserveCapacity(rawThreads.count)
            for (idx, item) in rawThreads.enumerated() {
                let explicitID = stringValue(in: item, keys: ["id"])
                let threadTitle = stringValue(in: item, keys: ["title"])
                guard let resolvedTitle = threadTitle ?? explicitID else { continue }
                let resolvedID = explicitID ?? "thread-\(idx)"
                let threadGoal = stringValue(in: item, keys: ["goal"])
                let threadTasks = (item["tasks"]?.arrayValue ?? [])
                    .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                threads.append(SwarmPlanThread(
                    id: resolvedID,
                    title: resolvedTitle,
                    goal: threadGoal,
                    tasks: threadTasks
                ))
            }
        }

        if goalTitle == nil && goalLine == nil && tasks.isEmpty && threads.isEmpty {
            return nil
        }
        return SwarmPlanSnapshot(
            goalTitle: goalTitle,
            goalLine: goalLine,
            tasks: tasks,
            threads: threads
        )
    }

    private static func parseBoardJSONL(
        _ rawContents: String?
    ) -> (messages: [SwarmBoardMessage], explicitReplySeqs: [Int: Int]) {
        guard let rawContents, !rawContents.isEmpty else {
            return ([], [:])
        }
        var seenIndexBySeq: [Int: Int] = [:]
        var messages: [SwarmBoardMessage] = []
        var explicitReplySeqs: [Int: Int] = [:]

        for rawLine in rawContents.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let json = try? JSONValue.decode(from: data),
                  let seq = intValue(in: json, keys: ["seq"]),
                  let agent = stringValue(in: json, keys: ["agent"]),
                  let text = json["text"]?.stringValue else {
                continue
            }

            let timestamp = stringValue(in: json, keys: ["time", "timestamp", "created_at"])
                .flatMap(parseSwarmTimestamp)
            let kind = stringValue(in: json, keys: ["kind"])
            let channel = stringValue(in: json, keys: ["channel"])
            let requestID = stringValue(in: json, keys: ["request_id", "requestId"])

            if let explicitReply = intValue(in: json, keys: ["reply_to_seq", "reply_to", "parent_seq"]) {
                explicitReplySeqs[seq] = explicitReply
            } else {
                explicitReplySeqs.removeValue(forKey: seq)
            }

            let message = SwarmBoardMessage(
                seq: seq,
                agent: agent,
                text: text,
                timestamp: timestamp,
                kind: kind,
                channel: channel,
                requestID: requestID
            )
            if let existingIndex = seenIndexBySeq[seq] {
                messages[existingIndex] = message
            } else {
                seenIndexBySeq[seq] = messages.count
                messages.append(message)
            }
        }

        messages.sort { $0.seq < $1.seq }
        return (messages, explicitReplySeqs)
    }

    private static func extractBoardMentions(from text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var seen: Set<String> = []
        var mentions: [String] = []
        for match in boardMentionRegex.matches(in: text, range: range) {
            guard match.numberOfRanges >= 2,
                  let captureRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            let name = String(text[captureRange])
            if seen.insert(name.lowercased()).inserted {
                mentions.append(name)
            }
        }
        return mentions
    }

    private static func extractBoardStatusTag(from text: String, kind: String?) -> String? {
        var idx = text.startIndex
        while idx < text.endIndex && text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        while idx < text.endIndex && text[idx] == "@" {
            let afterAt = text.index(after: idx)
            var end = afterAt
            while end < text.endIndex {
                let ch = text[end]
                if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                    end = text.index(after: end)
                } else {
                    break
                }
            }
            guard end > afterAt else { break }
            idx = end
            while idx < text.endIndex && (text[idx].isWhitespace || text[idx] == "," || text[idx] == ":" || text[idx] == ";") {
                idx = text.index(after: idx)
            }
        }

        if idx < text.endIndex && text[idx] == "[" {
            let innerStart = text.index(after: idx)
            if let closeBracket = text[innerStart...].firstIndex(of: "]") {
                let candidate = String(text[innerStart..<closeBracket])
                let afterBracket = text.index(after: closeBracket)
                let followedByParen = afterBracket < text.endIndex && text[afterBracket] == "("
                if !followedByParen && isValidStatusTagToken(candidate) {
                    return candidate.lowercased()
                }
            }
        }

        if kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "brief" {
            return "brief"
        }
        return nil
    }

    private static func isValidStatusTagToken(_ candidate: String) -> Bool {
        guard candidate.count >= 2 && candidate.count <= 24,
              let first = candidate.first,
              first.isASCII && first.isLetter else {
            return false
        }
        return candidate.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }
    }

    private static func extractReferencedSeqs(
        from text: String,
        currentSeq: Int,
        existingSeqs: Set<Int>
    ) -> [Int] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var seen: Set<Int> = []
        var refs: [Int] = []
        for match in referencedSeqRegex.matches(in: text, range: range) {
            guard match.numberOfRanges >= 2,
                  let captureRange = Range(match.range(at: 1), in: text),
                  let num = Int(text[captureRange]),
                  num < currentSeq,
                  existingSeqs.contains(num),
                  seen.insert(num).inserted else {
                continue
            }
            refs.append(num)
        }
        return refs
    }

    private static func inferBoardParentSeq(
        msg: SwarmBoardMessage,
        mentions: [String],
        referencedSeqs: [Int],
        explicitReplySeqs: [Int: Int],
        existingSeqs: Set<Int>,
        priorResolved: [SwarmBoardMessage],
        rootSeqBySeq: [Int: Int],
        participantsByRootSeq: [Int: Set<String>]
    ) -> Int? {
        if let explicit = explicitReplySeqs[msg.seq],
           explicit < msg.seq,
           existingSeqs.contains(explicit) {
            return explicit
        }
        if let firstRef = referencedSeqs.first {
            return firstRef
        }

        let lowerKind = msg.kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerAgent = msg.agent.lowercased()
        let lowerMentions = mentions.map { $0.lowercased() }
        if lowerKind == "brief" || lowerMentions.isEmpty || lowerMentions.contains("all") {
            return nil
        }

        let specificTargets = lowerMentions.filter { $0 != "all" && $0 != lowerAgent }
        guard let target = specificTargets.first else {
            return nil
        }

        if lowerAgent != "coordinator" {
            let trimmedChannel = msg.channel?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let match = priorResolved.reversed().first(where: { candidate in
                guard candidate.agent.lowercased() == target else { return false }
                if candidate.mentions.contains(where: { $0.lowercased() == lowerAgent }) {
                    return true
                }
                if let trimmedChannel, !trimmedChannel.isEmpty, candidate.channel == trimmedChannel {
                    return true
                }
                if let root = rootSeqBySeq[candidate.seq],
                   participantsByRootSeq[root]?.contains(lowerAgent) == true {
                    return true
                }
                return false
            }) {
                return match.seq
            }
            if target == "coordinator",
               let briefFallback = priorResolved.reversed().first(where: { candidate in
                candidate.agent.lowercased() == "coordinator"
                    && candidate.kind?.lowercased() == "brief"
                    && candidate.mentions.contains(where: { $0.lowercased() == lowerAgent })
            }) {
                return briefFallback.seq
            }
            return nil
        }

        if let workerPost = priorResolved.reversed().first(where: { candidate in
            candidate.agent.lowercased() == target
                && candidate.mentions.contains(where: { $0.lowercased() == "coordinator" })
        }) {
            return workerPost.seq
        }
        if let targetBrief = priorResolved.reversed().first(where: { candidate in
            candidate.agent.lowercased() == "coordinator"
                && candidate.kind?.lowercased() == "brief"
                && candidate.mentions.contains(where: { $0.lowercased() == target })
        }) {
            return targetBrief.seq
        }
        return nil
    }

    // MARK: - Child transcript.jsonl Parser

    private static let swarmIdleToolNames: Set<String> = [
        "post_message", "swarm_wait",
    ]

    struct ParsedChildTranscript: Equatable, Sendable {
        var items: [AgentTurnItem]
        var assistantMarkdown: String
        var thinkingText: String
        var modelID: String?
        var usage: MessageTraceUsage?
        var isRunning: Bool
        var hasActiveToolOrPlanner: Bool = false
        var hasCompletedFinalResponse: Bool = false
        var endedAtSwarmIdle: Bool = false
        var awaitingNextPlannerTurn: Bool = false
        var hasFatalError: Bool
        var hasUnrecoveredFatalError: Bool = false
        var hasUnrecoveredCancellation: Bool = false
        var hasInterruptedToolOrPlanner: Bool = false
        var lastSwarmPostText: String? = nil
        var lastSwarmPostTag: String? = nil
        var errorMessage: String?
        var lastStepStatus: String?
        var lastEffectiveStepAt: Date? = nil
        var startedAt: Date?
        var finishedAt: Date?
    }

    /// Parses `<childID>/.system_generated/logs/transcript.jsonl` into deterministic DiffCode `AgentTurnItem`s and usage metrics.
    static func parseTranscriptJSONL(
        _ rawContents: String,
        childID: String,
        launchPrompt: String?,
        finalize: Bool
    ) -> ParsedChildTranscript {
        struct RawStep {
            var index: Int
            var type: String
            var status: String?
            var createdAt: Date?
            var model: String?
            var inputTokens: Int?
            var cacheReadTokens: Int?
            var outputTokens: Int?
            var thinking: String?
            var content: String?
            var error: String?
            var toolCalls: [(name: String, args: JSONValue?)]
        }

        var steps: [RawStep] = []
        for line in rawContents.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONValue.decode(from: data),
                  let stepIndex = json["step_index"]?.intValue,
                  let stepType = json["type"]?.stringValue else {
                continue
            }
            let toolCalls: [(name: String, args: JSONValue?)] = (json["tool_calls"]?.arrayValue ?? []).compactMap { entry in
                guard let name = entry["name"]?.stringValue, !name.isEmpty else { return nil }
                return (name: name, args: entry["args"])
            }
            steps.append(RawStep(
                index: stepIndex,
                type: stepType,
                status: json["status"]?.stringValue,
                createdAt: json["created_at"]?.stringValue.flatMap(parseISO8601Date),
                model: json["model"]?.stringValue,
                inputTokens: json["input_tokens"]?.intValue,
                cacheReadTokens: json["cache_read_tokens"]?.intValue,
                outputTokens: json["output_tokens"]?.intValue,
                thinking: json["thinking"]?.stringValue,
                content: json["content"]?.stringValue,
                error: json["error"]?.stringValue,
                toolCalls: toolCalls
            ))
        }

        let trimmedLaunchPrompt = launchPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var items: [AgentTurnItem] = []
        var assistantChunks: [String] = []
        var thinkingChunks: [String] = []
        var detectedModel: String?
        var totalInputTokens = 0
        var totalCachedRead = 0
        var totalOutputTokens = 0
        var sawTokenStats = false
        var totalToolCount = 0
        var isStillRunning = false
        var openBackgroundTaskIDs: Set<String> = []
        var hasUntaggedPendingTool = false
        var hasFatalError = false
        var hasUnrecoveredFatalError = false
        var hasUnrecoveredCancellation = false
        var hasInterruptedToolOrPlanner = false
        var lastPlannerEndedAtIdleWait = false
        var lastSwarmPostText: String?
        var lastSwarmPostTag: String?
        var latestError: String?
        var plannerStepsCount = 0
        let fallbackTimestamp = Date(timeIntervalSince1970: 0)
        var lastSystemCompletionIndexByTaskID: [String: Int] = [:]
        for (idx, step) in steps.enumerated() where step.type == "SYSTEM_MESSAGE" && step.index > 0 {
            if let taskID = extractCompletedBackgroundTaskID(from: step.content) {
                lastSystemCompletionIndexByTaskID[taskID] = idx
            }
        }

        var cursor = 0
        while cursor < steps.count {
            let step = steps[cursor]
            if step.type == "CHECKPOINT" {
                cursor += 1
                continue
            }

            if step.type == "SYSTEM_MESSAGE" {
                if step.index == 0,
                   trimmedLaunchPrompt.isEmpty || (step.content?.contains(trimmedLaunchPrompt) == true) {
                    cursor += 1
                    continue
                }
                lastPlannerEndedAtIdleWait = false
                if let completedTaskID = extractCompletedBackgroundTaskID(from: step.content) {
                    openBackgroundTaskIDs.remove(completedTaskID)
                    isStillRunning = !openBackgroundTaskIDs.isEmpty || hasUntaggedPendingTool
                }
                if let delivered = extractDeliveredSystemMessage(from: step.content) {
                    items.append(AgentTurnItem(
                        id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):sys"),
                        createdAt: step.createdAt ?? fallbackTimestamp,
                        kind: .statusNote(text: delivered, isError: false)
                    ))
                }
                cursor += 1
                continue
            }

            if step.type == "USER_INPUT" {
                lastPlannerEndedAtIdleWait = false
                if let text = step.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    let clean = extractUserRequestBody(from: text)
                    items.append(AgentTurnItem(
                        id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):usr"),
                        createdAt: step.createdAt ?? fallbackTimestamp,
                        kind: .statusNote(text: "User: \(clean)", isError: false)
                    ))
                }
                cursor += 1
                continue
            }

            if step.type == "ERROR_MESSAGE" {
                lastPlannerEndedAtIdleWait = false
                let err = (step.error ?? step.content ?? "Subagent error").trimmingCharacters(in: .whitespacesAndNewlines)
                if !err.isEmpty {
                    hasFatalError = true
                    hasUnrecoveredFatalError = true
                    latestError = err
                    items.append(AgentTurnItem(
                        id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):err"),
                        createdAt: step.createdAt ?? fallbackTimestamp,
                        kind: .error(err)
                    ))
                }
                cursor += 1
                continue
            }

            if step.type == "PLANNER_RESPONSE" {
                plannerStepsCount += 1
                lastPlannerEndedAtIdleWait = false
                if let model = step.model, !model.isEmpty {
                    detectedModel = model
                }
                if step.inputTokens != nil || step.outputTokens != nil || step.cacheReadTokens != nil {
                    sawTokenStats = true
                    totalInputTokens += step.inputTokens ?? 0
                    totalCachedRead += step.cacheReadTokens ?? 0
                    totalOutputTokens += step.outputTokens ?? 0
                }
                let stepStatusUpper = step.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
                let stepInProgress = (stepStatusUpper == "RUNNING" || stepStatusUpper == "PENDING" || stepStatusUpper == "IN_PROGRESS")
                let stepRunning = !finalize && stepInProgress
                if stepRunning {
                    isStillRunning = true
                } else if finalize && stepInProgress {
                    hasInterruptedToolOrPlanner = true
                }

                let stepIsError = (stepStatusUpper == "ERROR" || stepStatusUpper == "FAILED")
                let stepIsCancelled = (stepStatusUpper == "CANCELLED" || stepStatusUpper == "CANCELED")
                if stepIsError {
                    let err = (step.error ?? cleanToolResultContent(step.content) ?? "Subagent error").trimmingCharacters(in: .whitespacesAndNewlines)
                    hasFatalError = true
                    hasUnrecoveredFatalError = true
                    if !err.isEmpty {
                        latestError = err
                        items.append(AgentTurnItem(
                            id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):err"),
                            createdAt: step.createdAt ?? fallbackTimestamp,
                            kind: .error(err)
                        ))
                    } else if latestError == nil {
                        latestError = "Subagent error"
                    }
                } else if stepIsCancelled {
                    hasUnrecoveredCancellation = true
                }

                if let thinking = step.thinking?.trimmingCharacters(in: .whitespacesAndNewlines), !thinking.isEmpty {
                    thinkingChunks.append(thinking)
                    items.append(AgentTurnItem(
                        id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):think"),
                        createdAt: step.createdAt ?? fallbackTimestamp,
                        kind: .thinking(text: thinking, isStreaming: stepRunning, durationSeconds: nil)
                    ))
                }

                if !stepIsError,
                   let rawContent = step.content {
                    let sanitized = AntigravityMessageSanitizer.sanitize(rawContent)
                    let content = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !content.isEmpty {
                        assistantChunks.append(content)
                        items.append(AgentTurnItem(
                            id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):md"),
                            createdAt: step.createdAt ?? fallbackTimestamp,
                            kind: .markdown(text: content)
                        ))
                    }
                }

                if !step.toolCalls.isEmpty {
                    var resultSteps: [RawStep] = []
                    var scan = cursor + 1
                    while scan < steps.count && resultSteps.count < step.toolCalls.count {
                        let candidate = steps[scan]
                        if candidate.type == "CHECKPOINT" {
                            scan += 1
                            continue
                        }
                        if nonToolResultStepTypes.contains(candidate.type) {
                            break
                        }
                        resultSteps.append(candidate)
                        scan += 1
                    }
                    cursor = scan

                    var stepHadCancelledTool = false
                    var stepHadUnfinishedTool = false
                    var allToolsIdleOrPost = true
                    for (toolIdx, call) in step.toolCalls.enumerated() {
                        totalToolCount += 1
                        let resultStep = toolIdx < resultSteps.count ? resultSteps[toolIdx] : nil
                        let resultStatusUpper = resultStep?.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
                        let backgroundTaskID = extractStartedBackgroundTaskID(from: resultStep?.content)
                        let callStatus: ToolCallStatus = {
                            if resultStep != nil {
                                if resultStatusUpper == "ERROR" || resultStatusUpper == "FAILED" {
                                    return .outputError
                                }
                                if resultStatusUpper == "CANCELLED" || resultStatusUpper == "CANCELED" {
                                    stepHadCancelledTool = true
                                    return .cancelled
                                }
                                if resultStatusUpper == "RUNNING" || resultStatusUpper == "PENDING" || resultStatusUpper == "WAITING" {
                                    if let backgroundTaskID,
                                       let completedIdx = lastSystemCompletionIndexByTaskID[backgroundTaskID],
                                       completedIdx >= cursor {
                                        return .outputAvailable
                                    }
                                    if !finalize {
                                        if let backgroundTaskID {
                                            openBackgroundTaskIDs.insert(backgroundTaskID)
                                        } else {
                                            hasUntaggedPendingTool = true
                                        }
                                        isStillRunning = true
                                        return .inputAvailable
                                    }
                                    stepHadUnfinishedTool = true
                                    return .cancelled
                                }
                                return .outputAvailable
                            }
                            if !finalize {
                                hasUntaggedPendingTool = true
                                isStillRunning = true
                                return .inputAvailable
                            }
                            stepHadUnfinishedTool = true
                            return .cancelled
                        }()

                        let lowerToolName = call.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !swarmIdleToolNames.contains(lowerToolName) || callStatus != .outputAvailable {
                            allToolsIdleOrPost = false
                        }

                        let decodedArgs = decodeToolArgs(call.args)
                        if lowerToolName == "post_message",
                           callStatus == .outputAvailable,
                           let postText = stringValue(in: decodedArgs, keys: ["text"]) {
                            lastSwarmPostText = postText
                            lastSwarmPostTag = extractBoardStatusTag(from: postText, kind: nil)
                        }
                        let formatted = formatTranscriptToolCall(name: call.name, args: decodedArgs)
                        let rawOut = cleanToolResultContent(resultStep?.error ?? resultStep?.content)
                        let itemUUID = deterministicUUID(seed: "agy:\(childID):step:\(step.index):tool:\(toolIdx)")
                        let durationMs: Int? = {
                            if let start = step.createdAt, let end = resultStep?.createdAt {
                                return max(0, Int(end.timeIntervalSince(start) * 1000))
                            }
                            return nil
                        }()
                        items.append(AgentTurnItem(
                            id: itemUUID,
                            createdAt: resultStep?.createdAt ?? step.createdAt ?? fallbackTimestamp,
                            kind: .toolCall(
                                id: "agy-child-tool-\(step.index)-\(toolIdx)",
                                title: formatted.title,
                                kind: formatted.kind,
                                input: formatted.input,
                                output: rawOut,
                                status: callStatus,
                                segmentKey: formatted.kind,
                                durationMs: durationMs
                            )
                        ))
                    }
                    if stepHadCancelledTool {
                        hasUnrecoveredCancellation = true
                    }
                    if stepHadUnfinishedTool {
                        hasInterruptedToolOrPlanner = true
                    }
                    if stepStatusUpper == "DONE" && !stepHadCancelledTool && !stepHadUnfinishedTool && !stepInProgress {
                        hasUnrecoveredFatalError = false
                        if !stepHadCancelledTool {
                            hasUnrecoveredCancellation = false
                        }
                        if allToolsIdleOrPost {
                            lastPlannerEndedAtIdleWait = true
                        }
                    }
                    continue
                }

                if stepStatusUpper == "DONE" && !stepInProgress {
                    hasUnrecoveredFatalError = false
                    hasUnrecoveredCancellation = false
                }
                cursor += 1
                continue
            }

            let stepStatusUpper = step.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
            if stepStatusUpper == "ERROR" || stepStatusUpper == "FAILED" {
                lastPlannerEndedAtIdleWait = false
                hasFatalError = true
                hasUnrecoveredFatalError = true
                let err = (step.error ?? cleanToolResultContent(step.content) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !err.isEmpty {
                    latestError = err
                    items.append(AgentTurnItem(
                        id: deterministicUUID(seed: "agy:\(childID):step:\(step.index):err"),
                        createdAt: step.createdAt ?? fallbackTimestamp,
                        kind: .error(err)
                    ))
                } else if latestError == nil {
                    latestError = "Subagent error"
                }
            } else if stepStatusUpper == "CANCELLED" || stepStatusUpper == "CANCELED" {
                lastPlannerEndedAtIdleWait = false
                hasUnrecoveredCancellation = true
            }
            cursor += 1
        }

        let startedAt = steps.first(where: { $0.createdAt != nil })?.createdAt
        let finishedAt = steps.last(where: { $0.createdAt != nil })?.createdAt
        let lastEffectiveStep = steps.last(where: { $0.type != "CHECKPOINT" })
        let lastEffectiveStatus = lastEffectiveStep?.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let hasCompletedFinalResponse = (lastEffectiveStep?.type == "PLANNER_RESPONSE"
            && (lastEffectiveStep?.toolCalls.isEmpty ?? true)
            && lastEffectiveStatus == "DONE"
            && !isStillRunning
            && !hasInterruptedToolOrPlanner
            && !hasUnrecoveredFatalError
            && !hasUnrecoveredCancellation)
        let endedAtSwarmIdle = lastPlannerEndedAtIdleWait
            && !isStillRunning
            && !hasUnrecoveredFatalError
            && !hasUnrecoveredCancellation
            && !hasInterruptedToolOrPlanner
        let hasActiveToolOrPlanner = isStillRunning
        let awaitingNextPlannerTurn = !steps.isEmpty
            && !hasCompletedFinalResponse
            && !endedAtSwarmIdle
            && !hasUnrecoveredFatalError
            && !hasUnrecoveredCancellation
            && !hasInterruptedToolOrPlanner
        let effectiveIsRunning = isStillRunning || (!finalize && awaitingNextPlannerTurn)

        let durationMs = (startedAt != nil && finishedAt != nil)
            ? max(0, Int(finishedAt!.timeIntervalSince(startedAt!) * 1000))
            : nil

        let usage: MessageTraceUsage? = (sawTokenStats || totalToolCount > 0 || durationMs != nil)
            ? MessageTraceUsage(
                inputTokens: sawTokenStats ? totalInputTokens : nil,
                outputTokens: sawTokenStats ? totalOutputTokens : nil,
                cachedInputTokens: sawTokenStats ? totalCachedRead : nil,
                totalTokens: sawTokenStats ? (totalInputTokens + totalCachedRead + totalOutputTokens) : nil,
                toolCallsCount: totalToolCount,
                stepsCount: max(1, plannerStepsCount),
                durationMs: durationMs,
                stopReason: steps.last?.status,
                inputIncludesCachedTokens: false
            )
            : nil

        return ParsedChildTranscript(
            items: items,
            assistantMarkdown: assistantChunks.joined(separator: "\n\n"),
            thinkingText: thinkingChunks.joined(separator: "\n\n"),
            modelID: detectedModel,
            usage: usage,
            isRunning: effectiveIsRunning,
            hasActiveToolOrPlanner: hasActiveToolOrPlanner,
            hasCompletedFinalResponse: hasCompletedFinalResponse,
            endedAtSwarmIdle: endedAtSwarmIdle,
            awaitingNextPlannerTurn: awaitingNextPlannerTurn,
            hasFatalError: hasFatalError,
            hasUnrecoveredFatalError: hasUnrecoveredFatalError,
            hasUnrecoveredCancellation: hasUnrecoveredCancellation,
            hasInterruptedToolOrPlanner: hasInterruptedToolOrPlanner,
            lastSwarmPostText: lastSwarmPostText,
            lastSwarmPostTag: lastSwarmPostTag,
            errorMessage: latestError,
            lastStepStatus: steps.last?.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            lastEffectiveStepAt: lastEffectiveStep?.createdAt ?? finishedAt,
            startedAt: startedAt,
            finishedAt: finishedAt
        )
    }

    // MARK: - Helpers & Disk Readers

    fileprivate struct InboxMessage: Sendable {
        var sender: String?
        var timestamp: Date?
        var content: String?
        var toolCallID: String?
        var toolName: String?
        var argumentsJSON: String?
    }

    fileprivate struct DetachedSubagentMeta: Sendable {
        var state: String?
        var typeName: String?
        var role: String?
    }

    fileprivate struct SwarmMemberInfo: Sendable {
        var name: String
        var role: String
        var killed: Bool
        var parked: Bool
    }

    private static func fileFingerprint(at url: URL) -> FileFingerprint? {
        var st = stat()
        guard Darwin.fstatat(AT_FDCWD, url.path, &st, 0) == 0 else { return nil }
        return FileFingerprint(
            inode: UInt64(st.st_ino),
            size: UInt64(max(0, st.st_size)),
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNsec: Int(st.st_mtimespec.tv_nsec)
        )
    }

    private static func readInboxMessages(
        brainRoot: URL,
        conversationID: String,
        cache: inout IncrementalScanCache
    ) -> [InboxMessage] {
        guard let inboxDir = safeSubpath(
            brainRoot,
            components: [conversationID, ".system_generated", "messages"],
            expectingDirectory: true
        ),
              let files = try? FileManager.default.contentsOfDirectory(atPath: inboxDir.path) else {
            return []
        }
        var results: [InboxMessage] = []
        for fileName in files.sorted().prefix(maxInboxFiles) where fileName.hasSuffix(".json") && fileName != "read.json" {
            guard let fileURL = safeSubpath(inboxDir, components: [fileName], expectingDirectory: false) else {
                continue
            }
            let pathKey = fileURL.path
            let fp = fileFingerprint(at: fileURL)
            if let fp, let cached = cache.inboxFilesByPath[pathKey], cached.fingerprint == fp {
                if let msg = cached.message {
                    results.append(msg)
                }
                continue
            }
            guard let data = readBoundedData(at: fileURL, maxBytes: maxTranscriptReadBytes),
                  let json = try? JSONValue.decode(from: data) else {
                if let fp {
                    cache.inboxFilesByPath[pathKey] = .init(fingerprint: fp, message: nil)
                }
                continue
            }
            let toolCall = json["sourceMetadata"]?["tool"]?["toolCall"]
            let msg = InboxMessage(
                sender: json["sender"]?.stringValue,
                timestamp: json["timestamp"]?.stringValue.flatMap(parseISO8601Date),
                content: json["content"]?.stringValue,
                toolCallID: toolCall?["id"]?.stringValue,
                toolName: toolCall?["name"]?.stringValue,
                argumentsJSON: toolCall?["argumentsJson"]?.stringValue
            )
            if let fp {
                cache.inboxFilesByPath[pathKey] = .init(fingerprint: fp, message: msg)
            }
            results.append(msg)
        }
        return results
    }

    private static func readDetachedSubagentRecord(
        subagentsDir: URL?,
        childID: String,
        cache: inout IncrementalScanCache
    ) -> DetachedSubagentMeta? {
        guard let subagentsDir,
              let fileURL = safeSubpath(subagentsDir, components: ["\(childID).json"], expectingDirectory: false) else {
            cache.detachedMetaByChildID.removeValue(forKey: childID)
            return nil
        }
        let fp = fileFingerprint(at: fileURL)
        if let fp, let cached = cache.detachedMetaByChildID[childID], cached.fingerprint == fp {
            return cached.meta
        }
        guard let data = readBoundedData(at: fileURL, maxBytes: 256 * 1024),
              let json = try? JSONValue.decode(from: data) else {
            if let fp {
                cache.detachedMetaByChildID[childID] = .init(fingerprint: fp, meta: nil)
            }
            return nil
        }
        if let conv = json["conversationId"]?.stringValue, !conv.isEmpty, conv != childID {
            if let fp {
                cache.detachedMetaByChildID[childID] = .init(fingerprint: fp, meta: nil)
            }
            return nil
        }
        let descriptor = json["subagentDescriptor"]
        let meta = DetachedSubagentMeta(
            state: json["state"]?.stringValue,
            typeName: descriptor?["typeName"]?.stringValue,
            role: descriptor?["role"]?.stringValue
        )
        if let fp {
            cache.detachedMetaByChildID[childID] = .init(fingerprint: fp, meta: meta)
        }
        return meta
    }

    private static func readSwarmMembers(
        rootDir: URL,
        cache: inout IncrementalScanCache
    ) -> [String: SwarmMemberInfo] {
        guard let membersURL = safeSubpath(
            rootDir,
            components: [".system_generated", "swarm", "members.json"],
            expectingDirectory: false
        ) else {
            cache.swarmMembersFingerprint = nil
            cache.swarmMembersCache = [:]
            return [:]
        }
        let fp = fileFingerprint(at: membersURL)
        if let fp, cache.swarmMembersFingerprint == fp {
            return cache.swarmMembersCache
        }
        guard let data = readBoundedData(at: membersURL, maxBytes: 256 * 1024),
              let json = try? JSONValue.decode(from: data),
              let members = json["members"]?.objectValue else {
            cache.swarmMembersFingerprint = fp
            cache.swarmMembersCache = [:]
            return [:]
        }
        var result: [String: SwarmMemberInfo] = [:]
        for (name, member) in members {
            guard let convID = member["conversation_id"]?.stringValue, isSafeSessionID(convID) else {
                continue
            }
            let role = member["role"]?.stringValue ?? "worker"
            if role == "coordinator" { continue }
            let desired = member["desired_state"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let phase = member["phase"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let wakeMode = member["wake_mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let explicitKilled = member["killed"]?.boolValue ?? false
            let isKilledMember = explicitKilled || desired.uppercased() == "KILLED" || phase.uppercased() == "KILLED"
            let isStoppedMember = desired.uppercased() == "STOPPED" || phase.uppercased() == "STOPPED" || wakeMode == "stopped"
            let isWaitingWakeMode = (wakeMode == "mentions" || wakeMode == "anything" || wakeMode == "waiting" || wakeMode == "idle")
            let label = role == "worker" ? "@\(name)" : "@\(name) (\(role))"
            result[convID] = SwarmMemberInfo(
                name: name,
                role: label,
                killed: isKilledMember,
                parked: !isKilledMember && !isStoppedMember && isWaitingWakeMode
            )
        }
        cache.swarmMembersFingerprint = fp
        cache.swarmMembersCache = result
        return result
    }

    private static func parseChildTranscript(
        brainRoot: URL,
        childID: String,
        launchPrompt: String?,
        finalize: Bool,
        cache: inout IncrementalScanCache
    ) -> ParsedChildTranscript {
        guard let transcriptURL = safeSubpath(
            brainRoot,
            components: [childID, ".system_generated", "logs", "transcript.jsonl"],
            expectingDirectory: false
        ) else {
            cache.transcriptsByChildID.removeValue(forKey: childID)
            return ParsedChildTranscript(
                items: [],
                assistantMarkdown: "",
                thinkingText: "",
                modelID: nil,
                usage: nil,
                isRunning: false,
                hasFatalError: false,
                errorMessage: nil,
                lastStepStatus: nil,
                startedAt: nil,
                finishedAt: nil
            )
        }
        let fp = fileFingerprint(at: transcriptURL)
        if let fp,
           let cached = cache.transcriptsByChildID[childID],
           cached.fingerprint == fp,
           cached.launchPrompt == launchPrompt,
           cached.finalize == finalize {
            cache.transcriptCacheHits += 1
            return cached.parsed
        }
        cache.transcriptCacheMisses += 1

        guard let raw = readTailUTF8(at: transcriptURL, maxBytes: maxTranscriptReadBytes) else {
            return ParsedChildTranscript(
                items: [],
                assistantMarkdown: "",
                thinkingText: "",
                modelID: nil,
                usage: nil,
                isRunning: false,
                hasFatalError: false,
                errorMessage: nil,
                lastStepStatus: nil,
                startedAt: nil,
                finishedAt: nil
            )
        }
        let parsed = parseTranscriptJSONL(raw, childID: childID, launchPrompt: launchPrompt, finalize: finalize)
        if let fp {
            cache.transcriptsByChildID[childID] = .init(
                fingerprint: fp,
                launchPrompt: launchPrompt,
                finalize: finalize,
                parsed: parsed
            )
        }
        return parsed
    }

    private static func matchTrackedLaunch(
        childID: String,
        launchToolCallID: String?,
        knownLaunches: [String: LaunchDescriptor]
    ) -> LaunchDescriptor? {
        if let exact = knownLaunches.values.first(where: { $0.childSessionID == childID }) {
            return exact
        }
        if let launchToolCallID {
            return knownLaunches.values.first(where: { $0.parentToolCallID == launchToolCallID || $0.subagentID == launchToolCallID })
        }
        return nil
    }

    private static func normalizedSwarmRole(_ descriptorRole: String?) -> String? {
        guard let trimmed = descriptorRole?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("Swarm Worker (") && trimmed.hasSuffix(")") {
            let inner = String(trimmed.dropFirst("Swarm Worker (".count).dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return "@\(inner)" }
        }
        return trimmed
    }

    private static func parseArgumentsJSON(_ raw: String?) -> JSONValue? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8) else {
            return nil
        }
        return try? JSONValue.decode(from: data)
    }

    private static func decodeToolArgs(_ args: JSONValue?) -> JSONValue? {
        guard let dict = args?.objectValue else { return args }
        var out: [String: JSONValue] = [:]
        for (key, val) in dict {
            if let s = val.stringValue,
               let data = s.data(using: .utf8),
               let decoded = try? JSONValue.decode(from: data) {
                out[key] = decoded
            } else {
                out[key] = val
            }
        }
        return .object(out)
    }

    private static func formatTranscriptToolCall(name: String, args: JSONValue?) -> (title: String, kind: String, input: String?) {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isEdit = editToolNames.contains(lower)
            || SessionFileAttribution.isEditTool(kind: nil, title: name)
            || SessionFileAttribution.looksLikeEditInput(args)
        let rawCompactInput = args?.compactText(maxChars: isEdit ? 65_536 : 4000)
        if executeToolNames.contains(lower) || lower == "exec_command" || lower == "execute_command" {
            let formatted = CommandToolFormatter.format(rawTitle: name, rawKind: "execute", rawInput: args)
            let resolvedTitle = formatted.title.isEmpty ? name : formatted.title
            return (resolvedTitle, formatted.kind ?? "execute", formatted.input ?? rawCompactInput)
        }
        let summary = stringValue(in: args, keys: ["toolSummary"])
        if readToolNames.contains(lower) {
            if lower == "read_file" || lower == "view_file" || lower == "read" || lower == "view" || lower == "read_text_file" {
                let formatted = CommandToolFormatter.format(rawTitle: name, rawKind: "read", rawInput: args)
                if formatted.isReadFileTool {
                    let resolvedTitle = formatted.title.isEmpty ? name : formatted.title
                    return (resolvedTitle, formatted.kind ?? "read", formatted.input)
                }
            }
            let path = stringValue(in: args, keys: ["Path", "AbsolutePath", "File", "DirectoryPath", "path", "file_path", "filePath"])
            return (summary ?? path.map { "Read \($0)" } ?? name, "read", rawCompactInput)
        }
        if isEdit {
            let path = stringValue(in: args, keys: ["Path", "TargetFile", "AbsolutePath", "path", "file_path", "filePath"])
            return (summary ?? path.map { "Edit \($0)" } ?? name, "edit", rawCompactInput)
        }
        if searchToolNames.contains(lower) {
            let query = stringValue(in: args, keys: ["Query", "Pattern", "query", "pattern", "search_query", "q"])
            return (summary ?? query.map { "Search \($0)" } ?? name, "search", rawCompactInput)
        }
        if fetchToolNames.contains(lower) {
            let url = stringValue(in: args, keys: ["Url", "url", "URL"])
            return (summary ?? url ?? name, "fetch", rawCompactInput)
        }
        return (summary ?? name, "other", rawCompactInput)
    }

    private static func cleanToolResultContent(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        // Strip leading `Created At: ...\nCompleted At: ...\n` metadata lines emitted in transcript steps.
        let lines = trimmed.components(separatedBy: .newlines)
        var startIdx = 0
        while startIdx < lines.count {
            let line = lines[startIdx].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Created At:") || line.hasPrefix("Completed At:") {
                startIdx += 1
            } else {
                break
            }
        }
        let remainder = lines[startIdx...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? trimmed : remainder
    }

    private static func extractDeliveredSystemMessage(from raw: String?) -> String? {
        guard let raw, let start = raw.range(of: "<SYSTEM_MESSAGE>"), let end = raw.range(of: "</SYSTEM_MESSAGE>", range: start.upperBound..<raw.endIndex) else {
            return nil
        }
        let body = String(raw[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let contentRange = body.range(of: "content=") {
            let extracted = String(body[contentRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return extracted.isEmpty ? nil : extracted
        }
        return body.isEmpty ? nil : body
    }

    private static func extractStartedBackgroundTaskID(from raw: String?) -> String? {
        guard let raw,
              let markerRange = raw.range(of: "Tool is running as a background task with task id:") else {
            return nil
        }
        let remainder = raw[markerRange.upperBound...].drop(while: { $0.isWhitespace })
        let token = remainder.prefix(while: { !$0.isWhitespace && !$0.isNewline })
        return token.isEmpty ? nil : String(token)
    }

    private static func extractCompletedBackgroundTaskID(from raw: String?) -> String? {
        guard let raw,
              let startMarker = raw.range(of: "Task id \"") else {
            return nil
        }
        let afterQuote = raw[startMarker.upperBound...]
        guard let endQuote = afterQuote.firstIndex(of: "\"") else {
            return nil
        }
        let taskID = String(afterQuote[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
        return taskID.isEmpty ? nil : taskID
    }

    private static func extractUserRequestBody(from raw: String) -> String {
        if let start = raw.range(of: "<USER_REQUEST>"), let end = raw.range(of: "</USER_REQUEST>", range: start.upperBound..<raw.endIndex) {
            let inner = String(raw[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return inner }
        }
        return raw
    }

    private static func stringValue(in json: JSONValue?, keys: [String]) -> String? {
        guard let json else { return nil }
        for key in keys {
            if let value = json[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func intValue(in json: JSONValue?, keys: [String]) -> Int? {
        guard let json else { return nil }
        for key in keys {
            if let value = json[key]?.intValue {
                return value
            }
            if let str = json[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int(str) {
                return parsed
            }
        }
        return nil
    }

    private static func isSafeSessionID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return false
        }
        return true
    }

    private static func extractFirstUUID(in text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = uuidRegex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func safeSubpath(
        _ base: URL,
        components: [String],
        expectingDirectory: Bool
    ) -> URL? {
        let baseResolved = base.resolvingSymlinksInPath()
        var target = baseResolved
        for comp in components {
            guard isSafeSessionID(comp) else { return nil }
            target.appendPathComponent(comp, isDirectory: expectingDirectory && comp == components.last)
        }
        let resolved = target.resolvingSymlinksInPath()
        guard resolved.path == baseResolved.path || resolved.path.hasPrefix(baseResolved.path + "/") else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
              isDir.boolValue == expectingDirectory else {
            return nil
        }
        return resolved
    }

    private static func readBoundedData(at url: URL, maxBytes: Int) -> Data? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size <= maxBytes else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    /// Reads up to the trailing `maxBytes` of a UTF-8 log/JSONL file without returning `nil`
    /// when `tailStart` slices mid-codepoint or when a writer is halfway through a multi-byte UTF-8 sequence.
    static func readTailUTF8(at url: URL, maxBytes: Int) -> String? {
        guard maxBytes > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        if fileSize == 0 { return nil }
        let tailStart = fileSize > UInt64(maxBytes) ? (fileSize - UInt64(maxBytes)) : 0
        try? handle.seek(toOffset: tailStart)
        let data = (try? handle.readToEnd()) ?? Data()
        guard !data.isEmpty else { return nil }
        var slice = data[...]
        if tailStart > 0 {
            if let firstNewline = slice.firstIndex(of: 0x0A) {
                slice = slice[slice.index(after: firstNewline)...]
            } else {
                // Single long line exceeding `maxBytes`: drop leading UTF-8 continuation bytes (10xxxxxx).
                while let first = slice.first, (first & 0xC0) == 0x80 {
                    slice = slice.dropFirst()
                }
            }
        }
        while let first = slice.first, (first & 0xC0) == 0x80 {
            slice = slice.dropFirst()
        }
        guard !slice.isEmpty else { return nil }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        ProviderDateParsing.parseISO8601(raw)
    }

    private static func parseSwarmTimestamp(_ raw: String) -> Date? {
        ProviderDateParsing.parseSwarmTimestamp(raw)
    }

    /// Generates a stable UUID v5-like deterministic identifier so transcript polls update items in place without SwiftUI identity churn.
    static func deterministicUUID(seed: String) -> UUID {
        var h1: UInt64 = 14695981039346656037
        var h2: UInt64 = 1099511628211
        for byte in seed.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 1099511628211
            h2 &*= 14695981039346656037
            h2 ^= UInt64(byte) &+ 0x9e3779b97f4a7c15
        }
        var bytes = withUnsafeBytes(of: h1.bigEndian) { Array($0) }
        bytes.append(contentsOf: withUnsafeBytes(of: h2.bigEndian) { Array($0) })
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
