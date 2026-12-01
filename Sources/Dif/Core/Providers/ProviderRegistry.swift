import Foundation

/// Central registry managing all pure-Swift `T3ProviderDriver`s, per-instance configuration persistence
/// (`~/Library/Application Support/DiffCode/providers.json` with XCTest temp isolation), health probes,
/// model discovery, and live session creation, gated by `!AppEnvironment.isAppStore`.
actor ProviderRegistry {
    static let shared = ProviderRegistry()

    private struct ConfigEnvelope: Codable {
        var version: Int = 1
        var instances: [ProviderInstanceConfig]
    }

    static var defaultFileURL: URL {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("DiffCodeTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("providers.json", isDirectory: false)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("providers.json", isDirectory: false)
    }

    static var defaultConfigs: [ProviderInstanceConfig] {
        [
            ProviderInstanceConfig(id: "agy-default", kind: .agy, label: "Antigravity", authMethod: .oauthPersonal),
            ProviderInstanceConfig(id: "codex-default", kind: .codex, label: "Codex", authMethod: .cliLogin),
            ProviderInstanceConfig(id: "claude-default", kind: .claude, label: "Claude Code", authMethod: .cliLogin),
            ProviderInstanceConfig(id: "opencode-default", kind: .opencode, label: "OpenCode", authMethod: .cliLogin),
            ProviderInstanceConfig(id: "pi-default", kind: .pi, label: "Pi", authMethod: .cliLogin),
            ProviderInstanceConfig(id: "grok-default", kind: .grok, label: "Grok", authMethod: .cliLogin),
            ProviderInstanceConfig(id: "kiro-default", kind: .kiro, label: "Kiro", authMethod: .cliLogin),
            ProviderInstanceConfig(id: "fx-default", kind: .fx, label: "fx", authMethod: .cliLogin),
        ]
    }

    nonisolated static func defaultInstanceID(for kind: T3ProviderKind) -> String? {
        defaultConfigs.first(where: { $0.kind == kind })?.id
    }

    nonisolated static func effectiveInstanceID(_ raw: String?, for kind: T3ProviderKind) -> String? {
        if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return defaultInstanceID(for: kind)
    }

    private struct ModelCacheEnvelope: Codable {
        var version: Int = 1
        var modelsByInstanceKey: [String: [ProviderModelDescriptor]]
        var slashCommandsByInstanceKey: [String: [ProviderSlashCommandDescriptor]]?
    }

    private let fileURL: URL
    private let modelCacheFileURL: URL
    private let drivers: [T3ProviderKind: any T3ProviderDriver]
    private var cachedConfigs: [ProviderInstanceConfig]?
    private var hasLoadedModelCache = false
    private var modelCache: [String: [ProviderModelDescriptor]] = [:]
    private var slashCommandCache: [String: [ProviderSlashCommandDescriptor]] = [:]

    init(
        fileURL: URL = ProviderRegistry.defaultFileURL,
        drivers: [T3ProviderKind: any T3ProviderDriver]? = nil
    ) {
        self.fileURL = fileURL
        self.modelCacheFileURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("provider-models-cache.json", isDirectory: false)
        if let drivers {
            self.drivers = drivers
        } else {
            self.drivers = [
                .agy: AntigravityDriver(),
                .codex: CodexDriver(),
                .claude: ClaudeDriver(),
                .opencode: OpenCodeDriver(),
                .pi: PiRPCDriver(),
                .grok: GenericACPDriver(kind: .grok),
                .kiro: GenericACPDriver(kind: .kiro),
                .fx: GenericACPDriver(kind: .fx),
                .acpCustom: GenericACPDriver(kind: .acpCustom),
                .openAIAPI: OpenAICompatibleAPIDriver(),
                .anthropicAPI: AnthropicAPIDriver(),
            ]
        }
    }

    func driver(for kind: T3ProviderKind) -> (any T3ProviderDriver)? {
        drivers[kind]
    }

    // MARK: Persistence

    func loadConfigs() -> [ProviderInstanceConfig] {
        if let cachedConfigs {
            return cachedConfigs
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            let defaults = Self.defaultConfigs
            cachedConfigs = defaults
            return defaults
        }
        if let envelope = try? JSONDecoder().decode(ConfigEnvelope.self, from: data) {
            cachedConfigs = envelope.instances
            return envelope.instances
        }
        if let direct = try? JSONDecoder().decode([ProviderInstanceConfig].self, from: data) {
            cachedConfigs = direct
            return direct
        }
        let defaults = Self.defaultConfigs
        cachedConfigs = defaults
        return defaults
    }

    func saveConfigs(_ configs: [ProviderInstanceConfig]) throws {
        cachedConfigs = configs
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(ConfigEnvelope(version: 1, instances: configs))
        try data.write(to: fileURL, options: .atomic)
    }

    func upsertConfig(_ config: ProviderInstanceConfig) throws {
        var current = loadConfigs()
        if let idx = current.firstIndex(where: { $0.id == config.id }) {
            current[idx] = config
        } else {
            current.append(config)
        }
        try saveConfigs(current)
    }

    func removeConfig(id: String) throws {
        var current = loadConfigs()
        current.removeAll { $0.id == id }
        try saveConfigs(current)
        clearModelCache(for: id)
    }

    private func loadModelCacheIfNeeded() {
        guard !hasLoadedModelCache else { return }
        hasLoadedModelCache = true
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelCacheFileURL.path),
              let data = try? Data(contentsOf: modelCacheFileURL) else {
            return
        }
        if let envelope = try? JSONDecoder().decode(ModelCacheEnvelope.self, from: data) {
            modelCache = envelope.modelsByInstanceKey.filter { !$0.value.isEmpty }
            slashCommandCache = (envelope.slashCommandsByInstanceKey ?? [:]).filter { !$0.value.isEmpty }
        } else if let direct = try? JSONDecoder().decode([String: [ProviderModelDescriptor]].self, from: data) {
            modelCache = direct.filter { !$0.value.isEmpty }
        }
    }

    private func persistModelCache() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: modelCacheFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(ModelCacheEnvelope(
                version: 1,
                modelsByInstanceKey: modelCache,
                slashCommandsByInstanceKey: slashCommandCache
            ))
            try data.write(to: modelCacheFileURL, options: .atomic)
        } catch {
            // Best-effort disk cache write; ignore transient I/O errors.
        }
    }

    nonisolated static func canonicalSlashWorkspaceKey(for cwd: URL?) -> String {
        guard let cwd else { return "" }
        return cwd.standardizedFileURL.resolvingSymlinksInPath().path
    }

    nonisolated static func slashCommandCacheKey(
        kind: T3ProviderKind,
        instanceID: String,
        cwd: URL? = nil
    ) -> String {
        let base = "\(kind.rawValue):\(instanceID)"
        let workspace = canonicalSlashWorkspaceKey(for: cwd)
        return workspace.isEmpty ? base : "\(base)@\(workspace)"
    }

    /// Returns persisted slash commands & skills across enabled instances strictly scoped to `cwd` so `/` never leaks across projects.
    func cachedSlashCommands(
        for configs: [ProviderInstanceConfig]? = nil,
        cwd: URL? = nil
    ) -> [T3ProviderKind: [ProviderSlashCommandDescriptor]] {
        loadModelCacheIfNeeded()
        let enabled = (configs ?? loadConfigs()).filter(\.isEnabled)
        var byKind: [T3ProviderKind: [[ProviderSlashCommandDescriptor]]] = [:]
        for cfg in enabled {
            let cacheKey = Self.slashCommandCacheKey(kind: cfg.kind, instanceID: cfg.id, cwd: cwd)
            if let cached = slashCommandCache[cacheKey], !cached.isEmpty {
                byKind[cfg.kind, default: []].append(cached)
            }
        }
        var merged: [T3ProviderKind: [ProviderSlashCommandDescriptor]] = [:]
        for (kind, groups) in byKind {
            let flattened = ProviderCommandDiscovery.merge(groups)
            if !flattened.isEmpty {
                merged[kind] = flattened
            }
        }
        return merged
    }

    /// Returns cached + custom models across all enabled instances so pickers populate immediately across launches.
    func cachedModels(for configs: [ProviderInstanceConfig]? = nil) -> [ProviderModelDescriptor] {
        loadModelCacheIfNeeded()
        let enabled = (configs ?? loadConfigs()).filter(\.isEnabled)
        var result: [ProviderModelDescriptor] = []
        var seenByKindAndID: [T3ProviderKind: Set<String>] = [:]

        for cfg in enabled {
            let cacheKey = "\(cfg.kind.rawValue):\(cfg.id)"
            let cached = modelCache[cacheKey] ?? []
            var existing = seenByKindAndID[cfg.kind] ?? []
            for model in cached {
                if existing.insert(model.id).inserted {
                    result.append(model)
                }
            }
            for rawCustomID in cfg.customModelIDs {
                let id = rawCustomID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, existing.insert(id).inserted else { continue }
                result.append(ProviderModelDescriptor(
                    id: id,
                    name: id,
                    provider: cfg.kind,
                    contextWindow: Self.defaultContextWindow(for: cfg.kind, modelID: id)
                ))
            }
            seenByKindAndID[cfg.kind] = existing
        }
        return result
    }

    func config(for kind: T3ProviderKind, instanceID: String? = nil) -> ProviderInstanceConfig {
        let configs = loadConfigs()
        if let instanceID, let exact = configs.first(where: { $0.id == instanceID && $0.kind == kind }) {
            return exact
        }
        if let firstEnabled = configs.first(where: { $0.kind == kind && $0.isEnabled }) {
            return firstEnabled
        }
        if let firstAny = configs.first(where: { $0.kind == kind }) {
            return firstAny
        }
        return ProviderInstanceConfig(kind: kind)
    }

    // MARK: Health, Model Discovery & Session Creation

    func probeAllHealth(configs: [ProviderInstanceConfig]? = nil) async -> [ProviderHealthStatus] {
        let targets = (configs ?? loadConfigs()).filter(\.isEnabled)
        guard !AppEnvironment.isAppStore else {
            return targets.map { cfg in
                ProviderHealthStatus(
                    provider: cfg.kind,
                    instanceID: cfg.id,
                    isInstalled: false,
                    isAuthenticated: false,
                    transportKind: drivers[cfg.kind]?.transportKind ?? .acp,
                    activeAuthMethod: cfg.authMethod,
                    detail: ProviderDriverError.unavailableInAppStore.errorDescription
                )
            }
        }

        return await withTaskGroup(of: (Int, ProviderHealthStatus).self) { group in
            for (index, cfg) in targets.enumerated() {
                let drv = drivers[cfg.kind]
                group.addTask {
                    if let drv {
                        return (index, await drv.probeHealth(config: cfg))
                    }
                    return (index, ProviderHealthStatus(
                        provider: cfg.kind,
                        instanceID: cfg.id,
                        isInstalled: false,
                        isAuthenticated: false,
                        transportKind: .acp,
                        activeAuthMethod: cfg.authMethod,
                        detail: "No driver registered for \(cfg.kind.displayName)."
                    ))
                }
            }
            var ordered = Array<ProviderHealthStatus?>(repeating: nil, count: targets.count)
            for await (index, status) in group {
                ordered[index] = status
            }
            return ordered.compactMap { $0 }
        }
    }

    func listModels(
        for kind: T3ProviderKind,
        config overrideConfig: ProviderInstanceConfig? = nil,
        cwd: URL? = nil,
        forceRefresh: Bool = false
    ) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        loadModelCacheIfNeeded()
        let cfg = overrideConfig ?? config(for: kind)
        let cacheKey = "\(cfg.kind.rawValue):\(cfg.id)"
        let shouldPersistForKey = overrideConfig == nil || loadConfigs().contains(where: { $0.id == cfg.id })
        if !forceRefresh, let cached = modelCache[cacheKey], !cached.isEmpty {
            return Self.mergingCustomModels(cfg.customModelIDs, kind: cfg.kind, into: cached)
        }
        guard let drv = drivers[cfg.kind] else {
            throw ProviderDriverError.notInstalled(cfg.kind, detail: "Driver not registered")
        }
        do {
            let rawModels = try await drv.listModels(config: cfg, cwd: cwd)
            let baseModels = Self.normalizeBaseModels(rawModels)
            let models = Self.mergingCustomModels(cfg.customModelIDs, kind: cfg.kind, into: baseModels)
            if shouldPersistForKey, !baseModels.isEmpty {
                modelCache[cacheKey] = baseModels
                persistModelCache()
            }
            let slashKey = Self.slashCommandCacheKey(kind: cfg.kind, instanceID: cfg.id, cwd: cwd)
            if let cachedCmds = (drv as? AntigravityDriver)?.cachedSlashCommands(for: cfg.id, cwd: cwd),
               !cachedCmds.isEmpty {
                slashCommandCache[slashKey] = cachedCmds
                if shouldPersistForKey {
                    persistModelCache()
                }
            }
            return models
        } catch {
            if shouldPersistForKey, let cached = modelCache[cacheKey], !cached.isEmpty {
                return Self.mergingCustomModels(cfg.customModelIDs, kind: cfg.kind, into: cached)
            }
            throw error
        }
    }

    private static func mergingCustomModels(
        _ customModelIDs: [String],
        kind: T3ProviderKind,
        into baseModels: [ProviderModelDescriptor]
    ) -> [ProviderModelDescriptor] {
        var models = baseModels
        var seenIDs = Set(models.map(\.id))
        for rawCustomID in customModelIDs {
            let id = rawCustomID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seenIDs.insert(id).inserted else { continue }
            models.append(ProviderModelDescriptor(
                id: id,
                name: id,
                provider: kind,
                contextWindow: Self.defaultContextWindow(for: kind, modelID: id)
            ))
        }
        return models
    }

    func listSlashCommands(
        for kind: T3ProviderKind,
        config overrideConfig: ProviderInstanceConfig? = nil,
        cwd: URL? = nil,
        forceRefresh: Bool = false
    ) async -> [ProviderSlashCommandDescriptor] {
        guard !AppEnvironment.isAppStore else { return [] }
        loadModelCacheIfNeeded()
        let cfg = overrideConfig ?? config(for: kind)
        let cacheKey = Self.slashCommandCacheKey(kind: cfg.kind, instanceID: cfg.id, cwd: cwd)
        let shouldPersistForKey = overrideConfig == nil || loadConfigs().contains(where: { $0.id == cfg.id })
        let requiresLiveWorkspaceSync = (drivers[cfg.kind] is AntigravityDriver) && cwd != nil
        if !forceRefresh, !requiresLiveWorkspaceSync, let cached = slashCommandCache[cacheKey], !cached.isEmpty {
            return cached
        }
        guard let drv = drivers[cfg.kind] else {
            return slashCommandCache[cacheKey] ?? []
        }
        let commands = await drv.listSlashCommands(config: cfg, cwd: cwd)
        if !commands.isEmpty {
            if shouldPersistForKey {
                slashCommandCache[cacheKey] = commands
                persistModelCache()
            }
            return commands
        }
        return slashCommandCache[cacheKey] ?? []
    }

    /// Runtime helper to persist freshly emitted session slash commands scoped to `(providerKind, instanceID, cwd)`.
    func recordRuntimeSlashCommands(
        _ commands: [ProviderSlashCommandDescriptor],
        for kind: T3ProviderKind,
        instanceID: String?,
        cwd: URL? = nil
    ) {
        guard !AppEnvironment.isAppStore, !commands.isEmpty else { return }
        loadModelCacheIfNeeded()
        let configs = loadConfigs()
        let cfg = (instanceID.flatMap { id in configs.first(where: { $0.id == id }) }) ?? config(for: kind)
        (drivers[cfg.kind] as? AntigravityDriver)?.recordRuntimeSlashCommands(commands, for: cfg.id, cwd: cwd)
        let cacheKey = Self.slashCommandCacheKey(kind: cfg.kind, instanceID: cfg.id, cwd: cwd)
        let merged = ProviderCommandDiscovery.merge([commands, slashCommandCache[cacheKey] ?? []])
        guard merged != slashCommandCache[cacheKey] else { return }
        slashCommandCache[cacheKey] = merged
        persistModelCache()
    }

    // MARK: Model Normalization & Context Window Defaults

    static let effortKeywords: Set<String> = ["low", "medium", "high", "xhigh", "max"]

    /// Strips a trailing reasoning-effort suffix (e.g. `-high` / `(High)`) from a model ID and display name,
    /// while preserving non-effort variant names such as `Orchestrator (Neon)` or `Orchestrator (Carbon)`.
    static func stripEffortSuffix(id: String, name: String) -> (baseID: String, baseName: String, extractedEffort: String?) {
        var baseID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        var baseName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var extractedEffort: String?

        // Check parenthesized or dashed display-name suffix first, e.g. "Gemini 4 Neon (High)" or "Gemini 4 Neon - High"
        let lowerName = baseName.lowercased()
        for keyword in effortKeywords {
            let parenSuffix = " (\(keyword))"
            let dashSuffix = " - \(keyword)"
            if lowerName.hasSuffix(parenSuffix), baseName.count > parenSuffix.count {
                baseName = String(baseName.dropLast(parenSuffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                extractedEffort = keyword
                break
            }
            if lowerName.hasSuffix(dashSuffix), baseName.count > dashSuffix.count {
                baseName = String(baseName.dropLast(dashSuffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                extractedEffort = keyword
                break
            }
        }

        // Check trailing `-<effort>` or ` (<effort>)` on model ID
        let lowerID = baseID.lowercased()
        for keyword in effortKeywords {
            let idDashSuffix = "-\(keyword)"
            let idParenSuffix = " (\(keyword))"
            if lowerID.hasSuffix(idDashSuffix), baseID.count > idDashSuffix.count {
                // Guard against genuine model family names like `qwen-max` ("Qwen Max") unless display name also indicates an effort tag or matches ID.
                let isAmbiguousMax = keyword == "max"
                    && extractedEffort == nil
                    && lowerName.hasSuffix(" max")
                    && !lowerName.hasSuffix("(\(keyword))")
                    && !lowerName.hasSuffix("- \(keyword)")
                if !isAmbiguousMax {
                    baseID = String(baseID.dropLast(idDashSuffix.count))
                    extractedEffort = extractedEffort ?? keyword
                    break
                }
            }
            if lowerID.hasSuffix(idParenSuffix), baseID.count > idParenSuffix.count {
                baseID = String(baseID.dropLast(idParenSuffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                extractedEffort = extractedEffort ?? keyword
                break
            }
        }

        if baseName.isEmpty {
            baseName = baseID
        }
        return (baseID, baseName, extractedEffort)
    }

    /// Deduplicates effort-suffixed model variants into clean base `ProviderModelDescriptor` entries,
    /// aggregating `supportedReasoningEfforts` and preserving non-effort variant models.
    static func normalizeBaseModels(_ rawModels: [ProviderModelDescriptor]) -> [ProviderModelDescriptor] {
        var orderedIDs: [String] = []
        var mergedByID: [String: ProviderModelDescriptor] = [:]

        for raw in rawModels {
            let stripped = stripEffortSuffix(id: raw.id, name: raw.name)
            let key = stripped.baseID
            var incomingEfforts = raw.supportedReasoningEfforts
            if let extracted = stripped.extractedEffort, !incomingEfforts.contains(extracted) {
                incomingEfforts.append(extracted)
            }
            let inferredDefaultEffort = raw.defaultReasoningEffort ?? (raw.isDefault ? stripped.extractedEffort : nil)

            if var existing = mergedByID[key] {
                existing.isDefault = existing.isDefault || raw.isDefault
                for effort in incomingEfforts where !existing.supportedReasoningEfforts.contains(effort) {
                    existing.supportedReasoningEfforts.append(effort)
                }
                if existing.defaultReasoningEffort == nil {
                    existing.defaultReasoningEffort = inferredDefaultEffort
                }
                if existing.options.isEmpty && !raw.options.isEmpty {
                    existing.options = raw.options
                }
                if existing.contextWindow == nil {
                    existing.contextWindow = raw.contextWindow
                }
                mergedByID[key] = existing
            } else {
                orderedIDs.append(key)
                let ctx = raw.contextWindow ?? defaultContextWindow(for: raw.provider, modelID: key)
                mergedByID[key] = ProviderModelDescriptor(
                    id: key,
                    name: stripped.baseName,
                    provider: raw.provider,
                    isDefault: raw.isDefault,
                    supportedReasoningEfforts: incomingEfforts,
                    defaultReasoningEffort: inferredDefaultEffort,
                    options: raw.options,
                    contextWindow: ctx
                )
            }
        }

        return orderedIDs.compactMap { mergedByID[$0] }
    }

    static func defaultContextWindow(for provider: T3ProviderKind, modelID: String?) -> Int? {
        let lower = (modelID ?? "").lowercased()
        if lower.contains("claude") { return 200_000 }
        if lower.contains("gemini") { return 1_048_576 }
        if lower.contains("gpt-5") { return 400_000 }
        if lower.contains("gpt-4.1") { return 1_048_576 }
        if lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.contains("gpt-4") {
            return 200_000
        }
        switch provider {
        case .agy: return 1_048_576
        case .claude, .anthropicAPI: return 200_000
        case .codex, .openAIAPI: return 200_000
        default: return nil
        }
    }

    func clearModelCache(for instanceID: String? = nil) {
        loadModelCacheIfNeeded()
        if let instanceID {
            let token = ":\(instanceID)"
            modelCache = modelCache.filter { !$0.key.hasSuffix(token) }
            slashCommandCache = slashCommandCache.filter { key, _ in
                !(key.hasSuffix(token) || key.contains("\(token)@"))
            }
        } else {
            modelCache.removeAll()
            slashCommandCache.removeAll()
        }
        persistModelCache()
    }

    func startSession(
        config overrideConfig: ProviderInstanceConfig? = nil,
        kind: T3ProviderKind? = nil,
        cwd: URL,
        resumeSessionID: String? = nil,
        runtimeMode: RuntimeMode = .approvalRequired,
        modelSelection: ModelSelection? = nil
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let resolvedKind = overrideConfig?.kind ?? modelSelection?.provider ?? kind ?? .agy
        let cfg = overrideConfig ?? config(for: resolvedKind, instanceID: modelSelection?.instanceID)
        guard cfg.isEnabled else {
            throw ProviderDriverError.configurationInvalid(cfg.kind, detail: "Provider instance '\(cfg.label)' is disabled.")
        }
        guard let drv = drivers[cfg.kind] else {
            throw ProviderDriverError.notInstalled(cfg.kind, detail: "Driver not registered")
        }
        return try await drv.startSession(
            config: cfg,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
    }

    /// Runs a one-shot `T3ProviderSession` for `modelSelection`, forwarding mapped `AgentStreamEvent`s and returning trimmed text + optional session ID.
    func generateTextWithStream(
        prompt: String,
        modelSelection: ModelSelection,
        cwd: URL? = nil,
        runtimeMode: RuntimeMode = .disabled,
        resumeSessionID: String? = nil,
        timeoutSeconds: TimeInterval = 120,
        onEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil
    ) async throws -> AgentGenerateResult {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let session = try await startSession(
            kind: modelSelection.provider,
            cwd: workDir,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
        let holder = OneShotSessionHolder(session: session)
        defer {
            Task { await holder.closeIfNeeded() }
        }

        let collector = OneShotDeltaCollector()
        let effectiveTimeout = max(0.01, timeoutSeconds)

        do {
            let generated: AgentGenerateResult = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: AgentGenerateResult.self) { group in
                    group.addTask {
                        try await session.sendPrompt(
                            prompt,
                            attachments: [],
                            interactionMode: .default,
                            runtimeMode: runtimeMode,
                            modelSelection: modelSelection
                        ) { delta in
                            collector.append(delta)
                            if let onEvent {
                                switch delta {
                                case .sessionStarted(let sid, _):
                                    onEvent(.sessionStarted(sid))
                                case .thinkingDelta(let chunk):
                                    onEvent(.thinkingDelta(chunk))
                                case .messageDelta(let chunk):
                                    onEvent(.messageDelta(chunk))
                                case .toolCallStarted(let id, let title, let kind, let input, _):
                                    onEvent(.toolActivity(
                                        id: id,
                                        title: title,
                                        kind: kind,
                                        input: input,
                                        status: "running",
                                        output: nil
                                    ))
                                case .toolCallUpdated(let id, let title, let status, let input, let output):
                                    onEvent(.toolActivity(
                                        id: id,
                                        title: title ?? id,
                                        kind: nil,
                                        input: input,
                                        status: status.rawValue,
                                        output: output
                                    ))
                                case .taskStepsUpdated(let steps):
                                    onEvent(.taskStepsUpdated(steps))
                                case .statusNote(let note):
                                    onEvent(.statusNote(note))
                                case .thinkingFinished,
                                     .turnCursor,
                                     .permissionRequested,
                                     .userInputRequested,
                                     .usageUpdated,
                                     .slashCommandsUpdated,
                                     .subagentUpdated,
                                     .subagentChildEvent,
                                     .swarmBoardUpdated,
                                     .turnCompleted,
                                     .turnFailed:
                                    break
                                }
                            }
                        }
                        let summary = collector.summary()
                        let trimmed = summary.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty, let failure = summary.failure {
                            throw ProviderDriverError.protocolError(modelSelection.provider, detail: failure)
                        }
                        let rawSID = session.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                        let sid = summary.sessionID ?? (rawSID.isEmpty ? nil : rawSID)
                        return AgentGenerateResult(text: trimmed, sessionID: sid)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
                        await holder.closeIfNeeded()
                        throw ProviderDriverError.timedOut(modelSelection.provider, operation: "one-shot generation")
                    }
                    defer { group.cancelAll() }
                    guard let first = try await group.next() else {
                        throw ProviderDriverError.timedOut(modelSelection.provider, operation: "one-shot generation")
                    }
                    return first
                }
            } onCancel: {
                Task { await holder.closeIfNeeded() }
            }
            await holder.closeIfNeeded()
            return generated
        } catch {
            await holder.closeIfNeeded()
            throw error
        }
    }

    /// Runs an ephemeral disabled-tools one-shot session to collect streamed `.messageDelta` text chunks.
    func generateOneShotText(
        prompt: String,
        modelSelection: ModelSelection,
        cwd: URL? = nil,
        timeoutSeconds: TimeInterval = 25
    ) async throws -> String {
        try await generateTextWithStream(
            prompt: prompt,
            modelSelection: modelSelection,
            cwd: cwd,
            runtimeMode: .disabled,
            resumeSessionID: nil,
            timeoutSeconds: timeoutSeconds,
            onEvent: nil
        ).text
    }

    // MARK: - Provider Command & Skill Discovery

    enum ProviderCommandDiscovery {
        /// Scans skill root directories (containing `<skill>/SKILL.md`) for slash-triggerable agent skills.
        static func scanSkillDirectories(
            _ directories: [URL],
            source: ProviderSlashCommandDescriptor.Source = .providerCommand
        ) -> [ProviderSlashCommandDescriptor] {
            let fm = FileManager.default
            var found: [ProviderSlashCommandDescriptor] = []
            for root in directories {
                let resolvedRoot = root.resolvingSymlinksInPath()
                guard let children = try? fm.contentsOfDirectory(
                    at: resolvedRoot,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                    let resolvedChild = child.resolvingSymlinksInPath()
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: resolvedChild.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    let upperURL = resolvedChild.appendingPathComponent("SKILL.md")
                    let lowerURL = resolvedChild.appendingPathComponent("skill.md")
                    let skillURL = fm.fileExists(atPath: upperURL.path) ? upperURL : lowerURL
                    guard let content = try? String(contentsOf: skillURL, encoding: .utf8) else { continue }
                    let parsed = SkillRegistry.parseFrontmatter(from: content)
                    let rawName = parsed.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = (rawName?.isEmpty == false ? rawName! : child.lastPathComponent)
                    let desc = (parsed.description ?? parsed.summary ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    found.append(ProviderSlashCommandDescriptor(
                        name: name,
                        description: desc,
                        inputHint: nil,
                        source: source
                    ))
                }
            }
            return found
        }

        /// Scans markdown command/workflow directories (`*.md`), turning nested folders into `sub:name` commands.
        static func scanMarkdownCommands(
            in directories: [URL],
            source: ProviderSlashCommandDescriptor.Source = .providerCommand
        ) -> [ProviderSlashCommandDescriptor] {
            let fm = FileManager.default
            var found: [ProviderSlashCommandDescriptor] = []
            for root in directories {
                let resolvedRoot = root.resolvingSymlinksInPath()
                guard fm.fileExists(atPath: resolvedRoot.path),
                      let enumerator = fm.enumerator(
                          at: resolvedRoot,
                          includingPropertiesForKeys: [.isRegularFileKey],
                          options: [.skipsHiddenFiles]
                      ) else { continue }
                var entries: [(url: URL, depth: Int)] = []
                while let next = enumerator.nextObject() as? URL {
                    guard next.pathExtension.lowercased() == "md" else { continue }
                    entries.append((url: next, depth: max(1, enumerator.level)))
                }
                entries.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
                for entry in entries {
                    let fileName = entry.url.lastPathComponent.lowercased()
                    if fileName == "skill.md" || fileName == "readme.md" { continue }
                    let relativeComponents = entry.url.deletingPathExtension().pathComponents.suffix(entry.depth)
                    let cmdName = relativeComponents.joined(separator: ":")
                    let content = (try? String(contentsOf: entry.url.resolvingSymlinksInPath(), encoding: .utf8)) ?? ""
                    let parsed = SkillRegistry.parseFrontmatter(from: content)
                    let desc = (parsed.description ?? parsed.summary ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    found.append(ProviderSlashCommandDescriptor(
                        name: cmdName,
                        description: desc,
                        inputHint: nil,
                        source: source
                    ))
                }
            }
            return found
        }

        /// Deduplicates slash command groups case-insensitively while filling missing descriptions from later groups.
        static func merge(_ groups: [[ProviderSlashCommandDescriptor]]) -> [ProviderSlashCommandDescriptor] {
            var result: [ProviderSlashCommandDescriptor] = []
            var indexByKey: [String: Int] = [:]
            for group in groups {
                for raw in group {
                    var name = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if name.hasPrefix("/") {
                        name.removeFirst()
                        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { continue }
                    let normalized = ProviderSlashCommandDescriptor(
                        name: name,
                        description: raw.description.trimmingCharacters(in: .whitespacesAndNewlines),
                        inputHint: raw.inputHint?.trimmingCharacters(in: .whitespacesAndNewlines),
                        source: raw.source
                    )
                    let key = name.lowercased()
                    if let idx = indexByKey[key] {
                        if result[idx].description.isEmpty, !normalized.description.isEmpty {
                            result[idx].description = normalized.description
                        }
                        if (result[idx].inputHint ?? "").isEmpty, let hint = normalized.inputHint, !hint.isEmpty {
                            result[idx].inputHint = hint
                        }
                    } else {
                        indexByKey[key] = result.count
                        result.append(normalized)
                    }
                }
            }
            return result
        }
    }
}

private final class OneShotDeltaCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    private var failureDetail: String?
    private var sessionID: String?

    func append(_ delta: ProviderStreamDelta) {
        lock.lock()
        defer { lock.unlock() }
        switch delta {
        case .sessionStarted(let sid, _):
            let trimmed = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                sessionID = trimmed
            }
        case .messageDelta(let text):
            chunks.append(text)
        case .turnFailed(let detail):
            failureDetail = detail
        default:
            break
        }
    }

    func summary() -> (text: String, failure: String?, sessionID: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (chunks.joined(), failureDetail, sessionID)
    }
}

private actor OneShotSessionHolder {
    private var session: (any T3ProviderSession)?

    init(session: any T3ProviderSession) {
        self.session = session
    }

    func closeIfNeeded() async {
        guard let active = session else { return }
        session = nil
        await active.close()
    }
}
