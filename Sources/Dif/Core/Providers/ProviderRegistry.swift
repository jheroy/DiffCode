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
        if let instanceID, let exact = configs.first(where: { $0.id == instanceID }) {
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
        if !forceRefresh, let cached = modelCache[cacheKey], !cached.isEmpty {
            return cached
        }
        guard let drv = drivers[cfg.kind] else {
            throw ProviderDriverError.notInstalled(cfg.kind, detail: "Driver not registered")
        }
        let models = try await drv.listModels(config: cfg, cwd: cwd)
        if !models.isEmpty {
            modelCache[cacheKey] = models
        }
        return models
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
}
