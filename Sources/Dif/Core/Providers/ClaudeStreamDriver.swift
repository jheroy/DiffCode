import Foundation

// MARK: - Claude Stream-JSON & ACP Driver

/// Pure-Swift driver for Claude Code CLI (`--output-format stream-json --verbose`),
/// or `claude-agent-acp` / `claude-code-acp` when configured.
final class ClaudeDriver: T3ProviderDriver, @unchecked Sendable {
    static let supportedEfforts = ["low", "medium", "high", "max"]

    let kind: T3ProviderKind = .claude
    let transportKind: ProviderTransportKind = .cliStreamJson

    private let searchPathsOverride: [String]?

    init(searchPaths: [String]? = nil) {
        self.searchPathsOverride = searchPaths
    }

    enum ResolvedExecutable: Sendable, Equatable {
        case streamJson(path: String)
        case acp(path: String)

        var path: String {
            switch self {
            case .streamJson(let p), .acp(let p): return p
            }
        }

        var transportKind: ProviderTransportKind {
            switch self {
            case .streamJson: return .cliStreamJson
            case .acp: return .acp
            }
        }
    }

    func resolveExecutable(config: ProviderInstanceConfig) -> ResolvedExecutable? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            guard FileManager.default.isExecutableFile(atPath: explicit) else { return nil }
            let name = (explicit as NSString).lastPathComponent
            if name.contains("acp") {
                return .acp(path: explicit)
            }
            return .streamJson(path: explicit)
        }
        if let cliPath = LocalAgentEnvironment.resolve(executable: "claude", searchPaths: searchPathsOverride) {
            return .streamJson(path: cliPath)
        }
        for acpExe in ["claude-agent-acp", "claude-code-acp"] {
            if let acpPath = LocalAgentEnvironment.resolve(executable: acpExe, searchPaths: searchPathsOverride) {
                return .acp(path: acpPath)
            }
        }
        return nil
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .claude,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .cliStreamJson,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        guard let resolved = resolveExecutable(config: config) else {
            return ProviderHealthStatus(
                provider: .claude,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .cliStreamJson,
                activeAuthMethod: config.authMethod,
                detail: "Claude Code CLI (claude) was not found in PATH."
            )
        }
        let configDir = resolvedConfigDirectory(config: config)
        let hasEnvKey = !(config.environmentOverrides["ANTHROPIC_API_KEY"] ?? "").isEmpty
            || !(LocalAgentEnvironment.environment()["ANTHROPIC_API_KEY"] ?? "").isEmpty
        let hasCreds = FileManager.default.fileExists(atPath: configDir.appendingPathComponent(".credentials.json").path)
            || FileManager.default.fileExists(atPath: configDir.appendingPathComponent("settings.json").path)
        let isAuth = hasEnvKey || hasCreds

        return ProviderHealthStatus(
            provider: .claude,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: isAuth,
            version: nil,
            executablePath: resolved.path,
            transportKind: resolved.transportKind,
            activeAuthMethod: config.authMethod,
            detail: isAuth ? nil : "Run `claude login` or set ANTHROPIC_API_KEY."
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let resolved = resolveExecutable(config: config) else {
            throw ProviderDriverError.notInstalled(.claude, detail: "claude not found")
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let env = buildEnvironment(config: config)
        switch resolved {
        case .acp(let acpPath):
            let models = try await ACPTransport.listModels(
                provider: .claude,
                executable: acpPath,
                cwd: workDir,
                environment: env
            )
            return models.map {
                ProviderModelDescriptor(
                    id: $0.id,
                    name: $0.name,
                    provider: .claude,
                    isDefault: $0.isDefault,
                    supportedReasoningEfforts: Self.supportedEfforts,
                    defaultReasoningEffort: "medium"
                )
            }
        case .streamJson(let cliPath):
            let models = try await ClaudeCLIAdapter.listModels(
                executable: cliPath,
                cwd: workDir,
                environment: env
            )
            return models.map {
                ProviderModelDescriptor(
                    id: $0.id,
                    name: $0.name,
                    provider: .claude,
                    isDefault: $0.isDefault,
                    supportedReasoningEfforts: Self.supportedEfforts,
                    defaultReasoningEffort: "medium"
                )
            }
        }
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let resolved = resolveExecutable(config: config) else {
            throw ProviderDriverError.notInstalled(.claude, detail: "claude not found")
        }
        let env = buildEnvironment(config: config)
        switch resolved {
        case .acp(let acpPath):
            let acpSession = GenericACPSession(
                provider: .claude,
                executable: acpPath,
                arguments: config.customArguments,
                environment: env,
                cwd: cwd,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            )
            try await acpSession.connect(resumeSessionID: resumeSessionID)
            return acpSession
        case .streamJson(let cliPath):
            return ClaudeSession(
                executable: cliPath,
                customArguments: config.customArguments,
                environment: env,
                cwd: cwd,
                initialSessionID: resumeSessionID,
                initialRuntimeMode: runtimeMode,
                initialModelSelection: modelSelection
            )
        }
    }

    func resolvedConfigDirectory(config: ProviderInstanceConfig) -> URL {
        if let envDir = ProviderInstanceConfig.expandTildePath(config.environmentOverrides["CLAUDE_CONFIG_DIR"]) {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        if let custom = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent(".claude"), isDirectory: true)
    }

    func buildEnvironment(config: ProviderInstanceConfig) -> [String: String] {
        var env = LocalAgentEnvironment.environment()
        if let isolated = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) {
            env["CLAUDE_CONFIG_DIR"] = isolated
        }
        if let window = config.autoCompactWindow, window > 0 {
            env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = String(window)
        }
        if let idleMode = Self.normalizedIdleCompactionMode(config.idleCompaction), idleMode != "default" {
            env["CLAUDE_IDLE_COMPACTION_MODE"] = idleMode
        }
        if let apiKey = ProviderInstanceConfig.nonEmpty(config.apiKey) {
            env["ANTHROPIC_API_KEY"] = apiKey
        }
        for (k, v) in config.environmentOverrides {
            if k == "CLAUDE_CONFIG_DIR", let expanded = ProviderInstanceConfig.expandTildePath(v) {
                env[k] = expanded
            } else {
                env[k] = v
            }
        }
        return env
    }

    static func normalizedIdleCompactionMode(_ raw: String?) -> String? {
        guard let trimmed = ProviderInstanceConfig.nonEmpty(raw) else { return nil }
        switch trimmed {
        case "default", "after_return", "before_cache_expires", "never":
            return trimmed
        case "onReturn":
            return "after_return"
        case "beforeCacheExpires":
            return "before_cache_expires"
        case "off":
            return "never"
        default:
            return nil
        }
    }

    // MARK: Pure Stream-JSON Frame Builders & Parsers (Unit-Testable)

    static func buildTurnArguments(
        resumeSessionID: String?,
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        customArguments: [String] = []
    ) -> [String] {
        var args = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--permission-prompt-tool", "stdio",
        ]
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            args += ["--resume", resume]
        }
        if let model = modelSelection?.modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            args += ["--model", model]
        }
        if let effort = modelSelection?.reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
           supportedEfforts.contains(effort.lowercased()) {
            args += ["--effort", effort.lowercased()]
        }
        if interactionMode == .plan {
            args += ["--permission-mode", "plan"]
        } else {
            switch runtimeMode {
            case .disabled:
                args += ["--tools", ""]
            case .readOnly:
                args += [
                    "--permission-mode", "dontAsk",
                    "--tools", "Read,Grep,Glob,Bash",
                    "--disallowedTools", "Edit,Write,NotebookEdit,WebFetch,WebSearch",
                    "--allowedTools", ClaudeCLIAdapter.readOnlyAllowedTools.joined(separator: ","),
                ]
            case .approvalRequired:
                args += ["--permission-mode", "default"]
            case .autoAcceptEdits:
                args += ["--permission-mode", "acceptEdits"]
            case .fullAccess:
                args += ["--permission-mode", "bypassPermissions"]
            }
        }
        args.append(contentsOf: customArguments)
        return args
    }

    static func makeUserInputFrame(
        prompt: String,
        sessionID: String? = nil,
        attachments: [ChatAttachment] = []
    ) -> JSONValue {
        var contentBlocks: [JSONValue] = [
            .object(["type": .string("text"), "text": .string(prompt)]),
        ]
        for att in attachments where att.kind == .image {
            if let path = att.path,
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               !data.isEmpty,
               data.count <= 10_000_000 {
                let mediaType = att.mimeType ?? AgentAttachmentImageStore.mimeType(
                    forExtension: (path as NSString).pathExtension
                )
                contentBlocks.append(.object([
                    "type": .string("image"),
                    "source": .object([
                        "type": .string("base64"),
                        "media_type": .string(mediaType),
                        "data": .string(data.base64EncodedString()),
                    ]),
                ]))
            }
        }
        var obj: [String: JSONValue] = [
            "type": .string("user"),
            "message": .object([
                "role": .string("user"),
                "content": .array(contentBlocks),
            ]),
        ]
        if let sessionID, !sessionID.isEmpty {
            obj["session_id"] = .string(sessionID)
        }
        return .object(obj)
    }

    static func makeControlInterruptFrame(requestID: String = UUID().uuidString) -> JSONValue {
        .object([
            "type": .string("control_request"),
            "request_id": .string(requestID),
            "request": .object(["subtype": .string("interrupt")]),
        ])
    }

    static func makePermissionControlResponse(
        requestID: String,
        allow: Bool,
        updatedInput: JSONValue? = nil,
        denyMessage: String = "Denied by user"
    ) -> JSONValue {
        let inner: JSONValue
        if allow {
            var body: [String: JSONValue] = ["behavior": .string("allow")]
            if let updatedInput {
                body["updatedInput"] = updatedInput
            }
            inner = .object(body)
        } else {
            inner = .object([
                "behavior": .string("deny"),
                "message": .string(denyMessage),
            ])
        }
        return .object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("success"),
                "request_id": .string(requestID),
                "response": inner,
            ]),
        ])
    }

    static func parseStreamFrame(
        _ frame: JSONValue,
        sawPartialText: inout Bool,
        sawPartialThinking: inout Bool
    ) -> (sessionID: String?, deltas: [ProviderStreamDelta]) {
        let sid = frame["session_id"]?.stringValue
        var deltas: [ProviderStreamDelta] = []
        guard let frameType = frame["type"]?.stringValue else {
            return (sid, deltas)
        }

        switch frameType {
        case "stream_event":
            if let event = frame["event"], let eventType = event["type"]?.stringValue {
                if eventType == "content_block_delta", let delta = event["delta"] {
                    let deltaType = delta["type"]?.stringValue
                    if deltaType == "text_delta", let text = delta["text"]?.stringValue {
                        sawPartialText = true
                        deltas.append(.messageDelta(text))
                    } else if deltaType == "thinking_delta", let thinking = delta["thinking"]?.stringValue {
                        sawPartialThinking = true
                        deltas.append(.thinkingDelta(thinking))
                    }
                } else if eventType == "content_block_start",
                          let block = event["content_block"],
                          block["type"]?.stringValue == "tool_use" {
                    let id = block["id"]?.stringValue ?? "claude-tool-\(UUID().uuidString)"
                    let name = block["name"]?.stringValue ?? "tool"
                    let input = block["input"]?.compactText()
                    deltas.append(.toolCallStarted(id: id, title: name, kind: nil, input: input, segmentKey: nil))
                }
            }

        case "assistant":
            defer {
                sawPartialText = false
                sawPartialThinking = false
            }
            if let content = frame["message"]?["content"]?.arrayValue {
                for part in content {
                    switch part["type"]?.stringValue {
                    case "thinking":
                        if !sawPartialThinking, let thinking = part["thinking"]?.stringValue, !thinking.isEmpty {
                            deltas.append(.thinkingDelta(thinking))
                        }
                    case "text":
                        if !sawPartialText, let text = part["text"]?.stringValue, !text.isEmpty {
                            deltas.append(.messageDelta(text))
                        }
                    case "tool_use":
                        let id = part["id"]?.stringValue ?? "claude-tool-\(UUID().uuidString)"
                        let name = part["name"]?.stringValue ?? "tool"
                        let input = part["input"]?.compactText()
                        deltas.append(.toolCallStarted(id: id, title: name, kind: nil, input: input, segmentKey: nil))
                    default:
                        break
                    }
                }
            }

        case "user":
            if let content = frame["message"]?["content"]?.arrayValue {
                for part in content where part["type"]?.stringValue == "tool_result" {
                    guard let id = part["tool_use_id"]?.stringValue, !id.isEmpty else { continue }
                    let isError = part["is_error"]?.boolValue ?? false
                    let output = part["content"]?.compactText()
                    deltas.append(.toolCallUpdated(
                        id: id,
                        title: nil,
                        status: isError ? .outputError : .outputAvailable,
                        input: nil,
                        output: output
                    ))
                }
            }

        case "result":
            let usageObj = frame["usage"]
            if let usageObj, !usageObj.isNull {
                let modelUsageCtx = frame["modelUsage"]?.objectValue?.values.first?["contextWindow"]?.intValue
                let ctxWindow = modelUsageCtx
                    ?? frame["contextWindow"]?.intValue
                    ?? frame["context_window"]?.intValue
                    ?? usageObj["size"]?.intValue
                    ?? usageObj["contextWindow"]?.intValue
                let usage = MessageTraceUsage(
                    inputTokens: usageObj["input_tokens"]?.intValue ?? usageObj["inputTokens"]?.intValue,
                    outputTokens: usageObj["output_tokens"]?.intValue ?? usageObj["outputTokens"]?.intValue,
                    cachedInputTokens: usageObj["cache_read_input_tokens"]?.intValue ?? usageObj["cachedReadTokens"]?.intValue,
                    cacheWriteInputTokens: usageObj["cache_creation_input_tokens"]?.intValue ?? usageObj["cachedWriteTokens"]?.intValue,
                    reasoningTokens: usageObj["reasoning_tokens"]?.intValue ?? usageObj["thoughtTokens"]?.intValue,
                    totalTokens: usageObj["total_tokens"]?.intValue ?? usageObj["totalTokens"]?.intValue,
                    contextWindowTokens: ctxWindow,
                    durationMs: frame["duration_ms"]?.intValue,
                    stopReason: frame["subtype"]?.stringValue,
                    usedContextTokens: usageObj["used"]?.intValue ?? frame["used"]?.intValue
                )
                deltas.append(.usageUpdated(usage))
            }
            if frame["is_error"]?.boolValue == true {
                let detail = frame["result"]?.stringValue ?? frame["error"]?.stringValue ?? "Claude error"
                deltas.append(.turnFailed(detail))
            } else {
                deltas.append(.turnCompleted(stopReason: frame["subtype"]?.stringValue ?? "end_turn"))
            }

        default:
            break
        }
        return (sid, deltas)
    }
}

