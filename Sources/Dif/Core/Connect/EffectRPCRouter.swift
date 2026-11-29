import Foundation

// MARK: - JSONValue Codable ISO8601 Helpers

extension JSONValue {
    static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    func decodeAs<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder().encode(self)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}

// MARK: - Effect RPC Wire Envelopes (.repos/effect/packages/effect/src/rpc/RpcMessage.ts)

enum EffectRPCRequestID: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case int(Int)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.typeMismatch(
                EffectRPCRequestID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected String or Int requestId")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(s): try container.encode(s)
        case let .int(i): try container.encode(i)
        }
    }
}

enum EffectRPCCauseEntry: Codable, Equatable, Sendable {
    case fail(error: JSONValue)
    case die(defect: JSONValue)
    case interrupt(fiberId: Int?)

    private enum CodingKeys: String, CodingKey {
        case _tag
        case error
        case defect
        case fiberId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: ._tag)
        switch tag {
        case "Fail":
            self = .fail(error: try container.decode(JSONValue.self, forKey: .error))
        case "Die":
            self = .die(defect: try container.decode(JSONValue.self, forKey: .defect))
        case "Interrupt":
            self = .interrupt(fiberId: try container.decodeIfPresent(Int.self, forKey: .fiberId))
        default:
            throw DecodingError.dataCorruptedError(forKey: ._tag, in: container, debugDescription: "Unknown cause tag: \(tag)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .fail(error):
            try container.encode("Fail", forKey: ._tag)
            try container.encode(error, forKey: .error)
        case let .die(defect):
            try container.encode("Die", forKey: ._tag)
            try container.encode(defect, forKey: .defect)
        case let .interrupt(fiberId):
            try container.encode("Interrupt", forKey: ._tag)
            try container.encode(fiberId, forKey: .fiberId)
        }
    }
}

enum EffectRPCExit: Codable, Equatable, Sendable {
    case success(value: JSONValue)
    case failure(cause: [EffectRPCCauseEntry])

    private enum CodingKeys: String, CodingKey {
        case _tag
        case value
        case cause
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: ._tag)
        switch tag {
        case "Success":
            self = .success(value: try container.decode(JSONValue.self, forKey: .value))
        case "Failure":
            self = .failure(cause: try container.decode([EffectRPCCauseEntry].self, forKey: .cause))
        default:
            throw DecodingError.dataCorruptedError(forKey: ._tag, in: container, debugDescription: "Unknown exit tag: \(tag)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .success(value):
            try container.encode("Success", forKey: ._tag)
            try container.encode(value, forKey: .value)
        case let .failure(cause):
            try container.encode("Failure", forKey: ._tag)
            try container.encode(cause, forKey: .cause)
        }
    }
}

enum EffectRPCMessage: Codable, Equatable, Sendable {
    case request(
        id: EffectRPCRequestID,
        tag: String,
        payload: JSONValue,
        headers: [[String]],
        isNotification: Bool? = nil,
        discard: Bool? = nil,
        traceId: String? = nil,
        spanId: String? = nil,
        sampled: Bool? = nil
    )
    case ack(requestId: EffectRPCRequestID)
    case interrupt(requestId: EffectRPCRequestID)
    case ping
    case pong
    case chunk(requestId: EffectRPCRequestID, values: [JSONValue])
    case exit(requestId: EffectRPCRequestID, exit: EffectRPCExit)
    case defect(defect: JSONValue)
    case eof

    private enum CodingKeys: String, CodingKey {
        case _tag
        case id
        case tag
        case payload
        case headers
        case isNotification
        case discard
        case traceId
        case spanId
        case sampled
        case requestId
        case values
        case exit
        case defect
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let messageTag = try container.decode(String.self, forKey: ._tag)
        switch messageTag {
        case "Request":
            self = .request(
                id: try container.decode(EffectRPCRequestID.self, forKey: .id),
                tag: try container.decode(String.self, forKey: .tag),
                payload: (try container.decodeIfPresent(JSONValue.self, forKey: .payload)) ?? .object([:]),
                headers: (try container.decodeIfPresent([[String]].self, forKey: .headers)) ?? [],
                isNotification: try container.decodeIfPresent(Bool.self, forKey: .isNotification),
                discard: try container.decodeIfPresent(Bool.self, forKey: .discard),
                traceId: try container.decodeIfPresent(String.self, forKey: .traceId),
                spanId: try container.decodeIfPresent(String.self, forKey: .spanId),
                sampled: try container.decodeIfPresent(Bool.self, forKey: .sampled)
            )
        case "Ack":
            self = .ack(requestId: try container.decode(EffectRPCRequestID.self, forKey: .requestId))
        case "Interrupt":
            self = .interrupt(requestId: try container.decode(EffectRPCRequestID.self, forKey: .requestId))
        case "Ping":
            self = .ping
        case "Pong":
            self = .pong
        case "Chunk":
            self = .chunk(
                requestId: try container.decode(EffectRPCRequestID.self, forKey: .requestId),
                values: try container.decode([JSONValue].self, forKey: .values)
            )
        case "Exit":
            self = .exit(
                requestId: try container.decode(EffectRPCRequestID.self, forKey: .requestId),
                exit: try container.decode(EffectRPCExit.self, forKey: .exit)
            )
        case "Defect":
            self = .defect(defect: try container.decode(JSONValue.self, forKey: .defect))
        case "Eof":
            self = .eof
        default:
            throw DecodingError.dataCorruptedError(
                forKey: ._tag,
                in: container,
                debugDescription: "Unknown Effect RPC message _tag: \(messageTag)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .request(id, tag, payload, headers, isNotification, discard, traceId, spanId, sampled):
            try container.encode("Request", forKey: ._tag)
            try container.encode(id, forKey: .id)
            try container.encode(tag, forKey: .tag)
            try container.encode(payload, forKey: .payload)
            try container.encode(headers, forKey: .headers)
            try container.encodeIfPresent(isNotification, forKey: .isNotification)
            try container.encodeIfPresent(discard, forKey: .discard)
            try container.encodeIfPresent(traceId, forKey: .traceId)
            try container.encodeIfPresent(spanId, forKey: .spanId)
            try container.encodeIfPresent(sampled, forKey: .sampled)
        case let .ack(requestId):
            try container.encode("Ack", forKey: ._tag)
            try container.encode(requestId, forKey: .requestId)
        case let .interrupt(requestId):
            try container.encode("Interrupt", forKey: ._tag)
            try container.encode(requestId, forKey: .requestId)
        case .ping:
            try container.encode("Ping", forKey: ._tag)
        case .pong:
            try container.encode("Pong", forKey: ._tag)
        case let .chunk(requestId, values):
            try container.encode("Chunk", forKey: ._tag)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(values, forKey: .values)
        case let .exit(requestId, exit):
            try container.encode("Exit", forKey: ._tag)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(exit, forKey: .exit)
        case let .defect(defect):
            try container.encode("Defect", forKey: ._tag)
            try container.encode(defect, forKey: .defect)
        case .eof:
            try container.encode("Eof", forKey: ._tag)
        }
    }
}

enum EffectRPCCodec {
    /// Decodes either a single Effect RPC JSON object or an array of Effect RPC JSON objects.
    static func decodeMessages(from data: Data) throws -> [EffectRPCMessage] {
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(EffectRPCMessage.self, from: data) {
            return [single]
        }
        return try decoder.decode([EffectRPCMessage].self, from: data)
    }

    static func encodeMessage(_ message: EffectRPCMessage) throws -> Data {
        try JSONEncoder().encode(message)
    }
}

// MARK: - Service Bridge & DTOs

struct ConnectProjectSummary: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var workspaceRoot: String
    var defaultModelSelection: JSONValue?
    var scripts: [JSONValue]
    var createdAt: String
    var updatedAt: String
    var deletedAt: String?

