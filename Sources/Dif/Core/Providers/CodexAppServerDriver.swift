import Foundation

// MARK: - Codex App-Server & ACP Fallback Driver

/// Pure-Swift driver speaking `codex app-server -c thread_unload_delay_secs=0` JSON-RPC over stdio,
/// with automatic fallback to `codex-acp` when configured or when `codex` is unavailable.
final class CodexDriver: T3ProviderDriver, @unchecked Sendable {
    static let supportedReasoningEfforts = ["low", "medium", "high", "xhigh"]

    let kind: T3ProviderKind = .codex
    let transportKind: ProviderTransportKind = .jsonRpcStdio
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
        case appServer(path: String)
        case acp(path: String)

        var path: String {
            switch self {
            case .appServer(let p), .acp(let p): return p
            }
        }

        var transportKind: ProviderTransportKind {
            switch self {
            case .appServer: return .jsonRpcStdio
            case .acp: return .acp
            }
        }
    }

    func resolveExecutable(config: ProviderInstanceConfig) -> ResolvedExecutable? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            guard FileManager.default.isExecutableFile(atPath: explicit) else { return nil }
            let name = (explicit as NSString).lastPathComponent
            return name == "codex-acp" ? .acp(path: explicit) : .appServer(path: explicit)
        }
        if let codexPath = LocalAgentEnvironment.resolve(executable: "codex", searchPaths: searchPathsOverride) {
            return .appServer(path: codexPath)
        }
        if let acpPath = LocalAgentEnvironment.resolve(executable: "codex-acp", searchPaths: searchPathsOverride) {
            return .acp(path: acpPath)
        }
        return nil
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .codex,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonRpcStdio,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        guard let resolved = resolveExecutable(config: config) else {
            return ProviderHealthStatus(
                provider: .codex,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonRpcStdio,
                activeAuthMethod: config.authMethod,
                detail: "Codex CLI (codex or codex-acp) was not found in PATH."
            )
        }

        let codexHome = resolvedCodexHome(config: config)
        let authFile = codexHome.appendingPathComponent("auth.json")
        let hasEnvKey = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["OPENAI_API_KEY"]) != nil
            || ProviderInstanceConfig.nonEmpty(config.environmentOverrides["CODEX_API_KEY"]) != nil
            || ProviderInstanceConfig.nonEmpty(config.apiKey) != nil
            || ProviderInstanceConfig.nonEmpty(LocalAgentEnvironment.environment()["OPENAI_API_KEY"]) != nil
        let isAuth = hasEnvKey || FileManager.default.fileExists(atPath: authFile.path)

        return ProviderHealthStatus(
            provider: .codex,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: isAuth,
            version: nil,
            executablePath: resolved.path,
            transportKind: resolved.transportKind,
            activeAuthMethod: config.authMethod,
            detail: isAuth ? nil : "Run `codex login` or set OPENAI_API_KEY."
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let resolved = resolveExecutable(config: config) else {
            throw ProviderDriverError.notInstalled(.codex, detail: "codex not found")
        }
        ensureCodexDirectories(config: config)
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let env = buildEnvironment(config: config)
        switch resolved {
        case .acp(let acpPath):
            let models = try await ACPTransport.listModels(
                provider: .codex,
                executable: acpPath,
                cwd: workDir,
                environment: env
            )
            return models.map {
                ProviderModelDescriptor(
                    id: $0.id,
                    name: $0.name,
                    provider: .codex,
                    isDefault: $0.isDefault,
                    supportedReasoningEfforts: Self.supportedReasoningEfforts,
                    defaultReasoningEffort: "medium"
                )
            }
        case .appServer(let exePath):
            let cacheURL = resolvedCodexHome(config: config).appendingPathComponent("models_cache.json")
            let models = try await CodexCLIAdapter.listModels(
                executable: exePath,
                cwd: workDir,
                environment: env,
                cacheURL: cacheURL
            )
            return models.map {
                ProviderModelDescriptor(
                    id: $0.id,
                    name: $0.name,
                    provider: .codex,
                    isDefault: $0.isDefault,
                    supportedReasoningEfforts: Self.supportedReasoningEfforts,
                    defaultReasoningEffort: "medium"
                )
            }
        }
    }

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        guard !AppEnvironment.isAppStore else { return [] }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let codexHome = resolvedCodexHome(config: config)
        let realHome = URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)

        var rpcSkills: [ProviderSlashCommandDescriptor] = []
        if let resolved = resolveExecutable(config: config),
           case .appServer(let exePath) = resolved {
            rpcSkills = await probeAppServerSkills(executable: exePath, config: config, cwd: workDir)
        }

        let promptDirs = [codexHome.appendingPathComponent("prompts", isDirectory: true)]
        var skillDirs: [URL] = [
            codexHome.appendingPathComponent("skills", isDirectory: true),
            realHome.appendingPathComponent(".agents/skills", isDirectory: true),
        ]
        if let cwd {
            skillDirs.append(cwd.appendingPathComponent(".codex/skills", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".agents/skills", isDirectory: true))
        }

        let prompts = ProviderRegistry.ProviderCommandDiscovery.scanMarkdownCommands(in: promptDirs)
        let dirSkills = ProviderRegistry.ProviderCommandDiscovery.scanSkillDirectories(skillDirs)
        let builtins: [ProviderSlashCommandDescriptor] = [
            ProviderSlashCommandDescriptor(name: "review", description: "Run code review on current changes"),
            ProviderSlashCommandDescriptor(name: "compact", description: "Summarize conversation to compact context"),
            ProviderSlashCommandDescriptor(name: "plan", description: "Switch to planning / collaboration mode"),
            ProviderSlashCommandDescriptor(name: "clear", description: "Clear the conversation history"),
            ProviderSlashCommandDescriptor(name: "status", description: "Show Codex session and rate-limit status"),
            ProviderSlashCommandDescriptor(name: "diff", description: "Inspect current working tree diff"),
            ProviderSlashCommandDescriptor(name: "mcp", description: "List configured MCP tools and servers"),
        ]
        return ProviderRegistry.ProviderCommandDiscovery.merge([builtins, rpcSkills, prompts, dirSkills])
    }

    private func probeAppServerSkills(
        executable: String,
        config: ProviderInstanceConfig,
        cwd: URL
    ) async -> [ProviderSlashCommandDescriptor] {
        let env = buildEnvironment(config: config)
        var args = Self.appServerArguments()
        args.append(contentsOf: config.customArguments)
        guard let proc = try? InteractiveLineProcess(
            executable: executable,
            arguments: args,
            environment: env,
            workingDirectory: cwd
        ) else {
            return []
        }
        let rpc = JSONRPCConnection(provider: .codex, process: proc)
        defer { Task { await rpc.close() } }
        do {
            _ = try await rpc.request(method: "initialize", params: Self.makeInitializeParams())
            try await rpc.notify(method: "initialized", params: .object([:]))
            let response = try await rpc.request(
                method: "skills/list",
                params: .object(["cwds": .array([.string(cwd.path)])])
            )
            var found: [ProviderSlashCommandDescriptor] = []
            for entry in response["data"]?.arrayValue ?? [] {
                for skill in entry["skills"]?.arrayValue ?? [] {
                    if skill["enabled"]?.boolValue == false { continue }
                    guard let name = skill["name"]?.stringValue, !name.isEmpty else { continue }
                    let desc = skill["description"]?.stringValue ?? ""
                    found.append(ProviderSlashCommandDescriptor(name: name, description: desc, source: .providerCommand))
                }
            }
            return found
        } catch {
            return []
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
            throw ProviderDriverError.notInstalled(.codex, detail: "codex not found")
        }
        ensureCodexDirectories(config: config)
        let env = buildEnvironment(config: config)
        switch resolved {
        case .acp(let acpPath):
            let acpSession = GenericACPSession(
                provider: .codex,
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
        case .appServer(let exePath):
            var args = Self.appServerArguments()
            args.append(contentsOf: config.customArguments)
            let session = CodexSession(
                executable: exePath,
                arguments: args,
                environment: env,
                cwd: cwd,
                initialRuntimeMode: runtimeMode,
                initialModelSelection: modelSelection
            )
            do {
                try await session.connect(resumeSessionID: resumeSessionID)
                return session
            } catch {
                await session.close()
                throw error
            }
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
        switch try await forkThreadSession(
            config: config,
            cwd: cwd,
            sourceSessionID: sourceSessionID,
            boundaryTurnID: boundaryTurnID,
            boundaryAssistantMessageID: boundaryAssistantMessageID,
            nextUserMessageID: nextUserMessageID,
            isForkingFromEarlierTurn: false,
            turnsAfterBoundaryCount: 0,
            isSourceRunning: false,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        ) {
        case .session(let session):
            return session
        case .deferredResumeFork, .unsupported:
            return nil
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
        ensureCodexDirectories(config: config)
        let env = buildEnvironment(config: config)
        switch resolved {
        case .acp(let acpPath):
            guard !isForkingFromEarlierTurn, !isSourceRunning else {
                return .unsupported
            }
            let acpSession = GenericACPSession(
                provider: .codex,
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
        case .appServer(let exePath):
            let normalizedLastTurnID = TurnHandoverInfo.normalizedNonEmpty(boundaryTurnID)
            let normalizedBeforeTurnID = TurnHandoverInfo.normalizedNonEmpty(nextUserMessageID)
            if isForkingFromEarlierTurn && normalizedLastTurnID == nil {
                if turnsAfterBoundaryCount > 0 {
                    guard normalizedBeforeTurnID != nil else {
                        return .unsupported
                    }
                } else if TurnHandoverInfo.normalizedNonEmpty(boundaryAssistantMessageID) != nil {
                    return .unsupported
                }
            }
            var args = Self.appServerArguments()
            args.append(contentsOf: config.customArguments)
            let session = CodexSession(
                executable: exePath,
                arguments: args,
                environment: env,
                cwd: cwd,
                initialRuntimeMode: runtimeMode,
                initialModelSelection: modelSelection
            )
            do {
                try await session.connectFork(
                    sourceSessionID: sourceSessionID,
                    lastTurnID: normalizedLastTurnID,
                    beforeTurnID: (isForkingFromEarlierTurn && normalizedLastTurnID == nil) ? normalizedBeforeTurnID : nil,
                    rollbackTurnCount: 0
                )
                return .session(session)
            } catch {
                await session.close()
                throw error
            }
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
              case .appServer(let exePath) = resolved else {
            return .unsupported
        }
        ensureCodexDirectories(config: config)
        let env = buildEnvironment(config: config)
        var args = Self.appServerArguments()
        args.append(contentsOf: config.customArguments)
        let tempSession = CodexSession(
            executable: exePath,
            arguments: args,
            environment: env,
            cwd: cwd,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection
        )
        let outcome = await tempSession.performRollback(
            sessionID: sessionID,
            beforeTurnID: beforeTurnID,
            keptTurnCount: keptTurnCount,
            totalTurnCount: totalTurnCount
        )
        await tempSession.close()
        return outcome
    }

    func deleteSession(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {
        guard !AppEnvironment.isAppStore else { return }
        var seen = Set<String>()
        let allIDs = ([sessionID] + childSessionIDs).compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("/"),
                  !trimmed.contains("\\"),
                  !trimmed.contains(".."),
                  seen.insert(trimmed).inserted else {
                return nil
            }
            return trimmed
        }
        guard !allIDs.isEmpty else { return }

        let codexHome = resolvedCodexHome(config: config)
        let executablePath: String? = {
            if case .appServer(let path) = resolveExecutable(config: config) {
                return path
            }
            return nil
        }()
        let environment = buildEnvironment(config: config)

        await Task.detached(priority: .utility) {
            if let executablePath {
                for id in allIDs where UUID(uuidString: id) != nil {
                    Self.runCodexForceDeleteCLI(executablePath: executablePath, sessionID: id, environment: environment)
                }
            }
            Self.deleteSessionRolloutFiles(in: codexHome, sessionIDs: allIDs)
        }.value
    }

    private static func runCodexForceDeleteCLI(
        executablePath: String,
        sessionID: String,
        environment: [String: String]
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["delete", "--force", sessionID]
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return
        }
        let deadline = Date().addingTimeInterval(15)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
        }
    }

    /// Removes matching rollout files under `<CODEX_HOME>/sessions/YYYY/MM/DD/` and `<CODEX_HOME>/archived_sessions/`.
    static func deleteSessionRolloutFiles(in codexHome: URL, sessionIDs: [String]) {
        let fm = FileManager.default
        let validIDs = sessionIDs.filter { id in
            !id.isEmpty && !id.contains("/") && !id.contains("\\") && !id.contains("..")
        }
        guard !validIDs.isEmpty else { return }

        func matchesAnySession(_ fileName: String) -> Bool {
            for id in validIDs {
                if fileName == "\(id).jsonl"
                    || fileName == "\(id).jsonl.zst"
                    || fileName.hasSuffix("-\(id).jsonl")
                    || fileName.hasSuffix("-\(id).jsonl.zst") {
                    return true
                }
            }
            return false
        }

        // 1. `<CODEX_HOME>/archived_sessions/*` (flat)
        let archivedDir = codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: archivedDir, includingPropertiesForKeys: nil) {
            for item in items where matchesAnySession(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }
        }

        // 2. `<CODEX_HOME>/sessions/` (either flat or YYYY/MM/DD nested — bounded depth <= 4)
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        func walkBounded(_ dir: URL, remainingDepth: Int) {
            guard remainingDepth >= 0,
                  let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                  ) else {
                return
            }
            for entry in entries {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    walkBounded(entry, remainingDepth: remainingDepth - 1)
                } else if matchesAnySession(entry.lastPathComponent) {
                    try? fm.removeItem(at: entry)
                }
            }
        }
        walkBounded(sessionsDir, remainingDepth: 4)
    }

    func resolvedCodexHome(config: ProviderInstanceConfig) -> URL {
        if let envHome = ProviderInstanceConfig.expandTildePath(config.environmentOverrides["CODEX_HOME"]) {
            return URL(fileURLWithPath: envHome, isDirectory: true)
        }
        if let shadowHome = ProviderInstanceConfig.expandTildePath(config.shadowHomePath) {
            return URL(fileURLWithPath: shadowHome, isDirectory: true)
        }
        if let custom = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent(".codex"), isDirectory: true)
    }

    func ensureCodexDirectories(config: ProviderInstanceConfig) {
        let fm = FileManager.default
        if let shadowHome = ProviderInstanceConfig.expandTildePath(config.shadowHomePath) {
            try? fm.createDirectory(atPath: shadowHome, withIntermediateDirectories: true)
            if let isolated = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) {
                try? fm.createDirectory(atPath: isolated, withIntermediateDirectories: true)
            }
        } else if let isolated = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) {
            try? fm.createDirectory(atPath: isolated, withIntermediateDirectories: true)
        }
    }

    func buildEnvironment(config: ProviderInstanceConfig) -> [String: String] {
        var env = LocalAgentEnvironment.environment()
        if let shadowHome = ProviderInstanceConfig.expandTildePath(config.shadowHomePath) {
            env["CODEX_HOME"] = shadowHome
        } else if let isolated = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath) {
            env["CODEX_HOME"] = isolated
        }
        if let apiKey = ProviderInstanceConfig.nonEmpty(config.apiKey) {
            env["OPENAI_API_KEY"] = apiKey
        }
        for (k, v) in config.environmentOverrides {
            if k == "CODEX_HOME", let expanded = ProviderInstanceConfig.expandTildePath(v) {
                env[k] = expanded
            } else {
                env[k] = v
            }
        }
        return env
    }

    // MARK: Pure Codex App-Server Frame Builders & Decoders (Unit-Testable)

    static func appServerArguments() -> [String] {
        ["app-server", "-c", "thread_unload_delay_secs=0"]
    }

    static func makeInitializeParams() -> JSONValue {
        .object([
            "capabilities": .object([
                "experimentalApi": .bool(true),
            ]),
            "clientInfo": .object([
                "name": .string(ACPTransport.clientName),
                "version": .string(ACPTransport.clientVersion),
            ]),
        ])
    }

    static func makeThreadStartParams(
        cwd: URL,
        model: String?,
        runtimeMode: RuntimeMode
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "cwd": .string(cwd.path),
            "approvalPolicy": .string(approvalPolicy(for: runtimeMode)),
            "sandbox": .string(sandboxMode(for: runtimeMode)),
        ]
        if let model, !model.isEmpty {
            params["model"] = .string(model)
        }
        return .object(params)
    }

    static func makeThreadForkParams(
        sourceThreadID: String,
        cwd: URL,
        model: String?,
        runtimeMode: RuntimeMode,
        lastTurnID: String?
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "threadId": .string(sourceThreadID),
            "cwd": .string(cwd.path),
            "approvalPolicy": .string(approvalPolicy(for: runtimeMode)),
            "sandbox": .string(sandboxMode(for: runtimeMode)),
            "excludeTurns": .bool(true),
        ]
        if let model, !model.isEmpty {
            params["model"] = .string(model)
        }
        if let lastTurnID = lastTurnID?.trimmingCharacters(in: .whitespacesAndNewlines), !lastTurnID.isEmpty {
            params["lastTurnId"] = .string(lastTurnID)
        }
        return .object(params)
    }

    static func makeTurnStartParams(
        threadID: String,
        prompt: String,
        attachments: [ChatAttachment] = [],
        cwd: URL,
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) -> JSONValue {
        let items = ImageReferenceCodec.buildInterleavedPromptItems(prompt: prompt, attachments: attachments)
        var inputItems: [JSONValue] = []
        inputItems.reserveCapacity(items.count)
        for item in items {
            switch item {
            case .text(let chunk):
                inputItems.append(.object(["type": .string("text"), "text": .string(chunk)]))
            case .attachment(let att):
                switch att.kind {
                case .pastedText:
                    if let inline = att.inlineText, !inline.isEmpty {
                        inputItems.append(.object(["type": .string("text"), "text": .string("[\(att.name)]\n\(inline)")]))
                    }
                case .file, .repoPath:
                    if let path = att.path {
                        inputItems.append(.object(["type": .string("text"), "text": .string("@\(path)")]))
                    }
                case .image:
                    if let path = att.path {
                        inputItems.append(.object(["type": .string("localImage"), "path": .string(path)]))
                    }
                }
            }
        }

        var params: [String: JSONValue] = [
            "threadId": .string(threadID),
            "input": .array(inputItems),
            "cwd": .string(cwd.path),
            "approvalPolicy": .string(approvalPolicy(for: runtimeMode)),
            "sandboxPolicy": .object(["type": .string(sandboxPolicyType(for: runtimeMode))]),
            "summary": .string("auto"),
        ]
        if let model = modelSelection?.modelID, !model.isEmpty {
            params["model"] = .string(model)
        }
        let effort = normalizedReasoningEffort(modelSelection?.reasoningEffort)
        if let effort {
            params["effort"] = .string(effort)
        }
        var collabSettings: [String: JSONValue] = [:]
        if let model = modelSelection?.modelID, !model.isEmpty {
            collabSettings["model"] = .string(model)
        }
        if let effort {
            collabSettings["reasoning_effort"] = .string(effort)
        }
        params["collaborationMode"] = .object([
            "mode": .string(interactionMode == .plan ? "plan" : "default"),
            "settings": .object(collabSettings),
        ])
        return .object(params)
    }

    static func makeTurnSteerParams(threadID: String, prompt: String, expectedTurnID: String? = nil) -> JSONValue {
        var params: [String: JSONValue] = [
            "threadId": .string(threadID),
            "input": .array([.object(["type": .string("text"), "text": .string(prompt)])]),
        ]
        if let expectedTurnID, !expectedTurnID.isEmpty {
            params["expectedTurnId"] = .string(expectedTurnID)
        }
        return .object(params)
    }

    static func makeTurnInterruptParams(threadID: String, turnID: String?) -> JSONValue {
        var params: [String: JSONValue] = ["threadId": .string(threadID)]
        if let turnID, !turnID.isEmpty {
            params["turnId"] = .string(turnID)
        }
        return .object(params)
    }

    static func normalizedReasoningEffort(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              supportedReasoningEfforts.contains(trimmed) else {
            return nil
        }
        return trimmed
    }

    static func approvalPolicy(for runtimeMode: RuntimeMode) -> String {
        switch runtimeMode {
        case .disabled, .readOnly, .autoAcceptEdits, .fullAccess:
            return "never"
        case .approvalRequired:
            return "on-request"
        }
    }

    static func sandboxMode(for runtimeMode: RuntimeMode) -> String {
        switch runtimeMode {
        case .disabled, .readOnly:
            return "read-only"
        case .approvalRequired, .autoAcceptEdits:
            return "workspace-write"
        case .fullAccess:
            return "danger-full-access"
        }
    }

    static func sandboxPolicyType(for runtimeMode: RuntimeMode) -> String {
        switch runtimeMode {
        case .disabled, .readOnly:
            return "readOnly"
        case .approvalRequired, .autoAcceptEdits:
            return "workspaceWrite"
        case .fullAccess:
            return "dangerFullAccess"
        }
    }

    static func parseNotification(method: String, params: JSONValue?) -> [ProviderStreamDelta] {
        switch method {
        case "item/agentMessage/delta":
            if let delta = params?["delta"]?.stringValue {
                return [.messageDelta(delta)]
            }
            return []
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            if let delta = params?["delta"]?.stringValue {
                return [.thinkingDelta(delta)]
            }
            return []
        case "item/plan/delta":
            if let delta = params?["delta"]?.stringValue {
                return [.messageDelta(delta)]
            }
            return []
        case "item/commandExecution/outputDelta":
            if let itemID = params?["itemId"]?.stringValue,
               let delta = params?["delta"]?.stringValue {
                return [.toolCallUpdated(id: itemID, title: nil, status: .inputAvailable, input: nil, output: delta)]
            }
            return []
        case "item/started", "item/completed":
            guard let item = params?["item"],
                  let itemType = item["type"]?.stringValue else {
                return []
            }
            let itemID = item["id"]?.stringValue ?? "codex-\(UUID().uuidString)"
            let isCompleted = method == "item/completed"
            switch itemType {
            case "commandExecution":
                let formatted = CommandToolFormatter.format(rawTitle: "", rawKind: "execute", rawInput: item)
                let cmd = formatted.input ?? item["command"]?.stringValue ?? "shell"
                let title = formatted.title.isEmpty ? cmd : formatted.title
                let exitCode = item["exitCode"]?.intValue
                let output = item["aggregatedOutput"]?.compactText()
                if isCompleted {
                    let status: ToolCallStatus = (exitCode ?? 0) == 0 ? .outputAvailable : .outputError
                    return [.toolCallUpdated(id: itemID, title: title, status: status, input: cmd, output: output)]
                }
                return [.toolCallStarted(id: itemID, title: title, kind: "execute", input: cmd, segmentKey: "execute")]
            case "fileChange":
                let input = item["changes"]?.compactText(maxChars: 65_536)
                if isCompleted {
                    let status: ToolCallStatus = item["status"]?.stringValue == "declined" ? .outputDenied : .outputAvailable
                    return [.toolCallUpdated(id: itemID, title: "File changes", status: status, input: input, output: nil)]
                }
                return [.toolCallStarted(id: itemID, title: "File changes", kind: "edit", input: input, segmentKey: "edit")]
            case "mcpToolCall":
                let title = item["tool"]?.stringValue ?? item["server"]?.stringValue ?? "mcp"
                let args = item["arguments"]
                let isEdit = SessionFileAttribution.isEditTool(kind: nil, title: title)
                    || SessionFileAttribution.looksLikeEditInput(args)
                let input = args?.compactText(maxChars: isEdit ? 65_536 : 4000)
                let output = (item["result"] ?? item["error"])?.compactText()
                if isCompleted {
                    let status: ToolCallStatus = item["error"] != nil ? .outputError : .outputAvailable
                    return [.toolCallUpdated(id: itemID, title: title, status: status, input: input, output: output)]
                }
                return [.toolCallStarted(id: itemID, title: title, kind: "mcp", input: input, segmentKey: "mcp")]
            case "reasoning":
                guard isCompleted else { return [] }
                let text = item["summary"]?.compactText()
                    ?? item["content"]?.compactText()
                    ?? item["text"]?.stringValue
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return [.thinkingDelta(text), .thinkingFinished(durationSeconds: 0)]
                }
                return [.thinkingFinished(durationSeconds: 0)]
            case "collabAgentToolCall":
                return parseCollabAgentToolCall(item: item, itemID: itemID, isCompleted: isCompleted)
            default:
                return []
            }
        case "thread/tokenUsage/updated":
            let tokenUsage = params?["tokenUsage"]
            let usageObj = tokenUsage?["total"] ?? tokenUsage?["last"]
            let usage = MessageTraceUsage(
                inputTokens: usageObj?["inputTokens"]?.intValue,
                outputTokens: usageObj?["outputTokens"]?.intValue,
                cachedInputTokens: usageObj?["cachedInputTokens"]?.intValue,
                reasoningTokens: usageObj?["reasoningOutputTokens"]?.intValue,
                totalTokens: usageObj?["totalTokens"]?.intValue,
                contextWindowTokens: tokenUsage?["modelContextWindow"]?.intValue ?? tokenUsage?["size"]?.intValue,
                usedContextTokens: tokenUsage?["used"]?.intValue ?? usageObj?["used"]?.intValue,
                inputIncludesCachedTokens: true
            )
            return [.usageUpdated(usage)]
        case "turn/completed":
            let status = params?["turn"]?["status"]?.stringValue
            if status == "failed" {
                let errMsg = params?["turn"]?["error"]?["message"]?.stringValue ?? "Turn failed"
                return [.turnFailed(errMsg)]
            }
            return [.turnCompleted(stopReason: status)]
        default:
            return []
        }
    }

    private static func parseCollabAgentToolCall(
        item: JSONValue,
        itemID: String,
        isCompleted: Bool
    ) -> [ProviderStreamDelta] {
        let toolName = item["tool"]?.stringValue ?? "spawnAgent"
        let prompt = item["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = item["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let receivers = (item["receiverThreadIds"]?.arrayValue ?? []).compactMap(\.stringValue)
        let agentsStates = item["agentsStates"]?.objectValue ?? [:]
        let rawCallStatus = item["status"]?.stringValue?.lowercased() ?? ""

        func mapStatus(_ stateStr: String?) -> AgentSubagentStatus {
            switch stateStr?.lowercased() ?? "" {
            case "pendinginit", "pending_init", "pending": return .pending
            case "running", "inprogress", "in_progress": return .running
            case "completed", "done": return .completed
            case "errored", "failed", "error": return .failed
            case "shutdown", "notfound", "not_found", "cancelled", "canceled": return .cancelled
            default:
                if rawCallStatus == "failed" { return .failed }
                if toolName == "spawnAgent" { return .running }
                if isCompleted || rawCallStatus == "completed" { return .completed }
                return .running
            }
        }

        let targetIDs: [String] = !receivers.isEmpty ? receivers : (agentsStates.isEmpty ? [itemID] : Array(agentsStates.keys.sorted()))
        var deltas: [ProviderStreamDelta] = []
        for (index, receiverID) in targetIDs.enumerated() {
            let stateObj = agentsStates[receiverID]
            let status = mapStatus(stateObj?["status"]?.stringValue)
            let resultMsg = stateObj?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = AgentThreadRecord.resolvedSubagentFallbackTitle(
                title: nil,
                role: toolName == "spawnAgent" ? nil : toolName,
                prompt: prompt,
                agentType: "codex-collab",
                ordinal: index + 1
            ).title
            deltas.append(.subagentUpdated(SubagentUpdatePayload(
                subagentID: receiverID,
                parentToolCallID: itemID,
                childSessionID: receiverID == itemID ? nil : receiverID,
                title: resolvedTitle,
                role: toolName,
                agentType: "codex-collab",
                modelID: model,
                status: status,
                prompt: prompt,
                resultText: status == .failed ? nil : resultMsg,
                errorMessage: status == .failed ? resultMsg : nil
            )))
        }
        return deltas
    }

    static func approvalDecisionString(_ decision: RuntimeRequestDecision) -> String {
        switch decision {
        case .allowOnce, .submitAnswers: return "accept"
        case .allowAlways: return "acceptForSession"
        case .denyOnce, .denyAlways: return "decline"
        case .cancel: return "cancel"
        }
    }
}

