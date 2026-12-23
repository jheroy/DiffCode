import Foundation

// MARK: - Relay & Notification Models

enum RelayAwarenessPhase: String, Codable, Sendable {
    case starting
    case running
    case waitingForApproval = "waiting_for_approval"
    case waitingForInput = "waiting_for_input"
    case completed
    case failed
    case stale

    var isActiveAwarenessPhase: Bool {
        switch self {
        case .starting, .running, .waitingForApproval, .waitingForInput:
            return true
        case .completed, .failed, .stale:
            return false
        }
    }

    /// Phases that trigger user-visible mobile push notifications / alert banners on T3 Relay.
    var triggersMobileAlert: Bool {
        switch self {
        case .completed, .failed, .waitingForApproval, .waitingForInput:
            return true
        case .starting, .running, .stale:
            return false
        }
    }

    var defaultHeadline: String {
        switch self {
        case .starting:
            return "Starting"
        case .running:
            return "Running turn"
        case .waitingForApproval:
            return "Approval needed"
        case .waitingForInput:
            return "Input needed"
        case .completed:
            return "Turn completed"
        case .failed:
            return "Turn failed"
        case .stale:
            return "Waiting"
        }
    }
}

struct RelayActivityPayload: Codable, Equatable, Sendable {
    var environmentId: String
    var threadId: String
    var projectTitle: String
    var threadTitle: String
    var phase: String
    var headline: String
    var detail: String?
    var modelTitle: String
    var updatedAt: String
    var deepLink: String
}

struct DirectNotifyEvent: Equatable, Sendable {
    var kind: DirectNotifyEventKind
    var title: String
    var preview: String
    var threadID: UUID?
    var deepLink: String?
}

enum CloudRelayError: Error, Equatable, Sendable {
    case disabledInAppStore
    case relayNotConfigured
    case missingEnvironmentCredential
    case missingCloudflaredBinary
    case invalidEndpointURL
    case httpFailure(status: Int)
}

// MARK: - CloudRelayAndNotifyService

