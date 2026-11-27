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

    private let fileURL: URL
    private let drivers: [T3ProviderKind: any T3ProviderDriver]
    private var cachedConfigs: [ProviderInstanceConfig]?
    private var modelCache: [String: [ProviderModelDescriptor]] = [:]

    init(
        fileURL: URL = ProviderRegistry.defaultFileURL,
        drivers: [T3ProviderKind: any T3ProviderDriver]? = nil
    ) {
        self.fileURL = fileURL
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
        let cfg = overrideConfig ?? config(for: kind)
        let cacheKey = "\(cfg.kind.rawValue):\(cfg.id)"
        if overrideConfig == nil, !forceRefresh, let cached = modelCache[cacheKey], !cached.isEmpty {
            return cached
        }
        guard let drv = drivers[cfg.kind] else {
            throw ProviderDriverError.notInstalled(cfg.kind, detail: "Driver not registered")
        }
        let rawModels = try await drv.listModels(config: cfg, cwd: cwd)
        var models = Self.normalizeBaseModels(rawModels)
        var seenIDs = Set(models.map(\.id))
        for rawCustomID in cfg.customModelIDs {
            let id = rawCustomID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seenIDs.insert(id).inserted else { continue }
            models.append(ProviderModelDescriptor(
                id: id,
                name: id,
                provider: cfg.kind,
                contextWindow: Self.defaultContextWindow(for: cfg.kind, modelID: id)
            ))
        }
        if overrideConfig == nil, !models.isEmpty {
            modelCache[cacheKey] = models
        }
        return models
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
        switch provider {
        case .agy: return 1_048_576
        case .claude: return 200_000
        case .codex: return 200_000
        default: return nil
        }
    }

    func clearModelCache(for instanceID: String? = nil) {
        if let instanceID {
            modelCache = modelCache.filter { !$0.key.hasSuffix(":\(instanceID)") }
        } else {
            modelCache.removeAll()
        }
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

    /// Runs an ephemeral disabled-tools one-shot session to collect streamed `.messageDelta` text chunks.
    func generateOneShotText(
        prompt: String,
        modelSelection: ModelSelection,
        cwd: URL? = nil,
        timeoutSeconds: TimeInterval = 25
    ) async throws -> String {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let session = try await startSession(
            kind: modelSelection.provider,
            cwd: workDir,
            resumeSessionID: nil,
            runtimeMode: .disabled,
            modelSelection: modelSelection
        )
        let holder = OneShotSessionHolder(session: session)
        defer {
            Task { await holder.closeIfNeeded() }
        }

        let collector = OneShotDeltaCollector()
        let effectiveTimeout = max(0.01, timeoutSeconds)

        do {
            let generated = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: String.self) { group in
                    group.addTask {
                        try await session.sendPrompt(
                            prompt,
                            attachments: [],
                            interactionMode: .default,
                            runtimeMode: .disabled,
                            modelSelection: modelSelection
                        ) { delta in
                            collector.append(delta)
                        }
                        let summary = collector.summary()
                        let trimmed = summary.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty, let failure = summary.failure {
                            throw ProviderDriverError.protocolError(modelSelection.provider, detail: failure)
                        }
                        return trimmed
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
}

private final class OneShotDeltaCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    private var failureDetail: String?

    func append(_ delta: ProviderStreamDelta) {
        lock.lock()
        defer { lock.unlock() }
        switch delta {
        case .messageDelta(let text):
            chunks.append(text)
        case .turnFailed(let detail):
            failureDetail = detail
        default:
            break
        }
    }

    func summary() -> (text: String, failure: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (chunks.joined(), failureDetail)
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