// MARK: - Claude Session

final class ClaudeSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .claude
    var sessionID: String { stateActor.currentSessionID }

    private let stateActor: ClaudeSessionActor

    init(
        executable: String,
        customArguments: [String],
        environment: [String: String],
        cwd: URL,
        initialSessionID: String?,
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?
    ) {
        self.stateActor = ClaudeSessionActor(
            executable: executable,
            customArguments: customArguments,
            environment: environment,
            cwd: cwd,
            initialSessionID: initialSessionID,
            runtimeMode: initialRuntimeMode,
            modelSelection: initialModelSelection
        )
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        try await stateActor.sendPrompt(
            prompt,
            attachments: attachments,
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            onDelta: onDelta
        )
    }

    func steer(_ prompt: String) async throws {
        try await stateActor.steer(prompt)
    }

    func interrupt() async throws {
        await stateActor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        await stateActor.respondToPermission(requestID: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {
        await stateActor.respondToUserInput(requestID: requestID, answers: answers)
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        await stateActor.updateModelSelection(selection)
    }

    func close() async {
        await stateActor.close()
    }
}

private final class LockedSessionIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ initial: String) {
        self.value = initial
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private actor ClaudeSessionActor {
    private enum PendingReply {
        case permission(CheckedContinuation<RuntimeRequestDecision, Never>)
        case userInput(CheckedContinuation<[String: [String]], Never>)
    }

    private let executable: String
    private let customArguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private let sessionIDBox: LockedSessionIDBox
    nonisolated var currentSessionID: String { sessionIDBox.get() }
    private func updateSessionID(_ newID: String) {
        sessionIDBox.set(newID)
    }
    private var activeProcess: InteractiveLineProcess?
    private var pendingReplies: [String: PendingReply] = [:]

    init(
        executable: String,
        customArguments: [String],
        environment: [String: String],
        cwd: URL,
        initialSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) {
        self.executable = executable
        self.customArguments = customArguments
        self.environment = environment
        self.cwd = cwd
        self.sessionIDBox = LockedSessionIDBox(initialSessionID ?? "")
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        self.runtimeMode = runtimeMode
        if let modelSelection {
            self.modelSelection = modelSelection
        }
        let args = ClaudeDriver.buildTurnArguments(
            resumeSessionID: currentSessionID.isEmpty ? nil : currentSessionID,
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            modelSelection: self.modelSelection,
            customArguments: customArguments
        )
        var env = environment
        if let thinkingOpt = self.modelSelection?.options.first(where: { $0.optionID == "thinking" })?.value {
            if thinkingOpt == "off" {
                env["MAX_THINKING_TOKENS"] = "0"
            } else if let tokens = Int(thinkingOpt) {
                env["MAX_THINKING_TOKENS"] = String(tokens)
            }
        }

        try Task.checkCancellation()
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: args,
            environment: env,
            workingDirectory: cwd
        )
        self.activeProcess = proc

        let renderedPrompt = Self.renderPromptWithAttachments(prompt, attachments: attachments)
        try proc.sendJSON(ClaudeDriver.makeUserInputFrame(
            prompt: renderedPrompt,
            sessionID: currentSessionID.isEmpty ? nil : currentSessionID,
            attachments: attachments
        ))

        try await withTaskCancellationHandler {
            defer {
                drainPendingReplies()
                if activeProcess === proc {
                    activeProcess = nil
                }
            }
            var sawPartialText = false
            var sawPartialThinking = false
            var isThinking = false
            var thinkingStart: Date?
            var completed = false

            for await lineData in proc.lines {
                if Task.isCancelled { break }
                guard let frame = try? JSONValue.decode(from: lineData) else { continue }

                if frame["type"]?.stringValue == "control_request",
                   let reqID = frame["request_id"]?.stringValue,
                   let req = frame["request"] {
                    Task { [weak self] in
                        await self?.handleControlRequest(requestID: reqID, request: req, onDelta: onDelta, process: proc)
                    }
                    continue
                }

                let parsed = ClaudeDriver.parseStreamFrame(
                    frame,
                    sawPartialText: &sawPartialText,
                    sawPartialThinking: &sawPartialThinking
                )
                if let sid = parsed.sessionID, !sid.isEmpty, sid != currentSessionID {
                    updateSessionID(sid)
                    onDelta(.sessionStarted(sessionID: sid, metadata: [:]))
                }
                for delta in parsed.deltas {
                    switch delta {
                    case .thinkingDelta:
                        if !isThinking {
                            isThinking = true
                            thinkingStart = Date()
                        }
                        onDelta(delta)
                    case .messageDelta, .toolCallStarted:
                        if isThinking {
                            isThinking = false
                            let dur = thinkingStart.map { Date().timeIntervalSince($0) } ?? 0
                            thinkingStart = nil
                            onDelta(.thinkingFinished(durationSeconds: max(0, dur)))
                        }
                        onDelta(delta)
                    case .turnCompleted:
                        completed = true
                        if isThinking {
                            isThinking = false
                            let dur = thinkingStart.map { Date().timeIntervalSince($0) } ?? 0
                            thinkingStart = nil
                            onDelta(.thinkingFinished(durationSeconds: max(0, dur)))
                        }
                        onDelta(delta)
                        proc.closeStdin()
                    case .turnFailed(let detail):
                        completed = true
                        onDelta(delta)
                        proc.closeStdin()
                        throw ProviderDriverError.protocolError(.claude, detail: detail)
                    default:
                        onDelta(delta)
                    }
                }
            }

            try Task.checkCancellation()
            if !completed {
                if let status = proc.terminationStatus, status != 0 {
                    let tail = proc.stderrTail
                    throw ProviderDriverError.transportClosed(.claude, tail.isEmpty ? "Exited with status \(status)" : tail)
                }
                onDelta(.turnCompleted(stopReason: "end_turn"))
            }
        } onCancel: {
            proc.terminate()
            Task { [weak self] in
                await self?.drainPendingReplies()
            }
        }
    }

