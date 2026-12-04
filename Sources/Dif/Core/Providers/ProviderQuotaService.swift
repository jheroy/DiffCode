import Foundation

/// Fetches, caches, and normalizes rate-limit & quota snapshots across built-in providers
/// (`Antigravity`, `Codex`, `Claude Code`, `OpenCode`, `Grok`) and user-configured custom JSON scripts.
actor ProviderQuotaService {
    static let shared = ProviderQuotaService()

    struct CatalogItem: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let shortLabel: String?
        let brandIcon: ProviderQuotaIconBrand?
    }

    private final class CoalescedFlight: @unchecked Sendable {
        let id: UUID
        let task: Task<ProviderQuotaSnapshot, Never>
        var waiters: Int = 0

        init(id: UUID, task: Task<ProviderQuotaSnapshot, Never>) {
            self.id = id
            self.task = task
        }
    }

    struct CodeBuddyQuotaEntry: Equatable, Sendable {
        var reading: CodeBuddyModelQuotaReading
        var observedAt: Date
    }

    private struct CodeBuddyRuntimeObservation: Sendable {
        var quotasByModelKey: [String: CodeBuddyQuotaEntry] = [:]
        var latestModelID: String?
        var latestModelObservedAt: Date?
        var lastTurnCredits: Double?
        var lastTurnOriginalCredits: Double?
        var lastTurnAt: Date?
    }

    private struct CodeBuddyRemoteBalanceState: Sendable {
        var summary: CodeBuddyCreditsSummary
        var localDeducted: Double = 0
        var deductedByTurnID: [String: Double] = [:]
        var lastError: String? = nil
    }

    private var cacheByInstanceID: [String: ProviderQuotaSnapshot] = [:]
    private var cachedModelKeyByInstanceID: [String: String] = [:]
    private var inFlightByInstanceID: [String: CoalescedFlight] = [:]
    private var codebuddyRuntimeByHomePath: [String: CodeBuddyRuntimeObservation] = [:]
    private var codebuddyRemoteBalanceByInstanceID: [String: CodeBuddyRemoteBalanceState] = [:]
    private var codebuddyInitialFetchAttemptedInstanceIDs: Set<String> = []
    private let minimumAutoRefreshInterval: TimeInterval = 45

    private let realHomeDirectory: String
    private let urlSession: URLSession

    init(
        realHomeDirectory: String = Sandbox.realHome,
        urlSession: URLSession = .shared
    ) {
        self.realHomeDirectory = realHomeDirectory
        self.urlSession = urlSession
    }

    // MARK: - Known Quota Catalog & Filtering

    nonisolated static func defaultCatalog(for kind: T3ProviderKind) -> [CatalogItem] {
        switch kind {
        case .agy:
            return [
                CatalogItem(id: "gemini-5h", title: L("Gemini 5h Limit", "Gemini 5 小时用量"), shortLabel: "5h", brandIcon: .gemini),
                CatalogItem(id: "gemini-weekly", title: L("Gemini Weekly Limit", "Gemini 周用量"), shortLabel: L("7d", "周"), brandIcon: .gemini),
                CatalogItem(id: "3p-5h", title: L("Claude 5h Limit", "Claude 5 小时用量"), shortLabel: "5h", brandIcon: .claude),
                CatalogItem(id: "3p-weekly", title: L("Claude Weekly Limit", "Claude 周用量"), shortLabel: L("7d", "周"), brandIcon: .claude),
            ]
        case .codex:
            return [
                CatalogItem(id: "session", title: L("5h Session Limit", "5 小时用量"), shortLabel: "5h", brandIcon: nil),
                CatalogItem(id: "weekly", title: L("Weekly Limit", "周用量"), shortLabel: L("7d", "周"), brandIcon: nil),
                CatalogItem(id: "monthly", title: L("Monthly Limit", "月用量"), shortLabel: L("30d", "月"), brandIcon: nil),
            ]
        case .claude:
            return [
                CatalogItem(id: "five_hour", title: L("5h Session Limit", "5 小时用量"), shortLabel: "5h", brandIcon: .claude),
                CatalogItem(id: "seven_day", title: L("Weekly Limit", "周用量"), shortLabel: L("7d", "周"), brandIcon: .claude),
                CatalogItem(id: "monthly_spend", title: L("Monthly Extra Spend", "月度额外额度"), shortLabel: "$", brandIcon: .claude),
            ]
        case .opencode:
            return [
                CatalogItem(id: "go_rolling", title: L("Go 5h Limit", "Go 5 小时用量"), shortLabel: "5h", brandIcon: .opencode),
                CatalogItem(id: "go_weekly", title: L("Go Weekly Limit", "Go 周用量"), shortLabel: L("7d", "周"), brandIcon: .opencode),
                CatalogItem(id: "go_monthly", title: L("Go Monthly Limit", "Go 月用量"), shortLabel: L("30d", "月"), brandIcon: .opencode),
            ]
        case .grok:
            return [
                CatalogItem(id: "subscription", title: L("Subscription Limit", "订阅用量"), shortLabel: L("Plan", "套餐"), brandIcon: .grok),
            ]
        case .codebuddy:
            return [
                CatalogItem(id: "total_credits", title: L("Total Credits", "账户总积分"), shortLabel: L("Credits", "积分"), brandIcon: .codebuddy),
                CatalogItem(id: "model_quota", title: L("Model Quota", "模型配额"), shortLabel: L("Quota", "配额"), brandIcon: .codebuddy),
                CatalogItem(id: "credits_today", title: L("Today Credits", "今日积分"), shortLabel: L("Today", "今日"), brandIcon: .codebuddy),
            ]
        case .pi, .kiro, .fx, .acpCustom, .openAIAPI, .anthropicAPI:
            return []
        }
    }

    nonisolated static func visibleItems(
        from snapshot: ProviderQuotaSnapshot,
        config: ProviderInstanceConfig?
    ) -> [ProviderQuotaItem] {
        let hidden = Set(config?.hiddenQuotaItemIDs ?? [])
        return snapshot.items.filter { !hidden.contains($0.id) }
    }

    nonisolated static func exampleUsageScript() -> String {
        """
        cat <<'JSON'
        {
          "items": [
            { "id": "balance", "label": "余额", "value": "$18.40", "remainingPercent": 74 },
            { "id": "daily", "label": "日限额", "shortLabel": "24h", "remainingPercent": 88 }
          ]
        }
        JSON
        """
    }

    func cachedSnapshot(for instanceID: String) -> ProviderQuotaSnapshot? {
        cacheByInstanceID[instanceID]
    }

    func fetchQuota(
        for config: ProviderInstanceConfig,
        preferredModelID: String? = nil,
        forceRefresh: Bool = false
    ) async -> ProviderQuotaSnapshot {
        let modelCacheKey = config.kind == .codebuddy ? (Self.normalizeCodeBuddyModelKey(preferredModelID) ?? "") : ""
        if !forceRefresh,
           let cached = cacheByInstanceID[config.id],
           cachedModelKeyByInstanceID[config.id] == modelCacheKey,
           Date().timeIntervalSince(cached.fetchedAt) < minimumAutoRefreshInterval {
            return cached
        }

        guard !AppEnvironment.isAppStore else {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: nil,
                errorMessage: nil
            )
        }

        if Task.isCancelled {
            return cacheByInstanceID[config.id] ?? ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: nil,
                errorMessage: nil
            )
        }

        let flight: CoalescedFlight
        if let existing = inFlightByInstanceID[config.id],
           !forceRefresh,
           config.kind != .codebuddy || cachedModelKeyByInstanceID[config.id] == modelCacheKey {
            flight = existing
        } else {
            let flightID = UUID()
            let created = CoalescedFlight(id: flightID, task: Task { [self] in
                await self.executeFetchQuota(
                    for: config,
                    preferredModelID: preferredModelID,
                    modelCacheKey: modelCacheKey,
                    forceRefresh: forceRefresh,
                    flightID: flightID
                )
            })
            inFlightByInstanceID[config.id] = created
            flight = created
        }
        flight.waiters += 1

        final class WaiterReleasedFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var released = false
            func tryClaimRelease() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if released { return false }
                released = true
                return true
            }
        }
        let releaseFlag = WaiterReleasedFlag()
        let instanceID = config.id

        let snapshot = await withTaskCancellationHandler {
            let value = await flight.task.value
            if releaseFlag.tryClaimRelease() {
                releaseFlightWaiter(instanceID: instanceID, flightID: flight.id, cancelIfIdle: false)
            }
            return value
        } onCancel: {
            if releaseFlag.tryClaimRelease() {
                Task { [weak self] in
                    await self?.releaseFlightWaiter(instanceID: instanceID, flightID: flight.id, cancelIfIdle: true)
                }
            }
        }
        return snapshot
    }

    private func releaseFlightWaiter(instanceID: String, flightID: UUID, cancelIfIdle: Bool) {
        guard let current = inFlightByInstanceID[instanceID], current.id == flightID else { return }
        current.waiters = max(0, current.waiters - 1)
        if current.waiters == 0 {
            inFlightByInstanceID.removeValue(forKey: instanceID)
            if cancelIfIdle {
                current.task.cancel()
            }
        }
    }

    private func executeFetchQuota(
        for config: ProviderInstanceConfig,
        preferredModelID: String?,
        modelCacheKey: String,
        forceRefresh: Bool,
        flightID: UUID
    ) async -> ProviderQuotaSnapshot {
        defer {
            if inFlightByInstanceID[config.id]?.id == flightID {
                inFlightByInstanceID.removeValue(forKey: config.id)
            }
        }
        let snapshot: ProviderQuotaSnapshot
        if let customScript = ProviderInstanceConfig.nonEmpty(config.usageScript) {
            snapshot = await runCustomUsageScript(customScript, config: config)
        } else {
            switch config.kind {
            case .agy:
                snapshot = await fetchAntigravityQuota(for: config)
            case .codex:
                snapshot = await fetchCodexQuota(for: config)
            case .claude:
                snapshot = await fetchClaudeQuota(for: config)
            case .opencode:
                snapshot = await fetchOpenCodeQuota(for: config)
            case .grok:
                snapshot = await fetchGrokQuota(for: config)
            case .codebuddy:
                snapshot = await fetchCodeBuddyQuota(
                    for: config,
                    preferredModelID: preferredModelID,
                    forceRefresh: forceRefresh
                )
            case .pi, .kiro, .fx, .acpCustom, .openAIAPI, .anthropicAPI:
                snapshot = ProviderQuotaSnapshot(
                    instanceID: config.id,
                    provider: config.kind,
                    items: [],
                    sourceDescription: nil,
                    errorMessage: nil
                )
            }
        }

        if Task.isCancelled {
            return cacheByInstanceID[config.id] ?? snapshot
        }

        if !snapshot.items.isEmpty || snapshot.errorMessage == nil || cacheByInstanceID[config.id] == nil {
            cacheByInstanceID[config.id] = snapshot
            cachedModelKeyByInstanceID[config.id] = modelCacheKey
            return snapshot
        }

        // Preserve last good reading if transient network/daemon failure occurs during auto-refresh.
        if !forceRefresh, var prior = cacheByInstanceID[config.id], !prior.items.isEmpty {
            prior.errorMessage = snapshot.errorMessage
            return prior
        }
        return snapshot
    }

    // MARK: - Antigravity Quota (Local Daemon Fast-Path -> Official `agy -p /usage --output-format json`)

    private func fetchAntigravityQuota(for config: ProviderInstanceConfig) async -> ProviderQuotaSnapshot {
        if config.authMethod == .geminiApiKey || config.authMethod == .agentPlatform || config.authMethod == .apiKey {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .agy, items: [])
        }

        let isolatedHome = ProviderInstanceConfig.expandTildePath(
            config.isolatedHomePath,
            homeDirectory: realHomeDirectory
        )

        var daemonDirs: [URL] = []
        if let isolatedHome {
            daemonDirs.append(URL(fileURLWithPath: isolatedHome, isDirectory: true).appendingPathComponent("daemon", isDirectory: true))
        } else {
            daemonDirs.append(URL(fileURLWithPath: realHomeDirectory, isDirectory: true).appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true))
            daemonDirs.append(URL(fileURLWithPath: realHomeDirectory, isDirectory: true).appendingPathComponent(".gemini/antigravity-cli/daemon", isDirectory: true))
            daemonDirs.append(URL(fileURLWithPath: realHomeDirectory, isDirectory: true).appendingPathComponent(".gemini/antigravity-acp/daemon", isDirectory: true))
        }

        // Fast-path: query live local Antigravity Language Server loopback RPC when already running (~10-50ms).
        for dir in daemonDirs {
            if let snapshot = await fetchAntigravityDaemonQuota(daemonDir: dir, config: config) {
                return snapshot
            }
        }

        // Authoritative CLI fallback: ask official `agy -p /usage --output-format json` (handles OAuth refresh & isolation).
        if let cliSnapshot = await fetchAntigravityCLIQuota(for: config) {
            return cliSnapshot
        }

        return ProviderQuotaSnapshot(instanceID: config.id, provider: .agy, items: [])
    }

    private func fetchAntigravityDaemonQuota(
        daemonDir: URL,
        config: ProviderInstanceConfig
    ) async -> ProviderQuotaSnapshot? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: daemonDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let hubFiles = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d1 > d2
            }

        for hubURL in hubFiles {
            guard let data = try? Data(contentsOf: hubURL),
                  let obj = try? JSONValue.decode(from: data),
                  let httpPort = obj["httpPort"]?.intValue, httpPort > 0 else {
                continue
            }
            if let pid = obj["pid"]?.intValue, pid > 0 {
                // Skip stale lock files from exited daemon processes immediately.
                if Darwin.kill(pid_t(pid), 0) != 0 && errno == ESRCH {
                    continue
                }
            }
            let csrf = obj["csrfToken"]?.stringValue ?? ""
            guard let rpcURL = URL(string: "http://127.0.0.1:\(httpPort)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") else {
                continue
            }
            var req = URLRequest(url: rpcURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 3.0
            req.httpBody = Data("{}".utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            if !csrf.isEmpty {
                req.setValue(csrf, forHTTPHeaderField: "x-codeium-csrf-token")
            }
            guard let (respData, resp) = try? await urlSession.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                continue
            }
            let items = Self.parseAntigravityQuotaSummary(from: respData)
            if !items.isEmpty {
                return ProviderQuotaSnapshot(
                    instanceID: config.id,
                    provider: .agy,
                    items: items,
                    sourceDescription: "Antigravity Language Server"
                )
            }
        }
        return nil
    }

    private func fetchAntigravityCLIQuota(for config: ProviderInstanceConfig) async -> ProviderQuotaSnapshot? {
        let driver = AntigravityDriver(userHome: realHomeDirectory)
        guard let exe = driver.resolveExecutablePath(config: config),
              let profile = try? driver.prepareProfile(for: config) else {
            return nil
        }

        let env = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: LocalAgentEnvironment.environment(),
            config: config,
            profileDirectory: profile
        )

        let output: AgentSubprocess.Output
        do {
            output = try await AgentSubprocess.runOneShot(
                provider: .agy,
                executable: exe,
                arguments: ["-p", "/usage", "--output-format", "json"],
                environment: env,
                workingDirectory: FileManager.default.temporaryDirectory,
                stdinData: nil,
                timeout: 18.0,
                killGracePeriod: 0.5
            )
        } catch is CancellationError {
            return nil
        } catch LocalAgentError.timedOut {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: .agy,
                items: [],
                sourceDescription: "Antigravity CLI (/usage)",
                errorMessage: L("`agy -p /usage` timed out after 18s.", "`agy -p /usage` 查询超过 18 秒已超时。")
            )
        } catch {
            return nil
        }

        let outData = output.stdout
        let errData = output.stderr
        guard output.status == 0 else {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: .agy,
                items: [],
                sourceDescription: "Antigravity CLI (/usage)",
                errorMessage: errText.isEmpty ? "agy exit \(output.status)" : errText
            )
        }

        let items = Self.parseAntigravityQuotaSummary(from: outData)
        if !items.isEmpty {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: .agy,
                items: items,
                sourceDescription: "Antigravity CLI (/usage)"
            )
        }
        if let root = try? JSONValue.decode(from: outData),
           let status = root["status"]?.stringValue,
           status != "SUCCESS" {
            let errMsg = root["error"]?.stringValue ?? root["response"]?.stringValue ?? "agy usage returned \(status)"
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: .agy,
                items: [],
                sourceDescription: "Antigravity CLI (/usage)",
                errorMessage: errMsg
            )
        }
        return nil
    }

    // MARK: - Codex Quota

    private func fetchCodexQuota(for config: ProviderInstanceConfig) async -> ProviderQuotaSnapshot {
        if config.endpointURL != nil || config.authMethod == .apiKey {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .codex, items: [])
        }
        let home = ProviderInstanceConfig.expandTildePath(
            config.shadowHomePath ?? config.isolatedHomePath,
            homeDirectory: realHomeDirectory
        ) ?? (realHomeDirectory as NSString).appendingPathComponent(".codex")

        let authURL = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("auth.json")
        if let data = try? Data(contentsOf: authURL),
           let json = try? JSONValue.decode(from: data),
           let tokens = json["tokens"],
           let accessToken = tokens["access_token"]?.stringValue,
           !accessToken.isEmpty,
           let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 6.0
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
            req.setValue("Codex Desktop", forHTTPHeaderField: "Originator")
            if let accountID = tokens["account_id"]?.stringValue, !accountID.isEmpty {
                req.setValue(accountID, forHTTPHeaderField: "Chatgpt-Account-Id")
            }
            if let (respData, resp) = try? await urlSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                let items = Self.parseCodexWhamUsage(from: respData)
                if !items.isEmpty {
                    return ProviderQuotaSnapshot(
                        instanceID: config.id,
                        provider: .codex,
                        items: items,
                        sourceDescription: "ChatGPT WHAM API"
                    )
                }
            }
        }

        if let rpcItems = await probeCodexAppServerRateLimits(config: config), !rpcItems.isEmpty {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: .codex,
                items: rpcItems,
                sourceDescription: "Codex App-Server RPC"
            )
        }

        if config.isolatedHomePath == nil && config.shadowHomePath == nil,
           let cached = readT3CachedUsageLimits(candidateFileNames: [config.id, "codex"], provider: .codex) {
            return cached
        }
        return ProviderQuotaSnapshot(instanceID: config.id, provider: .codex, items: [])
    }

    private func probeCodexAppServerRateLimits(config: ProviderInstanceConfig) async -> [ProviderQuotaItem]? {
        let driver = CodexDriver()
        guard case .appServer(let executable) = driver.resolveExecutable(config: config) else {
            return nil
        }
        let env = driver.buildEnvironment(config: config)
        let cwd = URL(fileURLWithPath: realHomeDirectory, isDirectory: true)
        guard let proc = try? InteractiveLineProcess(
            executable: executable,
            arguments: CodexDriver.appServerArguments(),
            environment: env,
            workingDirectory: cwd
        ) else {
            return nil
        }
        let rpc = JSONRPCConnection(provider: .codex, process: proc)
        defer {
            Task { await rpc.close() }
        }
        do {
            _ = try await rpc.request(
                method: "initialize",
                params: CodexDriver.makeInitializeParams(),
                timeout: 4.0
            )
            try await rpc.notify(method: "initialized", params: .object([:]))
            let result = try await rpc.request(method: "account/rateLimits/read", params: nil, timeout: 4.0)
            return Self.parseCodexRateLimitsRPC(result)
        } catch {
            return nil
        }
    }

    // MARK: - Claude Quota

    private func fetchClaudeQuota(for config: ProviderInstanceConfig) async -> ProviderQuotaSnapshot {
        if config.endpointURL != nil || config.authMethod == .apiKey {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .claude, items: [])
        }
        let claudeHome = ProviderInstanceConfig.expandTildePath(
            config.isolatedHomePath,
            homeDirectory: realHomeDirectory
        ) ?? (realHomeDirectory as NSString).appendingPathComponent(".claude")

        let credURL = URL(fileURLWithPath: claudeHome, isDirectory: true).appendingPathComponent(".credentials.json")
        if let data = try? Data(contentsOf: credURL),
           let json = try? JSONValue.decode(from: data),
           let token = json["claudeAiOauth"]?["accessToken"]?.stringValue,
           !token.isEmpty,
           let url = URL(string: "https://api.anthropic.com/api/oauth/usage") {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 6.0
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            req.setValue("claude-code/2.1.332", forHTTPHeaderField: "User-Agent")
            if let (respData, resp) = try? await urlSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                let items = Self.parseClaudeOAuthUsage(from: respData)
                if !items.isEmpty {
                    return ProviderQuotaSnapshot(
                        instanceID: config.id,
                        provider: .claude,
                        items: items,
                        sourceDescription: "Claude OAuth Usage API"
                    )
                }
            }
        }

        if config.isolatedHomePath == nil,
           let cached = readT3CachedUsageLimits(candidateFileNames: [config.id, "claudeAgent", "claude"], provider: .claude) {
            return cached
        }
        return ProviderQuotaSnapshot(instanceID: config.id, provider: .claude, items: [])
    }

    // MARK: - OpenCode Quota

    private func fetchOpenCodeQuota(for config: ProviderInstanceConfig) async -> ProviderQuotaSnapshot {
        guard config.endpointURL == nil else {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .opencode, items: [])
        }
        let dataHome = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
            ?? (realHomeDirectory as NSString).appendingPathComponent(".local/share")
        let authURL = URL(fileURLWithPath: dataHome, isDirectory: true)
            .appendingPathComponent("opencode/auth.json", isDirectory: false)
        var candidateKeys: [String] = []
        if let data = try? Data(contentsOf: authURL),
           let json = try? JSONValue.decode(from: data),
           let key = json["opencode-go"]?["key"]?.stringValue,
           !key.isEmpty {
            candidateKeys.append(key)
        }
        if let envKey = config.environmentOverrides["OPENCODE_API_KEY"] ?? ProcessInfo.processInfo.environment["OPENCODE_API_KEY"],
           !envKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidateKeys.append(envKey.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        for key in candidateKeys {
            guard let url = URL(string: "https://opencode.ai/zen/go/v1/usage") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 6.0
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            if let (respData, resp) = try? await urlSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                let items = Self.parseOpenCodeGoUsage(from: respData)
                if !items.isEmpty {
                    return ProviderQuotaSnapshot(
                        instanceID: config.id,
                        provider: .opencode,
                        items: items,
                        sourceDescription: "OpenCode Go API"
                    )
                }
            }
        }

        if let cached = readT3CachedUsageLimits(candidateFileNames: [config.id, "opencode"], provider: .opencode) {
            return cached
        }
        return ProviderQuotaSnapshot(instanceID: config.id, provider: .opencode, items: [])
    }

    // MARK: - Grok Quota

    private func fetchGrokQuota(for config: ProviderInstanceConfig) async -> ProviderQuotaSnapshot {
        guard config.endpointURL == nil, config.authMethod != .apiKey else {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .grok, items: [])
        }
        let grokHome = ProviderInstanceConfig.expandTildePath(
            config.isolatedHomePath,
            homeDirectory: realHomeDirectory
        ) ?? (realHomeDirectory as NSString).appendingPathComponent(".grok")
        let authURL = URL(fileURLWithPath: grokHome, isDirectory: true).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: authURL),
              let json = try? JSONValue.decode(from: data),
              case .object(let root) = json else {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .grok, items: [])
        }
        let preferredKeys = [
            "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828",
            "https://accounts.x.ai/sign-in",
        ]
        var bearerToken: String?
        for k in preferredKeys {
            if let entry = root[k], entry["auth_mode"]?.stringValue != "api_key",
               let tok = entry["key"]?.stringValue, !tok.isEmpty {
                bearerToken = tok
                break
            }
        }
        guard let bearerToken,
              let url = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits") else {
            return ProviderQuotaSnapshot(instanceID: config.id, provider: .grok, items: [])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 6.0
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        req.setValue("xai-grok-cli", forHTTPHeaderField: "x-xai-token-auth")
        if let (respData, resp) = try? await urlSession.data(for: req),
           let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode) {
            let items = Self.parseGrokBillingUsage(from: respData)
            if !items.isEmpty {
                return ProviderQuotaSnapshot(
                    instanceID: config.id,
                    provider: .grok,
                    items: items,
                    sourceDescription: "Grok Billing API"
                )
            }
        }
        return ProviderQuotaSnapshot(instanceID: config.id, provider: .grok, items: [])
    }

    // MARK: - CodeBuddy (Runtime Quota + Local Usage Records)

    nonisolated static func normalizeCodeBuddyModelKey(_ rawModelID: String?) -> String? {
        guard let raw = ProviderInstanceConfig.nonEmpty(rawModelID) else { return nil }
        let stripped = raw
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        return stripped.isEmpty ? nil : stripped
    }

    /// Clears cached remote CodeBuddy balance and initial-fetch marker (e.g. after sign-in or sign-out).
    func clearCodeBuddyRemoteBalanceCache(for instanceID: String) {
        codebuddyRemoteBalanceByInstanceID.removeValue(forKey: instanceID)
        codebuddyInitialFetchAttemptedInstanceIDs.remove(instanceID)
        cacheByInstanceID.removeValue(forKey: instanceID)
        cachedModelKeyByInstanceID.removeValue(forKey: instanceID)
    }

    /// Stores the latest live CodeBuddy model quota & turn credit consumption observed during an ACP session,
    /// and deducts incremental turn credits from any cached remote total balance without issuing network calls.
    func recordCodeBuddyRuntimeUsage(
        codebuddyHomePath: String,
        activeModelID: String? = nil,
        quota: CodeBuddyModelQuotaReading?,
        turnID: String? = nil,
        turnCredits: Double? = nil,
        turnOriginalCredits: Double? = nil,
        observedAt: Date = Date()
    ) {
        let key = URL(fileURLWithPath: codebuddyHomePath, isDirectory: true).standardizedFileURL.path
        var obs = codebuddyRuntimeByHomePath[key] ?? CodeBuddyRuntimeObservation()
        if let active = ProviderInstanceConfig.nonEmpty(activeModelID) {
            obs.latestModelID = active
            obs.latestModelObservedAt = observedAt
        }
        if let quota {
            let entry = CodeBuddyQuotaEntry(reading: quota, observedAt: observedAt)
            var candidateKeys: [String] = []
            if let k = Self.normalizeCodeBuddyModelKey(quota.modelID) { candidateKeys.append(k) }
            if let k = Self.normalizeCodeBuddyModelKey(activeModelID) { candidateKeys.append(k) }
            for shared in quota.sharedModels {
                if let k = Self.normalizeCodeBuddyModelKey(shared) { candidateKeys.append(k) }
            }
            for mk in candidateKeys {
                if let existing = obs.quotasByModelKey[mk], existing.observedAt > observedAt {
                    continue
                }
                obs.quotasByModelKey[mk] = entry
            }
        }
        if let turnCredits, turnCredits.isFinite, turnCredits >= 0 {
            obs.lastTurnCredits = turnCredits
            obs.lastTurnAt = observedAt
            if let turnID, !turnID.isEmpty {
                for (instID, var balanceState) in codebuddyRemoteBalanceByInstanceID {
                    let prev = balanceState.deductedByTurnID[turnID] ?? 0
                    let delta = max(0, turnCredits - prev)
                    if delta > 0 {
                        balanceState.deductedByTurnID[turnID] = turnCredits
                        balanceState.localDeducted += delta
                        codebuddyRemoteBalanceByInstanceID[instID] = balanceState
                    }
                }
            }
        }
        if let turnOriginalCredits, turnOriginalCredits.isFinite, turnOriginalCredits >= 0 {
            obs.lastTurnOriginalCredits = turnOriginalCredits
            obs.lastTurnAt = observedAt
        }
        codebuddyRuntimeByHomePath[key] = obs
        for (instID, snap) in cacheByInstanceID where snap.provider == .codebuddy {
            cacheByInstanceID.removeValue(forKey: instID)
            cachedModelKeyByInstanceID.removeValue(forKey: instID)
        }
    }

    struct CodeBuddyLocalUsageScan: Equatable, Sendable {
        var quotasByModelKey: [String: CodeBuddyQuotaEntry] = [:]
        var latestMessageModelID: String?
        var latestMessageObservedAt: Date?
        var todayCredits: Double?
        var todayCreditsByModelKey: [String: Double] = [:]
        var todayOriginalCredits: Double = 0
        var todayMessageCount: Int = 0
    }

    private func resolvedCodeBuddyHomePath(for config: ProviderInstanceConfig) -> String {
        if let explicitEnv = ProviderInstanceConfig.expandTildePath(
            config.environmentOverrides["CODEBUDDY_HOME"],
            homeDirectory: realHomeDirectory
        ) {
            return explicitEnv
        }
        if let isolated = ProviderInstanceConfig.expandTildePath(
            config.isolatedHomePath,
            homeDirectory: realHomeDirectory
        ) {
            return isolated
        }
        let homeBase = ProviderInstanceConfig.expandTildePath(
            config.environmentOverrides["HOME"],
            homeDirectory: realHomeDirectory
        ) ?? realHomeDirectory
        return URL(fileURLWithPath: homeBase, isDirectory: true)
            .appendingPathComponent(".codebuddy", isDirectory: true)
            .path
    }

    private func fetchCodeBuddyQuota(
        for config: ProviderInstanceConfig,
        preferredModelID: String? = nil,
        forceRefresh: Bool = false,
        now: Date = Date()
    ) async -> ProviderQuotaSnapshot {
        let hasOAuth = await CodeBuddyAccountService.shared.credential(for: config.id) != nil
        if hasOAuth {
            let needsRemoteFetch = forceRefresh || !codebuddyInitialFetchAttemptedInstanceIDs.contains(config.id)
            if needsRemoteFetch {
                codebuddyInitialFetchAttemptedInstanceIDs.insert(config.id)
                do {
                    let remote = try await CodeBuddyAccountService.shared.fetchRemoteCreditsAndPromotions(for: config.id, now: now)
                    codebuddyRemoteBalanceByInstanceID[config.id] = CodeBuddyRemoteBalanceState(
                        summary: remote.credits,
                        localDeducted: 0,
                        deductedByTurnID: [:],
                        lastError: nil
                    )
                } catch {
                    var existing = codebuddyRemoteBalanceByInstanceID[config.id]
                    existing?.lastError = error.localizedDescription
                    if let existing {
                        codebuddyRemoteBalanceByInstanceID[config.id] = existing
                    } else {
                        codebuddyRemoteBalanceByInstanceID[config.id] = CodeBuddyRemoteBalanceState(
                            summary: CodeBuddyCreditsSummary(total: 0, expiringSoon: 0, packages: [], fetchedAt: now, isEnterprise: false),
                            localDeducted: 0,
                            deductedByTurnID: [:],
                            lastError: error.localizedDescription
                        )
                    }
                }
            }
        }

        let homePath = resolvedCodeBuddyHomePath(for: config)
        let key = URL(fileURLWithPath: homePath, isDirectory: true).standardizedFileURL.path
        let runtimeObs = codebuddyRuntimeByHomePath[key]
        let localScan = await Task.detached(priority: .utility) {
            Self.scanLocalCodeBuddyUsage(codebuddyHomePath: key, now: now)
        }.value

        let explicitModelID = ProviderInstanceConfig.nonEmpty(preferredModelID)
        let resolvedLatestModelID: String? = {
            switch (runtimeObs?.latestModelID, localScan.latestMessageModelID) {
            case (let rt?, let disk?):
                let rtDate = runtimeObs?.latestModelObservedAt ?? .distantPast
                let diskDate = localScan.latestMessageObservedAt ?? .distantPast
                return rtDate >= diskDate ? rt : disk
            case (let rt?, nil):
                return rt
            case (nil, let disk?):
                return disk
            case (nil, nil):
                return nil
            }
        }()
        let activeModelID = explicitModelID ?? resolvedLatestModelID
        let activeModelKey = Self.normalizeCodeBuddyModelKey(activeModelID)

        // Strict per-model lookup: never surface an unrelated model's quota when the active model is credit-billed.
        let matchedQuota: CodeBuddyModelQuotaReading? = {
            guard let activeModelKey else { return nil }
            let rtEntry = runtimeObs?.quotasByModelKey[activeModelKey]
            let diskEntry = localScan.quotasByModelKey[activeModelKey]
            switch (rtEntry, diskEntry) {
            case (let rt?, let disk?):
                return rt.observedAt >= disk.observedAt ? rt.reading : disk.reading
            case (let rt?, nil):
                return rt.reading
            case (nil, let disk?):
                return disk.reading
            case (nil, nil):
                return nil
            }
        }()

        var items: [ProviderQuotaItem] = []

        if hasOAuth, let remoteState = codebuddyRemoteBalanceByInstanceID[config.id] {
            if let errorMsg = remoteState.lastError, remoteState.summary.packages.isEmpty && remoteState.summary.total == 0 {
                items.append(ProviderQuotaItem(
                    id: "total_credits",
                    title: L("Account Total Credits", "账户总积分"),
                    shortLabel: L("Credits", "积分"),
                    brandIcon: .codebuddy,
                    remainingPercent: nil,
                    usedPercent: nil,
                    valueText: L("Sync Failed", "同步失败"),
                    resetAt: nil,
                    detail: errorMsg
                ))
            } else {
                let effectiveTotal = max(0, remoteState.summary.total - remoteState.localDeducted)
                let formattedTotal = ProviderUsageParser.formatCredits(effectiveTotal)
                var detailParts: [String] = []
                if remoteState.summary.isEnterprise {
                    detailParts.append(L("Enterprise account balance", "企业账号可用余额"))
                } else if !remoteState.summary.packages.isEmpty {
                    let pkgText = remoteState.summary.packages.prefix(3).map { pkg in
                        "\(pkg.packageName): \(ProviderUsageParser.formatCredits(pkg.remain))"
                    }.joined(separator: " / ")
                    detailParts.append(pkgText)
                }
                if remoteState.summary.expiringSoon > 0 {
                    detailParts.append(L(
                        "\(ProviderUsageParser.formatCredits(remoteState.summary.expiringSoon)) cr expiring within 3 days",
                        "3 天内即将过期 \(ProviderUsageParser.formatCredits(remoteState.summary.expiringSoon)) 积分"
                    ))
                }
                if remoteState.localDeducted > 0 {
                    detailParts.append(L(
                        "Locally deducted -\(ProviderUsageParser.formatCredits(remoteState.localDeducted)) cr since sync",
                        "上次同步后已本地扣减 \(ProviderUsageParser.formatCredits(remoteState.localDeducted)) 积分（点击刷新同步官网）"
                    ))
                }
                if let lastErr = remoteState.lastError {
                    detailParts.append(L("Last sync error: \(lastErr)", "最近同步失败：\(lastErr)"))
                }
                let nearestReset = remoteState.summary.packages.compactMap { $0.expiresAt ?? $0.refreshAt }.min()
                items.append(ProviderQuotaItem(
                    id: "total_credits",
                    title: L("Account Total Credits", "账户总积分"),
                    shortLabel: L("Credits", "积分"),
                    brandIcon: .codebuddy,
                    remainingPercent: nil,
                    usedPercent: nil,
                    valueText: "\(formattedTotal) \(L("cr", "积分"))",
                    resetAt: nearestReset,
                    detail: detailParts.joined(separator: " · ")
                ))
            }
        }

        if let quota = matchedQuota {
            let displayModel = activeModelID ?? quota.modelID
            let expiredReset = quota.resetAt.map { $0 <= now } ?? false
            let effectiveUsed = expiredReset ? 0.0 : quota.usedPercent
            let effectiveRemaining = max(0.0, min(100.0, 100.0 - effectiveUsed))
            var detailParts: [String] = [L("Model: \(displayModel)", "模型：\(displayModel)")]
            if !quota.sharedModels.isEmpty {
                detailParts.append(L("Shared: \(quota.sharedModels.joined(separator: ", "))", "共享额度：\(quota.sharedModels.joined(separator: ", "))"))
            }
            if expiredReset {
                detailParts.append(L("Window reset time passed; updates on next reply", "已过重置时间，将在下次对话后同步最新用量"))
            }
            items.append(ProviderQuotaItem(
                id: "model_quota",
                title: L("Model Quota (\(displayModel))", "模型配额（\(displayModel)）"),
                shortLabel: L("Quota", "配额"),
                brandIcon: .codebuddy,
                remainingPercent: effectiveRemaining,
                usedPercent: effectiveUsed,
                valueText: nil,
                resetAt: quota.resetAt,
                detail: detailParts.joined(separator: " · ")
            ))
        }

        let todayCreditsValue: Double? = {
            if let localToday = localScan.todayCredits {
                if let rtCredits = runtimeObs?.lastTurnCredits,
                   let rtAt = runtimeObs?.lastTurnAt,
                   Calendar.current.isDate(rtAt, inSameDayAs: now),
                   localScan.todayMessageCount == 0 {
                    return rtCredits
                }
                return localToday
            }
            if let rtCredits = runtimeObs?.lastTurnCredits,
               let rtAt = runtimeObs?.lastTurnAt,
               Calendar.current.isDate(rtAt, inSameDayAs: now) {
                return rtCredits
            }
            return nil
        }()

        let activeModelTodayCredits = activeModelKey.flatMap { localScan.todayCreditsByModelKey[$0] }

        if let todayCreditsValue {
            let formatted = ProviderUsageParser.formatCredits(todayCreditsValue)
            var detailParts: [String] = []
            if let activeModelID, matchedQuota == nil {
                if let activeModelTodayCredits {
                    detailParts.append(L(
                        "Current model \(activeModelID) is billed by credits (today: \(ProviderUsageParser.formatCredits(activeModelTodayCredits)) cr; no % quota window)",
                        "当前模型 \(activeModelID) 按积分计费（今日已消耗 \(ProviderUsageParser.formatCredits(activeModelTodayCredits)) 积分，无百分比配额窗口）"
                    ))
                } else {
                    detailParts.append(L(
                        "Current model \(activeModelID) is billed by credits (no % quota window)",
                        "当前模型 \(activeModelID) 按积分计费（无百分比配额窗口）"
                    ))
                }
            }
            let origToday = max(localScan.todayOriginalCredits, runtimeObs?.lastTurnOriginalCredits ?? 0)
            if origToday > todayCreditsValue + 0.0001 {
                detailParts.append(L(
                    "Original equivalent \(ProviderUsageParser.formatCredits(origToday)) cr (free/discounted)",
                    "折前原价约 \(ProviderUsageParser.formatCredits(origToday)) 积分（当前限时/免费已抵扣）"
                ))
            }
            if let lastTurn = runtimeObs?.lastTurnCredits {
                detailParts.append(L(
                    "Last turn: \(ProviderUsageParser.formatCredits(lastTurn)) cr",
                    "最近一轮：\(ProviderUsageParser.formatCredits(lastTurn)) 积分"
                ))
            }
            detailParts.append(L(
                "Aggregated from local CodeBuddy records (CodeBuddy ACP does not expose total remaining credit balance)",
                "汇总自本地 CodeBuddy 对话记录（CodeBuddy 暂未提供账户总剩余积分查询接口）"
            ))
            items.append(ProviderQuotaItem(
                id: "credits_today",
                title: L("Today's Consumed Credits", "今日已消耗积分"),
                shortLabel: L("Today", "今日"),
                brandIcon: .codebuddy,
                remainingPercent: nil,
                usedPercent: nil,
                valueText: "\(formatted) \(L("cr", "积分"))",
                resetAt: nil,
                detail: detailParts.joined(separator: " · ")
            ))
        } else if let activeModelID, matchedQuota == nil, localScan.latestMessageModelID != nil || runtimeObs?.latestModelID != nil {
            items.append(ProviderQuotaItem(
                id: "credits_today",
                title: L("Today's Consumed Credits", "今日已消耗积分"),
                shortLabel: L("Today", "今日"),
                brandIcon: .codebuddy,
                remainingPercent: nil,
                usedPercent: nil,
                valueText: "0 \(L("cr", "积分"))",
                resetAt: nil,
                detail: L(
                    "Current model \(activeModelID) is billed by credits (no % quota window). CodeBuddy ACP does not expose total remaining credit balance.",
                    "当前模型 \(activeModelID) 按积分计费（无百分比配额窗口）；CodeBuddy 暂未提供账户总剩余积分查询接口。"
                )
            ))
        }

        let sourceDesc = items.isEmpty
            ? nil
            : L("CodeBuddy Usage & Quota", "CodeBuddy 用量配额与积分统计")

        return ProviderQuotaSnapshot(
            instanceID: config.id,
            provider: .codebuddy,
            items: items,
            fetchedAt: now,
            sourceDescription: sourceDesc,
            errorMessage: nil
        )
    }

    nonisolated static func scanLocalCodeBuddyUsage(
        codebuddyHomePath: String,
        now: Date = Date(),
        maxProjectDirectories: Int = 20,
        maxSessionFiles: Int = 30
    ) -> CodeBuddyLocalUsageScan {
        let fm = FileManager.default
        let projectsDir = URL(fileURLWithPath: codebuddyHomePath, isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
        guard let projURLs = try? fm.contentsOfDirectory(
            at: projectsDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return CodeBuddyLocalUsageScan()
        }

        let sortedDirs = projURLs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted {
                let d1 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d2 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d1 > d2
            }
            .prefix(maxProjectDirectories)

        var jsonlFiles: [(url: URL, mtime: Date)] = []
        for dir in sortedDirs {
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in children where file.pathExtension == "jsonl" {
                let vals = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                guard vals?.isRegularFile == true else { continue }
                jsonlFiles.append((file, vals?.contentModificationDate ?? .distantPast))
            }
        }

        jsonlFiles.sort { $0.mtime > $1.mtime }
        let candidateFiles = jsonlFiles.prefix(maxSessionFiles)

        let startOfToday = Calendar.current.startOfDay(for: now)
        var creditsByKey: [String: (modelKey: String?, value: Double)] = [:]
        var originalCreditsByKey: [String: Double] = [:]
        var hasTodayRecord = false
        var quotasByModelKey: [String: CodeBuddyQuotaEntry] = [:]
        var latestMessageModelID: String?
        var latestMessageTimestamp: Date = .distantPast

        for (fileIndex, entry) in candidateFiles.enumerated() {
            guard let content = try? String(contentsOf: entry.url, encoding: .utf8), !content.isEmpty else {
                continue
            }
            var fallbackLineIdx = 0
            content.enumerateLines { line, _ in
                fallbackLineIdx += 1
                guard line.contains("\"quota\"") || line.contains("\"credit\"") || line.contains("\"credit-usage\"") || line.contains("\"rawUsage\"") else {
                    return
                }
                guard let data = line.data(using: .utf8),
                      let json = try? JSONValue.decode(from: data) else {
                    return
                }

                let recordDate: Date = {
                    if let ts = json["timestamp"]?.doubleValue, ts > 0 {
                        return Date(timeIntervalSince1970: ts > 1_000_000_000_000 ? ts / 1000 : ts)
                    }
                    return entry.mtime
                }()

                let providerData = json["providerData"]
                let rawUsage = providerData?["rawUsage"] ?? providerData?["usage"]
                let msgModel = ProviderInstanceConfig.nonEmpty(
                    json["model"]?.stringValue
                        ?? providerData?["model"]?.stringValue
                        ?? rawUsage?["quota"]?["model"]?.stringValue
                )
                if let msgModel, recordDate >= latestMessageTimestamp {
                    latestMessageTimestamp = recordDate
                    latestMessageModelID = msgModel
                }

                if let quota = AntigravityDriver.parseCodeBuddyQuota(from: json)
                    ?? AntigravityDriver.parseCodeBuddyQuota(from: providerData)
                    ?? AntigravityDriver.parseCodeBuddyQuota(from: rawUsage) {
                    let quotaEntry = CodeBuddyQuotaEntry(reading: quota, observedAt: recordDate)
                    var candidateKeys: [String] = []
                    if let k = normalizeCodeBuddyModelKey(quota.modelID) { candidateKeys.append(k) }
                    if let k = normalizeCodeBuddyModelKey(msgModel) { candidateKeys.append(k) }
                    for shared in quota.sharedModels {
                        if let k = normalizeCodeBuddyModelKey(shared) { candidateKeys.append(k) }
                    }
                    for mk in candidateKeys {
                        if let existing = quotasByModelKey[mk], existing.observedAt > recordDate {
                            continue
                        }
                        quotasByModelKey[mk] = quotaEntry
                    }
                }

                guard recordDate >= startOfToday else { return }

                let modelKey = normalizeCodeBuddyModelKey(msgModel)
                let recordType = json["type"]?.stringValue
                if recordType == "credit-usage",
                   let credit = providerData?["credit"]?.doubleValue,
                   credit.isFinite, credit >= 0 {
                    hasTodayRecord = true
                    let stageID = providerData?["stageId"]?.stringValue ?? json["id"]?.stringValue ?? "\(fileIndex):\(fallbackLineIdx)"
                    let key = "stage:\(stageID)"
                    let prev = creditsByKey[key]
                    if prev == nil || credit >= prev!.value {
                        creditsByKey[key] = (modelKey ?? prev?.modelKey, credit)
                    }
                    return
                }

                if let rawUsage {
                    let credit = ProviderUsageParser.firstDouble(in: rawUsage, keys: ["credit"])
                    let orig = ProviderUsageParser.firstDouble(in: rawUsage, keys: ["original_credit", "originalCredit"])
                    if credit != nil || orig != nil {
                        hasTodayRecord = true
                        let msgKey = providerData?["messageId"]?.stringValue
                            ?? json["id"]?.stringValue
                            ?? "\(fileIndex):\(fallbackLineIdx)"
                        let key = "msg:\(msgKey)"
                        if let credit, credit.isFinite, credit >= 0 {
                            let prev = creditsByKey[key]
                            if prev == nil || credit >= prev!.value {
                                creditsByKey[key] = (modelKey ?? prev?.modelKey, credit)
                            }
                        }
                        if let orig, orig.isFinite, orig > 0 {
                            originalCreditsByKey[key] = max(originalCreditsByKey[key] ?? 0, orig)
                        }
                    }
                }
            }
        }

        var todayCreditsByModelKey: [String: Double] = [:]
        var totalToday: Double = 0
        for item in creditsByKey.values {
            totalToday += item.value
            if let mk = item.modelKey {
                todayCreditsByModelKey[mk, default: 0] += item.value
            }
        }

        return CodeBuddyLocalUsageScan(
            quotasByModelKey: quotasByModelKey,
            latestMessageModelID: latestMessageModelID,
            latestMessageObservedAt: latestMessageModelID == nil ? nil : latestMessageTimestamp,
            todayCredits: hasTodayRecord ? totalToday : nil,
            todayCreditsByModelKey: todayCreditsByModelKey,
            todayOriginalCredits: originalCreditsByKey.values.reduce(0, +),
            todayMessageCount: creditsByKey.count
        )
    }

    // MARK: - Fallback ~/.t3/caches Reader

    private func readT3CachedUsageLimits(candidateFileNames: [String], provider: T3ProviderKind) -> ProviderQuotaSnapshot? {
        let cacheDir = URL(fileURLWithPath: realHomeDirectory, isDirectory: true)
            .appendingPathComponent(".t3/caches", isDirectory: true)
        for name in candidateFileNames {
            let cleanName = name.hasSuffix(".json") ? name : "\(name).json"
            let url = cacheDir.appendingPathComponent(cleanName, isDirectory: false)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONValue.decode(from: data),
                  let usageLimits = json["usageLimits"],
                  let windows = usageLimits["windows"]?.arrayValue,
                  !windows.isEmpty else {
                continue
            }
            var items: [ProviderQuotaItem] = []
            for win in windows {
                let id = win["id"]?.stringValue ?? UUID().uuidString
                let kind = win["kind"]?.stringValue?.lowercased() ?? ""
                let label = win["label"]?.stringValue ?? id
                let shortLabel: String? = switch kind {
                case "session": "5h"
                case "weekly": L("7d", "周")
                case "monthly": L("30d", "月")
                default: label
                }
                guard let used = win["usedPercent"]?.doubleValue else { continue }
                let rem = max(0, min(100, 100 - used))
                let resetAt = win["resetsAt"]?.stringValue.flatMap(Self.parseISO8601Date)
                let brand: ProviderQuotaIconBrand? = switch provider {
                case .claude: .claude
                case .opencode: .opencode
                case .grok: .grok
                default: nil
                }
                items.append(ProviderQuotaItem(
                    id: id,
                    title: label,
                    shortLabel: shortLabel,
                    brandIcon: brand,
                    remainingPercent: rem,
                    usedPercent: used,
                    valueText: nil,
                    resetAt: resetAt,
                    detail: nil
                ))
            }
            if !items.isEmpty {
                let checkedAt = usageLimits["checkedAt"]?.stringValue.flatMap(Self.parseISO8601Date) ?? Date()
                return ProviderQuotaSnapshot(
                    instanceID: candidateFileNames.first ?? name,
                    provider: provider,
                    items: items,
                    fetchedAt: checkedAt,
                    sourceDescription: L("T3 Cache", "T3 本地缓存")
                )
            }
        }
        return nil
    }

    // MARK: - Custom Shell Script Runner

    private func runCustomUsageScript(
        _ script: String,
        config: ProviderInstanceConfig
    ) async -> ProviderQuotaSnapshot {
        var env = LocalAgentEnvironment.environment()
        for (k, v) in config.environmentOverrides {
            env[k] = v
        }
        env["DIF_PROVIDER_ID"] = config.id
        env["DIF_PROVIDER_KIND"] = config.kind.rawValue
        env["DIF_PROVIDER_LABEL"] = config.label
        if let url = config.endpointURL?.absoluteString {
            env["DIF_ENDPOINT_URL"] = url
        }
        if let apiKey = ProviderInstanceConfig.nonEmpty(config.apiKey) {
            env["DIF_API_KEY"] = apiKey
        }
        if let home = ProviderInstanceConfig.expandTildePath(config.isolatedHomePath, homeDirectory: realHomeDirectory) {
            env["DIF_ISOLATED_HOME"] = home
        }

        let output: AgentSubprocess.Output
        do {
            output = try await AgentSubprocess.runOneShot(
                provider: config.kind.legacyAgentProvider ?? .agy,
                executable: "/bin/zsh",
                arguments: ["-l", "-c", script],
                environment: env,
                workingDirectory: URL(fileURLWithPath: realHomeDirectory, isDirectory: true),
                stdinData: nil,
                timeout: 10.0,
                killGracePeriod: 0.5
            )
        } catch is CancellationError {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: L("Custom Script", "自定义脚本"),
                errorMessage: nil
            )
        } catch LocalAgentError.timedOut {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: L("Custom Script", "自定义脚本"),
                errorMessage: L("Usage script timed out after 10s.", "用量脚本执行超过 10 秒已超时。")
            )
        } catch {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: L("Custom Script", "自定义脚本"),
                errorMessage: error.localizedDescription
            )
        }

        let outData = output.stdout
        let errData = output.stderr
        guard output.status == 0 else {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = errText.isEmpty ? "Exit status \(output.status)" : errText
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: L("Custom Script", "自定义脚本"),
                errorMessage: msg
            )
        }

        do {
            let items = try Self.parseCustomUsageJSON(outData)
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: items,
                sourceDescription: L("Custom Script", "自定义脚本"),
                errorMessage: items.isEmpty ? L("Script JSON produced no quota items.", "脚本返回的 JSON 未包含可显示的用量项。") : nil
            )
        } catch {
            return ProviderQuotaSnapshot(
                instanceID: config.id,
                provider: config.kind,
                items: [],
                sourceDescription: L("Custom Script", "自定义脚本"),
                errorMessage: error.localizedDescription
            )
        }
    }

    // MARK: - Pure Parsers (Unit-Tested)

    /// Parses both Antigravity Daemon RPC (`RetrieveUserQuotaSummary`) and official `agy -p /usage --output-format json`
    /// responses into ordered `gemini-5h`, `gemini-weekly`, `3p-5h`, `3p-weekly` metrics.
    nonisolated static func parseAntigravityQuotaSummary(from data: Data) -> [ProviderQuotaItem] {
        guard let root = try? JSONValue.decode(from: data) else { return [] }
        if let status = root["status"]?.stringValue, status != "SUCCESS" {
            return []
        }
        let payload = root["command"]?["data"] ?? root["response"] ?? root["quota_summary"] ?? root
        guard let groups = payload["groups"]?.arrayValue else { return [] }

        var rawItems: [ProviderQuotaItem] = []
        for group in groups {
            let groupName = (group["displayName"]?.stringValue ?? group["name"]?.stringValue ?? "").lowercased()
            let groupDesc = (group["description"]?.stringValue ?? "").lowercased()
            let isGeminiGroup = groupName.contains("gemini") || groupDesc.contains("gemini")
            let isClaudeGroup = groupName.contains("claude") || groupName.contains("3p") || groupDesc.contains("claude")
            guard let buckets = group["buckets"]?.arrayValue else { continue }

            for bucket in buckets {
                if bucket["disabled"]?.boolValue == true {
                    continue
                }
                let rawID = (bucket["bucketId"]?.stringValue ?? bucket["id"]?.stringValue ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let windowRaw = (bucket["window"]?.stringValue ?? "").lowercased()
                let is5h = windowRaw == "5h" || rawID.lowercased().contains("5h")
                let isWeekly = windowRaw == "weekly" || rawID.lowercased().contains("weekly")

                let brand: ProviderQuotaIconBrand?
                if rawID.lowercased().hasPrefix("gemini") || isGeminiGroup {
                    brand = .gemini
                } else if rawID.lowercased().hasPrefix("3p") || isClaudeGroup {
                    brand = .claude
                } else {
                    brand = nil
                }

                let canonicalID: String = {
                    if !rawID.isEmpty { return rawID }
                    let prefix = brand == .gemini ? "gemini" : "3p"
                    if is5h { return "\(prefix)-5h" }
                    if isWeekly { return "\(prefix)-weekly" }
                    return "\(prefix)-\(windowRaw.isEmpty ? "quota" : windowRaw)"
                }()

                let shortLabel: String = {
                    if is5h { return "5h" }
                    if isWeekly { return L("7d", "周") }
                    return windowRaw.isEmpty ? (bucket["displayName"]?.stringValue ?? bucket["name"]?.stringValue ?? canonicalID) : windowRaw
                }()

                let title: String = {
                    switch (brand, is5h, isWeekly) {
                    case (.gemini, true, _): return L("Gemini 5h Limit", "Gemini 5 小时用量")
                    case (.gemini, _, true): return L("Gemini Weekly Limit", "Gemini 周用量")
                    case (.claude, true, _): return L("Claude 5h Limit", "Claude 5 小时用量")
                    case (.claude, _, true): return L("Claude Weekly Limit", "Claude 周用量")
                    default: return bucket["displayName"]?.stringValue ?? bucket["name"]?.stringValue ?? canonicalID
                    }
                }()

                let fraction = bucket["remainingFraction"]?.doubleValue ?? bucket["remaining_fraction"]?.doubleValue
                let remainingPct = fraction.map { max(0, min(100, $0 * 100.0)) }
                let parsedReset = (bucket["resetTime"]?.stringValue ?? bucket["reset_time"]?.stringValue)
                    .flatMap(parseISO8601Date)
                let resetAt = parsedReset.flatMap { $0.timeIntervalSince1970 > 86_400 ? $0 : nil }
                let detail = bucket["description"]?.stringValue

                rawItems.append(ProviderQuotaItem(
                    id: canonicalID,
                    title: title,
                    shortLabel: shortLabel,
                    brandIcon: brand,
                    remainingPercent: remainingPct,
                    usedPercent: remainingPct.map { max(0, min(100, 100 - $0)) },
                    valueText: nil,
                    resetAt: resetAt,
                    detail: detail
                ))
            }
        }

        // Order consistently: Gemini 5h, Gemini Weekly, Claude 5h, Claude Weekly, then any extras.
        let priority = ["gemini-5h": 0, "gemini-weekly": 1, "3p-5h": 2, "3p-weekly": 3]
        return rawItems.enumerated().sorted { lhs, rhs in
            let p1 = priority[lhs.element.id] ?? (100 + lhs.offset)
            let p2 = priority[rhs.element.id] ?? (100 + rhs.offset)
            return p1 < p2
        }.map(\.element)
    }

    nonisolated static func parseCodexWhamUsage(from data: Data) -> [ProviderQuotaItem] {
        guard let root = try? JSONValue.decode(from: data) else { return [] }
        let planType = root["plan_type"]?.stringValue?.lowercased()
        let rateLimit = root["rate_limit"]
        return codexWindowsToItems(
            planType: planType,
            primaryUsed: rateLimit?["primary_window"]?["used_percent"]?.doubleValue,
            primaryReset: rateLimit?["primary_window"]?["reset_at"]?.doubleValue,
            primaryDurationSecs: rateLimit?["primary_window"]?["limit_window_seconds"]?.doubleValue,
            secondaryUsed: rateLimit?["secondary_window"]?["used_percent"]?.doubleValue,
            secondaryReset: rateLimit?["secondary_window"]?["reset_at"]?.doubleValue,
            secondaryDurationSecs: rateLimit?["secondary_window"]?["limit_window_seconds"]?.doubleValue
        )
    }

    nonisolated static func parseCodexRateLimitsRPC(_ root: JSONValue) -> [ProviderQuotaItem] {
        let byLimit = root["rateLimitsByLimitId"]
        let snapshot = byLimit?["codex"] ?? root["rateLimits"] ?? root
        let planType = snapshot["planType"]?.stringValue?.lowercased()
        let primary = snapshot["primary"]
        let secondary = snapshot["secondary"]
        var items = codexWindowsToItems(
            planType: planType,
            primaryUsed: primary?["usedPercent"]?.doubleValue,
            primaryReset: primary?["resetsAt"]?.doubleValue,
            primaryDurationSecs: (primary?["windowDurationMins"]?.doubleValue).map { $0 * 60 },
            secondaryUsed: secondary?["usedPercent"]?.doubleValue,
            secondaryReset: secondary?["resetsAt"]?.doubleValue,
            secondaryDurationSecs: (secondary?["windowDurationMins"]?.doubleValue).map { $0 * 60 }
        )
        if let indRem = snapshot["individualLimit"]?["remainingPercent"]?.doubleValue {
            let clamped = max(0, min(100, indRem))
            let reset = (snapshot["individualLimit"]?["resetsAt"]?.doubleValue).flatMap {
                $0 > 0 ? Date(timeIntervalSince1970: $0) : nil
            }
            items.append(ProviderQuotaItem(
                id: "individual",
                title: L("Monthly Credit Limit", "月度额度上限"),
                shortLabel: L("Credit", "额度"),
                brandIcon: nil,
                remainingPercent: clamped,
                usedPercent: max(0, min(100, 100 - clamped)),
                valueText: nil,
                resetAt: reset,
                detail: nil
            ))
        }
        return items
    }

    private nonisolated static func codexWindowsToItems(
        planType: String?,
        primaryUsed: Double?,
        primaryReset: Double?,
        primaryDurationSecs: Double?,
        secondaryUsed: Double?,
        secondaryReset: Double?,
        secondaryDurationSecs: Double?
    ) -> [ProviderQuotaItem] {
        let isMonthlyPlan = planType == "free" || planType == "go"
        var items: [ProviderQuotaItem] = []

        func appendWindow(used: Double?, resetEpoch: Double?, secs: Double?, defaultMins: Double) {
            guard let used, used.isFinite else { return }
            let mins = secs.map { $0 / 60 } ?? defaultMins
            let id: String
            let title: String
            let shortLabel: String
            if mins >= 30 * 24 * 60 {
                id = "monthly"
                title = L("Monthly Limit", "月用量")
                shortLabel = L("30d", "月")
            } else if mins >= 7 * 24 * 60 {
                id = "weekly"
                title = L("Weekly Limit", "周用量")
                shortLabel = L("7d", "周")
            } else {
                id = "session"
                title = L("5h Session Limit", "5 小时用量")
                shortLabel = "5h"
            }
            let clampedUsed = max(0, min(100, used))
            let resetAt = resetEpoch.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            items.append(ProviderQuotaItem(
                id: id,
                title: title,
                shortLabel: shortLabel,
                brandIcon: nil,
                remainingPercent: max(0, min(100, 100 - clampedUsed)),
                usedPercent: clampedUsed,
                valueText: nil,
                resetAt: resetAt,
                detail: nil
            ))
        }

        appendWindow(
            used: primaryUsed,
            resetEpoch: primaryReset,
            secs: primaryDurationSecs,
            defaultMins: isMonthlyPlan ? 30 * 24 * 60 : 5 * 60
        )
        appendWindow(
            used: secondaryUsed,
            resetEpoch: secondaryReset,
            secs: secondaryDurationSecs,
            defaultMins: 7 * 24 * 60
        )
        return items
    }

    nonisolated static func parseClaudeOAuthUsage(from data: Data) -> [ProviderQuotaItem] {
        guard let root = try? JSONValue.decode(from: data) else { return [] }
        var items: [ProviderQuotaItem] = []

        if let five = root["five_hour"], let util = five["utilization"]?.doubleValue {
            let used = max(0, min(100, util))
            items.append(ProviderQuotaItem(
                id: "five_hour",
                title: L("5h Session Limit", "5 小时用量"),
                shortLabel: "5h",
                brandIcon: .claude,
                remainingPercent: max(0, 100 - used),
                usedPercent: used,
                valueText: nil,
                resetAt: five["resets_at"]?.stringValue.flatMap(parseISO8601Date),
                detail: nil
            ))
        }
        if let seven = root["seven_day"], let util = seven["utilization"]?.doubleValue {
            let used = max(0, min(100, util))
            items.append(ProviderQuotaItem(
                id: "seven_day",
                title: L("Weekly Limit", "周用量"),
                shortLabel: L("7d", "周"),
                brandIcon: .claude,
                remainingPercent: max(0, 100 - used),
                usedPercent: used,
                valueText: nil,
                resetAt: seven["resets_at"]?.stringValue.flatMap(parseISO8601Date),
                detail: nil
            ))
        }
        if let extra = root["extra_usage"], extra["is_enabled"]?.boolValue == true {
            let pct: Double? = {
                if let usedCredits = extra["used_credits"]?.doubleValue,
                   let limit = extra["monthly_limit"]?.doubleValue, limit > 0 {
                    return max(0, min(100, (usedCredits / limit) * 100))
                }
                return extra["utilization"]?.doubleValue.map { max(0, min(100, $0)) }
            }()
            if let pct {
                items.append(ProviderQuotaItem(
                    id: "monthly_spend",
                    title: L("Monthly Extra Spend", "月度额外额度"),
                    shortLabel: "$",
                    brandIcon: .claude,
                    remainingPercent: max(0, 100 - pct),
                    usedPercent: pct,
                    valueText: nil,
                    resetAt: nil,
                    detail: nil
                ))
            }
        }
        return items
    }

    nonisolated static func parseOpenCodeGoUsage(from data: Data) -> [ProviderQuotaItem] {
        guard let root = try? JSONValue.decode(from: data) else { return [] }
        let usage = root["usage"] ?? root
        let defs: [(key: String, id: String, title: String, short: String)] = [
            ("rolling", "go_rolling", L("Go 5h Limit", "Go 5 小时用量"), "5h"),
            ("weekly", "go_weekly", L("Go Weekly Limit", "Go 周用量"), L("7d", "周")),
            ("monthly", "go_monthly", L("Go Monthly Limit", "Go 月用量"), L("30d", "月")),
        ]
        var items: [ProviderQuotaItem] = []
        for def in defs {
            guard let win = usage[def.key], let pct = win["percent"]?.doubleValue else { continue }
            let used = max(0, min(100, pct))
            items.append(ProviderQuotaItem(
                id: def.id,
                title: def.title,
                shortLabel: def.short,
                brandIcon: .opencode,
                remainingPercent: max(0, 100 - used),
                usedPercent: used,
                valueText: nil,
                resetAt: win["resetsAt"]?.stringValue.flatMap(parseISO8601Date),
                detail: nil
            ))
        }
        return items
    }

    nonisolated static func parseGrokBillingUsage(from data: Data) -> [ProviderQuotaItem] {
        guard let root = try? JSONValue.decode(from: data) else { return [] }
        let config = root["config"] ?? root
        guard let usedRaw = config["creditUsagePercent"]?.doubleValue else { return [] }
        let used = max(0, min(100, usedRaw))
        let periodType = config["currentPeriod"]?["type"]?.stringValue ?? ""
        let short = periodType.contains("WEEKLY") ? L("7d", "周") : (periodType.contains("MONTHLY") ? L("30d", "月") : L("Plan", "套餐"))
        let reset = config["currentPeriod"]?["end"]?.stringValue.flatMap(parseISO8601Date)
        return [
            ProviderQuotaItem(
                id: "subscription",
                title: L("Subscription Limit", "订阅用量"),
                shortLabel: short,
                brandIcon: .grok,
                remainingPercent: max(0, 100 - used),
                usedPercent: used,
                valueText: nil,
                resetAt: reset,
                detail: nil
            )
        ]
    }

    /// Parses user-supplied shell script JSON stdout into `ProviderQuotaItem` entries.
    /// Accepts array root, envelope (`items` / `quotas` / `limits` / `windows` / `data`), or flat key-value object.
    nonisolated static func parseCustomUsageJSON(_ data: Data) throws -> [ProviderQuotaItem] {
        let trimmedText = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, let cleanData = trimmedText.data(using: .utf8) else {
            throw NSError(domain: "ProviderQuotaService", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L("Script returned empty output.", "脚本未输出任何内容。")
            ])
        }
        let decoded: JSONValue
        do {
            decoded = try JSONValue.decode(from: cleanData)
        } catch {
            throw NSError(domain: "ProviderQuotaService", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L("Invalid JSON output: \(error.localizedDescription)", "JSON 解析失败：\(error.localizedDescription)")
            ])
        }

        if case .array(let arr) = decoded {
            return arr.enumerated().compactMap { idx, entry in
                parseCustomEntry(entry, index: idx)
            }
        }

        guard case .object(let obj) = decoded else {
            return []
        }

        for containerKey in ["items", "quotas", "limits", "windows", "data"] {
            if let nested = obj[containerKey]?.arrayValue {
                return nested.enumerated().compactMap { idx, entry in
                    parseCustomEntry(entry, index: idx)
                }
            }
        }

        // Single metric object containing explicit value/percent keys
        let singleMetricKeys = ["remainingPercent", "remaining_percent", "remainingFraction", "remaining_fraction",
                                "usedPercent", "used_percent", "percent", "value", "valueText", "text"]
        if singleMetricKeys.contains(where: { obj[$0] != nil }),
           let single = parseCustomEntry(decoded, index: 0) {
            return [single]
        }

        // Flat dictionary fallback: each scalar entry becomes a quota item (sorted stably by key).
        let ignoredMetaKeys: Set<String> = ["ok", "status", "error", "message", "resetat", "resettime", "resets_at", "updatedat", "timestamp"]
        var flatItems: [ProviderQuotaItem] = []
        for key in obj.keys.sorted() {
            guard !ignoredMetaKeys.contains(key.lowercased()), let val = obj[key] else { continue }
            switch val {
            case .string(let s) where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                flatItems.append(ProviderQuotaItem(
                    id: key,
                    title: key,
                    shortLabel: key,
                    brandIcon: nil,
                    remainingPercent: nil,
                    usedPercent: nil,
                    valueText: s.trimmingCharacters(in: .whitespacesAndNewlines),
                    resetAt: nil,
                    detail: nil
                ))
            case .int(let i):
                flatItems.append(ProviderQuotaItem(
                    id: key,
                    title: key,
                    shortLabel: key,
                    brandIcon: nil,
                    remainingPercent: key.lowercased().contains("percent") ? max(0, min(100, Double(i))) : nil,
                    usedPercent: nil,
                    valueText: key.lowercased().contains("percent") ? nil : "\(i)",
                    resetAt: nil,
                    detail: nil
                ))
            case .double(let d) where d.isFinite:
                flatItems.append(ProviderQuotaItem(
                    id: key,
                    title: key,
                    shortLabel: key,
                    brandIcon: nil,
                    remainingPercent: key.lowercased().contains("percent") ? max(0, min(100, d)) : nil,
                    usedPercent: nil,
                    valueText: key.lowercased().contains("percent") ? nil : String(format: "%.2f", d),
                    resetAt: nil,
                    detail: nil
                ))
            case .object:
                if let entry = parseCustomEntry(val, index: flatItems.count, fallbackKey: key) {
                    flatItems.append(entry)
                }
            default:
                break
            }
        }
        return flatItems
    }

    private nonisolated static func parseCustomEntry(
        _ val: JSONValue,
        index: Int,
        fallbackKey: String? = nil
    ) -> ProviderQuotaItem? {
        guard case .object(let obj) = val else { return nil }
        let label = obj["label"]?.stringValue
            ?? obj["title"]?.stringValue
            ?? obj["name"]?.stringValue
            ?? fallbackKey
        let rawID = obj["id"]?.stringValue
            ?? obj["key"]?.stringValue
            ?? fallbackKey
            ?? label
            ?? "item-\(index + 1)"
        let title = label ?? rawID
        let shortLabel = obj["shortLabel"]?.stringValue
            ?? obj["short_label"]?.stringValue
            ?? obj["window"]?.stringValue
            ?? obj["badge"]?.stringValue
            ?? label
        let valueText = obj["valueText"]?.stringValue
            ?? obj["value"]?.stringValue
            ?? obj["text"]?.stringValue
            ?? obj["balance"]?.stringValue
            ?? obj["remainingTokens"]?.stringValue
            ?? obj["remaining_tokens"]?.stringValue
            ?? obj["credits"]?.stringValue

        let remainingPercent: Double? = {
            if let rem = obj["remainingPercent"]?.doubleValue ?? obj["remaining_percent"]?.doubleValue ?? obj["remaining"]?.doubleValue {
                return max(0, min(100, rem))
            }
            if let frac = obj["remainingFraction"]?.doubleValue ?? obj["remaining_fraction"]?.doubleValue {
                return max(0, min(100, frac <= 1.0 ? frac * 100 : frac))
            }
            if let pct = obj["percent"]?.doubleValue {
                return max(0, min(100, pct))
            }
            if let used = obj["usedPercent"]?.doubleValue ?? obj["used_percent"]?.doubleValue {
                return max(0, min(100, 100 - used))
            }
            return nil
        }()

        let usedPercent: Double? = {
            if let used = obj["usedPercent"]?.doubleValue ?? obj["used_percent"]?.doubleValue {
                return max(0, min(100, used))
            }
            return remainingPercent.map { max(0, min(100, 100 - $0)) }
        }()

        guard remainingPercent != nil || (valueText?.isEmpty == false) else {
            return nil
        }

        let brand: ProviderQuotaIconBrand? = {
            guard let raw = (obj["brand"]?.stringValue ?? obj["icon"]?.stringValue ?? obj["family"]?.stringValue)?.lowercased() else {
                return nil
            }
            switch raw {
            case "gemini": return .gemini
            case "claude": return .claude
            case "openai", "codex": return .openai
            case "grok": return .grok
            case "opencode": return .opencode
            case "codebuddy": return .codebuddy
            default: return nil
            }
        }()

        let resetAt: Date? = {
            let rawStr = obj["resetAt"]?.stringValue
                ?? obj["resetsAt"]?.stringValue
                ?? obj["resets_at"]?.stringValue
                ?? obj["resetTime"]?.stringValue
            if let rawStr { return parseISO8601Date(rawStr) }
            if let epoch = obj["resetAt"]?.doubleValue ?? obj["resetsAt"]?.doubleValue, epoch > 0 {
                return Date(timeIntervalSince1970: epoch > 1_000_000_000_000 ? epoch / 1000 : epoch)
            }
            return nil
        }()

        return ProviderQuotaItem(
            id: rawID,
            title: title,
            shortLabel: shortLabel,
            brandIcon: brand,
            remainingPercent: remainingPercent,
            usedPercent: usedPercent,
            valueText: valueText,
            resetAt: resetAt,
            detail: obj["detail"]?.stringValue ?? obj["description"]?.stringValue
        )
    }

    nonisolated static func parseISO8601Date(_ raw: String) -> Date? {
        ProviderDateParsing.parseISO8601(raw)
    }
}