actor CloudRelayAndNotifyService {
    static let relayActivityPublishTyp = "t3-env-activity+jwt"
    static let relayLinkProofTyp = "t3-env-link+jwt"
    static let maxPreviewLength = 220

    private struct PersistedActivityState: Codable {
        var activeThreadIDs: [String] = []
        var legacyStaleCleanupDone: Bool = false
    }

    private struct ActiveHeartbeatSnapshot: Sendable {
        var projectTitle: String
        var threadTitle: String
        var phase: RelayAwarenessPhase
        var headline: String
        var detail: String?
        var modelTitle: String
        var generation: UInt64
        var lastSentAt: Date
        var nextAttemptAt: Date
    }

    private let authService: ConnectAuthService
    private var urlSession: URLSession
    private let ownsURLSession: Bool
    private let activityStateURL: URL?
    private let heartbeatIntervalSeconds: TimeInterval
    private let heartbeatRetryDelaySeconds: TimeInterval
    private let retryDelaysNanoseconds: [UInt64]
    private let idleConnectionResetSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let onResetURLSession: (@Sendable () -> Void)?

    private var relayConfig: RelayConfiguration
    private var environmentCredential: String?
    private var clerkAccessToken: String?
    private var clerkUserID: String?
    private var directNotifyConfigs: [DirectNotifyConfig] = []
    private var onRelayConfigChanged: (@MainActor @Sendable (RelayConfiguration) -> Void)?

    private var cloudflaredProcess: Process?
    private(set) var tunnelHostname: String?
    private var pendingActivityTasksByThread: [UUID: Task<Void, Never>] = [:]
    private var activityGenerationByThread: [UUID: UInt64] = [:]
    private var lastPublishedSignatureByThread: [UUID: String] = [:]
    private var activePublishedThreadIDs: Set<UUID> = []
    private var activeHeartbeatSnapshots: [UUID: ActiveHeartbeatSnapshot] = [:]
    private var heartbeatTask: Task<Void, Never>?
    private var legacyStaleCleanupDone: Bool = false
    private var isReconcilingActivities: Bool = false
    private var linkEpoch: UInt64 = 0
    private var lastRelayNetworkSuccessAt: Date?
    private var inFlightRelayRequestCount: Int = 0
    private var needsURLSessionReset: Bool = false

    private static let httpRequestTimeoutSeconds: TimeInterval = 25
    private static let maxTrackedSignatureEntries = 512
    /// Reset idle pooled connections before sending so alerts don't die on half-open proxy/TUN sockets.
    static let defaultIdleConnectionResetSeconds: TimeInterval = 45
    /// Refresh active Live Activities well inside Relay/iOS's 10-minute `stale-date` window.
    static let defaultHeartbeatIntervalSeconds: TimeInterval = 4 * 60
    static let defaultHeartbeatRetryDelaySeconds: TimeInterval = 30
    static let defaultRetryDelaysNanoseconds: [UInt64] = [
        1_000_000_000,
        2_000_000_000,
        4_000_000_000,
        8_000_000_000,
        16_000_000_000,
        60_000_000_000,
    ]
    private static let tryCloudflareRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "https://([a-zA-Z0-9-]+\\.trycloudflare\\.com)")
    }()

    static func defaultActivityStateURL() -> URL? {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return nil
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("Connect", isDirectory: true)
            .appendingPathComponent("relay_activity_state.json")
    }

    static func makeDefaultURLSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = httpRequestTimeoutSeconds
        cfg.timeoutIntervalForResource = 35
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }

    init(
        authService: ConnectAuthService,
        relayConfig: RelayConfiguration = RelayConfiguration(),
        environmentCredential: String? = nil,
        urlSession: URLSession? = nil,
        activityStateURL: URL? = CloudRelayAndNotifyService.defaultActivityStateURL(),
        heartbeatIntervalSeconds: TimeInterval = CloudRelayAndNotifyService.defaultHeartbeatIntervalSeconds,
        heartbeatRetryDelaySeconds: TimeInterval = CloudRelayAndNotifyService.defaultHeartbeatRetryDelaySeconds,
        retryDelaysNanoseconds: [UInt64] = CloudRelayAndNotifyService.defaultRetryDelaysNanoseconds,
        idleConnectionResetSeconds: TimeInterval = CloudRelayAndNotifyService.defaultIdleConnectionResetSeconds,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        onResetURLSession: (@Sendable () -> Void)? = nil
    ) {
        self.authService = authService
        let resolvedCred = (environmentCredential ?? relayConfig.environmentCredential)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCred = resolvedCred?.isEmpty == true ? nil : resolvedCred
        var syncedConfig = relayConfig
        syncedConfig.environmentCredential = cleanCred
        if let configuredEnvID = relayConfig.environmentID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configuredEnvID.isEmpty {
            syncedConfig.environmentID = configuredEnvID
        } else {
            syncedConfig.environmentID = authService.environmentID
        }
        self.relayConfig = syncedConfig
        self.environmentCredential = cleanCred
        if let urlSession {
            self.urlSession = urlSession
            self.ownsURLSession = false
        } else {
            self.urlSession = Self.makeDefaultURLSession()
            self.ownsURLSession = true
        }
        self.activityStateURL = activityStateURL
        self.heartbeatIntervalSeconds = max(0.02, heartbeatIntervalSeconds)
        self.heartbeatRetryDelaySeconds = max(0.02, min(heartbeatIntervalSeconds, heartbeatRetryDelaySeconds))
        self.retryDelaysNanoseconds = retryDelaysNanoseconds
        self.idleConnectionResetSeconds = max(0, idleConnectionResetSeconds)
        self.nowProvider = nowProvider
        self.onResetURLSession = onResetURLSession
        if let activityStateURL,
           let data = try? Data(contentsOf: activityStateURL),
           let state = try? JSONDecoder().decode(PersistedActivityState.self, from: data) {
            self.activePublishedThreadIDs = Set(state.activeThreadIDs.compactMap(UUID.init(uuidString:)))
            self.legacyStaleCleanupDone = state.legacyStaleCleanupDone
        }
    }

    private func persistActivityState() {
        guard let activityStateURL else { return }
        let state = PersistedActivityState(
            activeThreadIDs: activePublishedThreadIDs.map { $0.uuidString.lowercased() }.sorted(),
            legacyStaleCleanupDone: legacyStaleCleanupDone
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        let dir = activityStateURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: activityStateURL, options: .atomic)
    }

    // MARK: - Relay & Clerk OAuth State

    func setOnRelayConfigChanged(_ handler: (@MainActor @Sendable (RelayConfiguration) -> Void)?) {
        self.onRelayConfigChanged = handler
    }

    func updateRelayConfiguration(_ config: RelayConfiguration) {
        var next = config
        if let raw = config.environmentCredential {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = trimmed.isEmpty ? nil : trimmed
            self.environmentCredential = normalized
            next.environmentCredential = normalized
        } else {
            next.environmentCredential = self.environmentCredential
        }
        if let configuredEnvID = config.environmentID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configuredEnvID.isEmpty {
            next.environmentID = configuredEnvID
        } else if let existingEnvID = self.relayConfig.environmentID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !existingEnvID.isEmpty {
            next.environmentID = existingEnvID
        } else {
            next.environmentID = authService.environmentID
        }
        self.relayConfig = next
        if next.isEnabled, self.environmentCredential != nil, next.environmentID != authService.environmentID {
            ConnectDiagLog.info("Relay environmentID (\(next.environmentID ?? "-")) differs from host auth environmentID (\(authService.environmentID)); re-link Relay from mobile if deep links open the wrong environment.")
        }
        if !next.isEnabled || !next.publishAgentActivity || self.environmentCredential == nil {
            stopAllActivityTasks(clearPersistedState: false)
        }
    }

    private var effectiveRelayEnvironmentID: String {
        if let configured = relayConfig.environmentID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            return configured
        }
        return authService.environmentID
    }

    func currentRelayConfiguration() -> RelayConfiguration {
        relayConfig
    }

    func setEnvironmentCredential(_ credential: String?) {
        let trimmed = credential?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed?.isEmpty == true ? nil : trimmed
        self.environmentCredential = normalized
        self.relayConfig.environmentCredential = normalized
    }

    func setClerkOAuthState(accessToken: String?, userID: String?) {
        self.clerkAccessToken = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clerkUserID = userID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.relayConfig.clerkAuthenticated = (self.clerkAccessToken?.isEmpty == false)
    }

    func updateDirectNotifyConfigs(_ configs: [DirectNotifyConfig]) {
        self.directNotifyConfigs = configs
    }

    // MARK: - Mobile-Assisted Cloud Link Endpoints (`/api/connect/*`)

    func currentLinkState() -> JSONValue {
        let trimmedCred = environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCred = (trimmedCred?.isEmpty == false)
        let trimmedRelay = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let linked = hasCred && (trimmedRelay?.isEmpty == false)
        let issuer = relayConfig.relayIssuer?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? trimmedRelay.map { Self.normalizeRelayIssuer($0) }
        let effectiveEnvID = effectiveRelayEnvironmentID
        let envMismatch = effectiveEnvID != authService.environmentID
        var obj: [String: JSONValue] = [
            "linked": .bool(linked),
            "cloudUserId": relayConfig.cloudUserId.map { .string($0) } ?? .null,
            "relayUrl": trimmedRelay.map { .string($0) } ?? .null,
            "relayIssuer": issuer.map { .string($0) } ?? .null,
            "environmentId": .string(effectiveEnvID),
            "environmentIdMismatch": .bool(linked && envMismatch),
            "managedTunnelActive": .bool(cloudflaredProcess?.isRunning == true),
            "publishAgentActivity": .bool(relayConfig.isEnabled && relayConfig.publishAgentActivity),
            "holdWebhooksWhileOffline": .bool(relayConfig.holdWebhooksWhileOffline),
            "linkRevoked": .bool(false),
            "linkableHere": .bool(true),
        ]
        if let tunnelHostname, !tunnelHostname.isEmpty {
            obj["tunnelHostname"] = .string(tunnelHostname)
        }
        return .object(obj)
    }

    func updateCloudPreferences(publishAgentActivity: Bool, holdWebhooksWhileOffline: Bool?) async -> JSONValue {
        relayConfig.publishAgentActivity = publishAgentActivity
        if let holdWebhooksWhileOffline {
            relayConfig.holdWebhooksWhileOffline = holdWebhooksWhileOffline
        }
        if !relayConfig.publishAgentActivity {
            stopAllActivityTasks(clearPersistedState: false)
        }
        await onRelayConfigChanged?(relayConfig)
        return currentLinkState()
    }

    func updateLiveActivityPreference(enabled: Bool) async -> JSONValue {
        relayConfig.liveActivitiesEnabled = enabled
        await onRelayConfigChanged?(relayConfig)
        let hasCred = (environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        return .object(["ok": .bool(relayConfig.isEnabled && hasCred)])
    }

    func applyMobileRelayConfig(
        relayUrl: String,
        relayIssuer: String?,
        cloudUserId: String,
        environmentCredential: String,
        cloudMintPublicKey: String,
        endpointRuntime: JSONValue?
    ) async -> JSONValue {
        guard let validatedURL = Self.validateRelayURL(relayUrl) else {
            return .object([
                "ok": .bool(false),
                "error": .string("invalid_relay_url"),
                "endpointRuntimeStatus": .object(["status": .string("disabled")]),
            ])
        }
        let validatedIssuer: String
        if let rawIssuer = relayIssuer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawIssuer.isEmpty {
            guard let checkedIssuer = Self.validateRelayURL(rawIssuer) else {
                return .object([
                    "ok": .bool(false),
                    "error": .string("invalid_relay_issuer"),
                    "endpointRuntimeStatus": .object(["status": .string("disabled")]),
                ])
            }
            validatedIssuer = checkedIssuer
        } else {
            validatedIssuer = validatedURL
        }
        let cleanCred = environmentCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = cloudUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMint = cloudMintPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isManagedTunnel = (endpointRuntime != nil && endpointRuntime != .null)

        self.environmentCredential = cleanCred.isEmpty ? nil : cleanCred
        self.clerkUserID = cleanUser.isEmpty ? nil : cleanUser
        self.relayConfig.isEnabled = !validatedURL.isEmpty && !cleanCred.isEmpty
        self.relayConfig.relayURL = validatedURL
        self.relayConfig.relayIssuer = validatedIssuer
        self.relayConfig.cloudUserId = cleanUser.isEmpty ? nil : cleanUser
        self.relayConfig.environmentCredential = self.environmentCredential
        self.relayConfig.cloudMintPublicKey = cleanMint.isEmpty ? nil : cleanMint
        self.relayConfig.environmentID = authService.environmentID
        self.relayConfig.publishOnly = !isManagedTunnel
        self.relayConfig.publishAgentActivity = true
        self.relayConfig.clerkAuthenticated = true

        await onRelayConfigChanged?(relayConfig)
        return .object([
            "ok": .bool(true),
            "endpointRuntimeStatus": .object(["status": .string("disabled")]),
        ])
    }

    func shutdownActivityTasks() {
        stopAllActivityTasks(clearPersistedState: false)
    }

    private func stopAllActivityTasks(clearPersistedState: Bool) {
        for task in pendingActivityTasksByThread.values {
            task.cancel()
        }
        pendingActivityTasksByThread.removeAll()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        activeHeartbeatSnapshots.removeAll()
        if clearPersistedState {
            activityGenerationByThread.removeAll()
            lastPublishedSignatureByThread.removeAll()
            activePublishedThreadIDs.removeAll()
            persistActivityState()
        }
    }

    func unlinkCloudRelay() async -> JSONValue {
        linkEpoch &+= 1
        stopAllActivityTasks(clearPersistedState: false)
        activityGenerationByThread.removeAll()
        lastPublishedSignatureByThread.removeAll()
        activePublishedThreadIDs.removeAll()
        legacyStaleCleanupDone = false
        if let activityStateURL {
            try? FileManager.default.removeItem(at: activityStateURL)
        }
        self.environmentCredential = nil
        self.relayConfig.isEnabled = false
        self.relayConfig.environmentID = nil
        self.relayConfig.environmentCredential = nil
        self.relayConfig.cloudUserId = nil
        self.relayConfig.cloudMintPublicKey = nil
        self.relayConfig.clerkAuthenticated = false
        await onRelayConfigChanged?(relayConfig)
        return .object([
            "ok": .bool(true),
            "endpointRuntimeStatus": .object(["status": .string("disabled")]),
        ])
    }

    /// Signs a `t3-env-link+jwt` proof binding the host Ed25519 identity to a Relay link challenge.
    func buildEnvironmentLinkProof(
        challenge: String,
        relayIssuer: String,
        endpoint: JSONValue,
        descriptor: ConnectEnvironmentDescriptor,
        listenPort: UInt16,
        now: Date = Date()
    ) async throws -> String {
        let envID = descriptor.environmentId
        let normalizedIssuer = Self.normalizeRelayIssuer(relayIssuer)
        let decodedIAT = Self.decodeJWTIssuedAt(challenge)
        let iat = decodedIAT ?? Int64(now.timeIntervalSince1970.rounded(.down))
        let exp = iat + 300
        let providerKind = endpoint["providerKind"]?.stringValue ?? "manual"
        let scopes: [JSONValue] = providerKind == "cloudflare_tunnel"
            ? [.string("agent_activity_notifications"), .string("managed_tunnels")]
            : [.string("agent_activity_notifications")]

        let publicKeyPEM = await authService.hostPublicKeySPKIPEM
        let descriptorJSON = try JSONValue.fromEncodable(descriptor)
        let payload: JSONValue = .object([
            "iss": .string("t3-env:\(envID)"),
            "aud": .string(normalizedIssuer),
            "sub": .string(envID),
            "jti": .string(UUID().uuidString.lowercased()),
            "iat": .int(Int(iat)),
            "exp": .int(Int(exp)),
            "challenge": .string(challenge),
            "descriptor": descriptorJSON,
            "environmentId": .string(envID),
            "environmentPublicKey": .string(publicKeyPEM),
            "endpoint": endpoint,
            "origin": .object([
                "localHttpHost": .string("127.0.0.1"),
                "localHttpPort": .int(Int(listenPort)),
            ]),
            "scopes": .array(scopes),
        ])
        let payloadData = try JSONEncoder().encode(payload)
        return try await authService.signEdDSAJWT(typ: Self.relayLinkProofTyp, payloadData: payloadData)
    }

    private nonisolated static func decodeJWTIssuedAt(_ jwt: String) -> Int64? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2,
              let payloadData = ConnectBase64URL.decode(String(parts[1])),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let rawIAT = json["iat"] else {
            return nil
        }
        if let intVal = rawIAT as? Int64, intVal > 0 { return intVal }
        if let intVal = rawIAT as? Int, intVal > 0 { return Int64(intVal) }
        if let dblVal = rawIAT as? Double, dblVal > 0 { return Int64(dblVal) }
        return nil
    }

    // MARK: - Ed25519 Activity Publishing to T3 Connect Relay

    /// Schedules or immediately publishes a `t3-env-activity+jwt` update; `.completed` and clears (`phase == nil`)
    /// are debounced by `debounceSeconds` (default 5s) so immediate follow-up turns or settles cancel stale alerts.
    func scheduleAgentActivity(
        threadID: UUID,
        projectTitle: String,
        threadTitle: String,
        phase: RelayAwarenessPhase?,
        headline: String = "",
        detail: String? = nil,
        modelTitle: String = "Agent",
        debounceSeconds: TimeInterval = 5.0
    ) {
        pendingActivityTasksByThread.removeValue(forKey: threadID)?.cancel()
        if phase == nil || phase?.isActiveAwarenessPhase == false {
            stopHeartbeat(for: threadID)
        }
        let generation = (activityGenerationByThread[threadID] ?? 0) &+ 1
        activityGenerationByThread[threadID] = generation
        let needsDebounce = (phase == nil || phase == .completed) && debounceSeconds > 0
        let delayNs = needsDebounce ? UInt64((debounceSeconds * 1_000_000_000).rounded()) : 0
        pendingActivityTasksByThread[threadID] = Task { [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            await self.executeScheduledActivity(
                threadID: threadID,
                generation: generation,
                projectTitle: projectTitle,
                threadTitle: threadTitle,
                phase: phase,
                headline: headline,
                detail: detail,
                modelTitle: modelTitle
            )
        }
    }

    private func executeScheduledActivity(
        threadID: UUID,
        generation: UInt64,
        projectTitle: String,
        threadTitle: String,
        phase: RelayAwarenessPhase?,
        headline: String,
        detail: String?,
        modelTitle: String
    ) async {
        // Keep one stable event timestamp across retries so Relay/Android alert deduplication sees the same event,
        // while always signing the proof JWT with a fresh timestamp so long outages past the 5-minute `exp` window
        // never fail permanently with HTTP 401.
        let eventTimestamp = nowProvider()
        var attempt = 0
        while activityGenerationByThread[threadID] == generation, !Task.isCancelled {
            let attemptProofTimestamp = attempt == 0 ? eventTimestamp : nowProvider()
            let attemptStateTimestamp = phase?.triggersMobileAlert == true ? eventTimestamp : attemptProofTimestamp
            do {
                if let phase {
                    try await publishAgentActivity(
                        threadID: threadID,
                        projectTitle: projectTitle,
                        threadTitle: threadTitle,
                        phase: phase,
                        headline: headline,
                        detail: detail,
                        modelTitle: modelTitle,
                        now: attemptStateTimestamp,
                        proofNow: attemptProofTimestamp,
                        expectedGeneration: generation
                    )
                } else {
                    // Explicit clears (settle / archive / cancel / delete) must still reach Relay even if
                    // the app restarted since the initial `.running` alert was published.
                    try await clearAgentActivity(
                        threadID: threadID,
                        force: true,
                        now: attemptProofTimestamp,
                        expectedGeneration: generation
                    )
                }
                break
            } catch {
                let willRetry = Self.isRetryableActivityError(error, phase: phase)
                    && !retryDelaysNanoseconds.isEmpty
                    && !Task.isCancelled
                    && activityGenerationByThread[threadID] == generation
                let ambiguous = Self.isAmbiguousDeliveryError(error)
                ConnectDiagLog.error(
                    "Relay activity \(phase?.rawValue ?? "clear") failed for thread=\(threadID.uuidString.lowercased()) attempt=\(attempt + 1) retry=\(willRetry) ambiguous=\(ambiguous): \(error)"
                )
                guard willRetry else {
                    break
                }
                let delayNs = retryDelaysNanoseconds[min(attempt, retryDelaysNanoseconds.count - 1)]
                attempt += 1
                try? await Task.sleep(nanoseconds: delayNs)
            }
        }
        if activityGenerationByThread[threadID] == generation {
            pendingActivityTasksByThread.removeValue(forKey: threadID)
        }
    }

    private struct RelayActivityReconcileCandidate: Sendable {
        let id: UUID
        let isArchived: Bool
        let origin: AgentThreadOrigin
        let isRunning: Bool
        let isWaitingApproval: Bool
        let updatedAt: Date
    }

    /// Reconciles Relay activity state after startup or relink by clearing any persisted or recent
    /// non-running threads whose `.running` status may have been stranded across restarts,
    /// and refreshing active heartbeats (e.g. after system wake).
    func reconcileAgentActivities(threads: [AgentThreadRecord], now: Date = Date()) async {
        let candidates = threads.map { thread in
            RelayActivityReconcileCandidate(
                id: thread.id,
                isArchived: thread.isArchived,
                origin: thread.origin,
                isRunning: thread.isRunning,
                isWaitingApproval: thread.latestTurnStatus == .waitingApproval
                    || thread.turns.last?.status == .waitingApproval
                    || thread.pendingInputKind != nil,
                updatedAt: thread.updatedAt
            )
        }
        await reconcileAgentActivities(candidates: candidates, now: now)
    }

    /// Lightweight index-based overload avoiding full `<uuid>.json` decoding during startup and system wake.
    func reconcileAgentActivities(entries: [ThreadIndexEntry], now: Date = Date()) async {
        let candidates = entries.map { entry in
            RelayActivityReconcileCandidate(
                id: entry.id,
                isArchived: entry.isArchived,
                origin: entry.origin,
                isRunning: entry.isRunning,
                isWaitingApproval: entry.latestTurnStatus == .waitingApproval
                    || entry.pendingInputKind != nil,
                updatedAt: entry.updatedAt
            )
        }
        await reconcileAgentActivities(candidates: candidates, now: now)
    }

    private func reconcileAgentActivities(candidates: [RelayActivityReconcileCandidate], now: Date) async {
        // Prevent startup, wake, and mobile-reconnect reconciles from overlapping and duplicating clears.
        guard !isReconcilingActivities else { return }
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty,
              let environmentCredential,
              !environmentCredential.isEmpty else {
            return
        }
        isReconcilingActivities = true
        defer { isReconcilingActivities = false }
        let epoch = linkEpoch

        let liveThreadIDs: Set<UUID> = Set(candidates.compactMap { candidate in
            guard !candidate.isArchived, candidate.origin != .subagent else { return nil }
            return (candidate.isRunning || candidate.isWaitingApproval) ? candidate.id : nil
        })

        let staleHeartbeatIDs = Set(activeHeartbeatSnapshots.keys).subtracting(liveThreadIDs)
        for staleHeartbeatID in staleHeartbeatIDs {
            stopHeartbeat(for: staleHeartbeatID)
        }

        let staleTrackedIDs = activePublishedThreadIDs.subtracting(liveThreadIDs)
        // Snapshot generations before suspending so a new turn starting on a later staleID is never cleared.
        let expectedGenerationByThread: [UUID: UInt64] = Dictionary(
            uniqueKeysWithValues: staleTrackedIDs.map { ($0, activityGenerationByThread[$0] ?? 0) }
        )
        for staleID in staleTrackedIDs {
            // Skip threads with an active scheduled task (e.g. a debounced `.completed` alert) so reconnect
            // reconciliation never cancels or races ahead of a pending terminal notification.
            guard pendingActivityTasksByThread[staleID] == nil else { continue }
            guard let expectedGen = expectedGenerationByThread[staleID],
                  (activityGenerationByThread[staleID] ?? 0) == expectedGen else {
                continue
            }
            try? await clearAgentActivity(threadID: staleID, force: true, now: nowProvider(), expectedGeneration: expectedGen)
            guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else { return }
        }

        for liveID in liveThreadIDs {
            guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else { return }
            guard pendingActivityTasksByThread[liveID] == nil,
                  let snapshot = activeHeartbeatSnapshots[liveID] else {
                continue
            }
            try? await publishAgentActivity(
                threadID: liveID,
                projectTitle: snapshot.projectTitle,
                threadTitle: snapshot.threadTitle,
                phase: snapshot.phase,
                headline: snapshot.headline,
                detail: snapshot.detail,
                modelTitle: snapshot.modelTitle,
                now: nowProvider(),
                expectedGeneration: snapshot.generation,
                forceRepublish: true
            )
            guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else { return }
        }

        if !legacyStaleCleanupDone {
            let cutoff = now.addingTimeInterval(-7 * 24 * 3600)
            let legacyCandidates = candidates
                .filter { candidate in
                    candidate.origin != .subagent
                        && !liveThreadIDs.contains(candidate.id)
                        && !staleTrackedIDs.contains(candidate.id)
                        && candidate.updatedAt >= cutoff
                }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(30)

            var allSucceeded = true
            for candidate in legacyCandidates {
                guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else { return }
                guard pendingActivityTasksByThread[candidate.id] == nil else { continue }
                let expectedGen = activityGenerationByThread[candidate.id] ?? 0
                do {
                    try await clearAgentActivity(threadID: candidate.id, force: true, now: nowProvider(), expectedGeneration: expectedGen)
                } catch {
                    allSucceeded = false
                }
            }
            guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else { return }
            if allSucceeded {
                legacyStaleCleanupDone = true
                persistActivityState()
            }
        }
    }

    /// Signs a `RELAY_ACTIVITY_PUBLISH_TYP` (`t3-env-activity+jwt`) JWT and POSTs it to `/v1/environments/:id/threads/:threadId/agent-activity`.
    func publishAgentActivity(
        threadID: UUID,
        projectTitle: String,
        threadTitle: String,
        phase: RelayAwarenessPhase,
        headline: String,
        detail: String? = nil,
        modelTitle: String = "Agent",
        now: Date = Date(),
        proofNow: Date? = nil,
        expectedGeneration: UInt64? = nil,
        forceRepublish: Bool = false
    ) async throws {
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty else {
            throw CloudRelayError.relayNotConfigured
        }
        guard let normalizedRelayURL = Self.validateRelayURL(rawRelayURL) else {
            throw CloudRelayError.invalidEndpointURL
        }
        guard let environmentCredential, !environmentCredential.isEmpty else {
            throw CloudRelayError.missingEnvironmentCredential
        }
        let epoch = linkEpoch

        let envID = effectiveRelayEnvironmentID
        let threadIDString = threadID.uuidString.lowercased()
        let sanitizedProjectTitle = Self.nonEmptyTrimmed(projectTitle, fallback: "DiffCode")
        let sanitizedThreadTitle = Self.nonEmptyTrimmed(threadTitle, fallback: "Thread")
        let sanitizedModelTitle = Self.nonEmptyTrimmed(modelTitle, fallback: "Agent")
        let sanitizedHeadline = Self.nonEmptyTrimmed(headline, fallback: phase.defaultHeadline)
        // Surface the real failure reason (quota exhausted, provider error, ...) instead of a generic line.
        let sanitizedDetail = Self.optionalSanitizedDetail(detail, limit: 160)

        let state = RelayActivityPayload(
            environmentId: envID,
            threadId: threadIDString,
            projectTitle: sanitizedProjectTitle,
            threadTitle: sanitizedThreadTitle,
            phase: phase.rawValue,
            headline: sanitizedHeadline,
            detail: sanitizedDetail,
            modelTitle: sanitizedModelTitle,
            updatedAt: ConnectAuthService.isoString(now),
            deepLink: Self.buildAwarenessDeepLink(environmentID: envID, threadID: threadIDString)
        )

        let signature = "\(envID)|\(phase.rawValue)|\(sanitizedProjectTitle)|\(sanitizedThreadTitle)|\(sanitizedModelTitle)|\(sanitizedHeadline)|\(sanitizedDetail ?? "")"
        if !forceRepublish, lastPublishedSignatureByThread[threadID] == signature {
            return
        }

        let resolvedProofNow = proofNow ?? now
        let jwt = try await buildSignedActivityJWT(
            environmentID: envID,
            relayIssuer: normalizedRelayURL,
            threadID: threadIDString,
            state: state,
            now: resolvedProofNow
        )
        guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else {
            return
        }
        if let expectedGeneration, (activityGenerationByThread[threadID] ?? 0) != expectedGeneration {
            return
        }

        guard let postURL = URL(string: "\(normalizedRelayURL)/v1/environments/\(envID)/threads/\(threadIDString)/agent-activity") else {
            throw CloudRelayError.invalidEndpointURL
        }

        var request = URLRequest(url: postURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.httpRequestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(Self.sanitizeHTTPHeaderValue(environmentCredential))", forHTTPHeaderField: "Authorization")

        struct PublishBody: Codable {
            var state: RelayActivityPayload?
            var proof: String
        }
        request.httpBody = try JSONEncoder().encode(PublishBody(state: state, proof: jwt))

        let (responseData, response) = try await performRelayRequest(request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            ConnectDiagLog.error("Relay publishAgentActivity HTTP \(http.statusCode) envID=\(envID) thread=\(threadIDString) phase=\(phase.rawValue)")
            throw CloudRelayError.httpFailure(status: http.statusCode)
        }
        ConnectDiagLog.info("Relay publishAgentActivity ok thread=\(threadIDString) phase=\(phase.rawValue) \(Self.formatRelayDeliverySummary(from: responseData))")
        guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else {
            return
        }
        if let expectedGeneration, (activityGenerationByThread[threadID] ?? 0) != expectedGeneration {
            return
        }
        pruneTrackedSignaturesIfNeeded()
        lastPublishedSignatureByThread[threadID] = signature
        if activePublishedThreadIDs.insert(threadID).inserted {
            persistActivityState()
        }
        if phase.isActiveAwarenessPhase {
            let sentAt = Date()
            let trackedGeneration = expectedGeneration ?? activityGenerationByThread[threadID] ?? 0
            activeHeartbeatSnapshots[threadID] = ActiveHeartbeatSnapshot(
                projectTitle: sanitizedProjectTitle,
                threadTitle: sanitizedThreadTitle,
                phase: phase,
                headline: sanitizedHeadline,
                detail: sanitizedDetail,
                modelTitle: sanitizedModelTitle,
                generation: trackedGeneration,
                lastSentAt: sentAt,
                nextAttemptAt: sentAt.addingTimeInterval(heartbeatIntervalSeconds)
            )
            ensureHeartbeatLoopRunning()
        } else {
            stopHeartbeat(for: threadID)
        }
    }

    /// Sends a tombstone (`state: null`) to Relay to clear any active Live Activity or card for `threadID`.
    func clearAgentActivity(
        threadID: UUID,
        force: Bool = false,
        now: Date = Date(),
        proofNow: Date? = nil,
        expectedGeneration: UInt64? = nil
    ) async throws {
        if let expectedGeneration, (activityGenerationByThread[threadID] ?? 0) != expectedGeneration {
            return
        }
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty else {
            stopHeartbeat(for: threadID)
            throw CloudRelayError.relayNotConfigured
        }
        guard let normalizedRelayURL = Self.validateRelayURL(rawRelayURL) else {
            stopHeartbeat(for: threadID)
            throw CloudRelayError.invalidEndpointURL
        }
        guard let environmentCredential, !environmentCredential.isEmpty else {
            stopHeartbeat(for: threadID)
            throw CloudRelayError.missingEnvironmentCredential
        }
        stopHeartbeat(for: threadID)
        let epoch = linkEpoch
        if !force, lastPublishedSignatureByThread[threadID] == nil, !activePublishedThreadIDs.contains(threadID) {
            return
        }

        let envID = effectiveRelayEnvironmentID
        let threadIDString = threadID.uuidString.lowercased()
        let resolvedProofNow = proofNow ?? now
        let jwt = try await buildSignedActivityJWT(
            environmentID: envID,
            relayIssuer: normalizedRelayURL,
            threadID: threadIDString,
            state: nil,
            now: resolvedProofNow
        )
        guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else {
            return
        }
        if let expectedGeneration, (activityGenerationByThread[threadID] ?? 0) != expectedGeneration {
            return
        }
        guard let postURL = URL(string: "\(normalizedRelayURL)/v1/environments/\(envID)/threads/\(threadIDString)/agent-activity") else {
            throw CloudRelayError.invalidEndpointURL
        }
        var request = URLRequest(url: postURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.httpRequestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(Self.sanitizeHTTPHeaderValue(environmentCredential))", forHTTPHeaderField: "Authorization")

        struct ClearBody: Encodable {
            var state: RelayActivityPayload?
            var proof: String
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeNil(forKey: .state)
                try container.encode(proof, forKey: .proof)
            }
            private enum CodingKeys: String, CodingKey { case state, proof }
        }
        request.httpBody = try JSONEncoder().encode(ClearBody(state: nil, proof: jwt))
        let (responseData, response) = try await performRelayRequest(request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            ConnectDiagLog.error("Relay clearAgentActivity HTTP \(http.statusCode) envID=\(envID) thread=\(threadIDString)")
            throw CloudRelayError.httpFailure(status: http.statusCode)
        }
        ConnectDiagLog.info("Relay clearAgentActivity ok thread=\(threadIDString) \(Self.formatRelayDeliverySummary(from: responseData))")
        guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else {
            return
        }
        if let expectedGeneration, (activityGenerationByThread[threadID] ?? 0) != expectedGeneration {
            return
        }
        lastPublishedSignatureByThread.removeValue(forKey: threadID)
        if activePublishedThreadIDs.remove(threadID) != nil {
            persistActivityState()
        }
    }

    private func stopHeartbeat(for threadID: UUID) {
        activeHeartbeatSnapshots.removeValue(forKey: threadID)
        if activeHeartbeatSnapshots.isEmpty {
            heartbeatTask?.cancel()
            heartbeatTask = nil
        }
    }

    private func ensureHeartbeatLoopRunning() {
        guard heartbeatTask == nil, !activeHeartbeatSnapshots.isEmpty else { return }
        heartbeatTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard let delayNs = await self.nextHeartbeatSleepNanoseconds() else {
                    break
                }
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                guard !Task.isCancelled else { break }
                await self.runDueHeartbeats()
            }
        }
    }

    private func nextHeartbeatSleepNanoseconds() -> UInt64? {
        guard let earliestDue = activeHeartbeatSnapshots.values.map(\.nextAttemptAt).min() else {
            heartbeatTask = nil
            return nil
        }
        let seconds = max(0, earliestDue.timeIntervalSinceNow)
        return UInt64((seconds * 1_000_000_000).rounded(.up))
    }

    private func runDueHeartbeats() async {
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty,
              let environmentCredential,
              !environmentCredential.isEmpty else {
            stopAllActivityTasks(clearPersistedState: false)
            return
        }
        let epoch = linkEpoch

        let dueEntries = activeHeartbeatSnapshots.filter { _, snapshot in
            snapshot.nextAttemptAt <= Date()
        }
        for (threadID, snapshot) in dueEntries {
            guard !Task.isCancelled, relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else { return }
            guard pendingActivityTasksByThread[threadID] == nil,
                  activeHeartbeatSnapshots[threadID]?.generation == snapshot.generation else {
                continue
            }
            if let currentGen = activityGenerationByThread[threadID], currentGen != snapshot.generation {
                stopHeartbeat(for: threadID)
                continue
            }
            do {
                try await publishAgentActivity(
                    threadID: threadID,
                    projectTitle: snapshot.projectTitle,
                    threadTitle: snapshot.threadTitle,
                    phase: snapshot.phase,
                    headline: snapshot.headline,
                    detail: snapshot.detail,
                    modelTitle: snapshot.modelTitle,
                    now: Date(),
                    expectedGeneration: snapshot.generation,
                    forceRepublish: true
                )
            } catch {
                guard relayConfig.isEnabled, self.environmentCredential != nil, epoch == linkEpoch else {
                    return
                }
                guard activeHeartbeatSnapshots[threadID]?.generation == snapshot.generation else {
                    continue
                }
                if Self.isRetryableActivityError(error) {
                    activeHeartbeatSnapshots[threadID]?.nextAttemptAt = Date().addingTimeInterval(heartbeatRetryDelaySeconds)
                } else {
                    stopHeartbeat(for: threadID)
                }
            }
        }
        if activeHeartbeatSnapshots.isEmpty {
            heartbeatTask = nil
        }
    }

    private nonisolated static func nonEmptyTrimmed(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    private nonisolated static func optionalSanitizedDetail(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let truncated = truncatePreview(raw, limit: limit)
        return truncated.isEmpty ? nil : truncated
    }

    /// Centralizes idle-pool and error-triggered connection resets across publish, clear, heartbeat, and reconcile paths.
    private func performRelayRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        resetURLSessionIfNeeded()
        inFlightRelayRequestCount += 1
        let result: (Data, URLResponse)
        do {
            result = try await urlSession.data(for: request)
        } catch {
            inFlightRelayRequestCount = max(0, inFlightRelayRequestCount - 1)
            if Self.shouldResetURLSessionAfterError(error) {
                needsURLSessionReset = true
                lastRelayNetworkSuccessAt = nil
                resetURLSessionIfNeeded()
            }
            throw error
        }
        inFlightRelayRequestCount = max(0, inFlightRelayRequestCount - 1)
        if let http = result.1 as? HTTPURLResponse {
            if Self.isAmbiguousHTTPStatus(http.statusCode) {
                needsURLSessionReset = true
                lastRelayNetworkSuccessAt = nil
                resetURLSessionIfNeeded()
            } else if !needsURLSessionReset {
                lastRelayNetworkSuccessAt = nowProvider()
            }
        }
        return result
    }

    private func resetURLSessionIfNeeded() {
        guard ownsURLSession || onResetURLSession != nil, inFlightRelayRequestCount == 0 else { return }
        let isIdleExpired = lastRelayNetworkSuccessAt.map {
            nowProvider().timeIntervalSince($0) >= idleConnectionResetSeconds
        } ?? false
        guard needsURLSessionReset || isIdleExpired else { return }
        needsURLSessionReset = false
        lastRelayNetworkSuccessAt = nil
        if let onResetURLSession {
            onResetURLSession()
        } else {
            let previous = urlSession
            urlSession = Self.makeDefaultURLSession()
            previous.finishTasksAndInvalidate()
        }
    }

    /// Formats Relay `publishAgentActivity` / `clearAgentActivity` JSON responses without exposing push tokens.
    nonisolated static func formatRelayDeliverySummary(from data: Data) -> String {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "deliveries=unknown"
        }
        let okStr = (json["ok"] as? Bool).map { $0 ? "true" : "false" } ?? "?"
        guard let deliveries = json["deliveries"] as? [[String: Any]] else {
            return "ok=\(okStr) deliveries=none"
        }
        var queued = 0
        var succeeded = 0
        var failed = 0
        var kinds: [String] = []
        var failedReasons: [String] = []
        var notes: [String] = []
        for item in deliveries {
            if let kind = item["kind"] as? String, !kinds.contains(kind) {
                kinds.append(kind)
            }
            let reason = (item["apnsReason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if (item["queued"] as? Bool) == true {
                queued += 1
            } else if (item["ok"] as? Bool) == true {
                succeeded += 1
                if let reason, !reason.isEmpty {
                    notes.append(reason)
                }
            } else {
                failed += 1
                let status = (item["apnsStatus"] as? Int).map(String.init) ?? "transport"
                failedReasons.append("\(status):\(reason?.isEmpty == false ? reason! : "unknown")")
            }
        }
        let kindSummary = kinds.isEmpty ? "-" : kinds.joined(separator: ",")
        let failSummary = failedReasons.isEmpty ? "" : " failedReasons=\(failedReasons.joined(separator: ","))"
        let noteSummary = notes.isEmpty ? "" : " notes=\(notes.joined(separator: ","))"
        return "ok=\(okStr) deliveries=\(deliveries.count)(ok=\(succeeded),queued=\(queued),failed=\(failed),kinds=\(kindSummary))\(failSummary)\(noteSummary)"
    }

    private nonisolated static func isAmbiguousHTTPStatus(_ status: Int) -> Bool {
        status == 408 || status == 504
    }

    /// Returns `true` when the request failed due to a broken/timed-out/TLS network error where resetting pooled sockets helps.
    nonisolated static func shouldResetURLSessionAfterError(_ error: Error) -> Bool {
        isAmbiguousDeliveryError(error) || ((error as? URLError).map { $0.code != .cancelled } ?? false)
    }

    /// Returns `true` when the request may already have reached Relay and triggered a push before failing.
    nonisolated static func isAmbiguousDeliveryError(_ error: Error) -> Bool {
        if let relayError = error as? CloudRelayError, case .httpFailure(let status) = relayError {
            return isAmbiguousHTTPStatus(status)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost:
                return true
            default:
                return false
            }
        }
        return false
    }

    nonisolated static func isRetryableActivityError(
        _ error: Error,
        phase: RelayAwarenessPhase? = nil
    ) -> Bool {
        if error is CancellationError {
            return false
        }
        // Alert-emitting phases (`.completed`, `.failed`, approval/input) must not resend after ambiguous
        // post-send errors (`-1005` / `-1001` / `504`), because Relay does not deduplicate iOS pushes across new requests.
        if phase?.triggersMobileAlert == true, isAmbiguousDeliveryError(error) {
            return false
        }
        if let relayError = error as? CloudRelayError {
            switch relayError {
            case .httpFailure(let status):
                return status == 408 || status == 429 || (500...599).contains(status)
            case .disabledInAppStore,
                 .relayNotConfigured,
                 .missingEnvironmentCredential,
                 .missingCloudflaredBinary,
                 .invalidEndpointURL:
                return false
            }
        }
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        return false
    }

    private func pruneTrackedSignaturesIfNeeded() {
        if lastPublishedSignatureByThread.count > Self.maxTrackedSignatureEntries {
            for id in Array(lastPublishedSignatureByThread.keys) where !activePublishedThreadIDs.contains(id) {
                lastPublishedSignatureByThread.removeValue(forKey: id)
            }
        }
        if activityGenerationByThread.count > Self.maxTrackedSignatureEntries {
            for id in Array(activityGenerationByThread.keys)
            where !activePublishedThreadIDs.contains(id) && pendingActivityTasksByThread[id] == nil {
                activityGenerationByThread.removeValue(forKey: id)
            }
        }
    }

    nonisolated static func buildAwarenessDeepLink(environmentID: String, threadID: String) -> String {
        let encodedEnv = environmentID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? environmentID
        let encodedThread = threadID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? threadID
        return "/threads/\(encodedEnv)/\(encodedThread)"
    }

    nonisolated static func buildDirectNotifyDeepLink(environmentID: String, threadID: String) -> String {
        let encodedEnv = environmentID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? environmentID
        let encodedThread = threadID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? threadID
        return "t3code://threads/\(encodedEnv)/\(encodedThread)"
    }

    func buildSignedActivityJWT(
        environmentID: String,
        relayIssuer: String,
        threadID: String,
        state: RelayActivityPayload?,
        now: Date = Date()
    ) async throws -> String {
        struct Claims: Encodable {
            var iss: String
            var aud: String
            var sub: String
            var jti: String
            var iat: Int64
            var exp: Int64
            var environmentId: String
            var threadId: String
            var state: RelayActivityPayload?

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(iss, forKey: .iss)
                try c.encode(aud, forKey: .aud)
                try c.encode(sub, forKey: .sub)
                try c.encode(jti, forKey: .jti)
                try c.encode(iat, forKey: .iat)
                try c.encode(exp, forKey: .exp)
                try c.encode(environmentId, forKey: .environmentId)
                try c.encode(threadId, forKey: .threadId)
                if let state {
                    try c.encode(state, forKey: .state)
                } else {
                    try c.encodeNil(forKey: .state)
                }
            }
            private enum CodingKeys: String, CodingKey {
                case iss, aud, sub, jti, iat, exp, environmentId, threadId, state
            }
        }
        let iat = Int64(now.timeIntervalSince1970.rounded(.down))
        let claims = Claims(
            iss: "t3-env:\(environmentID)",
            aud: Self.normalizeRelayIssuer(relayIssuer),
            sub: environmentID,
            jti: UUID().uuidString.lowercased(),
            iat: iat,
            exp: iat + 300,
            environmentId: environmentID,
            threadId: threadID,
            state: state
        )
        let payloadData = try JSONEncoder().encode(claims)
        return try await authService.signEdDSAJWT(typ: Self.relayActivityPublishTyp, payloadData: payloadData)
    }

    static func normalizeRelayIssuer(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Validates a Relay URL: requires `https://` with a non-empty host (or `http://` strictly for loopback),
    /// with no embedded credentials, query, fragment, or control characters.
    nonisolated static func validateRelayURL(_ raw: String) -> String? {
        let normalized = normalizeRelayIssuer(raw)
        guard !normalized.isEmpty,
              normalized.count <= 2048,
              !normalized.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }
        if scheme == "https" {
            return normalized
        }
        if scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1") {
            return normalized
        }
        return nil
    }

    /// Strips CR/LF and ASCII control characters from HTTP header values to prevent header injection.
    nonisolated static func sanitizeHTTPHeaderValue(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if scalar == "\r" || scalar == "\n" {
                if !out.hasSuffix(" ") {
                    out.append(" ")
                }
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private nonisolated static func validateDirectNotifyURL(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host,
              !host.isEmpty else {
            throw CloudRelayError.invalidEndpointURL
        }
    }

    // MARK: - Managed cloudflared Tunnel Subprocess Lifecycle

    /// Starts a managed `cloudflared` tunnel pointing at `localPort` (disabled in App Store sandbox).
    func startCloudflaredTunnel(localPort: UInt16, tunnelToken: String? = nil) async throws -> String? {
        guard !AppEnvironment.isAppStore else {
            throw CloudRelayError.disabledInAppStore
        }
        stopCloudflaredTunnel()

        guard let binary = Self.resolveCloudflaredExecutable() else {
            throw CloudRelayError.missingCloudflaredBinary
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        if let tunnelToken, !tunnelToken.isEmpty {
            process.arguments = ["tunnel", "--no-autoupdate", "run", "--token", tunnelToken]
        } else {
            process.arguments = ["tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(localPort)"]
        }
        process.environment = AppEnvironment.childEnvironment
        process.standardInput = FileHandle.nullDevice

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        self.cloudflaredProcess = process

        try process.run()
        // Close parent's write end so background reader receives EOF as soon as cloudflared exits.
        try? stderrPipe.fileHandleForWriting.close()

        let readHandle = stderrPipe.fileHandleForReading
        let wantsQuickHostname = (tunnelToken == nil || tunnelToken?.isEmpty == true)
        let capturedHostname = await Self.captureHostnameAndDrainStderr(
            from: readHandle,
            waitForHostname: wantsQuickHostname,
            timeoutSeconds: 4.0
        )
        self.tunnelHostname = capturedHostname
        return capturedHostname
    }

    func stopCloudflaredTunnel() {
        guard let process = cloudflaredProcess else { return }
        cloudflaredProcess = nil
        tunnelHostname = nil
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if process.isRunning, pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    /// Reads stderr on a dedicated background thread until EOF so `cloudflared` can never stall on a full 64KB pipe,
    /// while resuming the caller immediately once a `trycloudflare.com` hostname is found or `timeoutSeconds` elapses.
    private static func captureHostnameAndDrainStderr(
        from handle: FileHandle,
        waitForHostname: Bool,
        timeoutSeconds: TimeInterval
    ) async -> String? {
        guard waitForHostname else {
            DispatchQueue.global(qos: .utility).async {
                while let chunk = try? handle.read(upToCount: 16 * 1024), !chunk.isEmpty {}
                try? handle.close()
            }
            return nil
        }

        return await withCheckedContinuation { continuation in
            let box = ConnectResumeBox()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                if box.claim() {
                    continuation.resume(returning: nil)
                }
            }
            DispatchQueue.global(qos: .utility).async {
                var accumulated = ""
                var matched = false
                while let chunk = try? handle.read(upToCount: 16 * 1024), !chunk.isEmpty {
                    if !matched, let text = String(data: chunk, encoding: .utf8) {
                        accumulated += text
                        if accumulated.utf8.count > 16 * 1024 {
                            accumulated = String(accumulated.suffix(8 * 1024))
                        }
                        if let host = extractTryCloudflareHost(from: accumulated) {
                            matched = true
                            accumulated = ""
                            if box.claim() {
                                continuation.resume(returning: host)
                            }
                        }
                    }
                    // Continue draining stderr until EOF so the child process never blocks on a full pipe.
                }
                try? handle.close()
                if box.claim() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    static func extractTryCloudflareHost(from text: String) -> String? {
        guard let regex = tryCloudflareRegex else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let hostRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[hostRange])
    }

    static func resolveCloudflaredExecutable(
        userHome: String = Sandbox.realHome,
        pathEnvironment: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> String? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnvironment {
            for dir in pathEnvironment.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("cloudflared").path
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        // Also discover managed cloudflared installed by T3 Code (`~/.t3/tools/cloudflared/<ver>/<arch>/cloudflared`)
        // or DiffCode (`~/Library/Application Support/DiffCode/tools/cloudflared/...`).
        let toolRoots = [
            URL(fileURLWithPath: userHome).appendingPathComponent(".t3/tools/cloudflared", isDirectory: true),
            URL(fileURLWithPath: userHome).appendingPathComponent("Library/Application Support/DiffCode/tools/cloudflared", isDirectory: true),
        ]
        for root in toolRoots {
            guard let versions = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for ver in versions.sorted().reversed() {
                let verDir = root.appendingPathComponent(ver, isDirectory: true)
                let direct = verDir.appendingPathComponent("cloudflared").path
                if fm.isExecutableFile(atPath: direct) {
                    return direct
                }
                for arch in ["darwin-arm64", "darwin-x64"] {
                    let archBin = verDir.appendingPathComponent(arch, isDirectory: true).appendingPathComponent("cloudflared").path
                    if fm.isExecutableFile(atPath: archBin) {
                        return archBin
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Direct Phone Push Fallback (Bark / ntfy / Pushover / Webhook)

    func dispatchDirectNotification(_ event: DirectNotifyEvent) async {
        for config in directNotifyConfigs where config.isEnabled {
            switch event.kind {
            case .completed where !config.notifyOnCompletion: continue
            case .failed where !config.notifyOnFailure: continue
            case .approvalRequested where !config.notifyOnApproval: continue
            case .userInputRequested where !config.notifyOnApproval: continue
            default: break
            }
            guard let request = try? Self.buildDirectNotifyRequest(config: config, event: event) else {
                continue
            }
            _ = try? await urlSession.data(for: request)
        }
    }

    nonisolated static func truncatePreview(_ text: String, limit: Int = maxPreviewLength) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let cutoff = max(0, limit - 1)
        return String(trimmed.prefix(cutoff)) + "…"
    }

    nonisolated static func buildDirectNotifyRequest(config: DirectNotifyConfig, event: DirectNotifyEvent) throws -> URLRequest {
        let preview = truncatePreview(event.preview, limit: maxPreviewLength)
        switch config.channel {
        case .bark:
            return try buildBarkRequest(config: config, title: event.title, body: preview, deepLink: event.deepLink)
        case .ntfy:
            return try buildNtfyRequest(config: config, event: event, body: preview)
        case .pushover:
            return try buildPushoverRequest(config: config, title: event.title, body: preview, deepLink: event.deepLink)
        case .webhook:
            return try buildWebhookRequest(config: config, event: event, preview: preview)
        }
    }

    nonisolated static func buildBarkRequest(
        config: DirectNotifyConfig,
        title: String,
        body: String,
        deepLink: String? = nil
    ) throws -> URLRequest {
        let base = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, var components = URLComponents(string: base) else {
            throw CloudRelayError.invalidEndpointURL
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/push") {
            path += "/push"
        }
        components.path = path
        guard let url = components.url else {
            throw CloudRelayError.invalidEndpointURL
        }
        try validateDirectNotifyURL(url)

        var payload: [String: String] = [
            "title": title,
            "body": truncatePreview(body, limit: maxPreviewLength),
        ]
        if let key = config.topicOrKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            payload["device_key"] = key
        }
        if let deepLink, !deepLink.isEmpty {
            payload["url"] = deepLink
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = httpRequestTimeoutSeconds
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue("Bearer \(sanitizeHTTPHeaderValue(auth))", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    nonisolated static func buildNtfyRequest(
        config: DirectNotifyConfig,
        event: DirectNotifyEvent,
        body: String
    ) throws -> URLRequest {
        var rawBase = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawBase.isEmpty else {
            throw CloudRelayError.invalidEndpointURL
        }
        while rawBase.hasSuffix("/") { rawBase.removeLast() }
        if let topic = config.topicOrKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !topic.isEmpty,
           !rawBase.hasSuffix("/\(topic)") {
            rawBase += "/\(topic)"
        }
        guard let url = URL(string: rawBase) else {
            throw CloudRelayError.invalidEndpointURL
        }
        try validateDirectNotifyURL(url)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = httpRequestTimeoutSeconds
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let cleanTitle = sanitizeHTTPHeaderValue(event.title)
        if !cleanTitle.isEmpty {
            request.setValue(cleanTitle, forHTTPHeaderField: "Title")
        }
        let priority: String
        switch event.kind {
        case .approvalRequested, .userInputRequested: priority = "4"
        case .failed: priority = "4"
        case .completed: priority = "3"
        }
        request.setValue(priority, forHTTPHeaderField: "Priority")
        if let deepLink = event.deepLink.map(sanitizeHTTPHeaderValue), !deepLink.isEmpty {
            request.setValue(deepLink, forHTTPHeaderField: "Click")
        }
        if let auth = config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue("Bearer \(sanitizeHTTPHeaderValue(auth))", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Data(truncatePreview(body, limit: maxPreviewLength).utf8)
        return request
    }

    nonisolated static func buildPushoverRequest(
        config: DirectNotifyConfig,
        title: String,
        body: String,
        deepLink: String? = nil
    ) throws -> URLRequest {
        let rawURL = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = rawURL.isEmpty ? "https://api.pushover.net/1/messages.json" : rawURL
        guard let url = URL(string: target) else {
            throw CloudRelayError.invalidEndpointURL
        }
        try validateDirectNotifyURL(url)
        var payload: [String: String] = [
            "token": config.authToken ?? "",
            "user": config.topicOrKey ?? "",
            "title": title,
            "message": truncatePreview(body, limit: maxPreviewLength),
        ]
        if let deepLink, !deepLink.isEmpty {
            payload["url"] = deepLink
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = httpRequestTimeoutSeconds
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    nonisolated static func buildWebhookRequest(
        config: DirectNotifyConfig,
        event: DirectNotifyEvent,
        preview: String
    ) throws -> URLRequest {
        let rawURL = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty, let url = URL(string: rawURL) else {
            throw CloudRelayError.invalidEndpointURL
        }
        try validateDirectNotifyURL(url)
        var payload: [String: Any] = [
            "event": event.kind.rawValue,
            "title": event.title,
            "preview": truncatePreview(preview, limit: maxPreviewLength),
            "timestamp": ConnectAuthService.isoString(Date()),
        ]
        if let threadID = event.threadID {
            payload["threadId"] = threadID.uuidString.lowercased()
        }
        if let deepLink = event.deepLink {
            payload["deepLink"] = deepLink
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = httpRequestTimeoutSeconds
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue("Bearer \(sanitizeHTTPHeaderValue(auth))", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }
}
