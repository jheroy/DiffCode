import Darwin
import Foundation

/// Sensitive credential fields supported by `ProviderCredentialStoring`.
enum ProviderCredentialField: String, Sendable {
    case apiKey = "api_key"
    case serverPassword = "server_password"
}

/// Abstract secret storage used by `ProviderRegistry`. Production defaults to storing credentials
/// directly in the `0600` private `providers.json` file without touching macOS Keychain.
protocol ProviderCredentialStoring: Sendable {
    func loadSecret(instanceID: String, field: ProviderCredentialField) -> String?
    func saveSecret(_ value: String, instanceID: String, field: ProviderCredentialField) -> Bool
    func deleteSecret(instanceID: String, field: ProviderCredentialField)
}

/// Default credential store: keeps secrets in the `0600` `providers.json` file so local builds
/// never trigger macOS Keychain authorization prompts.
struct NoopProviderCredentialStore: ProviderCredentialStoring {
    func loadSecret(instanceID: String, field: ProviderCredentialField) -> String? { nil }
    func saveSecret(_ value: String, instanceID: String, field: ProviderCredentialField) -> Bool { false }
    func deleteSecret(instanceID: String, field: ProviderCredentialField) {}
}

/// Thread-safe in-memory credential store for deterministic migration and fallback verification.
final class InMemoryProviderCredentialStore: @unchecked Sendable, ProviderCredentialStoring {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]
    private var failSaves: Bool

    init(failSaves: Bool = false) {
        self.failSaves = failSaves
    }

    private func key(_ instanceID: String, _ field: ProviderCredentialField) -> String {
        "\(instanceID):\(field.rawValue)"
    }

    func setFailSaves(_ shouldFail: Bool) {
        lock.lock()
        failSaves = shouldFail
        lock.unlock()
    }

    func snapshot() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return secrets
    }

    func loadSecret(instanceID: String, field: ProviderCredentialField) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return secrets[key(instanceID, field)]
    }

    func saveSecret(_ value: String, instanceID: String, field: ProviderCredentialField) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if failSaves { return false }
        if let trimmed = ProviderInstanceConfig.nonEmpty(value) {
            secrets[key(instanceID, field)] = trimmed
        } else {
            secrets.removeValue(forKey: key(instanceID, field))
        }
        return true
    }

    func deleteSecret(instanceID: String, field: ProviderCredentialField) {
        lock.lock()
        secrets.removeValue(forKey: key(instanceID, field))
        lock.unlock()
    }
}

/// Optional capability for drivers that natively honor a JSON Schema constraint for structured output.
protocol StructuredOutputSupportingDriver: T3ProviderDriver {
    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String?
    ) async throws -> any T3ProviderSession
}