// MARK: - Codex Session

final class CodexSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .codex
    var sessionID: String { sessionIDBox.get() }

    private let sessionIDBox = LockedSessionIDBox()
    private let stateActor: CodexSessionActor

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?
    ) {
        self.stateActor = CodexSessionActor(
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            runtimeMode: initialRuntimeMode,
            modelSelection: initialModelSelection
        )
    }

    func connect(resumeSessionID: String?) async throws {
        let sid = try await stateActor.connect(resumeSessionID: resumeSessionID)
        sessionIDBox.set(sid)
    }

    func connectFork(
        sourceSessionID: String,
        lastTurnID: String?,
        beforeTurnID: String? = nil,
        rollbackTurnCount: Int = 0
    ) async throws {
        let sid = try await stateActor.connectFork(
            sourceSessionID: sourceSessionID,
            lastTurnID: lastTurnID,
            beforeTurnID: beforeTurnID,
            rollbackTurnCount: rollbackTurnCount
        )
        sessionIDBox.set(sid)
    }

    func performRollback(
        sessionID: String,
        beforeTurnID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int
    ) async -> ProviderNativeRollbackOutcome {
        await stateActor.performRollback(
            sessionID: sessionID,
            beforeTurnID: beforeTurnID,
            keptTurnCount: keptTurnCount,
            totalTurnCount: totalTurnCount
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
        try await stateActor.interrupt()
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

private actor CodexSessionActor {
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private var threadID: String?
    private var activeTurnID: String?
    private var rpc: JSONRPCConnection?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var turnGate = ProviderTurnCompletionGate<String?>()
    private var pendingReplies = ProviderPendingReplyStore()
    private var thinkingTimer = ProviderThinkingTimer()
    private var streamedReasoningItemIDs: Set<String> = []

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
    }

    func connect(resumeSessionID: String?) async throws -> String {
        let conn = try await startRPCConnection()
        do {
            let resolvedThreadID: String
            if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
                let resumed = try await conn.request(
                    method: "thread/resume",
                    params: .object(["threadId": .string(resume)])
                )
                resolvedThreadID = resumed["thread"]?["id"]?.stringValue ?? resume
            } else {
                let started = try await conn.request(
                    method: "thread/start",
                    params: CodexDriver.makeThreadStartParams(
                        cwd: cwd,
                        model: modelSelection?.modelID,
                        runtimeMode: runtimeMode
                    )
                )
                guard let tid = started["thread"]?["id"]?.stringValue, !tid.isEmpty else {
                    throw ProviderDriverError.protocolError(.codex, detail: "thread/start returned no thread.id")
                }
                resolvedThreadID = tid
            }
            self.threadID = resolvedThreadID
            return resolvedThreadID
        } catch {
            await close()
            throw error
        }
    }

    func connectFork(
        sourceSessionID: String,
        lastTurnID: String?,
        beforeTurnID: String? = nil,
        rollbackTurnCount: Int = 0
    ) async throws -> String {
        let conn = try await startRPCConnection()
        var createdForkThreadID: String?
        do {
            let forkParams = CodexDriver.makeThreadForkParams(
                sourceThreadID: sourceSessionID,
                cwd: cwd,
                model: modelSelection?.modelID,
                runtimeMode: runtimeMode,
                lastTurnID: lastTurnID
            )
            let forked: JSONValue
            do {
                forked = try await conn.request(method: "thread/fork", params: forkParams)
            } catch {
                let lower = error.localizedDescription.lowercased()
                if lower.contains("archived") || lower.contains("codex unarchive") {
                    _ = try? await conn.request(
                        method: "thread/unarchive",
                        params: .object(["threadId": .string(sourceSessionID)])
                    )
                    forked = try await conn.request(method: "thread/fork", params: forkParams)
                } else {
                    throw error
                }
            }
            guard let tid = forked["thread"]?["id"]?.stringValue, !tid.isEmpty else {
                throw ProviderDriverError.protocolError(.codex, detail: "thread/fork returned no thread.id")
            }
            guard tid != sourceSessionID else {
                throw ProviderDriverError.protocolError(.codex, detail: "thread/fork returned source thread.id instead of a distinct thread")
            }
            createdForkThreadID = tid
            let normalizedBeforeTurnID = TurnHandoverInfo.normalizedNonEmpty(beforeTurnID)
            if normalizedBeforeTurnID != nil || rollbackTurnCount > 0 {
                let readResp = try await conn.request(
                    method: "thread/read",
                    params: .object(["threadId": .string(tid), "includeTurns": .bool(false)])
                )
                let historyMode = readResp["thread"]?["historyMode"]?.stringValue
                    ?? readResp["historyMode"]?.stringValue
                guard historyMode == nil || historyMode == "paginated" else {
                    throw ProviderDriverError.protocolError(
                        .codex,
                        detail: "Cannot revert forked Codex thread at boundary without paginated historyMode"
                    )
                }
                let targetTurnID: String
                if let normalizedBeforeTurnID {
                    targetTurnID = normalizedBeforeTurnID
                } else {
                    guard rollbackTurnCount <= 100 else {
                        throw ProviderDriverError.protocolError(
                            .codex,
                            detail: "Forked Codex thread rollback count exceeds pagination limit"
                        )
                    }
                    let listResp = try await conn.request(
                        method: "thread/turns/list",
                        params: .object([
                            "threadId": .string(tid),
                            "sortDirection": .string("desc"),
                            "itemsView": .string("summary"),
                            "limit": .int(min(100, max(rollbackTurnCount + 2, 20))),
                        ])
                    )
                    guard let turns = listResp["data"]?.arrayValue,
                          turns.count >= rollbackTurnCount,
                          let resolvedTurnID = turns[rollbackTurnCount - 1]["id"]?.stringValue,
                          !resolvedTurnID.isEmpty else {
                        throw ProviderDriverError.protocolError(
                            .codex,
                            detail: "Forked Codex thread missing boundary turn for revert fallback"
                        )
                    }
                    targetTurnID = resolvedTurnID
                }
                _ = try await conn.request(
                    method: "thread/revert",
                    params: .object([
                        "threadId": .string(tid),
                        "beforeTurnId": .string(targetTurnID),
                    ])
                )
            }
            self.threadID = tid
            return tid
        } catch {
            if let orphanID = createdForkThreadID {
                _ = try? await conn.request(
                    method: "thread/archive",
                    params: .object(["threadId": .string(orphanID)])
                )
            }
            await close()
            throw error
        }
    }

    func performRollback(
        sessionID: String,
        beforeTurnID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int
    ) async -> ProviderNativeRollbackOutcome {
        do {
            let conn = try await startRPCConnection()
            let readResp = try await conn.request(
                method: "thread/read",
                params: .object(["threadId": .string(sessionID), "includeTurns": .bool(false)])
            )
            let historyMode = readResp["thread"]?["historyMode"]?.stringValue
                ?? readResp["historyMode"]?.stringValue
            guard historyMode == nil || historyMode == "paginated" else {
                return .unsupported
            }
            let statusType = readResp["thread"]?["status"]?["type"]?.stringValue
            if statusType == "notLoaded" {
                _ = try await conn.request(
                    method: "thread/resume",
                    params: .object(["threadId": .string(sessionID)])
                )
            }

            var resolvedBeforeTurnID = beforeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if resolvedBeforeTurnID?.isEmpty != false {
                let turnsToDrop = max(1, totalTurnCount - keptTurnCount)
                let listResp = try await conn.request(
                    method: "thread/turns/list",
                    params: .object([
                        "threadId": .string(sessionID),
                        "sortDirection": .string("desc"),
                        "itemsView": .string("summary"),
                        "limit": .int(min(100, max(turnsToDrop + 2, 20))),
                    ])
                )
                if let turns = listResp["data"]?.arrayValue, turns.count >= turnsToDrop {
                    resolvedBeforeTurnID = turns[turnsToDrop - 1]["id"]?.stringValue
                }
            }

            guard let targetTurnID = resolvedBeforeTurnID, !targetTurnID.isEmpty else {
                return .unsupported
            }
            _ = try await conn.request(
                method: "thread/revert",
                params: .object([
                    "threadId": .string(sessionID),
                    "beforeTurnId": .string(targetTurnID),
                ])
            )
            return .succeeded(updatedSessionID: sessionID)
        } catch {
            return .unsupported
        }
    }

    private func startRPCConnection() async throws -> JSONRPCConnection {
        let process = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        let conn = JSONRPCConnection(provider: .codex, process: process)
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] detail in
                Task { await self?.handleDisconnect(detail: detail) }
            }
        )
        self.rpc = conn
        do {
            _ = try await conn.request(method: "initialize", params: CodexDriver.makeInitializeParams())
            try await conn.notify(method: "initialized", params: .object([:]))
            return conn
        } catch {
            await close()
            throw error
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        guard let rpc, let threadID else {
            throw ProviderDriverError.sessionNotStarted(.codex)
        }
        self.runtimeMode = runtimeMode
        if let modelSelection {
            self.modelSelection = modelSelection
        }
        self.activeDeltaHandler = onDelta
        self.thinkingTimer.reset()
        onDelta(.sessionStarted(sessionID: threadID, metadata: [:]))

        // Arm the turn completion gate BEFORE `turn/start` so an early `turn/completed` or `turn/failed`
        // notification arriving before `withCheckedThrowingContinuation` is buffered rather than lost.
        turnGate.beginTurn()
        defer {
            drainPendingReplies()
            turnGate.reset()
            self.activeTurnID = nil
        }

        let startParams = CodexDriver.makeTurnStartParams(
            threadID: threadID,
            prompt: prompt,
            attachments: attachments,
            cwd: cwd,
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            modelSelection: self.modelSelection
        )
        let started = try await rpc.request(method: "turn/start", params: startParams)
        if let turnID = started["turn"]?["id"]?.stringValue {
            self.activeTurnID = turnID
            onDelta(.turnCursor(turnID: turnID, assistantMessageID: nil))
        }

        try Task.checkCancellation()
        let stopReason = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String?, Error>) in
                self.turnGate.register(cont)
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelActiveTurn()
            }
        }
        thinkingTimer.finishIfNeeded(onDelta: onDelta)
        onDelta(.turnCompleted(stopReason: stopReason))
    }

    private func cancelActiveTurn() async {
        drainPendingReplies()
        turnGate.cancel()
        try? await interrupt()
    }

    func steer(_ prompt: String) async throws {
        guard let rpc, let threadID else {
            throw ProviderDriverError.sessionNotStarted(.codex)
        }
        _ = try await rpc.request(
            method: "turn/steer",
            params: CodexDriver.makeTurnSteerParams(
                threadID: threadID,
                prompt: prompt,
                expectedTurnID: activeTurnID
            )
        )
    }

    func interrupt() async throws {
        guard let rpc, let threadID else { return }
        _ = try? await rpc.request(
            method: "turn/interrupt",
            params: CodexDriver.makeTurnInterruptParams(threadID: threadID, turnID: activeTurnID)
        )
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

    func close() async {
        drainPendingReplies()
        turnGate.reset()
        await rpc?.close()
        self.rpc = nil
    }

    private func drainPendingReplies() {
        pendingReplies.drainAll()
    }

    private func handleDisconnect(detail: String) {
        drainPendingReplies()
        turnGate.complete(.failure(ProviderDriverError.transportClosed(.codex, detail)))
    }

    private func handleNotification(method: String, params: JSONValue?) {
        if method == "turn/started" {
            if let tid = params?["turn"]?["id"]?.stringValue {
                activeTurnID = tid
                activeDeltaHandler?(.turnCursor(turnID: tid, assistantMessageID: nil))
            }
            streamedReasoningItemIDs.removeAll()
            return
        }
        if method == "item/reasoning/summaryTextDelta" || method == "item/reasoning/textDelta",
           let itemID = params?["itemId"]?.stringValue, !itemID.isEmpty {
            streamedReasoningItemIDs.insert(itemID)
        }
        if method == "item/completed",
           let item = params?["item"],
           item["type"]?.stringValue == "reasoning",
           let itemID = item["id"]?.stringValue,
           streamedReasoningItemIDs.contains(itemID) {
            thinkingTimer.finishIfNeeded(onDelta: activeDeltaHandler)
            return
        }
        let deltas = CodexDriver.parseNotification(method: method, params: params)
        for delta in deltas {
            switch delta {
            case .thinkingDelta:
                thinkingTimer.noteThinkingDelta()
                activeDeltaHandler?(delta)
            case .thinkingFinished:
                thinkingTimer.finishIfNeeded(onDelta: activeDeltaHandler)
            case .messageDelta, .toolCallStarted:
                thinkingTimer.finishIfNeeded(onDelta: activeDeltaHandler)
                activeDeltaHandler?(delta)
            case .turnCompleted(let reason):
                turnGate.complete(.success(reason))
            case .turnFailed(let message):
                turnGate.complete(.failure(ProviderDriverError.protocolError(.codex, detail: message)))
            default:
                activeDeltaHandler?(delta)
            }
        }
    }

    private func handleServerRequest(id: JSONValue, method: String, params: JSONValue?) async -> JSONValue? {
        switch method {
        case "item/commandExecution/requestApproval":
            let reqID = params?["itemId"]?.stringValue ?? "codex-cmd-\(UUID().uuidString)"
            let cmd = params?["command"]?.stringValue
            let reason = params?["reason"]?.stringValue
            let decision = await requestPermissionDecision(
                requestID: reqID,
                title: cmd ?? "Run command",
                kind: "execute",
                detail: reason,
                rawCommand: cmd,
                targetPaths: params?["cwd"]?.stringValue.map { [$0] } ?? []
            )
            return .object(["decision": .string(CodexDriver.approvalDecisionString(decision))])

        case "item/fileChange/requestApproval":
            let reqID = params?["itemId"]?.stringValue ?? "codex-edit-\(UUID().uuidString)"
            let reason = params?["reason"]?.stringValue
            let grantRoot = params?["grantRoot"]?.stringValue
            let decision = await requestPermissionDecision(
                requestID: reqID,
                title: "Apply file changes",
                kind: "edit",
                detail: reason,
                rawCommand: nil,
                targetPaths: grantRoot.map { [$0] } ?? []
            )
            return .object(["decision": .string(CodexDriver.approvalDecisionString(decision))])

        case "item/permissions/requestApproval":
            let reqID = params?["itemId"]?.stringValue ?? "codex-perm-\(UUID().uuidString)"
            let decision = await requestPermissionDecision(
                requestID: reqID,
                title: params?["reason"]?.stringValue ?? "Grant additional permissions",
                kind: "permissions",
                detail: params?["permissions"]?.compactText(),
                rawCommand: nil,
                targetPaths: []
            )
            if decision == .allowOnce || decision == .allowAlways {
                return .object([
                    "permissions": params?["permissions"] ?? .object([:]),
                    "scope": .string(decision == .allowAlways ? "session" : "turn"),
                ])
            }
            return .object(["permissions": .object([:]), "scope": .string("turn")])

        case "item/tool/requestUserInput":
            let reqID = params?["itemId"]?.stringValue ?? "codex-input-\(UUID().uuidString)"
            let rawQuestions = params?["questions"]?.arrayValue ?? []
            let questions: [UserInputQuestion] = rawQuestions.compactMap { q in
                guard let qid = q["id"]?.stringValue,
                      let text = q["question"]?.stringValue else { return nil }
                let opts = (q["options"]?.arrayValue ?? []).compactMap { o -> UserInputQuestion.Option? in
                    guard let label = o["label"]?.stringValue else { return nil }
                    return UserInputQuestion.Option(id: label, label: label, description: o["description"]?.stringValue)
                }
                return UserInputQuestion(
                    id: qid,
                    header: q["header"]?.stringValue,
                    question: text,
                    isMultiSelect: q["isMultiSelect"]?.boolValue ?? false,
                    isSecret: q["isSecret"]?.boolValue ?? false,
                    options: opts
                )
            }
            activeDeltaHandler?(.userInputRequested(id: reqID, title: "Input requested", questions: questions))
            let answers: [String: [String]] = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerUserInput(id: reqID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: reqID)
                }
            }
            let encodedAnswers: [String: JSONValue] = answers.mapValues { list in
                .object(["answers": .array(list.map { .string($0) })])
            }
            return .object(["answers": .object(encodedAnswers)])

        default:
            return nil
        }
    }

    private func requestPermissionDecision(
        requestID: String,
        title: String,
        kind: String,
        detail: String?,
        rawCommand: String?,
        targetPaths: [String]
    ) async -> RuntimeRequestDecision {
        switch runtimeMode {
        case .fullAccess:
            return .allowAlways
        case .disabled:
            return .denyOnce
        case .readOnly:
            if kind == "execute", let rawCommand {
                switch ACPTransport.evaluateReadOnlyShellCommand(rawCommand, repoRoot: cwd) {
                case .success:
                    return .allowOnce
                case .failure(let rejection):
                    activeDeltaHandler?(.toolCallUpdated(
                        id: requestID,
                        title: title,
                        status: .permissionDenied,
                        input: detail ?? rawCommand,
                        output: "Read-only policy rejected (\(title)): \(rejection.reason)"
                    ))
                    activeDeltaHandler?(.statusNote("Read-only policy rejected (\(title)): \(rejection.reason)"))
                    return .denyOnce
                }
            }
            activeDeltaHandler?(.toolCallUpdated(
                id: requestID,
                title: title,
                status: .permissionDenied,
                input: detail,
                output: "Read-only policy rejected (\(title)): tool kind '\(kind)' is not permitted in read-only mode"
            ))
            activeDeltaHandler?(.statusNote("Read-only policy rejected (\(title)): tool kind '\(kind)' is not permitted in read-only mode"))
            return .denyOnce
        case .autoAcceptEdits where kind == "edit":
            return .allowOnce
        case .autoAcceptEdits, .approvalRequired:
            activeDeltaHandler?(.permissionRequested(
                id: requestID,
                title: title,
                kind: kind,
                detail: detail,
                rawCommand: rawCommand,
                targetPaths: targetPaths
            ))
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerPermission(id: requestID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: requestID)
                }
            }
        }
    }
}