    private func drainPendingReplies() {
        let replies = pendingReplies
        pendingReplies.removeAll()
        for (_, reply) in replies {
            switch reply {
            case .permission(let c): c.resume(returning: .cancel)
            case .userInput(let c): c.resume(returning: [:])
            }
        }
    }

    func steer(_ prompt: String) async throws {
        guard let proc = activeProcess else {
            throw ProviderDriverError.sessionNotStarted(.claude)
        }
        try proc.sendJSON(ClaudeDriver.makeUserInputFrame(
            prompt: prompt,
            sessionID: currentSessionID.isEmpty ? nil : currentSessionID
        ))
    }

    func interrupt() {
        if let proc = activeProcess {
            try? proc.sendJSON(ClaudeDriver.makeControlInterruptFrame())
            proc.signalInterrupt()
        }
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) {
        if case .permission(let cont) = pendingReplies.removeValue(forKey: requestID) {
            cont.resume(returning: decision)
        }
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) {
        if case .userInput(let cont) = pendingReplies.removeValue(forKey: requestID) {
            cont.resume(returning: answers)
        }
    }

    func updateModelSelection(_ selection: ModelSelection) {
        self.modelSelection = selection
    }

    func close() {
        drainPendingReplies()
        activeProcess?.terminate()
        activeProcess = nil
    }

