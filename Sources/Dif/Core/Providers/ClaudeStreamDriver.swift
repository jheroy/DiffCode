import Foundation

// MARK: - Claude Stream-JSON & ACP Driver

/// Pure-Swift driver for Claude Code CLI (`--output-format stream-json --verbose`),
/// or `claude-agent-acp` / `claude-code-acp` when configured.
final class ClaudeDriver: StructuredOutputSupportingDriver, @unchecked Sendable {
    static let supportedEfforts = ["low", "medium", "high", "max"]

    let kind: T3ProviderKind = .claude
    let transportKind: ProviderTransportKind = .cliStreamJson
    var nativeCapabilities: ProviderNativeCapabilities {
        ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: true,
            supportsNativeRollback: true,
            supportsForkWhileRunning: true
        )
    }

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

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        guard !AppEnvironment.isAppStore else { return [] }
        let realHome = URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)
        let claudeHome = resolvedConfigDirectory(config: config)

        var commandDirs: [URL] = [claudeHome.appendingPathComponent("commands", isDirectory: true)]
        var skillDirs: [URL] = [
            claudeHome.appendingPathComponent("skills", isDirectory: true),
            realHome.appendingPathComponent(".agents/skills", isDirectory: true),
        ]
        if let cwd {
            commandDirs.append(cwd.appendingPathComponent(".claude/commands", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".claude/skills", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".agents/skills", isDirectory: true))
        }

        let dirCommands = ProviderRegistry.ProviderCommandDiscovery.scanMarkdownCommands(in: commandDirs)
        let dirSkills = ProviderRegistry.ProviderCommandDiscovery.scanSkillDirectories(skillDirs)
        let builtins: [ProviderSlashCommandDescriptor] = [
            ProviderSlashCommandDescriptor(name: "compact", description: "Compact conversation context with optional focus instructions"),
            ProviderSlashCommandDescriptor(name: "clear", description: "Clear conversation history and free up context"),
            ProviderSlashCommandDescriptor(name: "plan", description: "Enter planning mode before making edits"),
            ProviderSlashCommandDescriptor(name: "review", description: "Review pending code changes"),
            ProviderSlashCommandDescriptor(name: "cost", description: "Show token usage and session cost"),
            ProviderSlashCommandDescriptor(name: "context", description: "Inspect current context window usage"),
            ProviderSlashCommandDescriptor(name: "init", description: "Initialize CLAUDE.md project instructions"),
            ProviderSlashCommandDescriptor(name: "memory", description: "Edit project or user CLAUDE.md memory"),
            ProviderSlashCommandDescriptor(name: "doctor", description: "Check Claude Code health and configuration"),
            ProviderSlashCommandDescriptor(name: "mcp", description: "Check MCP server connections"),
        ]
        return ProviderRegistry.ProviderCommandDiscovery.merge([builtins, dirCommands, dirSkills])
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            resumeAtMessageID: nil,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: nil
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            resumeAtMessageID: nil,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: jsonSchema
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            resumeAtMessageID: resumeAtMessageID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: nil
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String?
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
            do {
                try await acpSession.connect(resumeSessionID: resumeSessionID)
                return acpSession
            } catch {
                await acpSession.close()
                throw error
            }
        case .streamJson(let cliPath):
            return ClaudeSession(
                executable: cliPath,
                customArguments: config.customArguments,
                environment: env,
                cwd: cwd,
                initialSessionID: resumeSessionID,
                forkOnFirstTurn: false,
                resumeSessionAt: resumeAtMessageID,
                initialRuntimeMode: runtimeMode,
                initialModelSelection: modelSelection,
                jsonSchema: jsonSchema
            )
        }
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        guard !AppEnvironment.isAppStore,
              let resolved = resolveExecutable(config: config) else {
            return nil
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
            do {
                let forked = try await acpSession.connectFork(sourceSessionID: sourceSessionID)
                if !forked {
                    await acpSession.close()
                    return nil
                }
                return acpSession
            } catch {
                await acpSession.close()
                throw error
            }
        case .streamJson(let cliPath):
            return ClaudeSession(
                executable: cliPath,
                customArguments: config.customArguments,
                environment: env,
                cwd: cwd,
                initialSessionID: sourceSessionID,
                forkOnFirstTurn: true,
                resumeSessionAt: boundaryAssistantMessageID,
                initialRuntimeMode: runtimeMode,
                initialModelSelection: modelSelection
            )
        }
    }

    func forkThreadSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        isForkingFromEarlierTurn: Bool,
        turnsAfterBoundaryCount: Int,
        isSourceRunning: Bool,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeForkOutcome {
        guard !AppEnvironment.isAppStore,
              let resolved = resolveExecutable(config: config) else {
            return .unsupported
        }
        switch resolved {
        case .acp(let acpPath):
            guard !isForkingFromEarlierTurn, !isSourceRunning else {
                return .unsupported
            }
            let env = buildEnvironment(config: config)
            let acpSession = GenericACPSession(
                provider: .claude,
                executable: acpPath,
                arguments: config.customArguments,
                environment: env,
                cwd: cwd,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection
            )
            do {
                let forked = try await acpSession.connectFork(sourceSessionID: sourceSessionID)
                if !forked {
                    await acpSession.close()
                    return .unsupported
                }
                return .session(acpSession)
            } catch {
                await acpSession.close()
                throw error
            }
        case .streamJson:
            let cleanSource = sourceSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanSource.isEmpty,
                  let cleanResumeAt = TurnHandoverInfo.normalizedNonEmpty(boundaryAssistantMessageID) else {
                return .unsupported
            }
            return .deferredResumeFork(sourceSessionID: cleanSource, resumeAtMessageID: cleanResumeAt)
        }
    }

    func rollbackSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sessionID: String,
        beforeTurnID: String?,
        upToAssistantMessageID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeRollbackOutcome {
        guard keptTurnCount > 0 else {
            return .succeeded(updatedSessionID: nil)
        }
        guard !AppEnvironment.isAppStore,
              let resolved = resolveExecutable(config: config),
              case .streamJson = resolved,
              let resumeAt = upToAssistantMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resumeAt.isEmpty else {
            return .unsupported
        }
        return .deferredResumeAt(sessionID: sessionID, resumeAtMessageID: resumeAt)
    }

    func deleteSession(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {
        guard !AppEnvironment.isAppStore else { return }
        let configDir = resolvedConfigDirectory(config: config)
        let allIDs = [sessionID] + childSessionIDs
        await Task.detached(priority: .utility) {
            Self.deleteSessionFiles(in: configDir, sessionIDs: allIDs)
        }.value
    }

    /// Deletes matching Claude Code `<sessionID>.jsonl` files and `<sessionID>/` directories under `<CLAUDE_CONFIG_DIR>/projects/*/`.
    static func deleteSessionFiles(in configDirectory: URL, sessionIDs: [String]) {
        let fm = FileManager.default
        let validIDs = Set(sessionIDs.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\"), !trimmed.contains("..") else {
                return nil
            }
            return trimmed
        })
        guard !validIDs.isEmpty else { return }

        let projectsDir = configDirectory.appendingPathComponent("projects", isDirectory: true)
        guard let projectFolders = try? fm.contentsOfDirectory(
            at: projectsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for folder in projectFolders {
            let isDir = (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            for id in validIDs {
                let jsonlURL = folder.appendingPathComponent("\(id).jsonl", isDirectory: false)
                if fm.fileExists(atPath: jsonlURL.path) {
                    try? fm.removeItem(at: jsonlURL)
                }
                let subDirURL = folder.appendingPathComponent(id, isDirectory: true)
                if fm.fileExists(atPath: subDirURL.path) {
                    try? fm.removeItem(at: subDirURL)
                }
            }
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
        forkSession: Bool = false,
        resumeSessionAt: String? = nil,
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        customArguments: [String] = [],
        jsonSchema: String? = nil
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
            if forkSession {
                args.append("--fork-session")
            }
            if let resumeAt = resumeSessionAt?.trimmingCharacters(in: .whitespacesAndNewlines), !resumeAt.isEmpty {
                args += ["--resume-session-at", resumeAt]
            }
        }
        if let model = modelSelection?.modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            args += ["--model", model]
        }
        if let effort = modelSelection?.reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
           supportedEfforts.contains(effort.lowercased()) {
            args += ["--effort", effort.lowercased()]
        }
        if let trimmedSchema = jsonSchema?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedSchema.isEmpty {
            args += ["--json-schema", trimmedSchema]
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

    private static func makeImageContentBlock(for att: ChatAttachment) -> JSONValue? {
        guard let img = try? ProviderAttachmentEncoder.encodeImage(for: att) else {
            return nil
        }
        return .object([
            "type": .string("image"),
            "source": .object([
                "type": .string("base64"),
                "media_type": .string(img.mimeType),
                "data": .string(img.base64),
            ]),
        ])
    }

    static func makeUserInputFrame(
        prompt: String,
        sessionID: String? = nil,
        attachments: [ChatAttachment] = []
    ) -> JSONValue {
        var contentBlocks: [JSONValue] = []
        if ImageReferenceCodec.containsImageReferences(in: prompt) {
            let items = ImageReferenceCodec.buildInterleavedPromptItems(prompt: prompt, attachments: attachments)
            for item in items {
                switch item {
                case .text(let chunk):
                    contentBlocks.append(.object(["type": .string("text"), "text": .string(chunk)]))
                case .attachment(let att):
                    switch att.kind {
                    case .image:
                        if let block = makeImageContentBlock(for: att) {
                            contentBlocks.append(block)
                        } else if let path = att.path {
                            contentBlocks.append(.object(["type": .string("text"), "text": .string("Attachment (image): \(path)")]))
                        }
                    case .file, .repoPath:
                        if let path = att.path {
                            contentBlocks.append(.object(["type": .string("text"), "text": .string("Attachment (\(att.kind.rawValue)): \(path)")]))
                        }
                    case .pastedText:
                        if let inline = att.inlineText, !inline.isEmpty {
                            contentBlocks.append(.object(["type": .string("text"), "text": .string("Attachment (\(att.name)):\n\(inline)")]))
                        }
                    }
                }
            }
        } else {
            contentBlocks.append(.object(["type": .string("text"), "text": .string(prompt)]))
            for att in attachments where att.kind == .image {
                if let block = makeImageContentBlock(for: att) {
                    contentBlocks.append(block)
                }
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

    struct ClaudeTurnUsageAccumulator: Sendable {
        private struct StepUsage: Sendable {
            var input: Int = 0
            var output: Int = 0
            var cachedRead: Int = 0
            var cacheWrite: Int = 0
        }

        private var activeMessageID: String = "__default__"
        private var fallbackSeq: Int = 0
        private var stepOrder: [String] = []
        private var stepsByID: [String: StepUsage] = [:]

        mutating func ingest(messageID: String?, usageObj: JSONValue?, advanceMessageIfNil: Bool = false) -> MessageTraceUsage? {
            guard let usageObj, !usageObj.isNull else { return nil }
            let input = ProviderUsageParser.firstInt(in: usageObj, keys: ["input_tokens", "inputTokens"])
            let output = ProviderUsageParser.firstInt(in: usageObj, keys: ["output_tokens", "outputTokens"])
            let cachedRead = ProviderUsageParser.firstInt(in: usageObj, keys: ["cache_read_input_tokens", "cachedReadTokens"])
            let cacheWrite = ProviderUsageParser.firstInt(in: usageObj, keys: ["cache_creation_input_tokens", "cachedWriteTokens"])
            guard input != nil || output != nil || cachedRead != nil || cacheWrite != nil else { return nil }

            if let cleanID = messageID?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanID.isEmpty {
                activeMessageID = cleanID
            } else if advanceMessageIfNil {
                fallbackSeq += 1
                activeMessageID = "__step_\(fallbackSeq)__"
            }
            if stepsByID[activeMessageID] == nil {
                stepOrder.append(activeMessageID)
            }
            var step = stepsByID[activeMessageID] ?? StepUsage()
            if let v = input { step.input = max(step.input, max(0, v)) }
            if let v = output { step.output = max(step.output, max(0, v)) }
            if let v = cachedRead { step.cachedRead = max(step.cachedRead, max(0, v)) }
            if let v = cacheWrite { step.cacheWrite = max(step.cacheWrite, max(0, v)) }
            stepsByID[activeMessageID] = step

            var totalIn = 0
            var totalOut = 0
            var totalCached = 0
            var totalCacheWrite = 0
            for key in stepOrder {
                guard let s = stepsByID[key] else { continue }
                totalIn += s.input
                totalOut += s.output
                totalCached += s.cachedRead
                totalCacheWrite += s.cacheWrite
            }
            let total = totalIn + totalCached + totalCacheWrite + totalOut
            return MessageTraceUsage(
                inputTokens: totalIn,
                outputTokens: totalOut,
                cachedInputTokens: totalCached > 0 ? totalCached : nil,
                cacheWriteInputTokens: totalCacheWrite > 0 ? totalCacheWrite : nil,
                totalTokens: total > 0 ? total : nil,
                stepsCount: max(1, stepOrder.count),
                inputIncludesCachedTokens: false
            )
        }
    }

    static func parseStreamFrame(
        _ frame: JSONValue,
        sawPartialText: inout Bool,
        sawPartialThinking: inout Bool
    ) -> (sessionID: String?, deltas: [ProviderStreamDelta]) {
        var textMap: [String: Bool] = ["": sawPartialText]
        var thinkingMap: [String: Bool] = ["": sawPartialThinking]
        var subagentMap: [String: SubagentUpdatePayload] = [:]
        var usageMap: [String: ClaudeTurnUsageAccumulator] = [:]
        let result = parseStreamFrame(
            frame,
            sawPartialTextByStream: &textMap,
            sawPartialThinkingByStream: &thinkingMap,
            trackedSubagentsByID: &subagentMap,
            usageAccumulatorByStream: &usageMap
        )
        sawPartialText = textMap[""] ?? false
        sawPartialThinking = thinkingMap[""] ?? false
        return result
    }

    static func parseStreamFrame(
        _ frame: JSONValue,
        sawPartialTextByStream: inout [String: Bool],
        sawPartialThinkingByStream: inout [String: Bool],
        trackedSubagentsByID: inout [String: SubagentUpdatePayload]
    ) -> (sessionID: String?, deltas: [ProviderStreamDelta]) {
        var usageMap: [String: ClaudeTurnUsageAccumulator] = [:]
        return parseStreamFrame(
            frame,
            sawPartialTextByStream: &sawPartialTextByStream,
            sawPartialThinkingByStream: &sawPartialThinkingByStream,
            trackedSubagentsByID: &trackedSubagentsByID,
            usageAccumulatorByStream: &usageMap
        )
    }

    static func parseStreamFrame(
        _ frame: JSONValue,
        sawPartialTextByStream: inout [String: Bool],
        sawPartialThinkingByStream: inout [String: Bool],
        trackedSubagentsByID: inout [String: SubagentUpdatePayload],
        usageAccumulatorByStream: inout [String: ClaudeTurnUsageAccumulator]
    ) -> (sessionID: String?, deltas: [ProviderStreamDelta]) {
        let sid = frame["session_id"]?.stringValue
        var deltas: [ProviderStreamDelta] = []
        guard let frameType = frame["type"]?.stringValue else {
            return (sid, deltas)
        }

        let parentToolUseID = frame["parent_tool_use_id"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let streamKey = (parentToolUseID?.isEmpty == false) ? parentToolUseID! : ""
        var sawPartialText = sawPartialTextByStream[streamKey] ?? false
        var sawPartialThinking = sawPartialThinkingByStream[streamKey] ?? false
        var usageAccumulator = usageAccumulatorByStream[streamKey] ?? ClaudeTurnUsageAccumulator()
        defer {
            sawPartialTextByStream[streamKey] = sawPartialText
            sawPartialThinkingByStream[streamKey] = sawPartialThinking
            usageAccumulatorByStream[streamKey] = usageAccumulator
        }

        func emit(_ delta: ProviderStreamDelta) {
            if let parentID = parentToolUseID, !parentID.isEmpty {
                if let childEvent = delta.subagentChildEvent {
                    deltas.append(.subagentChildEvent(subagentID: parentID, childSessionID: nil, event: childEvent))
                }
            } else {
                deltas.append(delta)
            }
        }

        switch frameType {
        case "system":
            if frame["subtype"]?.stringValue == "init" {
                var discovered: [ProviderSlashCommandDescriptor] = []
                for entry in frame["slash_commands"]?.arrayValue ?? [] {
                    if let name = entry.stringValue {
                        discovered.append(ProviderSlashCommandDescriptor(name: name, source: .providerCommand))
                    } else if let name = entry["name"]?.stringValue {
                        discovered.append(ProviderSlashCommandDescriptor(
                            name: name,
                            description: entry["description"]?.stringValue ?? "",
                            source: .providerCommand
                        ))
                    }
                }
                for entry in frame["skills"]?.arrayValue ?? [] {
                    if let name = entry.stringValue {
                        discovered.append(ProviderSlashCommandDescriptor(name: name, source: .providerCommand))
                    } else if let name = entry["name"]?.stringValue {
                        discovered.append(ProviderSlashCommandDescriptor(
                            name: name,
                            description: entry["description"]?.stringValue ?? "",
                            source: .providerCommand
                        ))
                    }
                }
                let merged = ProviderRegistry.ProviderCommandDiscovery.merge([discovered])
                if !merged.isEmpty {
                    deltas.append(.slashCommandsUpdated(merged))
                }
            }

        case "stream_event":
            if let event = frame["event"], let eventType = event["type"]?.stringValue {
                if eventType == "message_start",
                   let msg = event["message"],
                   let usage = usageAccumulator.ingest(
                       messageID: msg["id"]?.stringValue,
                       usageObj: msg["usage"],
                       advanceMessageIfNil: true
                   ) {
                    emit(.usageUpdated(usage))
                } else if eventType == "message_delta",
                          let usage = usageAccumulator.ingest(
                              messageID: nil,
                              usageObj: event["usage"],
                              advanceMessageIfNil: false
                          ) {
                    emit(.usageUpdated(usage))
                } else if eventType == "content_block_delta", let delta = event["delta"] {
                    let deltaType = delta["type"]?.stringValue
                    if deltaType == "text_delta", let text = delta["text"]?.stringValue {
                        sawPartialText = true
                        emit(.messageDelta(text))
                    } else if deltaType == "thinking_delta", let thinking = delta["thinking"]?.stringValue {
                        sawPartialThinking = true
                        emit(.thinkingDelta(thinking))
                    }
                } else if eventType == "content_block_start",
                          let block = event["content_block"],
                          block["type"]?.stringValue == "tool_use" {
                    let id = block["id"]?.stringValue ?? "claude-tool-\(UUID().uuidString)"
                    let name = block["name"]?.stringValue ?? "tool"
                    let inputJSON = block["input"]
                    if (parentToolUseID ?? "").isEmpty, isSubagentToolName(name) {
                        let payload = makeSubagentLaunchPayload(id: id, input: inputJSON, existing: trackedSubagentsByID[id])
                        trackedSubagentsByID[id] = payload
                        deltas.append(.subagentUpdated(payload))
                    } else {
                        let formatted = CommandToolFormatter.format(rawTitle: name, rawKind: nil, rawInput: inputJSON)
                        emit(.toolCallStarted(
                            id: id,
                            title: formatted.title.isEmpty ? name : formatted.title,
                            kind: formatted.kind,
                            input: formatted.input,
                            segmentKey: formatted.kind
                        ))
                    }
                }
            }

        case "assistant":
            defer {
                sawPartialText = false
                sawPartialThinking = false
            }
            if (parentToolUseID ?? "").isEmpty,
               let msgUUID = frame["uuid"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !msgUUID.isEmpty {
                deltas.append(.turnCursor(turnID: nil, assistantMessageID: msgUUID))
            }
            if let msg = frame["message"],
               let usage = usageAccumulator.ingest(
                   messageID: msg["id"]?.stringValue ?? frame["uuid"]?.stringValue,
                   usageObj: msg["usage"],
                   advanceMessageIfNil: true
               ) {
                emit(.usageUpdated(usage))
            }
            if let content = frame["message"]?["content"]?.arrayValue {
                for part in content {
                    switch part["type"]?.stringValue {
                    case "thinking":
                        if !sawPartialThinking, let thinking = part["thinking"]?.stringValue, !thinking.isEmpty {
                            emit(.thinkingDelta(thinking))
                        }
                    case "text":
                        if !sawPartialText, let text = part["text"]?.stringValue, !text.isEmpty {
                            emit(.messageDelta(text))
                        }
                    case "tool_use":
                        let id = part["id"]?.stringValue ?? "claude-tool-\(UUID().uuidString)"
                        let name = part["name"]?.stringValue ?? "tool"
                        let inputJSON = part["input"]
                        if (parentToolUseID ?? "").isEmpty, isSubagentToolName(name) {
                            let payload = makeSubagentLaunchPayload(id: id, input: inputJSON, existing: trackedSubagentsByID[id])
                            trackedSubagentsByID[id] = payload
                            deltas.append(.subagentUpdated(payload))
                        } else {
                            let formatted = CommandToolFormatter.format(rawTitle: name, rawKind: nil, rawInput: inputJSON)
                            emit(.toolCallStarted(
                                id: id,
                                title: formatted.title.isEmpty ? name : formatted.title,
                                kind: formatted.kind,
                                input: formatted.input,
                                segmentKey: formatted.kind
                            ))
                        }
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
                    if (parentToolUseID ?? "").isEmpty, var existing = trackedSubagentsByID[id] {
                        let toolResultMeta = frame["tool_use_result"]
                        let agentID = toolResultMeta?["agentId"]?.stringValue
                        let totalTokens = toolResultMeta?["totalTokens"]?.intValue
                        let totalDuration = toolResultMeta?["totalDurationMs"]?.intValue
                        let toolUses = toolResultMeta?["totalToolUseCount"]?.intValue
                        if let agentID, !agentID.isEmpty {
                            existing.childSessionID = agentID
                        }
                        existing.status = isError ? .failed : .completed
                        if isError {
                            existing.errorMessage = output ?? "Subagent failed"
                        } else if let output, !output.isEmpty {
                            existing.resultText = output
                        }
                        if totalTokens != nil || totalDuration != nil || toolUses != nil {
                            existing.usage = MessageTraceUsage(
                                totalTokens: totalTokens,
                                toolCallsCount: toolUses ?? 0,
                                durationMs: totalDuration
                            )
                        }
                        existing.durationMs = totalDuration
                        trackedSubagentsByID[id] = existing
                        deltas.append(.subagentUpdated(existing))
                    } else {
                        emit(.toolCallUpdated(
                            id: id,
                            title: nil,
                            status: isError ? .outputError : .outputAvailable,
                            input: nil,
                            output: output
                        ))
                    }
                }
            }

        case "result":
            let usageObj = frame["usage"]
            if let usageObj, !usageObj.isNull {
                let modelUsageCtx = Self.resolvePrimaryModelContextWindow(
                    from: frame["modelUsage"]?.objectValue,
                    preferredModelID: frame["model"]?.stringValue
                )
                let ctxWindow = modelUsageCtx
                    ?? frame["contextWindow"]?.intValue
                    ?? frame["context_window"]?.intValue
                    ?? usageObj["size"]?.intValue
                    ?? usageObj["contextWindow"]?.intValue
                let usage = MessageTraceUsage(
                    inputTokens: ProviderUsageParser.firstInt(in: usageObj, keys: ["input_tokens", "inputTokens"]),
                    outputTokens: ProviderUsageParser.firstInt(in: usageObj, keys: ["output_tokens", "outputTokens"]),
                    cachedInputTokens: ProviderUsageParser.firstInt(in: usageObj, keys: ["cache_read_input_tokens", "cachedReadTokens"]),
                    cacheWriteInputTokens: ProviderUsageParser.firstInt(in: usageObj, keys: ["cache_creation_input_tokens", "cachedWriteTokens"]),
                    reasoningTokens: ProviderUsageParser.firstInt(in: usageObj, keys: ["reasoning_tokens", "thoughtTokens"]),
                    totalTokens: ProviderUsageParser.firstInt(in: usageObj, keys: ["total_tokens", "totalTokens"]),
                    contextWindowTokens: ctxWindow,
                    durationMs: frame["duration_ms"]?.intValue,
                    stopReason: frame["subtype"]?.stringValue,
                    usedContextTokens: usageObj["used"]?.intValue ?? frame["used"]?.intValue,
                    inputIncludesCachedTokens: false
                )
                emit(.usageUpdated(usage))
            }
            if frame["is_error"]?.boolValue == true {
                let detail = frame["result"]?.stringValue ?? frame["error"]?.stringValue ?? "Claude error"
                emit(.turnFailed(detail))
            } else {
                if let structured = frame["structured_output"], !structured.isNull,
                   let data = try? structured.encodedData() {
                    let encoded = String(decoding: data, as: UTF8.self)
                    if !encoded.isEmpty {
                        emit(.messageDelta(encoded))
                    }
                }
                emit(.turnCompleted(stopReason: frame["subtype"]?.stringValue ?? "end_turn"))
            }

        default:
            break
        }
        return (sid, deltas)
    }

    /// Deterministically selects the primary model's `contextWindow` from Claude's `modelUsage` dictionary,
    /// avoiding Swift dictionary hash-order randomness when subagent models are also present.
    static func resolvePrimaryModelContextWindow(
        from modelUsage: [String: JSONValue]?,
        preferredModelID: String? = nil
    ) -> Int? {
        guard let modelUsage, !modelUsage.isEmpty else { return nil }
        if let preferred = ProviderInstanceConfig.nonEmpty(preferredModelID) {
            if let exact = modelUsage[preferred]?["contextWindow"]?.intValue, exact > 0 {
                return exact
            }
            if let ciMatch = modelUsage.keys.sorted().first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }),
               let ctx = modelUsage[ciMatch]?["contextWindow"]?.intValue, ctx > 0 {
                return ctx
            }
        }
        var bestKey: String?
        var bestTokens = -1
        var bestCtx: Int?
        for key in modelUsage.keys.sorted() {
            guard let entry = modelUsage[key],
                  let ctx = entry["contextWindow"]?.intValue, ctx > 0 else { continue }
            let tokens = (entry["inputTokens"]?.intValue ?? entry["input_tokens"]?.intValue ?? 0)
                + (entry["outputTokens"]?.intValue ?? entry["output_tokens"]?.intValue ?? 0)
                + (entry["cacheReadInputTokens"]?.intValue ?? entry["cache_read_input_tokens"]?.intValue ?? 0)
                + (entry["cacheCreationInputTokens"]?.intValue ?? entry["cache_creation_input_tokens"]?.intValue ?? 0)
            if bestKey == nil || tokens > bestTokens {
                bestKey = key
                bestTokens = tokens
                bestCtx = ctx
            }
        }
        return bestCtx
    }

    private static func isSubagentToolName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "agent" || lower == "task"
    }

    private static func makeSubagentLaunchPayload(
        id: String,
        input: JSONValue?,
        existing: SubagentUpdatePayload?
    ) -> SubagentUpdatePayload {
        let desc = input?["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitName = input?["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let role = input?["subagent_type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? existing?.role
        let prompt = input?["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? existing?.prompt
        let model = input?["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? existing?.modelID
        let rawTitle = (desc?.isEmpty == false ? desc : nil) ?? (explicitName?.isEmpty == false ? explicitName : nil) ?? existing?.title
        let title = AgentThreadRecord.resolvedSubagentFallbackTitle(
            title: rawTitle,
            role: role,
            prompt: prompt,
            agentType: role
        ).title
        return SubagentUpdatePayload(
            subagentID: id,
            parentToolCallID: id,
            childSessionID: existing?.childSessionID,
            title: title,
            role: role,
            agentType: role,
            modelID: model,
            status: existing?.status ?? .running,
            prompt: prompt,
            resultText: existing?.resultText,
            errorMessage: existing?.errorMessage,
            usage: existing?.usage,
            durationMs: existing?.durationMs
        )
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
        forkOnFirstTurn: Bool = false,
        resumeSessionAt: String? = nil,
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?,
        jsonSchema: String? = nil
    ) {
        self.stateActor = ClaudeSessionActor(
            executable: executable,
            customArguments: customArguments,
            environment: environment,
            cwd: cwd,
            initialSessionID: initialSessionID,
            forkOnFirstTurn: forkOnFirstTurn,
            resumeSessionAt: resumeSessionAt,
            runtimeMode: initialRuntimeMode,
            modelSelection: initialModelSelection,
            jsonSchema: jsonSchema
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

private actor ClaudeSessionActor {
    private let executable: String
    private let customArguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private let jsonSchema: String?
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private let sessionIDBox: LockedSessionIDBox
    nonisolated var currentSessionID: String { sessionIDBox.get() }
    private func updateSessionID(_ newID: String) {
        sessionIDBox.set(newID)
    }
    private var activeProcess: InteractiveLineProcess?
    private var pendingReplies = ProviderPendingReplyStore()
    private var pendingForkOnNextTurn: Bool
    private var pendingForkResumeSourceSessionID: String?
    private var pendingResumeSessionAt: String?

    init(
        executable: String,
        customArguments: [String],
        environment: [String: String],
        cwd: URL,
        initialSessionID: String?,
        forkOnFirstTurn: Bool = false,
        resumeSessionAt: String? = nil,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String? = nil
    ) {
        self.executable = executable
        self.customArguments = customArguments
        self.environment = environment
        self.cwd = cwd
        self.jsonSchema = jsonSchema
        // When forking on the first turn, keep `currentSessionID` empty until Claude emits the
        // newly allocated forked session ID so callers never persist the parent's session ID.
        self.sessionIDBox = LockedSessionIDBox(forkOnFirstTurn ? "" : (initialSessionID ?? ""))
        self.pendingForkOnNextTurn = forkOnFirstTurn
        self.pendingForkResumeSourceSessionID = forkOnFirstTurn ? TurnHandoverInfo.normalizedNonEmpty(initialSessionID) : nil
        self.pendingResumeSessionAt = resumeSessionAt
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
        let useFork = pendingForkOnNextTurn
        let forkSourceID = useFork ? pendingForkResumeSourceSessionID : nil
        let useResumeAt = pendingResumeSessionAt
        let effectiveResumeID = useFork
            ? forkSourceID
            : (currentSessionID.isEmpty ? nil : currentSessionID)
        let args = ClaudeDriver.buildTurnArguments(
            resumeSessionID: effectiveResumeID,
            forkSession: useFork,
            resumeSessionAt: useResumeAt,
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            modelSelection: self.modelSelection,
            customArguments: customArguments,
            jsonSchema: jsonSchema
        )
        pendingForkOnNextTurn = false
        pendingForkResumeSourceSessionID = nil
        pendingResumeSessionAt = nil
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
        defer {
            drainPendingReplies()
            if proc.isRunning {
                proc.terminate()
            }
            if activeProcess === proc {
                activeProcess = nil
            }
        }

        let effectivePrompt = ImageReferenceCodec.containsImageReferences(in: prompt)
            ? prompt
            : Self.renderPromptWithAttachments(prompt, attachments: attachments)
        try proc.sendJSON(ClaudeDriver.makeUserInputFrame(
            prompt: effectivePrompt,
            sessionID: useFork ? nil : effectiveResumeID,
            attachments: attachments
        ))

        try await withTaskCancellationHandler {
            var sawPartialTextByStream: [String: Bool] = [:]
            var sawPartialThinkingByStream: [String: Bool] = [:]
            var trackedSubagentsByID: [String: SubagentUpdatePayload] = [:]
            var usageAccumulatorByStream: [String: ClaudeDriver.ClaudeTurnUsageAccumulator] = [:]
            var thinkingTimer = ProviderThinkingTimer()
            var completed = false

            func convergeUnfinishedSubagents(status: AgentSubagentStatus) {
                for key in trackedSubagentsByID.keys.sorted() {
                    guard var sub = trackedSubagentsByID[key], !sub.status.isTerminal else { continue }
                    sub.status = status
                    trackedSubagentsByID[key] = sub
                    onDelta(.subagentUpdated(sub))
                }
            }

            do {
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
                        sawPartialTextByStream: &sawPartialTextByStream,
                        sawPartialThinkingByStream: &sawPartialThinkingByStream,
                        trackedSubagentsByID: &trackedSubagentsByID,
                        usageAccumulatorByStream: &usageAccumulatorByStream
                    )
                    if let sid = parsed.sessionID, !sid.isEmpty, sid != currentSessionID {
                        if useFork, let forkSourceID, sid == forkSourceID {
                            completed = true
                            thinkingTimer.finishIfNeeded(onDelta: onDelta)
                            convergeUnfinishedSubagents(status: .failed)
                            proc.terminate()
                            throw ProviderDriverError.protocolError(
                                .claude,
                                detail: "Claude fork returned the source session ID instead of a distinct session ID"
                            )
                        }
                        updateSessionID(sid)
                        onDelta(.sessionStarted(sessionID: sid, metadata: [:]))
                    }
                    for delta in parsed.deltas {
                        switch delta {
                        case .thinkingDelta:
                            thinkingTimer.noteThinkingDelta()
                            onDelta(delta)
                        case .messageDelta, .toolCallStarted:
                            thinkingTimer.finishIfNeeded(onDelta: onDelta)
                            onDelta(delta)
                        case .turnCompleted:
                            completed = true
                            thinkingTimer.finishIfNeeded(onDelta: onDelta)
                            convergeUnfinishedSubagents(status: .completed)
                            onDelta(delta)
                            proc.closeStdin()
                        case .turnFailed(let detail):
                            completed = true
                            thinkingTimer.finishIfNeeded(onDelta: onDelta)
                            convergeUnfinishedSubagents(status: .failed)
                            onDelta(delta)
                            proc.terminate()
                            throw ProviderDriverError.protocolError(.claude, detail: detail)
                        default:
                            onDelta(delta)
                        }
                    }
                }

                try Task.checkCancellation()
                if !completed {
                    if let status = proc.terminationStatus, status != 0 {
                        convergeUnfinishedSubagents(status: .failed)
                        let tail = proc.stderrTail
                        throw ProviderDriverError.transportClosed(.claude, tail.isEmpty ? "Exited with status \(status)" : tail)
                    }
                    thinkingTimer.finishIfNeeded(onDelta: onDelta)
                    convergeUnfinishedSubagents(status: .completed)
                    onDelta(.turnCompleted(stopReason: "end_turn"))
                }
            } catch {
                if useFork && currentSessionID.isEmpty {
                    pendingForkOnNextTurn = true
                    pendingForkResumeSourceSessionID = forkSourceID
                    pendingResumeSessionAt = useResumeAt
                }
                let isCancel = Task.isCancelled || (error is CancellationError)
                convergeUnfinishedSubagents(status: isCancel ? .cancelled : .failed)
                throw error
            }
        } onCancel: {
            proc.terminate()
            Task { [weak self] in
                await self?.drainPendingReplies()
            }
        }
    }

    private func drainPendingReplies() {
        pendingReplies.drainAll()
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
        pendingReplies.resolvePermission(id: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) {
        pendingReplies.resolveUserInput(id: requestID, answers: answers)
    }

    private func cancelPendingReply(id: String) {
        pendingReplies.cancel(id: id)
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
            var questionKeyByID: [String: String] = [:]
            let questions: [UserInputQuestion] = rawQuestions.enumerated().compactMap { idx, q in
                guard let qText = ProviderInstanceConfig.nonEmpty(q["question"]?.stringValue) else { return nil }
                let qID = ProviderInstanceConfig.nonEmpty(q["id"]?.stringValue) ?? qText
                questionKeyByID[qID] = qText
                let opts = (q["options"]?.arrayValue ?? []).compactMap { o -> UserInputQuestion.Option? in
                    guard let label = ProviderInstanceConfig.nonEmpty(o["label"]?.stringValue) else { return nil }
                    return UserInputQuestion.Option(
                        id: label,
                        label: label,
                        description: ProviderInstanceConfig.nonEmpty(o["description"]?.stringValue)
                    )
                }
                return UserInputQuestion(
                    id: qID,
                    header: q["header"]?.stringValue,
                    question: qText,
                    isMultiSelect: q["multiSelect"]?.boolValue ?? false,
                    options: opts,
                    allowCustomAnswer: true,
                    isRequired: true
                )
            }
            onDelta(.userInputRequested(id: requestID, title: "Question", questions: questions))
            let answers: [String: [String]] = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerUserInput(id: requestID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: requestID)
                }
            }
            if answers.isEmpty {
                try? process.sendJSON(ClaudeDriver.makePermissionControlResponse(requestID: requestID, allow: false, denyMessage: "Cancelled"))
            } else {
                var mapped: [String: JSONValue] = [:]
                for (ansID, vals) in answers {
                    let wireKey = questionKeyByID[ansID] ?? ansID
                    let cleaned = vals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !cleaned.isEmpty {
                        mapped[wireKey] = .string(cleaned.joined(separator: ", "))
                    }
                }
                var merged = input?.objectValue ?? [:]
                merged["answers"] = .object(mapped)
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
        let decision: RuntimeRequestDecision = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                pendingReplies.registerPermission(id: requestID, continuation: cont)
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingReply(id: requestID)
            }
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
