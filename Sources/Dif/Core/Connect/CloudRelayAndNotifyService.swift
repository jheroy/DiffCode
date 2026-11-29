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

    private let authService: ConnectAuthService
    private let urlSession: URLSession
    private let activityStateURL: URL?

    private var relayConfig: RelayConfiguration
    private var environmentCredential: String?
    private var clerkAccessToken: String?
    private var clerkUserID: String?
    private var directNotifyConfigs: [DirectNotifyConfig] = []
    private var onRelayConfigChanged: (@MainActor @Sendable (RelayConfiguration) -> Void)?

    private var cloudflaredProcess: Process?
    private(set) var tunnelHostname: String?
    private var pendingActivityTasksByThread: [UUID: Task<Void, Never>] = [:]
    private var lastPublishedSignatureByThread: [UUID: String] = [:]
    private var activePublishedThreadIDs: Set<UUID> = []
    private var legacyStaleCleanupDone: Bool = false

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

    init(
        authService: ConnectAuthService,
        relayConfig: RelayConfiguration = RelayConfiguration(),
        environmentCredential: String? = nil,
        urlSession: URLSession = .shared,
        activityStateURL: URL? = CloudRelayAndNotifyService.defaultActivityStateURL()
    ) {
        self.authService = authService
        let resolvedCred = (environmentCredential ?? relayConfig.environmentCredential)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCred = resolvedCred?.isEmpty == true ? nil : resolvedCred
        var syncedConfig = relayConfig
        syncedConfig.environmentCredential = cleanCred
        self.relayConfig = syncedConfig
        self.environmentCredential = cleanCred
        self.urlSession = urlSession
        self.activityStateURL = activityStateURL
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
        self.relayConfig = next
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
        var obj: [String: JSONValue] = [
            "linked": .bool(linked),
            "cloudUserId": relayConfig.cloudUserId.map { .string($0) } ?? .null,
            "relayUrl": trimmedRelay.map { .string($0) } ?? .null,
            "relayIssuer": issuer.map { .string($0) } ?? .null,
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
        let normalizedURL = Self.normalizeRelayIssuer(relayUrl)
        let normalizedIssuer = Self.normalizeRelayIssuer(relayIssuer ?? normalizedURL)
        let cleanCred = environmentCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = cloudUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMint = cloudMintPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isManagedTunnel = (endpointRuntime != nil && endpointRuntime != .null)

        self.environmentCredential = cleanCred.isEmpty ? nil : cleanCred
        self.clerkUserID = cleanUser.isEmpty ? nil : cleanUser
        self.relayConfig.isEnabled = !normalizedURL.isEmpty && !cleanCred.isEmpty
        self.relayConfig.relayURL = normalizedURL.isEmpty ? nil : normalizedURL
        self.relayConfig.relayIssuer = normalizedIssuer.isEmpty ? nil : normalizedIssuer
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

    func unlinkCloudRelay() async -> JSONValue {
        for task in pendingActivityTasksByThread.values {
            task.cancel()
        }
        pendingActivityTasksByThread.removeAll()
        lastPublishedSignatureByThread.removeAll()
        activePublishedThreadIDs.removeAll()
        persistActivityState()
        self.environmentCredential = nil
        self.relayConfig.isEnabled = false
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
        let needsDebounce = (phase == nil || phase == .completed) && debounceSeconds > 0
        if needsDebounce {
            let delayNs = UInt64((debounceSeconds * 1_000_000_000).rounded())
            pendingActivityTasksByThread[threadID] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self else { return }
                await self.executeScheduledActivity(
                    threadID: threadID,
                    projectTitle: projectTitle,
                    threadTitle: threadTitle,
                    phase: phase,
                    headline: headline,
                    detail: detail,
                    modelTitle: modelTitle
                )
            }
        } else {
            Task { [weak self] in
                guard let self else { return }
                await self.executeScheduledActivity(
                    threadID: threadID,
                    projectTitle: projectTitle,
                    threadTitle: threadTitle,
                    phase: phase,
                    headline: headline,
                    detail: detail,
                    modelTitle: modelTitle
                )
            }
        }
    }

    private func executeScheduledActivity(
        threadID: UUID,
        projectTitle: String,
        threadTitle: String,
        phase: RelayAwarenessPhase?,
        headline: String,
        detail: String?,
        modelTitle: String
    ) async {
        pendingActivityTasksByThread.removeValue(forKey: threadID)
        if let phase {
            try? await publishAgentActivity(
                threadID: threadID,
                projectTitle: projectTitle,
                threadTitle: threadTitle,
                phase: phase,
                headline: headline,
                detail: detail,
                modelTitle: modelTitle
            )
        } else {
            // Explicit clears (settle / archive / cancel / delete) must still reach Relay even if
            // the app restarted since the initial `.running` alert was published.
            try? await clearAgentActivity(threadID: threadID, force: true)
        }
    }

    /// Reconciles Relay activity state after startup or relink by clearing any persisted or recent
    /// non-running threads whose `.running` status may have been stranded across restarts.
    func reconcileAgentActivities(threads: [AgentThreadRecord], now: Date = Date()) async {
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty,
              let environmentCredential,
              !environmentCredential.isEmpty else {
            return
        }

        let liveThreadIDs: Set<UUID> = Set(threads.compactMap { thread in
            guard !thread.isArchived, thread.origin != .subagent else { return nil }
            let isWaiting = thread.latestTurnStatus == .waitingApproval
                || thread.turns.last?.status == .waitingApproval
            return (thread.isRunning || isWaiting) ? thread.id : nil
        })

        let staleTrackedIDs = activePublishedThreadIDs.subtracting(liveThreadIDs)
        for staleID in staleTrackedIDs {
            try? await clearAgentActivity(threadID: staleID, force: true, now: now)
        }

        if !legacyStaleCleanupDone {
            let cutoff = now.addingTimeInterval(-7 * 24 * 3600)
            let legacyCandidates = threads
                .filter { thread in
                    thread.origin != .subagent
                        && !liveThreadIDs.contains(thread.id)
                        && !staleTrackedIDs.contains(thread.id)
                        && thread.updatedAt >= cutoff
                }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(30)

            var allSucceeded = true
            for thread in legacyCandidates {
                do {
                    try await clearAgentActivity(threadID: thread.id, force: true, now: now)
                } catch {
                    allSucceeded = false
                }
            }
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
        now: Date = Date()
    ) async throws {
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty else {
            throw CloudRelayError.relayNotConfigured
        }
        guard let environmentCredential, !environmentCredential.isEmpty else {
            throw CloudRelayError.missingEnvironmentCredential
        }

        let normalizedRelayURL = Self.normalizeRelayIssuer(rawRelayURL)
        let envID = relayConfig.environmentID ?? authService.environmentID
        let threadIDString = threadID.uuidString.lowercased()
        let sanitizedDetail: String? = (phase == .failed)
            ? "The agent run failed."
            : detail.map { Self.truncatePreview($0, limit: 160) }

        let state = RelayActivityPayload(
            environmentId: envID,
            threadId: threadIDString,
            projectTitle: projectTitle,
            threadTitle: threadTitle,
            phase: phase.rawValue,
            headline: headline,
            detail: sanitizedDetail,
            modelTitle: modelTitle,
            updatedAt: ConnectAuthService.isoString(now),
            deepLink: Self.buildAwarenessDeepLink(environmentID: envID, threadID: threadIDString)
        )

        let signature = "\(phase.rawValue)|\(headline)|\(sanitizedDetail ?? "")|\(threadTitle)"
        if lastPublishedSignatureByThread[threadID] == signature {
            return
        }

        let jwt = try await buildSignedActivityJWT(
            environmentID: envID,
            relayIssuer: normalizedRelayURL,
            threadID: threadIDString,
            state: state,
            now: now
        )

        guard let postURL = URL(string: "\(normalizedRelayURL)/v1/environments/\(envID)/threads/\(threadIDString)/agent-activity") else {
            throw CloudRelayError.invalidEndpointURL
        }

        var request = URLRequest(url: postURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(environmentCredential)", forHTTPHeaderField: "Authorization")

        struct PublishBody: Codable {
            var state: RelayActivityPayload?
            var proof: String
        }
        request.httpBody = try JSONEncoder().encode(PublishBody(state: state, proof: jwt))

        let (_, response) = try await urlSession.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw CloudRelayError.httpFailure(status: http.statusCode)
        }
        lastPublishedSignatureByThread[threadID] = signature
        if activePublishedThreadIDs.insert(threadID).inserted {
            persistActivityState()
        }
    }

    /// Sends a tombstone (`state: null`) to Relay to clear any active Live Activity or card for `threadID`.
    func clearAgentActivity(threadID: UUID, force: Bool = false, now: Date = Date()) async throws {
        guard relayConfig.isEnabled,
              relayConfig.publishAgentActivity,
              let rawRelayURL = relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRelayURL.isEmpty else {
            throw CloudRelayError.relayNotConfigured
        }
        guard let environmentCredential, !environmentCredential.isEmpty else {
            throw CloudRelayError.missingEnvironmentCredential
        }
        if !force, lastPublishedSignatureByThread[threadID] == nil, !activePublishedThreadIDs.contains(threadID) {
            return
        }

        let normalizedRelayURL = Self.normalizeRelayIssuer(rawRelayURL)
        let envID = relayConfig.environmentID ?? authService.environmentID
        let threadIDString = threadID.uuidString.lowercased()
        let jwt = try await buildSignedActivityJWT(
            environmentID: envID,
            relayIssuer: normalizedRelayURL,
            threadID: threadIDString,
            state: nil,
            now: now
        )
        guard let postURL = URL(string: "\(normalizedRelayURL)/v1/environments/\(envID)/threads/\(threadIDString)/agent-activity") else {
            throw CloudRelayError.invalidEndpointURL
        }
        var request = URLRequest(url: postURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(environmentCredential)", forHTTPHeaderField: "Authorization")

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
        let (_, response) = try await urlSession.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw CloudRelayError.httpFailure(status: http.statusCode)
        }
        lastPublishedSignatureByThread.removeValue(forKey: threadID)
        if activePublishedThreadIDs.remove(threadID) != nil {
            persistActivityState()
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

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        self.cloudflaredProcess = process

        try process.run()

        // Capture initial trycloudflare.com URL if running quick tunnel (bounded wait).
        let capturedHostname = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await Self.readTunnelHostname(from: stderrPipe.fileHandleForReading)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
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
                if process.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private static func readTunnelHostname(from handle: FileHandle) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var accumulated = ""
                for _ in 0..<24 {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    if let text = String(data: chunk, encoding: .utf8) {
                        accumulated += text
                        if let match = extractTryCloudflareHost(from: accumulated) {
                            continuation.resume(returning: match)
                            return
                        }
                    }
                }
                continuation.resume(returning: nil)
            }
        }
    }

    static func extractTryCloudflareHost(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "https://([a-zA-Z0-9-]+\\.trycloudflare\\.com)") else {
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
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue("Bearer \(auth)", forHTTPHeaderField: "Authorization")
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

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(event.title, forHTTPHeaderField: "Title")
        let priority: String
        switch event.kind {
        case .approvalRequested, .userInputRequested: priority = "4"
        case .failed: priority = "4"
        case .completed: priority = "3"
        }
        request.setValue(priority, forHTTPHeaderField: "Priority")
        if let deepLink = event.deepLink, !deepLink.isEmpty {
            request.setValue(deepLink, forHTTPHeaderField: "Click")
        }
        if let auth = config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue("Bearer \(auth)", forHTTPHeaderField: "Authorization")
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
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = config.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !auth.isEmpty {
            request.setValue("Bearer \(auth)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }
}
