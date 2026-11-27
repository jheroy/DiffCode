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

    init(authService: ConnectAuthService, bridge: ConnectServiceBridge = ConnectServiceBridge()) {
        self.authService = authService
        self.bridge = bridge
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
        return ConnectEnvironmentDescriptor(
            environmentId: envID,
            label: bridge.environmentLabel,
            platform: ConnectEnvironmentPlatform(os: "darwin", arch: arch, machine: "desktop"),
            serverVersion: bridge.serverVersion,
            orchestrationProtocolVersion: Self.orchestrationProtocolVersion,
            capabilities: ConnectEnvironmentCapabilities(
                repositoryIdentity: true,
                connectionProbe: true,
                accessTokenRenewal: true,
                threadForceStop: true,
                shellThreadFamilies: true,
                agentActivityPublishing: true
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
            if tag == "orchestration.subscribeShell" || tag == "orchestration.subscribeThread" {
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
                let errJSON = (try? JSONValue.fromEncodable(authError.errorPayload)) ?? .object(["message": .string("Authorization failed")])
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            } catch {
                let errJSON = JSONValue.object(["message": .string(error.localizedDescription)])
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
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
            return await bridge.getServerConfig()

        case "server.probe":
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
            let errJSON = (try? JSONValue.fromEncodable(ConnectAuthError.insufficientScope(requiredScope: "orchestration:read").errorPayload)) ?? .null
            await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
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
                if !Task.isCancelled {
                    await send(.exit(requestId: id, exit: .success(value: .null)))
                }
            } catch {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: .object(["message": .string(error.localizedDescription)]))])))
            }
            return
        }

        if tag == "orchestration.subscribeThread" {
            guard let threadIDStr = payload.objectValue?["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: .object(["message": .string("Missing threadId")]))])))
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
                if !Task.isCancelled {
                    await send(.exit(requestId: id, exit: .success(value: .null)))
                }
            } catch {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: .object(["message": .string(error.localizedDescription)]))])))
            }
        }
    }

    // MARK: - Snapshot & Command Translation

    private func buildShellSnapshot() async throws -> JSONValue {
        let projects = await bridge.listProjects()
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
        let instanceID = thread.providerInstanceID ?? thread.modelSelection.provider.rawValue
        let createdAt = ConnectAuthService.isoString(thread.createdAt)
        let updatedAt = ConnectAuthService.isoString(thread.updatedAt)
        let archivedAt: JSONValue = thread.isArchived ? .string(updatedAt) : .null
        let modelJSON = wireModelSelectionJSON(thread.modelSelection, instanceID: instanceID)

        let threadJSON: JSONValue = .object([
            "createdBy": .string("user"),
            "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
            "id": .string(threadID),
            "projectId": .string(projectID),
            "title": .string(thread.title),
            "providerInstanceId": .string(instanceID),
            "modelSelection": modelJSON,
            "runtimeMode": .string(wireRuntimeMode(thread.runtimeMode)),
            "interactionMode": .string(thread.interactionMode.rawValue),
            "branch": .null,
            "worktreePath": thread.worktreePath.map { .string($0) } ?? .null,
            "activeProviderThreadId": thread.providerSessionID.map { .string($0) } ?? .null,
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
                "providerThreadId": thread.providerSessionID.map { .string($0) } ?? .null,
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
                    "providerThreadId": thread.providerSessionID.map { .string($0) } ?? .null,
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
                if case let .runtimeRequest(reqID, title, _, questions, resolution) = item.kind, resolution == nil {
                    runtimeRequests.append(.object([
                        "id": .string(reqID),
                        "threadId": .string(threadID),
                        "kind": .string(questions.isEmpty ? "command_approval" : "user_input"),
                        "title": .string(title),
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
        let instanceID = thread.providerInstanceID ?? thread.modelSelection.provider.rawValue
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
                        "kind": .string(questions.isEmpty ? "command_approval" : "user_input"),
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
            "worktreePath": thread.worktreePath.map { .string($0) } ?? .null,
            "lineage": .object([
                "parentThreadId": .null,
                "relationshipToParent": .null,
                "rootThreadId": .string(threadID),
            ]),
            "forkedFrom": .null,
            "activeProviderThreadId": thread.providerSessionID.map { .string($0) } ?? .null,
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
        return .object([
            "instanceId": .string(instanceID),
            "model": .string((model?.isEmpty == false ? model! : selection.provider.rawValue)),
        ])
    }

    private func wireRuntimeMode(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled, .readOnly: return "read-only"
        case .approvalRequired: return "approval-required"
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
                  let threadID = UUID(uuidString: threadIDStr),
                  let text = obj["text"]?.stringValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let modeType = obj["dispatchMode"]?.objectValue?["type"]?.stringValue ?? "start_immediately"
            let dispatchMode: MessageDispatchMode
            switch modeType {
            case "steer_active": dispatchMode = .steerActive
            case "restart_active": dispatchMode = .restartActive
            case "queue_after_active": dispatchMode = .queueAfterActive
            default: dispatchMode = .startImmediately
            }
            return .dispatchMessage(threadID: threadID, text: text, attachments: [], mode: dispatchMode)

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