    init(
        id: String,
        title: String,
        workspaceRoot: String,
        defaultModelSelection: JSONValue? = nil,
        scripts: [JSONValue] = [],
        createdAt: String = ConnectAuthService.isoString(Date()),
        updatedAt: String = ConnectAuthService.isoString(Date()),
        deletedAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.workspaceRoot = workspaceRoot
        self.defaultModelSelection = defaultModelSelection
        self.scripts = scripts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, workspaceRoot, defaultModelSelection, scripts, createdAt, updatedAt, deletedAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(workspaceRoot, forKey: .workspaceRoot)
        try container.encode(defaultModelSelection ?? .null, forKey: .defaultModelSelection)
        try container.encode(scripts, forKey: .scripts)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(deletedAt, forKey: .deletedAt)
    }
}

struct ConnectEnvironmentPlatform: Codable, Equatable, Sendable {
    var os: String
    var arch: String
    var machine: String?
}

struct ConnectEnvironmentCapabilities: Codable, Equatable, Sendable {
    var repositoryIdentity: Bool
    var connectionProbe: Bool
    var accessTokenRenewal: Bool
    var threadForceStop: Bool
    var shellThreadFamilies: Bool
    var agentActivityPublishing: Bool
    var threadTitleRegeneration: Bool
    var environmentThemes: Bool
    var usageLimitSources: Bool
    var sideChats: Bool

    init(
        repositoryIdentity: Bool = true,
        connectionProbe: Bool = true,
        accessTokenRenewal: Bool = true,
        threadForceStop: Bool = true,
        shellThreadFamilies: Bool = true,
        agentActivityPublishing: Bool = true,
        threadTitleRegeneration: Bool = true,
        environmentThemes: Bool = true,
        usageLimitSources: Bool = true,
        sideChats: Bool = true
    ) {
        self.repositoryIdentity = repositoryIdentity
        self.connectionProbe = connectionProbe
        self.accessTokenRenewal = accessTokenRenewal
        self.threadForceStop = threadForceStop
        self.shellThreadFamilies = shellThreadFamilies
        self.agentActivityPublishing = agentActivityPublishing
        self.threadTitleRegeneration = threadTitleRegeneration
        self.environmentThemes = environmentThemes
        self.usageLimitSources = usageLimitSources
        self.sideChats = sideChats
    }
}

struct ConnectEnvironmentDescriptor: Codable, Equatable, Sendable {
    var environmentId: String
    var label: String
    var platform: ConnectEnvironmentPlatform
    var serverVersion: String
    var orchestrationProtocolVersion: Int
    var capabilities: ConnectEnvironmentCapabilities
}

struct ConnectTurnDiffResult: Codable, Equatable, Sendable {
    var threadId: String
    var fromTurnCount: Int
    var toTurnCount: Int
    var diff: String
}

/// Decoupled Sendable bridge injecting orchestration, project, provider, scheduler, and server config into the RPC router.
struct ConnectServiceBridge: Sendable {
    var orchestration: (any OrchestrationServiceProtocol)?
    var environmentLabel: String
    var serverVersion: String
    var listProjects: @Sendable () async -> [ConnectProjectSummary]
    var listProviders: @Sendable () async -> [ProviderHealthStatus]
    var listProviderModels: (@Sendable (_ status: ProviderHealthStatus) async -> [ProviderModelDescriptor])?
    var getTurnDiff: @Sendable (_ threadID: UUID, _ fromTurnCount: Int, _ toTurnCount: Int) async throws -> ConnectTurnDiffResult
    var getFullThreadDiff: @Sendable (_ threadID: UUID, _ toTurnCount: Int) async throws -> ConnectTurnDiffResult
    var forceStopThread: @Sendable (_ threadID: UUID) async throws -> Void
    var listScheduledTasks: @Sendable () async -> [ScheduledTaskRecord]
    var upsertScheduledTask: @Sendable (_ task: ScheduledTaskRecord) async throws -> ScheduledTaskRecord
    var deleteScheduledTask: @Sendable (_ id: UUID) async throws -> Bool
    var runScheduledTaskNow: @Sendable (_ id: UUID) async throws -> Bool
    var getServerConfig: @Sendable () async -> JSONValue

    init(
        orchestration: (any OrchestrationServiceProtocol)? = nil,
        environmentLabel: String = Host.current().localizedName ?? "DiffCode Mac",
        serverVersion: String = "1.0.0",
        listProjects: @escaping @Sendable () async -> [ConnectProjectSummary] = { [] },
        listProviders: @escaping @Sendable () async -> [ProviderHealthStatus] = { [] },
        listProviderModels: (@Sendable (_ status: ProviderHealthStatus) async -> [ProviderModelDescriptor])? = nil,
        getTurnDiff: @escaping @Sendable (_ threadID: UUID, _ fromTurnCount: Int, _ toTurnCount: Int) async throws -> ConnectTurnDiffResult = { id, from, to in
            ConnectTurnDiffResult(threadId: id.uuidString.lowercased(), fromTurnCount: from, toTurnCount: to, diff: "")
        },
        getFullThreadDiff: @escaping @Sendable (_ threadID: UUID, _ toTurnCount: Int) async throws -> ConnectTurnDiffResult = { id, to in
            ConnectTurnDiffResult(threadId: id.uuidString.lowercased(), fromTurnCount: 0, toTurnCount: to, diff: "")
        },
        forceStopThread: @escaping @Sendable (_ threadID: UUID) async throws -> Void = { _ in },
        listScheduledTasks: @escaping @Sendable () async -> [ScheduledTaskRecord] = { [] },
        upsertScheduledTask: @escaping @Sendable (_ task: ScheduledTaskRecord) async throws -> ScheduledTaskRecord = { $0 },
        deleteScheduledTask: @escaping @Sendable (_ id: UUID) async throws -> Bool = { _ in false },
        runScheduledTaskNow: @escaping @Sendable (_ id: UUID) async throws -> Bool = { _ in false },
        getServerConfig: @escaping @Sendable () async -> JSONValue = { .object([:]) }
    ) {
        self.orchestration = orchestration
        self.environmentLabel = environmentLabel
        self.serverVersion = serverVersion
        self.listProjects = listProjects
        self.listProviders = listProviders
        self.listProviderModels = listProviderModels
        self.getTurnDiff = getTurnDiff
        self.getFullThreadDiff = getFullThreadDiff
        self.forceStopThread = forceStopThread
        self.listScheduledTasks = listScheduledTasks
        self.upsertScheduledTask = upsertScheduledTask
        self.deleteScheduledTask = deleteScheduledTask
        self.runScheduledTaskNow = runScheduledTaskNow
        self.getServerConfig = getServerConfig
    }
}

// MARK: - EffectRPCRouter