    private func handleControlRequest(
        requestID: String,
        request: JSONValue,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void,
        process: InteractiveLineProcess
    ) async {
        let subtype = request["subtype"]?.stringValue ?? ""
        guard subtype == "can_use_tool" else {
            try? process.sendJSON(ClaudeDriver.makePermissionControlResponse(requestID: requestID, allow: false, denyMessage: "Unsupported control request"))
            return
        }
        let toolName = request["tool_name"]?.stringValue ?? "Tool"
        let input = request["input"]

        if toolName == "AskUserQuestion",
           let rawQuestions = input?["questions"]?.arrayValue, !rawQuestions.isEmpty {
            let questions: [UserInputQuestion] = rawQuestions.enumerated().compactMap { idx, q in
                guard let qText = q["question"]?.stringValue else { return nil }
                let qID = q["id"]?.stringValue ?? "q-\(idx)"
                let opts = (q["options"]?.arrayValue ?? []).compactMap { o -> UserInputQuestion.Option? in
                    guard let label = o["label"]?.stringValue else { return nil }
                    return UserInputQuestion.Option(id: label, label: label, description: o["description"]?.stringValue)
                }
                return UserInputQuestion(
                    id: qID,
                    header: q["header"]?.stringValue,
                    question: qText,
                    isMultiSelect: q["multiSelect"]?.boolValue ?? false,
                    options: opts
                )
            }
            onDelta(.userInputRequested(id: requestID, title: "Question", questions: questions))
            let answers: [String: [String]] = await withCheckedContinuation { cont in
                pendingReplies[requestID] = .userInput(cont)
            }
            if answers.isEmpty {
                try? process.sendJSON(ClaudeDriver.makePermissionControlResponse(requestID: requestID, allow: false, denyMessage: "Cancelled"))
            } else {
                var merged = input?.objectValue ?? [:]
                merged["answers"] = .object(answers.mapValues { .string($0.joined(separator: ", ")) })
                try? process.sendJSON(ClaudeDriver.makePermissionControlResponse(requestID: requestID, allow: true, updatedInput: .object(merged)))
            }
            return
        }

        let cmd = input?["command"]?.stringValue
        let targetPath = input?["file_path"]?.stringValue ?? input?["path"]?.stringValue
        onDelta(.permissionRequested(
            id: requestID,
            title: toolName,
            kind: toolName.lowercased(),
            detail: input?.compactText(maxChars: 800),
            rawCommand: cmd,
            targetPaths: targetPath.map { [$0] } ?? []
        ))
        let decision: RuntimeRequestDecision = await withCheckedContinuation { cont in
            pendingReplies[requestID] = .permission(cont)
        }
        let allow = decision == .allowOnce || decision == .allowAlways || decision == .submitAnswers
        try? process.sendJSON(ClaudeDriver.makePermissionControlResponse(requestID: requestID, allow: allow))
    }

    private static func renderPromptWithAttachments(_ prompt: String, attachments: [ChatAttachment]) -> String {
        guard !attachments.isEmpty else { return prompt }
        var lines = [prompt]
        for att in attachments {
            if let path = att.path {
                lines.append("Attachment (\(att.kind.rawValue)): \(path)")
            } else if let inline = att.inlineText, !inline.isEmpty {
                lines.append("Attachment (\(att.name)):\n\(inline)")
            }
        }
        return lines.joined(separator: "\n\n")
    }
}