/// Central registry managing all pure-Swift `T3ProviderDriver`s, per-instance configuration persistence
/// (`~/Library/Application Support/DiffCode/providers.json` with XCTest temp isolation), health probes,
/// model discovery, and live session creation, gated by `!AppEnvironment.isAppStore`.
actor ProviderRegistry {
    static let shared = ProviderRegistry()

    private struct ConfigEnvelope: Codable {
        var version: Int = 2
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
            ProviderInstanceConfig(id: "codebuddy-default", kind: .codebuddy, label: "CodeBuddy", authMethod: .cliLogin),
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
    private let credentialStore: any ProviderCredentialStoring
    private var cachedConfigs: [ProviderInstanceConfig]?
    private var hasLoadedModelCache = false
    private var modelCache: [String: [ProviderModelDescriptor]] = [:]
    private var slashCommandCache: [String: [ProviderSlashCommandDescriptor]] = [:]
    private var backfilledOpenCodeVariantsKeys: Set<String> = []

    init(
        fileURL: URL = ProviderRegistry.defaultFileURL,
        drivers: [T3ProviderKind: any T3ProviderDriver]? = nil,
        credentialStore: (any ProviderCredentialStoring)? = nil
    ) {
        self.fileURL = fileURL
        self.modelCacheFileURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("provider-models-cache.json", isDirectory: false)
        self.credentialStore = credentialStore ?? NoopProviderCredentialStore()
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
                .codebuddy: GenericACPDriver(kind: .codebuddy),
                .acpCustom: GenericACPDriver(kind: .acpCustom),
                .openAIAPI: OpenAICompatibleAPIDriver(),
                .anthropicAPI: AnthropicAPIDriver(),
            ]
        }
    }

    func driver(for kind: T3ProviderKind) -> (any T3ProviderDriver)? {
        drivers[kind]
    }

    // MARK: Persistence & Credential Protection

    private nonisolated static func shouldTightenDirectoryPermissions(_ dirURL: URL) -> Bool {
        let resolved = dirURL.standardizedFileURL.resolvingSymlinksInPath().path
        let sysTemp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let protectedRoots: Set<String> = [
            "/",
            "/tmp",
            "/private/tmp",
            "/var/tmp",
            "/private/var/tmp",
            sysTemp,
            NSHomeDirectory(),
        ]
        return !protectedRoots.contains(resolved)
    }

    private nonisolated static func ensureSecureDirectory(_ dirURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        if shouldTightenDirectoryPermissions(dirURL) {
            _ = Darwin.chmod(dirURL.path, S_IRWXU) // 0o700
        }
    }

    /// Writes sensitive JSON atomically with `0600` permissions from creation (never exposing `0644` even briefly).
    nonisolated static func writeSecureFile(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try ensureSecureDirectory(parent)
        let tmpName = ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
        let tmpURL = parent.appendingPathComponent(tmpName, isDirectory: false)
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed {
                _ = Darwin.close(fd)
            }
        }
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR) // 0o600 regardless of process umask
        var writeFailedErrno: Int32 = 0
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            var remaining = rawBuffer.count
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if written == -1 && errno == EINTR {
                    continue
                } else {
                    writeFailedErrno = errno
                    return
                }
            }
        }
        _ = Darwin.close(fd)
        closed = true
        if writeFailedErrno != 0 {
            _ = Darwin.unlink(tmpURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: writeFailedErrno) ?? .EIO)
        }
        if Darwin.rename(tmpURL.path, url.path) != 0 {
            let err = errno
            _ = Darwin.unlink(tmpURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    private func encodeConfigEnvelope(_ configs: [ProviderInstanceConfig]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ConfigEnvelope(version: 2, instances: configs))
    }

    private func hydrateAndMigrateSecrets(for rawConfigs: [ProviderInstanceConfig]) -> (hydrated: [ProviderInstanceConfig], diskRedacted: [ProviderInstanceConfig], needsMigrationRewrite: Bool) {
        var hydrated: [ProviderInstanceConfig] = []
        var diskRedacted: [ProviderInstanceConfig] = []
        hydrated.reserveCapacity(rawConfigs.count)
        diskRedacted.reserveCapacity(rawConfigs.count)
        var needsMigrationRewrite = false

        for item in rawConfigs {
            var live = item
            var persisted = item

            if let plainKey = ProviderInstanceConfig.nonEmpty(item.apiKey) {
                live.apiKey = plainKey
                if credentialStore.saveSecret(plainKey, instanceID: item.id, field: .apiKey) {
                    persisted.apiKey = nil
                    needsMigrationRewrite = true
                }
            } else if let storedKey = credentialStore.loadSecret(instanceID: item.id, field: .apiKey) {
                live.apiKey = storedKey
                persisted.apiKey = nil
            }

            if let plainPass = ProviderInstanceConfig.nonEmpty(item.serverPassword) {
                live.serverPassword = plainPass
                if credentialStore.saveSecret(plainPass, instanceID: item.id, field: .serverPassword) {
                    persisted.serverPassword = nil
                    needsMigrationRewrite = true
                }
            } else if let storedPass = credentialStore.loadSecret(instanceID: item.id, field: .serverPassword) {
                live.serverPassword = storedPass
                persisted.serverPassword = nil
            }

            hydrated.append(live)
            diskRedacted.append(persisted)
        }
        return (hydrated, diskRedacted, needsMigrationRewrite)
    }

    private func preparePersistedConfigs(_ configs: [ProviderInstanceConfig]) -> [ProviderInstanceConfig] {
        var persisted: [ProviderInstanceConfig] = []
        persisted.reserveCapacity(configs.count)
        for item in configs {
            var copy = item
            if let key = ProviderInstanceConfig.nonEmpty(item.apiKey) {
                if credentialStore.saveSecret(key, instanceID: item.id, field: .apiKey) {
                    copy.apiKey = nil
                } else {
                    copy.apiKey = key
                }
            } else {
                credentialStore.deleteSecret(instanceID: item.id, field: .apiKey)
                copy.apiKey = nil
            }
            if let password = ProviderInstanceConfig.nonEmpty(item.serverPassword) {
                if credentialStore.saveSecret(password, instanceID: item.id, field: .serverPassword) {
                    copy.serverPassword = nil
                } else {
                    copy.serverPassword = password
                }
            } else {
                credentialStore.deleteSecret(instanceID: item.id, field: .serverPassword)
                copy.serverPassword = nil
            }
            persisted.append(copy)
        }
        return persisted
    }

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
        var decoded: [ProviderInstanceConfig]?
        var decodedEnvelopeVersion: Int?
        if let envelope = try? JSONDecoder().decode(ConfigEnvelope.self, from: data) {
            decoded = envelope.instances
            decodedEnvelopeVersion = envelope.version
        } else if let direct = try? JSONDecoder().decode([ProviderInstanceConfig].self, from: data) {
            decoded = direct
        }
        guard var rawConfigs = decoded else {
            let defaults = Self.defaultConfigs
            cachedConfigs = defaults
            return defaults
        }

        var migratedBuiltinDefaults = false
        if let envVer = decodedEnvelopeVersion, envVer < 2,
           rawConfigs.contains(where: { $0.id.hasSuffix("-default") }),
           !rawConfigs.contains(where: { $0.kind == .codebuddy }) {
            rawConfigs.append(ProviderInstanceConfig(
                id: "codebuddy-default",
                kind: .codebuddy,
                label: "CodeBuddy",
                authMethod: .cliLogin
            ))
            migratedBuiltinDefaults = true
        }

        let processed = hydrateAndMigrateSecrets(for: rawConfigs)
        cachedConfigs = processed.hydrated
        if processed.needsMigrationRewrite || migratedBuiltinDefaults {
            if let redactedData = try? encodeConfigEnvelope(processed.diskRedacted) {
                try? Self.writeSecureFile(redactedData, to: fileURL)
            }
        } else {
            // Tighten permissions on existing config files even when no migration rewrite is needed.
            let parent = fileURL.deletingLastPathComponent()
            if Self.shouldTightenDirectoryPermissions(parent) {
                _ = Darwin.chmod(parent.path, S_IRWXU)
            }
            _ = Darwin.chmod(fileURL.path, S_IRUSR | S_IWUSR)
        }
        return processed.hydrated
    }

    func saveConfigs(_ configs: [ProviderInstanceConfig]) throws {
        let previousIDs = Set((cachedConfigs ?? []).map(\.id))
        let nextIDs = Set(configs.map(\.id))
        for removedID in previousIDs.subtracting(nextIDs) {
            credentialStore.deleteSecret(instanceID: removedID, field: .apiKey)
            credentialStore.deleteSecret(instanceID: removedID, field: .serverPassword)
        }
        cachedConfigs = configs
        let persisted = preparePersistedConfigs(configs)
        let data = try encodeConfigEnvelope(persisted)
        try Self.writeSecureFile(data, to: fileURL)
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
        let removedConfigs = current.filter { $0.id == id }
        current.removeAll { $0.id == id }
        credentialStore.deleteSecret(instanceID: id, field: .apiKey)
        credentialStore.deleteSecret(instanceID: id, field: .serverPassword)
        try saveConfigs(current)
        clearModelCache(for: id)
        let supportRoot = fileURL.deletingLastPathComponent()
        for removed in removedConfigs {
            _ = AntigravityDriver.removeManagedProfileDirectory(for: removed, baseSupportDirectory: supportRoot)
        }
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

    /// Returns cached (discovered) models for a single provider instance WITHOUT mixing in `customModelIDs`,
    /// used to distinguish a true warm model cache from user-configured custom model IDs.
    func discoveredCachedModels(for config: ProviderInstanceConfig) -> [ProviderModelDescriptor] {
        loadModelCacheIfNeeded()
        let cacheKey = "\(config.kind.rawValue):\(config.id)"
        return modelCache[cacheKey] ?? []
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

    /// Non-blocking cache lookup for a single provider kind/instance (no CLI/ACP subprocess probes).
    func cachedModels(
        for kind: T3ProviderKind,
        instanceID: String? = nil,
        config overrideConfig: ProviderInstanceConfig? = nil
    ) -> [ProviderModelDescriptor] {
        loadModelCacheIfNeeded()
        let cfg = overrideConfig ?? config(for: kind, instanceID: instanceID)
        let cacheKey = "\(cfg.kind.rawValue):\(cfg.id)"
        var baseModels = modelCache[cacheKey] ?? []
        if baseModels.isEmpty,
           let driverCached = (drivers[cfg.kind] as? AntigravityDriver)?.cachedModels(for: cfg.id),
           !driverCached.isEmpty {
            baseModels = Self.normalizeBaseModels(driverCached)
        }
        return Self.mergingCustomModels(cfg.customModelIDs, kind: cfg.kind, into: baseModels)
    }

    /// Non-blocking cache lookup for slash commands scoped to `(kind, instanceID, cwd)` (no CLI/ACP probes).
    func cachedSlashCommands(
        for kind: T3ProviderKind,
        instanceID: String? = nil,
        config overrideConfig: ProviderInstanceConfig? = nil,
        cwd: URL? = nil
    ) -> [ProviderSlashCommandDescriptor] {
        loadModelCacheIfNeeded()
        let cfg = overrideConfig ?? config(for: kind, instanceID: instanceID)
        let cacheKey = Self.slashCommandCacheKey(kind: cfg.kind, instanceID: cfg.id, cwd: cwd)
        if let cached = slashCommandCache[cacheKey], !cached.isEmpty {
            return cached
        }
        if let driverCached = (drivers[cfg.kind] as? AntigravityDriver)?.cachedSlashCommands(for: cfg.id, cwd: cwd),
           !driverCached.isEmpty {
            return driverCached
        }
        return []
    }

    /// Returns whether non-empty base models are already cached in memory/disk for `(kind, instanceID)`.
    func hasCachedModels(
        for kind: T3ProviderKind,
        instanceID: String? = nil,
        config overrideConfig: ProviderInstanceConfig? = nil
    ) -> Bool {
        loadModelCacheIfNeeded()
        let cfg = overrideConfig ?? config(for: kind, instanceID: instanceID)
        let cacheKey = "\(cfg.kind.rawValue):\(cfg.id)"
        if let cached = modelCache[cacheKey], !cached.isEmpty {
            return true
        }
        if let driverCached = (drivers[cfg.kind] as? AntigravityDriver)?.cachedModels(for: cfg.id),
           !driverCached.isEmpty {
            return true
        }
        return false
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

    /// Returns `true` when `selection` resolves to the Decisions HTTP wire protocol
    /// (either explicitly configured or auto-detected for `mercury-decide` models).
    func usesDecisionsProtocol(for selection: ModelSelection) -> Bool {
        config(for: selection.provider, instanceID: selection.instanceID)
            .resolvedAPIProtocol(forModelID: selection.modelID) == .openAIDecisions
    }

    // MARK: Health, Model Discovery & Session Creation

    func probeHealth(
        for config: ProviderInstanceConfig,
        checkUpdates: Bool = true,
        forceUpdateCheck: Bool = false
    ) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: config.kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: drivers[config.kind]?.transportKind ?? .acp,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        guard let drv = drivers[config.kind] else {
            return ProviderHealthStatus(
                provider: config.kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "No driver registered for \(config.kind.displayName)."
            )
        }
        let rawStatus = await drv.probeHealth(config: config)
        return await ProviderCLIMaintenanceService.shared.enrichHealthStatus(
            rawStatus,
            config: config,
            checkUpdates: checkUpdates,
            forceRefresh: forceUpdateCheck
        )
    }

    func probeAllHealth(
        configs: [ProviderInstanceConfig]? = nil,
        checkUpdates: Bool = false,
        forceUpdateCheck: Bool = false,
        includeDisabled: Bool = false
    ) async -> [ProviderHealthStatus] {
        let allConfigs = configs ?? loadConfigs()
        let targets = includeDisabled ? allConfigs : allConfigs.filter(\.isEnabled)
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
                    let rawStatus: ProviderHealthStatus
                    if let drv {
                        rawStatus = await drv.probeHealth(config: cfg)
                    } else {
                        rawStatus = ProviderHealthStatus(
                            provider: cfg.kind,
                            instanceID: cfg.id,
                            isInstalled: false,
                            isAuthenticated: false,
                            transportKind: .acp,
                            activeAuthMethod: cfg.authMethod,
                            detail: "No driver registered for \(cfg.kind.displayName)."
                        )
                    }
                    let enriched = await ProviderCLIMaintenanceService.shared.enrichHealthStatus(
                        rawStatus,
                        config: cfg,
                        checkUpdates: checkUpdates,
                        forceRefresh: forceUpdateCheck
                    )
                    return (index, enriched)
                }
            }
            var ordered = Array<ProviderHealthStatus?>(repeating: nil, count: targets.count)
            for await (index, status) in group {
                ordered[index] = status
            }
            return ordered.compactMap { $0 }
        }
    }

    /// Enriches already-probed health statuses with installed CLI versions and latest-version advisories.
    func enrichHealthStatuses(
        _ statuses: [ProviderHealthStatus],
        configs: [ProviderInstanceConfig]? = nil,
        checkUpdates: Bool,
        forceUpdateCheck: Bool = false
    ) async -> [ProviderHealthStatus] {
        guard !AppEnvironment.isAppStore else { return statuses }
        let allConfigs = configs ?? loadConfigs()
        let configByID = Dictionary(allConfigs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return await withTaskGroup(of: (Int, ProviderHealthStatus).self) { group in
            for (index, status) in statuses.enumerated() {
                let cfg = status.instanceID.flatMap { configByID[$0] } ?? config(for: status.provider, instanceID: status.instanceID)
                group.addTask {
                    let enriched = await ProviderCLIMaintenanceService.shared.enrichHealthStatus(
                        status,
                        config: cfg,
                        checkUpdates: checkUpdates,
                        forceRefresh: forceUpdateCheck
                    )
                    return (index, enriched)
                }
            }
            var ordered = Array<ProviderHealthStatus?>(repeating: nil, count: statuses.count)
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
        let cacheNeedsMultiplierBackfill = cfg.kind == .codebuddy && (modelCache[cacheKey]?.allSatisfy { $0.creditMultiplier == nil } ?? false)
        let cacheNeedsOpenCodeVariantsBackfill = cfg.kind == .opencode
            && !backfilledOpenCodeVariantsKeys.contains(cacheKey)
            && (modelCache[cacheKey]?.allSatisfy { $0.supportedReasoningEfforts.isEmpty } ?? false)
        if cacheNeedsOpenCodeVariantsBackfill {
            backfilledOpenCodeVariantsKeys.insert(cacheKey)
        }
        if !forceRefresh, !cacheNeedsMultiplierBackfill, !cacheNeedsOpenCodeVariantsBackfill, let cached = modelCache[cacheKey], !cached.isEmpty {
            let merged = Self.mergingCustomModels(cfg.customModelIDs, kind: cfg.kind, into: cached)
            return await Self.mergingCodeBuddyPromotions(into: merged, config: cfg)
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
            return await Self.mergingCodeBuddyPromotions(into: models, config: cfg)
        } catch {
            if shouldPersistForKey, let cached = modelCache[cacheKey], !cached.isEmpty {
                let merged = Self.mergingCustomModels(cfg.customModelIDs, kind: cfg.kind, into: cached)
                return await Self.mergingCodeBuddyPromotions(into: merged, config: cfg)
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

    private static func mergingCodeBuddyPromotions(
        into models: [ProviderModelDescriptor],
        config: ProviderInstanceConfig
    ) async -> [ProviderModelDescriptor] {
        guard config.kind == .codebuddy else { return models }
        let promos = await CodeBuddyAccountService.shared.cachedPromotions(for: config.id)
        guard !promos.isEmpty else { return models }
        let now = Date()
        let preferChinese = Locale.preferredLanguages.first?.hasPrefix("zh") ?? true
        return models.map { model in
            var copy = model
            if copy.promotionLabel == nil {
                copy.promotionLabel = CodeBuddyAccountService.activePromotionLabel(
                    for: model.id,
                    in: promos,
                    at: now,
                    preferChinese: preferChinese
                )
            }
            return copy
        }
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
                if existing.creditMultiplier == nil {
                    existing.creditMultiplier = raw.creditMultiplier
                }
                if existing.promotionLabel == nil {
                    existing.promotionLabel = raw.promotionLabel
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
                    contextWindow: ctx,
                    creditMultiplier: raw.creditMultiplier,
                    promotionLabel: raw.promotionLabel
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
            if let agyDriver = drivers[.agy] as? AntigravityDriver {
                agyDriver.clearCachedModels(forInstanceID: instanceID)
            }
        } else {
            modelCache.removeAll()
            slashCommandCache.removeAll()
            if let agyDriver = drivers[.agy] as? AntigravityDriver {
                agyDriver.clearAllCachedModels()
            }
        }
        persistModelCache()
    }

    /// Removes cached slash command entries scoped to `projectPath` (both raw and symlink-resolved forms)
    /// when a project or worktree is removed from DiffCode.
    func clearSlashCommandCache(forProjectPath projectPath: String) {
        let trimmed = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let agyDriver = drivers[.agy] as? AntigravityDriver {
            agyDriver.clearCachedSlashCommands(forProjectPath: trimmed)
        }
        loadModelCacheIfNeeded()
        let rawNormalized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let resolvedNormalized = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        var suffixes: Set<String> = ["@\(rawNormalized)", "@\(resolvedNormalized)"]
        if trimmed != rawNormalized {
            suffixes.insert("@\(trimmed)")
        }
        let before = slashCommandCache.count
        slashCommandCache = slashCommandCache.filter { key, _ in
            !suffixes.contains(where: { key.hasSuffix($0) })
        }
        if slashCommandCache.count != before {
            persistModelCache()
        }
    }

    /// Injects read-only Git environment variables when a session runs in `.readOnly` or `.disabled` mode
    /// so inspection or one-shot generation never modifies the user's repository or takes `index.lock`.
    nonisolated static func applyingReadOnlyGitEnvironment(
        to config: ProviderInstanceConfig,
        runtimeMode: RuntimeMode
    ) -> ProviderInstanceConfig {
        guard runtimeMode == .readOnly || runtimeMode == .disabled else { return config }
        var updated = config
        if updated.environmentOverrides["GIT_OPTIONAL_LOCKS"] == nil {
            updated.environmentOverrides["GIT_OPTIONAL_LOCKS"] = "0"
        }
        if updated.environmentOverrides["GIT_PAGER"] == nil {
            updated.environmentOverrides["GIT_PAGER"] = "cat"
        }
        if updated.environmentOverrides["GIT_TERMINAL_PROMPT"] == nil {
            updated.environmentOverrides["GIT_TERMINAL_PROMPT"] = "0"
        }
        return updated
    }

    func startSession(
        config overrideConfig: ProviderInstanceConfig? = nil,
        kind: T3ProviderKind? = nil,
        cwd: URL,
        resumeSessionID: String? = nil,
        runtimeMode: RuntimeMode = .approvalRequired,
        modelSelection: ModelSelection? = nil,
        jsonSchema: String? = nil
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let resolvedKind = overrideConfig?.kind ?? modelSelection?.provider ?? kind ?? .agy
        let rawConfig = overrideConfig ?? config(for: resolvedKind, instanceID: modelSelection?.instanceID)
        guard rawConfig.isEnabled else {
            throw ProviderDriverError.configurationInvalid(rawConfig.kind, detail: "Provider instance '\(rawConfig.label)' is disabled.")
        }
        guard let drv = drivers[rawConfig.kind] else {
            throw ProviderDriverError.notInstalled(rawConfig.kind, detail: "Driver not registered")
        }
        let cfg = Self.applyingReadOnlyGitEnvironment(to: rawConfig, runtimeMode: runtimeMode)
        if let schema = ProviderInstanceConfig.nonEmpty(jsonSchema),
           let structuredDriver = drv as? any StructuredOutputSupportingDriver {
            return try await structuredDriver.startSession(
                config: cfg,
                cwd: cwd,
                resumeSessionID: resumeSessionID,
                runtimeMode: runtimeMode,
                modelSelection: modelSelection,
                jsonSchema: schema
            )
        }
        return try await drv.startSession(
            config: cfg,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
    }

    /// Maps structured `ToolCallStatus` lifecycle states to the normalized status strings expected by `AgentConversation`.
    static func legacyToolActivityStatus(for status: ToolCallStatus) -> String {
        switch status {
        case .outputAvailable:
            return "completed"
        case .outputError:
            return "failed"
        case .outputDenied, .permissionDenied:
            return "rejected"
        case .cancelled:
            return "cancelled"
        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested, .approvalResponded:
            return "running"
        }
    }

    /// Default wall-clock cap for `generateTextWithStream` when no explicit `maxTotalTimeoutSeconds` is provided.
    static func defaultMaxTotalTimeout(for idleTimeout: TimeInterval) -> TimeInterval {
        max(idleTimeout * 4, idleTimeout)
    }

    /// Runs a one-shot `T3ProviderSession` for `modelSelection`, forwarding mapped `AgentStreamEvent`s,
    /// full `ProviderStreamDelta`s, and optional interactive runtime requests, and returning trimmed text + optional session ID.
    /// When `persistSession` is `false` and `resumeSessionID` is `nil`, deletes the freshly created provider-side session after closing so one-shot tasks do not accumulate orphan files.
    /// - Parameters:
    ///   - timeoutSeconds: Per-activity idle timeout reset on each streamed `ProviderStreamDelta` (and after interactive requests).
    ///   - maxTotalTimeoutSeconds: Optional hard wall-clock cap across the entire call (defaults to `4 × timeoutSeconds`).
    func generateTextWithStream(
        prompt: String,
        modelSelection: ModelSelection,
        cwd: URL? = nil,
        runtimeMode: RuntimeMode = .disabled,
        resumeSessionID: String? = nil,
        persistSession: Bool = false,
        jsonSchema: String? = nil,
        environmentOverrides: [String: String] = [:],
        timeoutSeconds: TimeInterval = 120,
        maxTotalTimeoutSeconds: TimeInterval? = nil,
        maxPermissionDeniedRecoveries: Int = 2,
        onEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil,
        onDelta: (@Sendable (ProviderStreamDelta) -> Void)? = nil,
        onRuntimeRequest: (@Sendable (_ delta: ProviderStreamDelta, _ session: any T3ProviderSession) async -> Void)? = nil
    ) async throws -> AgentGenerateResult {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let rawConfig: ProviderInstanceConfig = {
            var cfg = config(for: modelSelection.provider, instanceID: modelSelection.instanceID)
            for (key, value) in environmentOverrides {
                cfg.environmentOverrides[key] = value
            }
            return cfg
        }()
        let resolvedDriver = drivers[rawConfig.kind]
        let session = try await startSession(
            config: rawConfig,
            kind: modelSelection.provider,
            cwd: workDir,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: jsonSchema
        )
        let holder = OneShotSessionHolder(session: session)
        let requestTracker = OneShotRuntimeRequestTracker()
        let collector = OneShotDeltaCollector()
        let shouldDeleteEphemeralSession = !persistSession && (resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let resolveCleanupSessionID: @Sendable (String?) -> String? = { explicitSID in
            let rawSID = session.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
            return explicitSID ?? collector.summary().sessionID ?? (rawSID.isEmpty ? nil : rawSID)
        }
        let scheduleCleanupEphemeralSession: @Sendable (String?) -> Void = { explicitSID in
            let candidate = resolveCleanupSessionID(explicitSID)
            Task.detached(priority: .utility) {
                await holder.closeAndDeleteEphemeralOnce(
                    shouldDelete: shouldDeleteEphemeralSession,
                    driver: resolvedDriver,
                    config: rawConfig,
                    sessionID: candidate
                )
            }
        }
        let effectiveIdleTimeout = max(0.01, timeoutSeconds)
        let effectiveTotalTimeout = max(
            effectiveIdleTimeout,
            maxTotalTimeoutSeconds ?? Self.defaultMaxTotalTimeout(for: effectiveIdleTimeout)
        )
        let watchdog = OneShotTimeoutWatchdog(
            provider: modelSelection.provider,
            idleTimeout: effectiveIdleTimeout,
            maxTotalTimeout: effectiveTotalTimeout
        )
        defer {
            watchdog.cancel()
            requestTracker.cancelAll()
        }

        do {
            let generated: AgentGenerateResult = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: AgentGenerateResult.self) { group in
                    group.addTask {
                        var currentPrompt = prompt
                        var recoveryCount = 0
                        var lastDenial: (summary: String, reason: String)?

                        while true {
                            try Task.checkCancellation()
                            collector.beginAttempt()
                            watchdog.touch()
                            try await session.sendPrompt(
                                currentPrompt,
                                attachments: [],
                                interactionMode: .default,
                                runtimeMode: runtimeMode,
                                modelSelection: modelSelection
                            ) { delta in
                                watchdog.touch()
                                collector.append(delta)
                                onDelta?(delta)
                                if let onRuntimeRequest {
                                    switch delta {
                                    case .permissionRequested, .userInputRequested:
                                        requestTracker.spawn {
                                            await onRuntimeRequest(delta, session)
                                            watchdog.touch()
                                        }
                                    default:
                                        break
                                    }
                                }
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
                                            status: Self.legacyToolActivityStatus(for: status),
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
                            if let latest = summary.denials.last {
                                lastDenial = latest
                            }
                            let trimmed = summary.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedPostDenial = summary.postDenialText.trimmingCharacters(in: .whitespacesAndNewlines)
                            let hasUsableText = summary.denials.isEmpty ? !trimmed.isEmpty : !trimmedPostDenial.isEmpty

                            // Mirror ACPTransport's soft-denial recovery for drivers that do not recover inside `sendPrompt`:
                            // when read-only policy rejects a tool call and no text is emitted after the rejection,
                            // instruct the same session to skip the blocked command and finish generating the response.
                            if !session.handlesReadOnlyDenialRecoveryInternally,
                               runtimeMode == .readOnly,
                               !hasUsableText,
                               !summary.denials.isEmpty,
                               recoveryCount < max(0, maxPermissionDeniedRecoveries),
                               let latest = summary.denials.last {
                                recoveryCount += 1
                                let note = "Tool call blocked (\(latest.reason)); instructing agent to continue without it (\(recoveryCount)/\(maxPermissionDeniedRecoveries))…"
                                onEvent?(.statusNote(note))
                                onDelta?(.statusNote(note))
                                currentPrompt = ACPTransport.makePermissionDeniedRecoveryPrompt(blocked: summary.denials)
                                continue
                            }

                            if !hasUsableText {
                                if let failure = summary.failure {
                                    throw ProviderDriverError.protocolError(modelSelection.provider, detail: failure)
                                }
                                if let denied = summary.denials.last ?? lastDenial {
                                    throw ProviderDriverError.protocolError(
                                        modelSelection.provider,
                                        detail: "Read-only policy rejected tool call (\(denied.summary)): \(denied.reason)"
                                    )
                                }
                            }
                            let finalText = summary.denials.isEmpty ? trimmed : (trimmedPostDenial.isEmpty ? trimmed : trimmedPostDenial)
                            let rawSID = session.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
                            let sid = summary.sessionID ?? (rawSID.isEmpty ? nil : rawSID)
                            return AgentGenerateResult(text: finalText, sessionID: sid)
                        }
                    }
                    group.addTask {
                        try await watchdog.waitForTimeout()
                    }
                    defer {
                        watchdog.cancel()
                        group.cancelAll()
                    }
                    guard let first = try await group.next() else {
                        throw ProviderDriverError.timedOut(modelSelection.provider, operation: "one-shot generation")
                    }
                    return first
                }
            } onCancel: {
                watchdog.cancel()
                requestTracker.cancelAll()
                scheduleCleanupEphemeralSession(nil)
            }
            watchdog.cancel()
            requestTracker.cancelAll()
            await holder.closeAndDeleteEphemeralOnce(
                shouldDelete: shouldDeleteEphemeralSession,
                driver: resolvedDriver,
                config: rawConfig,
                sessionID: resolveCleanupSessionID(generated.sessionID)
            )
            return generated
        } catch {
            watchdog.cancel()
            requestTracker.cancelAll()
            await holder.closeAndDeleteEphemeralOnce(
                shouldDelete: shouldDeleteEphemeralSession,
                driver: resolvedDriver,
                config: rawConfig,
                sessionID: resolveCleanupSessionID(nil)
            )
            if watchdog.isTimedOut && !Task.isCancelled {
                throw ProviderDriverError.timedOut(modelSelection.provider, operation: "one-shot generation")
            }
            throw error
        }
    }

    /// Runs an ephemeral disabled-tools one-shot session to collect streamed `.messageDelta` text chunks.
    func generateOneShotText(
        prompt: String,
        modelSelection: ModelSelection,
        cwd: URL? = nil,
        jsonSchema: String? = nil,
        timeoutSeconds: TimeInterval = 25,
        maxTotalTimeoutSeconds: TimeInterval? = nil
    ) async throws -> String {
        try await generateTextWithStream(
            prompt: prompt,
            modelSelection: modelSelection,
            cwd: cwd,
            runtimeMode: .disabled,
            resumeSessionID: nil,
            persistSession: false,
            jsonSchema: jsonSchema,
            timeoutSeconds: timeoutSeconds,
            maxTotalTimeoutSeconds: maxTotalTimeoutSeconds,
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
    private var postDenialChunks: [String] = []
    private var sawDenial = false
    private var failureDetail: String?
    private var sessionID: String?
    private var denials: [(summary: String, reason: String)] = []

    func beginAttempt() {
        lock.lock()
        defer { lock.unlock() }
        chunks.removeAll(keepingCapacity: true)
        postDenialChunks.removeAll(keepingCapacity: true)
        sawDenial = false
        failureDetail = nil
        denials.removeAll(keepingCapacity: true)
    }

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
            if sawDenial {
                postDenialChunks.append(text)
            }
        case .turnFailed(let detail):
            failureDetail = detail
        case .toolCallUpdated(let id, let title, let status, _, let output)
            where status == .permissionDenied || status == .outputDenied:
            let summary = title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
                : id
            let reason = output?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? output!.trimmingCharacters(in: .whitespacesAndNewlines)
                : "command blocked by read-only policy"
            denials.append((summary: summary, reason: reason))
            sawDenial = true
            postDenialChunks.removeAll(keepingCapacity: true)
        default:
            break
        }
    }

    func summary() -> (
        text: String,
        postDenialText: String,
        failure: String?,
        sessionID: String?,
        denials: [(summary: String, reason: String)]
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (chunks.joined(), postDenialChunks.joined(), failureDetail, sessionID, denials)
    }
}

/// Dual-timer watchdog for `ProviderRegistry.generateTextWithStream`:
/// - `idleTimer`: resets whenever a stream delta or activity occurs, failing fast on true stalls.
/// - `totalTimer`: absolute wall-clock cap preventing runaway streams.
private final class OneShotTimeoutWatchdog: @unchecked Sendable {
    private enum State {
        case active
        case timedOut
        case cancelled
    }

    private let lock = NSLock()
    private let provider: T3ProviderKind
    private let idleTimeoutMs: Int
    private let idleTimer: DispatchSourceTimer
    private let totalTimer: DispatchSourceTimer
    private var state: State = .active
    private var continuation: CheckedContinuation<AgentGenerateResult, Error>?

    init(
        provider: T3ProviderKind,
        idleTimeout: TimeInterval,
        maxTotalTimeout: TimeInterval
    ) {
        self.provider = provider
        let queue = DispatchQueue(label: "com.dif.providerregistry.oneshot.watchdog", qos: .utility)
        let resolvedIdleMs = max(10, Int((idleTimeout * 1000).rounded()))
        let resolvedTotalMs = max(resolvedIdleMs, Int((maxTotalTimeout * 1000).rounded()))
        self.idleTimeoutMs = resolvedIdleMs

        let idle = DispatchSource.makeTimerSource(queue: queue)
        let total = DispatchSource.makeTimerSource(queue: queue)
        self.idleTimer = idle
        self.totalTimer = total

        idle.schedule(deadline: .now() + .milliseconds(resolvedIdleMs))
        idle.setEventHandler { [weak self] in
            self?.fireTimeout()
        }

        total.schedule(deadline: .now() + .milliseconds(resolvedTotalMs))
        total.setEventHandler { [weak self] in
            self?.fireTimeout()
        }

        idle.resume()
        total.resume()
    }

    deinit {
        cancel()
    }

    var isTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .timedOut
    }

    func touch() {
        lock.lock()
        defer { lock.unlock() }
        guard state == .active else { return }
        idleTimer.schedule(deadline: .now() + .milliseconds(idleTimeoutMs))
    }

    func waitForTimeout() async throws -> AgentGenerateResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AgentGenerateResult, Error>) in
                register(cont)
            }
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        let cont: CheckedContinuation<AgentGenerateResult, Error>?
        lock.lock()
        guard state == .active else {
            cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(throwing: CancellationError())
            return
        }
        state = .cancelled
        idleTimer.cancel()
        totalTimer.cancel()
        cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: CancellationError())
    }

    private func register(_ cont: CheckedContinuation<AgentGenerateResult, Error>) {
        let immediateError: Error?
        let supersededContinuation: CheckedContinuation<AgentGenerateResult, Error>?
        lock.lock()
        if Task.isCancelled {
            if state == .active {
                state = .cancelled
                idleTimer.cancel()
                totalTimer.cancel()
            }
            supersededContinuation = continuation
            continuation = nil
            immediateError = CancellationError()
        } else {
            switch state {
            case .active:
                supersededContinuation = continuation
                continuation = cont
                immediateError = nil
            case .timedOut:
                supersededContinuation = nil
                immediateError = ProviderDriverError.timedOut(provider, operation: "one-shot generation")
            case .cancelled:
                supersededContinuation = nil
                immediateError = CancellationError()
            }
        }
        lock.unlock()
        supersededContinuation?.resume(throwing: CancellationError())
        if let immediateError {
            cont.resume(throwing: immediateError)
        }
    }

    private func fireTimeout() {
        let cont: CheckedContinuation<AgentGenerateResult, Error>?
        lock.lock()
        guard state == .active else {
            lock.unlock()
            return
        }
        state = .timedOut
        idleTimer.cancel()
        totalTimer.cancel()
        cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: ProviderDriverError.timedOut(provider, operation: "one-shot generation"))
    }
}