actor EffectRPCRouter {
    static let orchestrationProtocolVersion = 2
    static let orchestrationProtocolHeader = "x-t3-orchestration-protocol"

    private let authService: ConnectAuthService
    private let bridge: ConnectServiceBridge
    private var sequenceCounter: Int = 0
    private var listenPort: UInt16?

    init(authService: ConnectAuthService, bridge: ConnectServiceBridge = ConnectServiceBridge()) {
        self.authService = authService
        self.bridge = bridge
    }

    func setListenPort(_ port: UInt16?) {
        self.listenPort = port
    }

    private func nextSequence() -> Int {
        sequenceCounter += 1
        return sequenceCounter
    }

    // MARK: - REST Endpoints

    func environmentDescriptor() async -> ConnectEnvironmentDescriptor {
        let envID = authService.environmentID
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x64"
        #else
        let arch = "other"
        #endif
        let trimmedLabel = bridge.environmentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVersion = bridge.serverVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        return ConnectEnvironmentDescriptor(
            environmentId: envID,
            label: trimmedLabel.isEmpty ? "DiffCode Mac" : trimmedLabel,
            platform: ConnectEnvironmentPlatform(os: "darwin", arch: arch, machine: "desktop"),
            serverVersion: trimmedVersion.isEmpty ? "1.0.0" : trimmedVersion,
            orchestrationProtocolVersion: Self.orchestrationProtocolVersion,
            capabilities: ConnectEnvironmentCapabilities(
                repositoryIdentity: true,
                connectionProbe: true,
                accessTokenRenewal: true,
                threadForceStop: true,
                shellThreadFamilies: true,
                agentActivityPublishing: true,
                threadTitleRegeneration: true,
                environmentThemes: true,
                usageLimitSources: true,
                sideChats: true
            )
        )
    }

    func handleWellKnownEnvironment() async throws -> ConnectHTTPResponsePayload {
        let descriptor = await environmentDescriptor()
        let data = try JSONEncoder().encode(descriptor)
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: data
        )
    }

    func handleProjectsSnapshot(principal: ConnectAuthenticatedPrincipal) async throws -> ConnectHTTPResponsePayload {
        guard principal.scopes.contains("orchestration:read") else {
            throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
        }
        let projects = await bridge.listProjects()
        let payload = JSONValue.object([
            "projects": try JSONValue.fromEncodable(projects),
            "updatedAt": .string(ConnectAuthService.isoString(Date())),
        ])
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(payload)
        )
    }

    func handleOrchestrationShell(
        headers: [String: String],
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try validateOrchestrationProtocolHeader(headers)
        guard principal.scopes.contains("orchestration:read") else {
            throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
        }
        let snapshot = try await buildShellSnapshot()
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(snapshot)
        )
    }

    func handleThreadBoundedSnapshot(
        threadIDRaw: String,
        headers: [String: String],
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try validateOrchestrationProtocolHeader(headers)
        guard principal.scopes.contains("orchestration:read") else {
            throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
        }
        guard let threadUUID = UUID(uuidString: threadIDRaw),
              let thread = await bridge.orchestration?.thread(id: threadUUID) else {
            let err = JSONValue.object([
                "code": .string("not_found"),
                "reason": .string("thread_not_found"),
                "traceId": .string(UUID().uuidString.lowercased()),
            ])
            return ConnectHTTPResponsePayload(
                status: 404,
                headers: ["Content-Type": "application/json"],
                body: try JSONEncoder().encode(err)
            )
        }
        let snapshot = try buildThreadBoundedSnapshot(thread: thread)
        return ConnectHTTPResponsePayload(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(snapshot)
        )
    }

    private func validateOrchestrationProtocolHeader(_ headers: [String: String]) throws {
        guard let raw = ConnectAuthService.headerValue(Self.orchestrationProtocolHeader, in: headers),
              raw.trimmingCharacters(in: .whitespacesAndNewlines) == "\(Self.orchestrationProtocolVersion)" else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_orchestration_protocol")
        }
    }

    // MARK: - Effect RPC Dispatch

    private static let streamingRPCTags: Set<String> = [
        "subscribeServerConfig",
        "subscribeServerLifecycle",
        "scheduledTasks.subscribe",
        "orchestration.subscribeShell",
        "orchestration.subscribeThread",
    ]

    func handleRPCMessage(
        _ message: EffectRPCMessage,
        principal: ConnectAuthenticatedPrincipal,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        registerStreamTask: @escaping @Sendable (_ requestId: EffectRPCRequestID, _ task: Task<Void, Never>) async -> Void,
        cancelStreamTask: @escaping @Sendable (_ requestId: EffectRPCRequestID) async -> Void
    ) async {
        switch message {
        case .ping:
            await send(.pong)
        case .ack, .eof, .pong, .chunk, .exit, .defect:
            break
        case let .interrupt(requestId):
            await cancelStreamTask(requestId)
            await send(
                .exit(
                    requestId: requestId,
                    exit: .failure(cause: [.interrupt(fiberId: nil)])
                )
            )
        case let .request(id, tag, payload, _, _, discard, _, _, _):
            if Self.streamingRPCTags.contains(tag) {
                let task = Task {
                    await self.handleStreamingRPC(id: id, tag: tag, payload: payload, principal: principal, send: send)
                }
                await registerStreamTask(id, task)
                return
            }
            do {
                let value = try await handleUnaryRPC(tag: tag, payload: payload, principal: principal)
                if discard == true {
                    await send(.exit(requestId: id, exit: .success(value: .null)))
                } else {
                    await send(.exit(requestId: id, exit: .success(value: value)))
                }
            } catch let authError as ConnectAuthError {
                let defaultScope = Self.defaultScopeForRPC(tag)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON(defaultScope: defaultScope))])))
            } catch {
                let defaultScope = Self.defaultScopeForRPC(tag)
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON(defaultScope: defaultScope)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
        }
    }

    private static func defaultScopeForRPC(_ tag: String) -> String {
        switch tag {
        case "orchestration.dispatchCommand", "orchestration.forceStopThread",
             "scheduledTasks.upsert", "scheduledTasks.delete", "scheduledTasks.runNow":
            return "orchestration:operate"
        case "server.listTextGeneratorModels":
            return "settings:write"
        default:
            return "orchestration:read"
        }
    }

    private func handleUnaryRPC(
        tag: String,
        payload: JSONValue,
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> JSONValue {
        switch tag {
        case "orchestration.dispatchCommand":
            guard principal.scopes.contains("orchestration:operate") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:operate")
            }
            guard let orchestration = bridge.orchestration else {
                return .object(["sequence": .int(nextSequence())])
            }
            let command = try parseOrchestrationCommand(payload)
            _ = try await orchestration.execute(command)
            return .object(["sequence": .int(nextSequence())])

        case "orchestration.forceStopThread":
            guard principal.scopes.contains("orchestration:operate") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:operate")
            }
            guard let threadIDStr = payload.objectValue?["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            try await bridge.forceStopThread(threadID)
            return .object(["stopped": .bool(true)])

        case "orchestration.getTurnDiff":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            guard let obj = payload.objectValue,
                  let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let fromTurn = obj["fromTurnCount"]?.intValue,
                  let toTurn = obj["toTurnCount"]?.intValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let diff = try await bridge.getTurnDiff(threadID, fromTurn, toTurn)
            return try JSONValue.fromEncodable(diff)

        case "orchestration.getFullThreadDiff":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            guard let obj = payload.objectValue,
                  let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let toTurn = obj["toTurnCount"]?.intValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let diff = try await bridge.getFullThreadDiff(threadID, toTurn)
            return try JSONValue.fromEncodable(diff)

        case "orchestration.getArchivedShellSnapshot":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return try await buildArchivedShellSnapshot()

        case "orchestration.getThreadFamily":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return .object([
                "snapshotSequence": .int(nextSequence()),
                "threads": .array([]),
            ])

        case "orchestration.getThreadTitles":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let requestedIDs = payload.objectValue?["threadIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var titles: [String: JSONValue] = [:]
            if let orchestration = bridge.orchestration {
                let allThreads = await orchestration.listThreads(includeArchived: true)
                let byID = Dictionary(uniqueKeysWithValues: allThreads.map { ($0.id.uuidString.lowercased(), $0) })
                for rawID in requestedIDs {
                    let key = rawID.lowercased()
                    if let thread = byID[key] {
                        titles[rawID] = .string(thread.title)
                    }
                }
            }
            return .object(titles)

        case "orchestration.getThreadLinkMetadata":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let requestedIDs = payload.objectValue?["threadIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var metadata: [String: JSONValue] = [:]
            if let orchestration = bridge.orchestration {
                let allThreads = await orchestration.listThreads(includeArchived: true)
                let byID = Dictionary(uniqueKeysWithValues: allThreads.map { ($0.id.uuidString.lowercased(), $0) })
                for rawID in requestedIDs {
                    let key = rawID.lowercased()
                    if let thread = byID[key] {
                        metadata[rawID] = .object([
                            "title": .string(thread.title),
                            "projectId": thread.projectID.map { .string($0.uuidString.lowercased()) } ?? .null,
                        ])
                    }
                }
            }
            return .object(metadata)

        case "orchestration.getWorktreeThreadIds":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let worktreePath = payload.objectValue?["worktreePath"]?.stringValue ?? ""
            let allThreads = await bridge.orchestration?.listThreads(includeArchived: false) ?? []
            let matchingIDs = allThreads
                .filter { !$0.isArchived && $0.worktreePath == worktreePath }
                .map { JSONValue.string($0.id.uuidString.lowercased()) }
            return .object(["threadIds": .array(matchingIDs)])

        case "orchestration.getOlderSettledThreads":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return .object([
                "snapshotSequence": .int(nextSequence()),
                "threads": .array([]),
                "counts": .array([]),
            ])

        case "orchestration.getThreadProjection":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            guard let threadIDStr = payload.objectValue?["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let thread = await bridge.orchestration?.thread(id: threadID) else {
                throw ConnectAuthError.invalidRequest(reason: "thread_not_found")
            }
            return try buildV2ThreadProjection(thread: thread)

        case "projects.list":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let projects = await bridge.listProjects()
            return .object([
                "projects": try JSONValue.fromEncodable(projects),
                "updatedAt": .string(ConnectAuthService.isoString(Date())),
            ])

        case "provider.list":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let providers = await bridge.listProviders()
            return .object(["providers": try JSONValue.fromEncodable(providers)])

        case "scheduledTasks.list":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let tasks = await bridge.listScheduledTasks()
            return .object([
                "tasks": try JSONValue.fromEncodable(tasks),
                "timeZone": .string(TimeZone.current.identifier),
            ])

        case "scheduledTasks.upsert":
            guard principal.scopes.contains("orchestration:operate") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:operate")
            }
            let task = try payload.decodeAs(ScheduledTaskRecord.self)
            let saved = try await bridge.upsertScheduledTask(task)
            return try JSONValue.fromEncodable(saved)

        case "scheduledTasks.delete":
            guard principal.scopes.contains("orchestration:operate") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:operate")
            }
            guard let idStr = payload.objectValue?["id"]?.stringValue,
                  let id = UUID(uuidString: idStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let deleted = try await bridge.deleteScheduledTask(id)
            return .object(["deleted": .bool(deleted)])

        case "scheduledTasks.runNow":
            guard principal.scopes.contains("orchestration:operate") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:operate")
            }
            guard let idStr = payload.objectValue?["id"]?.stringValue,
                  let id = UUID(uuidString: idStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let started = try await bridge.runScheduledTaskNow(id)
            return .object(["started": .bool(started)])

        case "server.getConfig":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return await buildServerConfigJSON()

        case "server.getSettings":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return await buildServerSettingsJSON()

        case "server.refreshProviders":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            let obj = payload.objectValue ?? [:]
            if obj["omitProviders"]?.boolValue == true,
               obj["instanceId"]?.stringValue == nil || obj["cwd"]?.stringValue == nil {
                return .object(["providers": .array([])])
            }
            let providers = await buildServerProvidersJSON()
            return .object(["providers": .array(providers)])

        case "server.listTextGeneratorModels":
            guard principal.scopes.contains("settings:write") || principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "settings:write")
            }
            return .object(["models": .array([])])

        case "server.reportClientActivity":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return .null

        case "server.probe":
            guard principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "orchestration:read")
            }
            return .object(["serverTime": .string(ConnectAuthService.isoString(Date()))])

        default:
            throw ConnectAuthError.invalidRequest(reason: "unsupported_method:\(tag)")
        }
    }

    private func handleStreamingRPC(
        id: EffectRPCRequestID,
        tag: String,
        payload: JSONValue,
        principal: ConnectAuthenticatedPrincipal,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void
    ) async {
        guard principal.scopes.contains("orchestration:read") else {
            let errJSON = ConnectAuthError.insufficientScope(requiredScope: "orchestration:read").rpcErrorJSON()
            await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            return
        }

        if tag == "subscribeServerConfig" {
            let config = await buildServerConfigJSON()
            await send(.chunk(requestId: id, values: [
                .object([
                    "version": .int(1),
                    "type": .string("snapshot"),
                    "config": config,
                ]),
            ]))
            await waitUntilCancelled()
            return
        }

        if tag == "subscribeServerLifecycle" {
            let descriptor = await environmentDescriptor()
            let envJSON = (try? JSONValue.fromEncodable(descriptor)) ?? .object([:])
            let projects = await bridge.listProjects()
            let bridgeConfig = await bridge.getServerConfig()
            let cwd = Self.resolveServerCwd(bridgeConfig: bridgeConfig, projects: projects)
            let fallbackName = URL(fileURLWithPath: cwd).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let projectName = projects.first?.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? fallbackName.nilIfEmpty
                ?? "DiffCode"
            let welcomeSeq = nextSequence()
            let readySeq = nextSequence()
            let welcomeEvent = JSONValue.object([
                "version": .int(1),
                "sequence": .int(welcomeSeq),
                "type": .string("welcome"),
                "payload": .object([
                    "environment": envJSON,
                    "cwd": .string(cwd),
                    "projectName": .string(projectName),
                    "bootstrapStatus": .string("complete"),
                ]),
            ])
            let readyEvent = JSONValue.object([
                "version": .int(1),
                "sequence": .int(readySeq),
                "type": .string("ready"),
                "payload": .object([
                    "at": .string(ConnectAuthService.isoString(Date())),
                    "environment": envJSON,
                ]),
            ])
            await send(.chunk(requestId: id, values: [welcomeEvent, readyEvent]))
            await waitUntilCancelled()
            return
        }

        if tag == "scheduledTasks.subscribe" {
            let tasks = await bridge.listScheduledTasks()
            let projects = await bridge.listProjects()
            let defaultProjectID = projects.first?.id ?? "00000000-0000-0000-0000-000000000000"
            let mappedTasks = tasks.map { Self.wireScheduledTaskJSON($0, projects: projects, defaultProjectID: defaultProjectID) }
            await send(.chunk(requestId: id, values: [
                .object([
                    "tasks": .array(mappedTasks),
                    "timeZone": .string(TimeZone.current.identifier),
                ]),
            ]))
            await waitUntilCancelled()
            return
        }

        if tag == "orchestration.subscribeShell" {
            do {
                let snapshot = try await buildShellSnapshot()
                await send(.chunk(requestId: id, values: [
                    .object(["kind": .string("snapshot"), "snapshot": snapshot]),
                    .object(["kind": .string("synchronized")]),
                ]))
                if let orchestration = bridge.orchestration {
                    let stream = await orchestration.eventStream(for: nil)
                    for await event in stream {
                        if Task.isCancelled { break }
                        if let chunkItem = try? serializeShellEvent(event) {
                            await send(.chunk(requestId: id, values: [chunkItem]))
                        }
                    }
                }
                await waitUntilCancelled()
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON())])))
            } catch {
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
            return
        }

        if tag == "orchestration.subscribeThread" {
            guard let threadIDStr = payload.objectValue?["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                let errJSON = ConnectAuthError.invalidRequest(reason: "Missing threadId").rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                return
            }
            do {
                if let thread = await bridge.orchestration?.thread(id: threadID) {
                    let compactIds = payload.objectValue?["acceptCompactIds"]?.boolValue ?? false
                    let bounded = try buildThreadBoundedSnapshot(thread: thread, compactIds: compactIds)
                    var chunkObj = bounded.objectValue ?? [:]
                    chunkObj["kind"] = .string("snapshot")
                    await send(.chunk(requestId: id, values: [
                        .object(chunkObj),
                        .object(["kind": .string("synchronized")]),
                    ]))
                }
                if let orchestration = bridge.orchestration {
                    let stream = await orchestration.eventStream(for: threadID)
                    for await event in stream {
                        if Task.isCancelled { break }
                        let eventJSON = try JSONValue.fromEncodable(event)
                        await send(.chunk(requestId: id, values: [
                            .object([
                                "kind": .string("event"),
                                "sequence": .int(nextSequence()),
                                "event": eventJSON,
                            ]),
                        ]))
                    }
                }
                await waitUntilCancelled()
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON())])))
            } catch {
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
        }
    }

    private func waitUntilCancelled() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    // MARK: - ServerConfig & ServerProvider Builders

    func buildServerConfigJSON() async -> JSONValue {
        let descriptor = await environmentDescriptor()
        let envJSON = (try? JSONValue.fromEncodable(descriptor)) ?? .object([:])
        let authJSON = (try? JSONValue.fromEncodable(await authService.authDescriptor())) ?? .object([:])
        let projects = await bridge.listProjects()
        let bridgeConfig = await bridge.getServerConfig()
        let bridgeObj = bridgeConfig.objectValue ?? [:]

        let cwd = Self.resolveServerCwd(bridgeConfig: bridgeConfig, projects: projects)
        let hostName = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHostname = (bridgeObj["hostname"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(\.nilIfEmpty)
            ?? (hostName.isEmpty ? "localhost" : hostName)

        let homeDir = Sandbox.realHome.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? NSHomeDirectory()
        let defaultKeybindingsPath = URL(fileURLWithPath: homeDir)
            .appendingPathComponent(".config/diffcode/keybindings.json").path
        let keybindingsPath = bridgeObj["keybindingsConfigPath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? defaultKeybindingsPath

        let providersJSON = await buildServerProvidersJSON()
        let settingsJSON = await buildServerSettingsJSON(from: bridgeConfig)

        var directEndpointsJSON: [JSONValue] = []
        if let port = listenPort, port > 0 {
            let discovered = await DirectEndpointDiscovery.discoverEndpoints(
                environmentID: authService.environmentID,
                port: port,
                includeTailscale: true
            )
            directEndpointsJSON = discovered.map { endpoint in
                .object([
                    "kind": .string(endpoint.kind == "tailscale" ? "tailnet" : "lan"),
                    "httpBaseUrl": .string(endpoint.baseURL.absoluteString),
                ])
            }
        } else if let provided = bridgeObj["directEndpoints"]?.arrayValue {
            directEndpointsJSON = provided
        }

        let defaultLogsDir = URL(fileURLWithPath: homeDir)
            .appendingPathComponent("Library/Logs/DiffCode").path
        let observabilityJSON = bridgeObj["observability"] ?? .object([
            "logsDirectoryPath": .string(defaultLogsDir),
            "localTracingEnabled": .bool(true),
            "otlpTracesEnabled": .bool(false),
            "otlpMetricsEnabled": .bool(false),
            "otlpLogsEnabled": .bool(false),
            "relayTracingAllowed": .bool(false),
        ])

        return .object([
            "environment": envJSON,
            "auth": authJSON,
            "cwd": .string(cwd),
            "hostname": .string(resolvedHostname),
            "keybindingsConfigPath": .string(keybindingsPath),
            "keybindings": bridgeObj["keybindings"] ?? .array([]),
            "issues": bridgeObj["issues"] ?? .array([]),
            "providers": .array(providersJSON),
            "availableEditors": bridgeObj["availableEditors"] ?? .array([]),
            "directEndpoints": .array(directEndpointsJSON),
            "observability": observabilityJSON,
            "settings": settingsJSON,
            "shellResumeCompletionMarker": .bool(true),
            "shellThreadFamilies": .bool(true),
            "threadLinkMetadata": .bool(true),
            "shellOlderSettled": .bool(true),
            "threadResumeCompletionMarker": .bool(true),
            "serverTime": .string(ConnectAuthService.isoString(Date())),
        ])
    }

    private func buildServerSettingsJSON(from preloadedBridgeConfig: JSONValue? = nil) async -> JSONValue {
        let bridgeConfig = if let preloadedBridgeConfig {
            preloadedBridgeConfig
        } else {
            await bridge.getServerConfig()
        }
        if let settingsObj = bridgeConfig.objectValue?["settings"]?.objectValue {
            return .object(settingsObj)
        }
        return .object([:])
    }

    func buildServerProvidersJSON() async -> [JSONValue] {
        let statuses = await bridge.listProviders()
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        var result: [JSONValue] = []
        result.reserveCapacity(statuses.count)

        for status in statuses {
            let models: [ProviderModelDescriptor]
            if let customModelLoader = bridge.listProviderModels {
                models = await customModelLoader(status)
            } else if status.isInstalled, !AppEnvironment.isAppStore, !isRunningTests {
                models = (try? await ProviderRegistry.shared.listModels(for: status.provider, forceRefresh: false)) ?? []
            } else {
                models = []
            }
            result.append(Self.wireServerProviderJSON(status, models: models))
        }
        return result
    }

    static func wireServerProviderJSON(
        _ status: ProviderHealthStatus,
        models: [ProviderModelDescriptor] = []
    ) -> JSONValue {
        let driver = wireDriverKind(status.provider)
        let instanceID = sanitizeProviderInstanceID(status.instanceID, fallbackDriver: driver)
        let displayName = status.provider.displayName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? driver
        let versionValue: JSONValue = status.version?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            .map { .string($0) } ?? .null
        let state: String = status.isInstalled ? (status.isAuthenticated ? "ready" : "warning") : "error"
        let authStatus: String = status.isAuthenticated ? "authenticated" : (status.isInstalled ? "unauthenticated" : "unknown")

        var authObj: [String: JSONValue] = [
            "status": .string(authStatus),
        ]
        if let methodRaw = status.activeAuthMethod?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            authObj["type"] = .string(methodRaw)
        }

        let modelEntries: [JSONValue] = models.compactMap { model in
            let slug = model.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty, !name.isEmpty else { return nil }
            var obj: [String: JSONValue] = [
                "slug": .string(slug),
                "name": .string(name),
                "isCustom": .bool(false),
                "capabilities": .null,
            ]
            if model.isDefault {
                obj["isDefault"] = .bool(true)
            }
            return .object(obj)
        }

        var providerObj: [String: JSONValue] = [
            "instanceId": .string(instanceID),
            "driver": .string(driver),
            "displayName": .string(displayName),
            "enabled": .bool(true),
            "installed": .bool(status.isInstalled),
            "version": versionValue,
            "status": .string(state),
            "auth": .object(authObj),
            "checkedAt": .string(ConnectAuthService.isoString(status.checkedAt)),
            "models": .array(modelEntries),
            "slashCommands": .array([]),
            "skills": .array([]),
        ]
        if let detail = status.detail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            providerObj["message"] = .string(detail)
        }
        return .object(providerObj)
    }

    static func wireDriverKind(_ provider: T3ProviderKind) -> String {
        switch provider {
        case .agy: return "antigravity"
        case .claude: return "claudeAgent"
        case .codex: return "codex"
        case .opencode: return "opencode"
        case .pi: return "pi"
        case .grok: return "grok"
        case .kiro: return "kiro"
        case .fx: return "fx"
        case .acpCustom: return "acpRegistry"
        case .openAIAPI: return "openaiApi"
        case .anthropicAPI: return "anthropicApi"
        }
    }

    static func sanitizeProviderInstanceID(_ raw: String?, fallbackDriver: String) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty,
           trimmed.count <= 64,
           let first = trimmed.unicodeScalars.first,
           CharacterSet.letters.contains(first),
           trimmed.unicodeScalars.allSatisfy({
               CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
           }) {
            return trimmed
        }
        return fallbackDriver
    }

    private static func resolveServerCwd(bridgeConfig: JSONValue, projects: [ConnectProjectSummary]) -> String {
        if let explicit = bridgeConfig.objectValue?["cwd"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if let projectRoot = projects.first?.workspaceRoot
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !projectRoot.isEmpty {
            return projectRoot
        }
        let home = Sandbox.realHome.trimmingCharacters(in: .whitespacesAndNewlines)
        if !home.isEmpty { return home }
        let current = FileManager.default.homeDirectoryForCurrentUser.path
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return current.isEmpty ? "/" : current
    }

    private static func wireScheduledTaskJSON(
        _ task: ScheduledTaskRecord,
        projects: [ConnectProjectSummary],
        defaultProjectID: String
    ) -> JSONValue {
        let title = task.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Scheduled Task"
        let prompt = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Run task"
        let matchedProject = task.repoRootPath.flatMap { root in
            projects.first(where: { $0.workspaceRoot == root })?.id
        } ?? defaultProjectID
        let scheduleJSON: JSONValue
        switch task.kind {
        case .interval:
            let ms = max(1000, (task.intervalSeconds ?? 3600) * 1000)
            scheduleJSON = .object(["type": .string("interval"), "everyMs": .int(ms)])
        case .fixedTime:
            let hhmm = task.fixedTimeHHMM?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "09:00"
            scheduleJSON = .object(["type": .string("fixed_time"), "timeOfDay": .string(hhmm)])
        case .once:
            scheduleJSON = .object([
                "type": .string("once"),
                "runAt": .string(ConnectAuthService.isoString(task.onceAt ?? Date())),
            ])
        case .cron:
            scheduleJSON = .object(["type": .string("interval"), "everyMs": .int(3_600_000)])
        }

        let modelSelection = task.modelSelection ?? ModelSelection(provider: .agy)
        let driver = wireDriverKind(modelSelection.provider)
        let instanceID = sanitizeProviderInstanceID(modelSelection.instanceID, fallbackDriver: driver)
        let modelName = modelSelection.modelID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? driver
        let threadModeStr: String = {
            switch task.threadMode {
            case .newThread, .freshSession: return "new_thread"
            case .continueThread: return "continue"
            }
        }()
        let lastRunStatus: String = {
            switch task.lastStatus?.lowercased() {
            case "running": return "running"
            case "succeeded", "completed", "success": return "succeeded"
            case "failed", "error": return "failed"
            default: return "never"
            }
        }()
        let runtimeStr: String = {
            switch task.runtimeMode {
            case .disabled, .readOnly, .approvalRequired: return "approval-required"
            case .autoAcceptEdits: return "auto-accept-edits"
            case .fullAccess: return "full-access"
            }
        }()
        let nowISO = ConnectAuthService.isoString(Date())
        return .object([
            "id": .string(task.id.uuidString.lowercased()),
            "title": .string(title),
            "prompt": .string(prompt),
            "enabled": .bool(task.isEnabled),
            "schedule": scheduleJSON,
            "projectId": .string(matchedProject),
            "threadId": task.targetThreadID.map { .string($0.uuidString.lowercased()) } ?? .null,
            "threadMode": .string(threadModeStr),
            "workspaceStrategy": .object(["type": .string("root")]),
            "modelSelection": .object(["instanceId": .string(instanceID), "model": .string(modelName)]),
            "runtimeMode": .string(runtimeStr),
            "interactionMode": .string("default"),
            "createdBy": .string("user"),
            "creationSource": .string("server"),
            "createdAt": .string(nowISO),
            "updatedAt": .string(nowISO),
            "nextRunAt": task.nextRunAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            "lastRunAt": task.lastRunAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            "lastRunStatus": .string(lastRunStatus),
            "lastRunError": task.lastError.map { .string($0) } ?? .null,
            "runCount": .int(task.lastRunAt == nil ? 0 : 1),
        ])
    }

    // MARK: - Snapshot & Command Translation

    private func buildShellSnapshot() async throws -> JSONValue {
        let projects = await bridge.listProjects().map(Self.sanitizedProjectSummary)
        let allThreads = await bridge.orchestration?.listThreads(includeArchived: true) ?? []
        let activeThreads = allThreads.filter { !$0.isArchived }.map(shellThreadJSON)
        let archivedThreads = allThreads.filter { $0.isArchived }.map(shellThreadJSON)
        return .object([
            "schemaVersion": .int(1),
            "snapshotSequence": .int(nextSequence()),
            "projects": try JSONValue.fromEncodable(projects),
            "threads": .array(activeThreads),
            "archivedThreads": .array(archivedThreads),
        ])
    }

    private func buildArchivedShellSnapshot() async throws -> JSONValue {
        let projects = await bridge.listProjects().map(Self.sanitizedProjectSummary)
        let allThreads = await bridge.orchestration?.listThreads(includeArchived: true) ?? []
        let archivedThreads = allThreads.filter { $0.isArchived }.map(shellThreadJSON)
        return .object([
            "schemaVersion": .int(1),
            "snapshotSequence": .int(nextSequence()),
            "projects": try JSONValue.fromEncodable(projects),
            "threads": .array(archivedThreads),
        ])
    }

    private static func sanitizedProjectSummary(_ summary: ConnectProjectSummary) -> ConnectProjectSummary {
        var copy = summary
        if copy.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copy.title = "Project"
        }
        if copy.workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copy.workspaceRoot = "/"
        }
        return copy
    }

    private func buildThreadBoundedSnapshot(thread: AgentThreadRecord, compactIds: Bool = false) throws -> JSONValue {
        let projection = try buildV2ThreadProjection(thread: thread)
        var snapshot: [String: JSONValue] = [
            "snapshotSequence": .int(nextSequence()),
            "projection": projection,
            "historyCursor": .null,
            "hasMoreHistory": .bool(false),
            "latestLocalTurnOrdinal": thread.turns.isEmpty ? .null : .int(thread.turns.count - 1),
        ]
        if compactIds {
            snapshot["ids"] = .array([])
        }
        return .object(snapshot)
    }

    private func buildV2ThreadProjection(thread: AgentThreadRecord) throws -> JSONValue {
        let threadID = thread.id.uuidString.lowercased()
        let projectID = (thread.projectID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")!).uuidString.lowercased()
        let driver = Self.wireDriverKind(thread.modelSelection.provider)
        let instanceID = Self.sanitizeProviderInstanceID(thread.providerInstanceID, fallbackDriver: driver)
        let createdAt = ConnectAuthService.isoString(thread.createdAt)
        let updatedAt = ConnectAuthService.isoString(thread.updatedAt)
        let archivedAt: JSONValue = thread.isArchived ? .string(updatedAt) : .null
        let modelJSON = wireModelSelectionJSON(thread.modelSelection, instanceID: instanceID)
        let threadTitle = thread.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Untitled Thread"
        let worktreePath: JSONValue = thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null
        let activeProviderThreadId: JSONValue = thread.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null

        let threadJSON: JSONValue = .object([
            "createdBy": .string("user"),
            "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
            "id": .string(threadID),
            "projectId": .string(projectID),
            "title": .string(threadTitle),
            "providerInstanceId": .string(instanceID),
            "modelSelection": modelJSON,
            "runtimeMode": .string(wireRuntimeMode(thread.runtimeMode)),
            "interactionMode": .string(thread.interactionMode.rawValue),
            "branch": .null,
            "worktreePath": worktreePath,
            "activeProviderThreadId": activeProviderThreadId,
            "lineage": .object([
                "parentThreadId": .null,
                "relationshipToParent": .null,
                "rootThreadId": .string(threadID),
            ]),
            "forkedFrom": .null,
            "createdAt": .string(createdAt),
            "updatedAt": .string(updatedAt),
            "archivedAt": archivedAt,
            "settledOverride": .null,
            "settledAt": .null,
            "lastVisitedAt": .null,
            "deletedAt": .null,
        ])

        var messages: [JSONValue] = []
        var turnItems: [JSONValue] = []
        var visibleTurnItems: [JSONValue] = []
        var runtimeRequests: [JSONValue] = []
        var ordinal = 0

        for turn in thread.turns {
            let runID = turn.id.uuidString.lowercased()
            let nodeID = "node-\(runID)"
            let startedAt = ConnectAuthService.isoString(turn.startedAt)
            let finishedAt = turn.finishedAt.map { ConnectAuthService.isoString($0) }
            let userMsgID = "msg-user-\(runID)"
            messages.append(.object([
                "createdBy": .string("user"),
                "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
                "id": .string(userMsgID),
                "threadId": .string(threadID),
                "runId": .string(runID),
                "nodeId": .string(nodeID),
                "role": .string("user"),
                "text": .string(turn.userMessage),
                "attachments": .array([]),
                "streaming": .bool(false),
                "createdAt": .string(startedAt),
                "updatedAt": .string(startedAt),
            ]))

            let userItemID = "item-user-\(runID)"
            let userTurnItem: JSONValue = .object([
                "id": .string(userItemID),
                "threadId": .string(threadID),
                "runId": .string(runID),
                "nodeId": .string(nodeID),
                "providerThreadId": activeProviderThreadId,
                "providerTurnId": .null,
                "nativeItemRef": .null,
                "parentItemId": .null,
                "ordinal": .int(ordinal),
                "status": .string("completed"),
                "title": .null,
                "startedAt": .string(startedAt),
                "completedAt": .string(startedAt),
                "updatedAt": .string(startedAt),
                "createdBy": .string("user"),
                "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
                "type": .string("user_message"),
                "messageId": .string(userMsgID),
                "inputIntent": .string("turn_start"),
                "text": .string(turn.userMessage),
                "attachments": .array([]),
            ])
            turnItems.append(userTurnItem)
            visibleTurnItems.append(.object([
                "position": .int(ordinal),
                "visibility": .string("local"),
                "sourceThreadId": .string(threadID),
                "sourceItemId": .string(userItemID),
                "item": userTurnItem,
            ]))
            ordinal += 1

            if !turn.assistantMarkdown.isEmpty || turn.status.isActive {
                let asstMsgID = "msg-asst-\(runID)"
                let asstTime = finishedAt ?? startedAt
                let streaming = turn.status.isActive
                messages.append(.object([
                    "createdBy": .string("agent"),
                    "creationSource": .string("provider"),
                    "id": .string(asstMsgID),
                    "threadId": .string(threadID),
                    "runId": .string(runID),
                    "nodeId": .string(nodeID),
                    "role": .string("assistant"),
                    "text": .string(turn.assistantMarkdown),
                    "attachments": .array([]),
                    "streaming": .bool(streaming),
                    "createdAt": .string(startedAt),
                    "updatedAt": .string(asstTime),
                ]))

                let asstItemID = "item-asst-\(runID)"
                let asstTurnItem: JSONValue = .object([
                    "id": .string(asstItemID),
                    "threadId": .string(threadID),
                    "runId": .string(runID),
                    "nodeId": .string(nodeID),
                    "providerThreadId": activeProviderThreadId,
                    "providerTurnId": .null,
                    "nativeItemRef": .null,
                    "parentItemId": .null,
                    "ordinal": .int(ordinal),
                    "status": .string(streaming ? "running" : "completed"),
                    "title": .null,
                    "startedAt": .string(startedAt),
                    "completedAt": finishedAt.map { .string($0) } ?? .null,
                    "updatedAt": .string(asstTime),
                    "type": .string("assistant_message"),
                    "messageId": .string(asstMsgID),
                    "text": .string(turn.assistantMarkdown),
                    "streaming": .bool(streaming),
                ])
                turnItems.append(asstTurnItem)
                visibleTurnItems.append(.object([
                    "position": .int(ordinal),
                    "visibility": .string("local"),
                    "sourceThreadId": .string(threadID),
                    "sourceItemId": .string(asstItemID),
                    "item": asstTurnItem,
                ]))
                ordinal += 1
            }

            for item in turn.items {
                if case let .runtimeRequest(reqID, _, _, questions, resolution) = item.kind, resolution == nil {
                    runtimeRequests.append(.object([
                        "id": .string(reqID),
                        "nodeId": .string(nodeID),
                        "providerTurnId": .null,
                        "nativeRequestRef": .null,
                        "kind": .string(questions.isEmpty ? "command" : "user_input"),
                        "status": .string("pending"),
                        "responseCapability": .object(["type": .string("message")]),
                        "createdAt": .string(ConnectAuthService.isoString(item.createdAt)),
                        "resolvedAt": .null,
                    ]))
                }
            }
        }

        return .object([
            "thread": threadJSON,
            "runs": .array([]),
            "attempts": .array([]),
            "nodes": .array([]),
            "subagents": .array([]),
            "providerSessions": .array([]),
            "providerThreads": .array([]),
            "providerTurns": .array([]),
            "runtimeRequests": .array(runtimeRequests),
            "messages": .array(messages),
            "plans": .array([]),
            "turnItems": .array(turnItems),
            "checkpointScopes": .array([]),
            "checkpoints": .array([]),
            "contextHandoffs": .array([]),
            "contextTransfers": .array([]),
            "visibleTurnItems": .array(visibleTurnItems),
            "updatedAt": .string(updatedAt),
        ])
    }

    private func shellThreadJSON(_ thread: AgentThreadRecord) -> JSONValue {
        let threadID = thread.id.uuidString.lowercased()
        let projectID = (thread.projectID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")!).uuidString.lowercased()
        let driver = Self.wireDriverKind(thread.modelSelection.provider)
        let instanceID = Self.sanitizeProviderInstanceID(thread.providerInstanceID, fallbackDriver: driver)
        let createdAt = ConnectAuthService.isoString(thread.createdAt)
        let updatedAt = ConnectAuthService.isoString(thread.updatedAt)
        let latestRunID = thread.turns.last.map { JSONValue.string($0.id.uuidString.lowercased()) } ?? .null
        let activeRunID: JSONValue = thread.isRunning ? latestRunID : .null
        let status: String
        if thread.isRunning {
            status = "running"
        } else if let latestStatus = thread.latestTurnStatus, case .failed = latestStatus {
            status = "failed"
        } else {
            status = "idle"
        }

        var pendingRequest: JSONValue = .null
        if let lastTurn = thread.turns.last {
            for item in lastTurn.items.reversed() {
                if case let .runtimeRequest(reqID, _, _, questions, resolution) = item.kind, resolution == nil {
                    pendingRequest = .object([
                        "id": .string(reqID),
                        "kind": .string(questions.isEmpty ? "command" : "user_input"),
                        "createdAt": .string(ConnectAuthService.isoString(item.createdAt)),
                    ])
                    break
                }
            }
        }

        let latestMessage: JSONValue
        if let lastTurn = thread.turns.last {
            let text = lastTurn.assistantMarkdown.isEmpty ? lastTurn.userMessage : lastTurn.assistantMarkdown
            let role = lastTurn.assistantMarkdown.isEmpty ? "user" : "assistant"
            let msgTime = ConnectAuthService.isoString(lastTurn.finishedAt ?? lastTurn.startedAt)
            latestMessage = .object([
                "id": .string("msg-\(lastTurn.id.uuidString.lowercased())"),
                "role": .string(role),
                "text": .string(text),
                "updatedAt": .string(msgTime),
            ])
        } else {
            latestMessage = .null
        }

        let latestUserMessageAt = thread.turns.last.map { JSONValue.string(ConnectAuthService.isoString($0.startedAt)) } ?? .null
        let totalItems = thread.turns.reduce(0) { $0 + 1 + ($1.assistantMarkdown.isEmpty ? 0 : 1) }
        let worktreePath: JSONValue = thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null
        let activeProviderThreadId: JSONValue = thread.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null

        return .object([
            "createdBy": .string("user"),
            "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
            "id": .string(threadID),
            "projectId": .string(projectID),
            "title": .string(thread.title),
            "providerInstanceId": .string(instanceID),
            "modelSelection": wireModelSelectionJSON(thread.modelSelection, instanceID: instanceID),
            "runtimeMode": .string(wireRuntimeMode(thread.runtimeMode)),
            "interactionMode": .string(thread.interactionMode.rawValue),
            "branch": .null,
            "worktreePath": worktreePath,
            "lineage": .object([
                "parentThreadId": .null,
                "relationshipToParent": .null,
                "rootThreadId": .string(threadID),
            ]),
            "forkedFrom": .null,
            "activeProviderThreadId": activeProviderThreadId,
            "latestRunId": latestRunID,
            "activeRunId": activeRunID,
            "status": .string(status),
            "pendingRuntimeRequest": pendingRequest,
            "latestVisibleMessage": latestMessage,
            "latestUserMessageAt": latestUserMessageAt,
            "hasActionableProposedPlan": .bool(false),
            "itemCount": .int(totalItems),
            "visibleItemCount": .int(totalItems),
            "createdAt": .string(createdAt),
            "updatedAt": .string(updatedAt),
            "archivedAt": thread.isArchived ? .string(updatedAt) : .null,
            "settledOverride": .null,
            "settledAt": .null,
            "deletedAt": .null,
        ])
    }

    private func wireModelSelectionJSON(_ selection: ModelSelection, instanceID: String) -> JSONValue {
        let model = selection.modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackModel = Self.wireDriverKind(selection.provider)
        return .object([
            "instanceId": .string(instanceID),
            "model": .string((model?.isEmpty == false ? model! : fallbackModel)),
        ])
    }

    private func wireRuntimeMode(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled, .readOnly, .approvalRequired: return "approval-required"
        case .autoAcceptEdits: return "auto-accept-edits"
        case .fullAccess: return "full-access"
        }
    }

    private func serializeShellEvent(_ event: OrchestrationEvent) throws -> JSONValue? {
        switch event {
        case let .threadCreated(thread), let .threadUpdated(thread), let .threadSnapshot(thread):
            return .object([
                "kind": .string("thread.updated"),
                "sequence": .int(nextSequence()),
                "location": .string(thread.isArchived ? "archive" : "active"),
                "thread": shellThreadJSON(thread),
            ])
        case let .threadDeleted(threadID):
            return .object([
                "kind": .string("thread.removed"),
                "sequence": .int(nextSequence()),
                "location": .string("active"),
                "threadId": .string(threadID.uuidString.lowercased()),
            ])
        default:
            return nil
        }
    }

    func parseOrchestrationCommand(_ payload: JSONValue) throws -> OrchestrationCommand {
        // Accept native Swift Codable OrchestrationCommand directly if provided.
        if let direct = try? payload.decodeAs(OrchestrationCommand.self) {
            return direct
        }
        guard let obj = payload.objectValue,
              let type = obj["type"]?.stringValue else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_command")
        }

        switch type {
        case "message.dispatch":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let text = obj["text"]?.stringValue ?? ""
            let modeType = obj["dispatchMode"]?.objectValue?["type"]?.stringValue
                ?? obj["dispatchMode"]?.stringValue
                ?? "start_immediately"
            let dispatchMode: MessageDispatchMode
            switch modeType {
            case "steer_active": dispatchMode = .steerActive
            case "restart_active": dispatchMode = .restartActive
            case "queue_after_active": dispatchMode = .queueAfterActive
            default: dispatchMode = .startImmediately
            }
            return .dispatchMessage(threadID: threadID, text: text, attachments: [], mode: dispatchMode)

        case "thread.stop":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .stopThread(threadID: threadID)

        case "thread.archive":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .archiveThread(threadID: threadID, archived: true)

        case "thread.unarchive":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .archiveThread(threadID: threadID, archived: false)

        case "thread.delete":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .deleteThread(threadID: threadID)

        case "thread.settle":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .settleThread(threadID: threadID)

        case "thread.unsettle":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .setThreadSettled(threadID: threadID, settled: false)

        case "thread.pin":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .pinThread(threadID: threadID, pinned: true)

        case "thread.unpin":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .pinThread(threadID: threadID, pinned: false)

        case "thread.runtime-mode.set":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let modeStr = obj["runtimeMode"]?.stringValue,
                  let mode = Self.parseRuntimeMode(modeStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .setRuntimeMode(threadID: threadID, runtimeMode: mode)

        case "thread.interaction-mode.set":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let modeStr = obj["interactionMode"]?.stringValue,
                  let mode = InteractionMode(rawValue: modeStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .setInteractionMode(threadID: threadID, interactionMode: mode)

        case "run.interrupt":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let clearQueue = !(obj["holdQueue"]?.boolValue ?? false)
            return .interruptRun(threadID: threadID, clearQueue: clearQueue)

        case "runtime-request.respond":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let requestID = obj["requestId"]?.stringValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let answers = Self.parseRuntimeRequestAnswers(obj["answers"])
            let rawDecision = obj["decision"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let decision: RuntimeRequestDecision
            if let rawDecision, !rawDecision.isEmpty {
                guard let parsed = Self.parseRuntimeRequestDecision(rawDecision) else {
                    throw ConnectAuthError.invalidRequest(reason: "invalid_command")
                }
                decision = parsed
            } else if !answers.isEmpty {
                decision = .submitAnswers
            } else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .resolveRuntimeRequest(
                threadID: threadID,
                requestID: requestID,
                resolution: RuntimeRequestResolution(decision: decision, answers: answers)
            )

        case "checkpoint.rollback":
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr),
                  let turnIDStr = (obj["checkpointId"]?.stringValue ?? obj["turnId"]?.stringValue),
                  let turnID = UUID(uuidString: turnIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let filesOnly = obj["restoreFiles"]?.boolValue ?? true
            return .rollbackCheckpoint(threadID: threadID, turnID: turnID, filesOnly: filesOnly)

        default:
            throw ConnectAuthError.invalidRequest(reason: "invalid_command")
        }
    }

    static func parseRuntimeMode(_ raw: String) -> RuntimeMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "read-only", "readOnly":
            return .readOnly
        case "approval-required", "approvalRequired":
            return .approvalRequired
        case "auto-accept-edits", "auto", "autoAcceptEdits":
            return .autoAcceptEdits
        case "full-access", "fullAccess":
            return .fullAccess
        case "disabled":
            return .disabled
        default:
            return nil
        }
    }

    static func parseRuntimeRequestDecision(_ raw: String) -> RuntimeRequestDecision? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "accept", "allowOnce":
            return .allowOnce
        case "acceptForSession", "acceptAlways", "allowAlways":
            return .allowAlways
        case "decline", "denyOnce":
            return .denyOnce
        case "denyAlways":
            return .denyAlways
        case "cancel":
            return .cancel
        case "submitAnswers":
            return .submitAnswers
        default:
            return nil
        }
    }

    static func parseRuntimeRequestAnswers(_ raw: JSONValue?) -> [String: [String]] {
        guard let obj = raw?.objectValue else { return [:] }
        var parsed: [String: [String]] = [:]
        for (key, value) in obj {
            if let arr = value.arrayValue {
                parsed[key] = arr.compactMap { $0.stringValue }
            } else if let str = value.stringValue {
                parsed[key] = [str]
            }
        }
        return parsed
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