private actor OneShotSessionHolder {
    private var session: (any T3ProviderSession)?
    private var closeTask: Task<Void, Never>?
    private var hasScheduledDelete = false

    init(session: any T3ProviderSession) {
        self.session = session
    }

    func closeIfNeeded() async {
        if let existing = closeTask {
            await existing.value
            return
        }
        guard let active = session else { return }
        session = nil
        let task = Task {
            await active.close()
        }
        closeTask = task
        await task.value
    }

    func closeAndDeleteEphemeralOnce(
        shouldDelete: Bool,
        driver: (any T3ProviderDriver)?,
        config: ProviderInstanceConfig,
        sessionID: String?
    ) async {
        let fallbackSID = session?.sessionID
        let shouldTriggerDelete = !hasScheduledDelete && shouldDelete && driver != nil
        if shouldTriggerDelete {
            hasScheduledDelete = true
        }
        await closeIfNeeded()
        guard shouldTriggerDelete, let driver else { return }
        let resolvedSID = [sessionID, fallbackSID]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        if let resolvedSID {
            Task.detached(priority: .utility) {
                await driver.deleteSession(config: config, sessionID: resolvedSID, childSessionIDs: [])
            }
        }
    }
}

private final class OneShotRuntimeRequestTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var isCancelled = false

    func spawn(_ operation: @escaping @Sendable () async -> Void) {
        let id = UUID()
        lock.lock()
        if isCancelled {
            lock.unlock()
            return
        }
        let task = Task { [weak self] in
            await operation()
            self?.remove(id: id)
        }
        tasks[id] = task
        lock.unlock()
    }

    private func remove(id: UUID) {
        lock.lock()
        tasks.removeValue(forKey: id)
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        isCancelled = true
        let active = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for task in active {
            task.cancel()
        }
    }
}
