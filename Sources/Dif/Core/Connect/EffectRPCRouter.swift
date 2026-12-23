import CryptoKit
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

/// Matches `t3code`'s `ProjectIconOverride` / `ReceivedProjectIcon` union (`emoji` | `monogram` | `lucide`).
enum ConnectProjectIcon: Codable, Equatable, Sendable {
    case emoji(emoji: String)
    case monogram(text: String, color: String)
    case lucide(name: String, color: String)

    private enum CodingKeys: String, CodingKey {
        case kind, emoji, text, name, color
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "emoji":
            self = .emoji(emoji: try container.decode(String.self, forKey: .emoji))
        case "monogram":
            self = .monogram(
                text: try container.decode(String.self, forKey: .text),
                color: try container.decode(String.self, forKey: .color)
            )
        case "lucide":
            self = .lucide(
                name: try container.decode(String.self, forKey: .name),
                color: try container.decode(String.self, forKey: .color)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown project icon kind: \(kind)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .emoji(emoji):
            try container.encode("emoji", forKey: .kind)
            try container.encode(emoji, forKey: .emoji)
        case let .monogram(text, color):
            try container.encode("monogram", forKey: .kind)
            try container.encode(text, forKey: .text)
            try container.encode(color, forKey: .color)
        case let .lucide(name, color):
            try container.encode("lucide", forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(color, forKey: .color)
        }
    }
}

struct ConnectProjectSummary: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var workspaceRoot: String
    var defaultModelSelection: JSONValue?
    var faviconPath: String?
    var projectIcon: ConnectProjectIcon?
    var scripts: [JSONValue]
    var createdAt: String
    var updatedAt: String
    var deletedAt: String?
    /// Local custom PNG bytes (excluded from wire JSON; served via `assets.createUrl` + `/api/assets/*`).
    var customIconData: Data?

    init(
        id: String,
        title: String,
        workspaceRoot: String,
        defaultModelSelection: JSONValue? = nil,
        faviconPath: String? = nil,
        projectIcon: ConnectProjectIcon? = nil,
        scripts: [JSONValue] = [],
        createdAt: String = ConnectAuthService.isoString(Date()),
        updatedAt: String = ConnectAuthService.isoString(Date()),
        deletedAt: String? = nil,
        customIconData: Data? = nil
    ) {
        self.id = id
        self.title = title
        self.workspaceRoot = workspaceRoot
        self.defaultModelSelection = defaultModelSelection
        self.faviconPath = faviconPath
        self.projectIcon = projectIcon
        self.scripts = scripts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.customIconData = customIconData
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, workspaceRoot, defaultModelSelection, faviconPath, projectIcon, scripts, createdAt, updatedAt, deletedAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(workspaceRoot, forKey: .workspaceRoot)
        try container.encode(defaultModelSelection ?? .null, forKey: .defaultModelSelection)
        try container.encode(faviconPath, forKey: .faviconPath)
        try container.encode(projectIcon, forKey: .projectIcon)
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
    var threadSettlement: Bool
    var threadAutoSettlement: Bool
    var threadAutoSettleOptOut: Bool
    var threadPinning: Bool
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
        threadSettlement: Bool = true,
        threadAutoSettlement: Bool = true,
        threadAutoSettleOptOut: Bool = true,
        threadPinning: Bool = true,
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
        self.threadSettlement = threadSettlement
        self.threadAutoSettlement = threadAutoSettlement
        self.threadAutoSettleOptOut = threadAutoSettleOptOut
        self.threadPinning = threadPinning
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

/// Decoupled Sendable bridge injecting orchestration, relay, project, provider, scheduler, and server config into the RPC router.
struct ConnectServiceBridge: Sendable {
    var orchestration: (any OrchestrationServiceProtocol)?
    var relayService: CloudRelayAndNotifyService?
    var environmentLabel: String
    var serverVersion: String
    var listProjects: @Sendable () async -> [ConnectProjectSummary]
    var projectCustomIconData: (@Sendable (_ workspaceRoot: String) async -> Data?)?
    var listProviders: @Sendable () async -> [ProviderHealthStatus]
    var listProviderQuotas: (@Sendable () async -> [String: ProviderQuotaSnapshot])?
    var listProviderConfigs: (@Sendable () async -> [ProviderInstanceConfig])?
    var listProviderModels: (@Sendable (_ status: ProviderHealthStatus) async -> [ProviderModelDescriptor])?
    var listProviderSlashCommands: (@Sendable (_ status: ProviderHealthStatus, _ cwd: String?, _ forceRefresh: Bool) async -> [ProviderSlashCommandDescriptor])?
    var listSkills: (@Sendable (_ cwd: String?) async -> [SkillDefinition])?
    var generateCommitMessage: (@Sendable (_ cwd: URL, _ diff: String, _ summary: String) async -> String?)?
    var onRepoMutated: (@Sendable (_ cwd: String) async -> Void)?
    var shouldAutoFetch: @Sendable (_ cwd: String) async -> Bool
    var getTurnDiff: @Sendable (_ threadID: UUID, _ fromTurnCount: Int, _ toTurnCount: Int) async throws -> ConnectTurnDiffResult
    var getFullThreadDiff: @Sendable (_ threadID: UUID, _ toTurnCount: Int) async throws -> ConnectTurnDiffResult
    var forceStopThread: @Sendable (_ threadID: UUID) async throws -> Void
    var listScheduledTasks: @Sendable () async -> [ScheduledTaskRecord]
    var upsertScheduledTask: @Sendable (_ task: ScheduledTaskRecord) async throws -> ScheduledTaskRecord
    var deleteScheduledTask: @Sendable (_ id: UUID) async throws -> Bool
    var runScheduledTaskNow: @Sendable (_ id: UUID) async throws -> Bool
    var getServerConfig: @Sendable () async -> JSONValue
    var terminalManager: ConnectTerminalManager?
    /// Controls whether file/VCS/terminal RPCs may operate on arbitrary `cwd` values when no projects or threads are registered.
    /// Defaults to `false` in production and `true` under XCTest so unit tests with an empty bridge remain compatible.
    var allowUnregisteredWorkspaceRoots: Bool

    init(
        orchestration: (any OrchestrationServiceProtocol)? = nil,
        relayService: CloudRelayAndNotifyService? = nil,
        environmentLabel: String = Host.current().localizedName ?? "DiffCode Mac",
        serverVersion: String = "1.0.0",
        listProjects: @escaping @Sendable () async -> [ConnectProjectSummary] = { [] },
        projectCustomIconData: (@Sendable (_ workspaceRoot: String) async -> Data?)? = nil,
        listProviders: @escaping @Sendable () async -> [ProviderHealthStatus] = { [] },
        listProviderQuotas: (@Sendable () async -> [String: ProviderQuotaSnapshot])? = nil,
        listProviderConfigs: (@Sendable () async -> [ProviderInstanceConfig])? = nil,
        listProviderModels: (@Sendable (_ status: ProviderHealthStatus) async -> [ProviderModelDescriptor])? = nil,
        listProviderSlashCommands: (@Sendable (_ status: ProviderHealthStatus, _ cwd: String?, _ forceRefresh: Bool) async -> [ProviderSlashCommandDescriptor])? = nil,
        listSkills: (@Sendable (_ cwd: String?) async -> [SkillDefinition])? = nil,
        generateCommitMessage: (@Sendable (_ cwd: URL, _ diff: String, _ summary: String) async -> String?)? = nil,
        onRepoMutated: (@Sendable (_ cwd: String) async -> Void)? = nil,
        shouldAutoFetch: @escaping @Sendable (_ cwd: String) async -> Bool = { _ in true },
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
        getServerConfig: @escaping @Sendable () async -> JSONValue = { .object([:]) },
        terminalManager: ConnectTerminalManager? = nil,
        allowUnregisteredWorkspaceRoots: Bool = (ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    ) {
        self.orchestration = orchestration
        self.relayService = relayService
        self.environmentLabel = environmentLabel
        self.serverVersion = serverVersion
        self.listProjects = listProjects
        self.projectCustomIconData = projectCustomIconData
        self.listProviders = listProviders
        self.listProviderQuotas = listProviderQuotas
        self.listProviderConfigs = listProviderConfigs
        self.listProviderModels = listProviderModels
        self.listProviderSlashCommands = listProviderSlashCommands
        self.listSkills = listSkills
        self.generateCommitMessage = generateCommitMessage
        self.onRepoMutated = onRepoMutated
        self.shouldAutoFetch = shouldAutoFetch
        self.getTurnDiff = getTurnDiff
        self.getFullThreadDiff = getFullThreadDiff
        self.forceStopThread = forceStopThread
        self.listScheduledTasks = listScheduledTasks
        self.upsertScheduledTask = upsertScheduledTask
        self.deleteScheduledTask = deleteScheduledTask
        self.runScheduledTaskNow = runScheduledTaskNow
        self.getServerConfig = getServerConfig
        self.terminalManager = terminalManager
        self.allowUnregisteredWorkspaceRoots = allowUnregisteredWorkspaceRoots
    }
}

enum ConnectAssetRPCError: Error, Sendable {
    case attachmentNotFound(resource: JSONValue)

    func rpcErrorJSON() -> JSONValue {
        switch self {
        case let .attachmentNotFound(resource):
            return .object([
                "_tag": .string("AssetAttachmentNotFoundError"),
                "resource": resource,
                "message": .string("Attachment not found."),
            ])
        }
    }
}

// MARK: - EffectRPCRouter

actor EffectRPCRouter {
    static let orchestrationProtocolVersion = 2
    static let orchestrationProtocolHeader = "x-t3-orchestration-protocol"

    private static let maxLaunchedCommandCache = 512
    private static let maxRegisteredWorktrees = 128
    private static let maxBranchCacheEntries = 64
    private static let branchCacheTTL: TimeInterval = 20.0
    private static let maxLinkedWorktreeCacheEntries = 32
    private static let linkedWorktreeCacheTTL: TimeInterval = 45.0
    private static let maxShellDeltaRingEntries = 512
    private static let maxThreadSequenceEntries = 64
    private static let maxThreadReplayEvents = 128
    private static let maxThreadReplayBytes = 1_048_576
    private static let newestSettledKeptCount = 25
    private static let maxShellMessagePreviewChars = 500
    private static let boundedMaxUserTurns = 10
    private static let boundedMaxItems = 75
    private static let boundedMaxTurnItems = 500
    private static let boundedMaxEncodedBytes = 1_048_576
    private static let inlineWorkItemLimit = 150

    private struct ShellDeltaEntry: Sendable {
        var sequence: Int
        var threadID: UUID?
        var event: OrchestrationEvent
    }

    private struct BufferedThreadEvent: Sendable {
        var sequence: Int
        var json: JSONValue
        var byteCount: Int
    }

    private struct ThreadSequenceHistory: Sendable {
        var baseSequence: Int
        var latestSequence: Int
        var oldestPrunedSequence: Int
        var lastDiffState: ProjectionDiffState
        var cachedProjectID: String?
        var bufferedEvents: [BufferedThreadEvent]
        var bufferedBytes: Int
        var lastAccessAt: Date
    }

    private struct ThreadHistoryCursor: Codable, Sendable {
        var v: Int
        var seq: Int
        var st: String
        var si: String
        var p: Int
        var inclusive: Bool?

        static func encode(_ payload: ThreadHistoryCursor) -> String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(payload) else { return nil }
            return ConnectBase64URL.encode(data)
        }

        static func decode(_ raw: String) -> ThreadHistoryCursor? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 4096,
                  let data = ConnectBase64URL.decode(trimmed),
                  let parsed = try? JSONDecoder().decode(ThreadHistoryCursor.self, from: data),
                  parsed.v == 1,
                  parsed.p >= 0 else {
                return nil
            }
            return parsed
        }
    }

    private let authService: ConnectAuthService
    private let bridge: ConnectServiceBridge
    private let assetSigner = ConnectAssetSigner()
    private let vcsService: ConnectVCSService
    private let workspaceEntriesService = ConnectWorkspaceEntriesService()
    private var sequenceCounter: Int = 0
    private var listenPort: UInt16?
    private var launchedThreadIDByCommandID: [String: UUID] = [:]
    private var launchedCommandIDOrder: [String] = []
    private var registeredWorktreeRoots: [String] = []
    private var branchCacheByDir: [String: (branch: String?, fetchedAt: Date)] = [:]
    private var linkedWorktreesCacheByRoot: [String: (roots: [String], fetchedAt: Date)] = [:]
    private var ownedTerminalManager: ConnectTerminalManager?

    private var eventObserverStarted = false
    private var eventObserverTask: Task<Void, Never>?
    private var shellDeltaRing: [ShellDeltaEntry] = []
    private var shellOldestPrunedSequence: Int = 0
    private var threadHistoryByID: [UUID: ThreadSequenceHistory] = [:]
    private var shellStreamListeners: [UUID: AsyncStream<ShellStreamWakeup>.Continuation] = [:]
    private var threadStreamListeners: [UUID: [UUID: AsyncStream<ThreadStreamWakeup>.Continuation]] = [:]
    private var serverConfigStreamListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var backgroundWarmupInFlightKeys: Set<String> = []

    init(authService: ConnectAuthService, bridge: ConnectServiceBridge = ConnectServiceBridge()) {
        self.authService = authService
        self.bridge = bridge
        self.vcsService = ConnectVCSService(
            generateCommitMessageHook: bridge.generateCommitMessage,
            onRepoMutated: bridge.onRepoMutated,
            shouldAutoFetch: bridge.shouldAutoFetch
        )
    }

    private func resolveTerminalManager() async -> ConnectTerminalManager {
        if let injected = bridge.terminalManager {
            return injected
        }
        if let owned = ownedTerminalManager {
            return owned
        }
        let created = await MainActor.run { ConnectTerminalManager() }
        ownedTerminalManager = created
        return created
    }

    func shutdownTerminals() async {
        if let injected = bridge.terminalManager {
            await injected.terminateAll()
        }
        if let owned = ownedTerminalManager {
            await owned.terminateAll()
        }
    }

    func stopBackgroundWatchers() async {
        eventObserverTask?.cancel()
        eventObserverTask = nil
        eventObserverStarted = false
        for cont in shellStreamListeners.values {
            cont.finish()
        }
        shellStreamListeners.removeAll()
        for map in threadStreamListeners.values {
            for cont in map.values {
                cont.finish()
            }
        }
        threadStreamListeners.removeAll()
        for cont in serverConfigStreamListeners.values {
            cont.finish()
        }
        serverConfigStreamListeners.removeAll()
        await vcsService.stopAllWatchers()
    }

    func notifyProviderConfigChanged() {
        for cont in serverConfigStreamListeners.values {
            cont.yield(())
        }
    }

    func setListenPort(_ port: UInt16?) {
        self.listenPort = port
    }

    private func nextSequence() -> Int {
        sequenceCounter += 1
        return sequenceCounter
    }

    private func listThreadIndexEntries(includeArchived: Bool) async -> [ThreadIndexEntry] {
        guard let orchestration = bridge.orchestration else { return [] }
        if let engine = orchestration as? OrchestrationEngine {
            return await engine.listIndexEntries(includeArchived: includeArchived)
        }
        let records = await orchestration.listThreads(includeArchived: includeArchived)
        return records.map { ThreadIndexEntry(record: $0) }
    }

    static func makeEnvironmentNotFoundErrorJSON(reason: String = "thread_not_found") -> JSONValue {
        .object([
            "_tag": .string("EnvironmentResourceNotFoundError"),
            "code": .string("not_found"),
            "reason": .string(reason),
            "traceId": .string(UUID().uuidString.lowercased()),
        ])
    }

    static func projectIdentitiesDigest(projects: [ConnectProjectSummary]) -> String {
        var hasher = SHA256()
        for project in projects {
            if let encoded = try? JSONEncoder().encode([JSONValue.string(project.id), JSONValue.null]) {
                hasher.update(data: encoded)
            }
        }
        return ConnectBase64URL.encode(Data(hasher.finalize()))
    }

    private func requireScope(_ scope: String, principal: ConnectAuthenticatedPrincipal) throws {
        guard principal.scopes.contains(scope) else {
            throw ConnectAuthError.insufficientScope(requiredScope: scope)
        }
    }

    private func requireUUID(
        _ key: String,
        in obj: [String: JSONValue]?,
        reason: String = "invalid_command"
    ) throws -> UUID {
        guard let raw = obj?[key]?.stringValue,
              let uuid = UUID(uuidString: raw) else {
            throw ConnectAuthError.invalidRequest(reason: reason)
        }
        return uuid
    }

    private func jsonResponse<T: Encodable>(
        _ value: T,
        status: Int = 200,
        extraHeaders: [String: String] = [:]
    ) throws -> ConnectHTTPResponsePayload {
        var headers = ["Content-Type": "application/json"]
        for (k, v) in extraHeaders {
            headers[k] = v
        }
        return ConnectHTTPResponsePayload(
            status: status,
            headers: headers,
            body: try JSONEncoder().encode(value)
        )
    }

    private func plainTextResponse(_ text: String, status: Int) -> ConnectHTTPResponsePayload {
        ConnectHTTPResponsePayload(
            status: status,
            headers: ["Content-Type": "text/plain"],
            body: Data(text.utf8)
        )
    }

    private func recordLaunchedCommandID(_ commandID: String, threadID: UUID) {
        if launchedThreadIDByCommandID[commandID] == nil {
            launchedCommandIDOrder.append(commandID)
        }
        launchedThreadIDByCommandID[commandID] = threadID
        while launchedCommandIDOrder.count > Self.maxLaunchedCommandCache {
            let evicted = launchedCommandIDOrder.removeFirst()
            launchedThreadIDByCommandID.removeValue(forKey: evicted)
        }
    }

    private func recordRegisteredWorktreeRoot(_ rawPath: String) {
        let canonical = Self.canonicalWorkspacePath(rawPath)
        guard !canonical.isEmpty else { return }
        if !registeredWorktreeRoots.contains(canonical) {
            registeredWorktreeRoots.append(canonical)
            if registeredWorktreeRoots.count > Self.maxRegisteredWorktrees {
                registeredWorktreeRoots.removeFirst(registeredWorktreeRoots.count - Self.maxRegisteredWorktrees)
            }
        }
        linkedWorktreesCacheByRoot.removeAll()
    }

    private func invalidateDirectoryCaches(for rawPath: String) {
        let canonical = Self.canonicalWorkspacePath(rawPath)
        branchCacheByDir.removeValue(forKey: canonical)
        linkedWorktreesCacheByRoot.removeValue(forKey: canonical)
    }

    private func cachedBranchName(in dirPath: String, now: Date = Date()) async -> String? {
        let canonical = Self.canonicalWorkspacePath(dirPath)
        if let entry = branchCacheByDir[canonical],
           now.timeIntervalSince(entry.fetchedAt) < Self.branchCacheTTL {
            return entry.branch
        }
        let branch = await ConnectVCSService.currentBranchName(in: URL(fileURLWithPath: dirPath, isDirectory: true))
        if branchCacheByDir.count >= Self.maxBranchCacheEntries {
            let cutoff = now.addingTimeInterval(-Self.branchCacheTTL)
            branchCacheByDir = branchCacheByDir.filter { $0.value.fetchedAt > cutoff }
            if branchCacheByDir.count >= Self.maxBranchCacheEntries,
               let oldestKey = branchCacheByDir.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                branchCacheByDir.removeValue(forKey: oldestKey)
            }
        }
        branchCacheByDir[canonical] = (branch: branch, fetchedAt: now)
        return branch
    }

    /// Resolves symlinks on the deepest existing ancestor so non-existent paths under `/var` or `/tmp`
    /// match canonical `/private/var` or `/private/tmp` workspace roots consistently on macOS.
    static func canonicalWorkspacePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let fm = FileManager.default
        if fm.fileExists(atPath: expanded) {
            return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
        }
        var current = URL(fileURLWithPath: expanded).standardizedFileURL
        var trailing: [String] = []
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            trailing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    static func isPath(_ canonicalTarget: String, within canonicalRoot: String) -> Bool {
        guard !canonicalTarget.isEmpty, !canonicalRoot.isEmpty else { return false }
        if canonicalRoot == "/" {
            return canonicalTarget.hasPrefix("/")
        }
        return canonicalTarget == canonicalRoot || canonicalTarget.hasPrefix(canonicalRoot + "/")
    }

    private func collectAllowedWorkspaceRoots() async -> [String] {
        var seen: Set<String> = []
        var roots: [String] = []

        func addRoot(_ raw: String?) {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
            let canonical = Self.canonicalWorkspacePath(raw)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else { return }
            roots.append(canonical)
        }

        let projects = await bridge.listProjects()
        for project in projects {
            addRoot(project.workspaceRoot)
        }
        let entries = await listThreadIndexEntries(includeArchived: true)
        for entry in entries {
            addRoot(entry.repoRootPath)
            addRoot(entry.worktreePath)
        }
        for registered in registeredWorktreeRoots {
            addRoot(registered)
        }

        // Also authorize linked git worktrees belonging to registered repositories.
        let baseRoots = roots
        let now = Date()
        var uncachedGitRoots: [String] = []
        for root in baseRoots {
            if let cached = linkedWorktreesCacheByRoot[root],
               now.timeIntervalSince(cached.fetchedAt) < Self.linkedWorktreeCacheTTL {
                for wt in cached.roots {
                    addRoot(wt)
                }
                continue
            }
            let gitEntryPath = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(".git").path
            if FileManager.default.fileExists(atPath: gitEntryPath) {
                uncachedGitRoots.append(root)
            }
        }

        if !uncachedGitRoots.isEmpty {
            let fetchedWorktrees: [(String, [String])] = await withTaskGroup(of: (String, [String]).self) { group in
                let maxConcurrent = 4
                var iterator = uncachedGitRoots.makeIterator()
                for _ in 0..<min(maxConcurrent, uncachedGitRoots.count) {
                    if let root = iterator.next() {
                        group.addTask {
                            let worktrees = await Git.worktrees(in: URL(fileURLWithPath: root, isDirectory: true))
                            let wtPaths = worktrees.map { Self.canonicalWorkspacePath($0.path) }.filter { !$0.isEmpty }
                            return (root, wtPaths)
                        }
                    }
                }
                var collected: [(String, [String])] = []
                while let item = await group.next() {
                    collected.append(item)
                    if let nextRoot = iterator.next() {
                        group.addTask {
                            let worktrees = await Git.worktrees(in: URL(fileURLWithPath: nextRoot, isDirectory: true))
                            let wtPaths = worktrees.map { Self.canonicalWorkspacePath($0.path) }.filter { !$0.isEmpty }
                            return (nextRoot, wtPaths)
                        }
                    }
                }
                return collected
            }
            if linkedWorktreesCacheByRoot.count >= Self.maxLinkedWorktreeCacheEntries {
                linkedWorktreesCacheByRoot.removeAll()
            }
            for (root, wtPaths) in fetchedWorktrees {
                linkedWorktreesCacheByRoot[root] = (roots: wtPaths, fetchedAt: now)
                for wt in wtPaths {
                    addRoot(wt)
                }
            }
        }

        return roots
    }

    @discardableResult
    private func authorizeWorkspacePath(_ rawPath: String) async throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_workspace_path")
        }
        let allowedRoots = await collectAllowedWorkspaceRoots()
        if allowedRoots.isEmpty {
            if bridge.allowUnregisteredWorkspaceRoots {
                return trimmed
            }
            throw ConnectAuthError.operationForbidden(reason: "cwd_outside_registered_projects")
        }
        let canonicalTarget = Self.canonicalWorkspacePath(trimmed)
        if allowedRoots.contains(where: { Self.isPath(canonicalTarget, within: $0) }) {
            return trimmed
        }
        throw ConnectAuthError.operationForbidden(reason: "cwd_outside_registered_projects")
    }

    @discardableResult
    private func authorizePayloadCwd(
        _ payload: JSONValue,
        key: String = "cwd",
        required: Bool = true
    ) async throws -> String? {
        guard let raw = payload.objectValue?[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            if required {
                throw ConnectAuthError.invalidRequest(reason: "missing_\(key)")
            }
            return nil
        }
        return try await authorizeWorkspacePath(raw)
    }

    private func authorizeWorktreeDestinationPath(_ rawPath: String, parentRepoCwd: String) async throws {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_worktree_path")
        }
        let allowedRoots = await collectAllowedWorkspaceRoots()
        if allowedRoots.isEmpty && bridge.allowUnregisteredWorkspaceRoots {
            return
        }
        let canonicalDest = Self.canonicalWorkspacePath(trimmed)
        let canonicalRepo = Self.canonicalWorkspacePath(parentRepoCwd)
        let repoParent = URL(fileURLWithPath: canonicalRepo).deletingLastPathComponent().path
        let tmpRoot = Self.canonicalWorkspacePath(FileManager.default.temporaryDirectory.path)
        let home = Sandbox.realHome.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? NSHomeDirectory()
        let diffCodeWorktrees = Self.canonicalWorkspacePath(
            URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".diffcode/worktrees", isDirectory: true).path
        )
        let allowed = allowedRoots.contains(where: { Self.isPath(canonicalDest, within: $0) })
            || (repoParent != "/" && Self.isPath(canonicalDest, within: repoParent))
            || Self.isPath(canonicalDest, within: diffCodeWorktrees)
            || Self.isPath(canonicalDest, within: tmpRoot)
        guard allowed else {
            throw ConnectAuthError.operationForbidden(reason: "worktree_path_outside_allowed_roots")
        }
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
                threadSettlement: true,
                threadAutoSettlement: true,
                threadAutoSettleOptOut: true,
                threadPinning: true,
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
        try jsonResponse(await environmentDescriptor())
    }

    func handleProjectsSnapshot(principal: ConnectAuthenticatedPrincipal) async throws -> ConnectHTTPResponsePayload {
        try requireScope("orchestration:read", principal: principal)
        let entries = (await listThreadIndexEntries(includeArchived: true))
            .filter { !Self.isEmptySideChatPlaceholder($0) }
        let resolved = await resolveProjectsAndThreadMappings(entries: entries)
        let payload = JSONValue.object([
            "projects": try JSONValue.fromEncodable(resolved.projects),
            "updatedAt": .string(ConnectAuthService.isoString(Date())),
        ])
        return try jsonResponse(payload)
    }

    func handleOrchestrationShell(
        queryItems: [String: String] = [:],
        headers: [String: String],
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try validateOrchestrationProtocolHeader(headers)
        try requireScope("orchestration:read", principal: principal)
        await ensureEventObserverStarted()
        let omitIdleSubagents = (queryItems["omitIdleSubagents"] == "1")
        let omitOlderSettled = (queryItems["omitOlderSettled"] == "1")
        if let rawResumeFrom = queryItems["resumeFrom"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawResumeFrom.isEmpty,
           let resumeFrom = Int(rawResumeFrom),
           canResumeShell(afterSequence: resumeFrom) {
            return try jsonResponse(JSONValue.object(["resumable": .bool(true)]))
        }
        return try jsonResponse(
            try await buildShellSnapshot(
                omitIdleSubagents: omitIdleSubagents,
                omitOlderSettled: omitOlderSettled,
                includeProjectIdentities: true
            )
        )
    }

    func handleThreadBoundedSnapshot(
        threadIDRaw: String,
        queryItems: [String: String] = [:],
        headers: [String: String],
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try validateOrchestrationProtocolHeader(headers)
        try requireScope("orchestration:read", principal: principal)
        await ensureEventObserverStarted()
        guard let threadUUID = UUID(uuidString: threadIDRaw),
              let thread = await bridge.orchestration?.thread(id: threadUUID) else {
            return try jsonResponse(Self.makeEnvironmentNotFoundErrorJSON(reason: "thread_not_found"), status: 404)
        }
        let compactTurnItems = (queryItems["compactTurnItems"] == "1")
        let dedupeBodies = (queryItems["dedupeBodies"] == "1")
        let deferWork = (queryItems["deferWork"] == "1")
        let built = try await buildThreadBoundedSnapshot(
            thread: thread,
            compactTurnItems: compactTurnItems,
            dedupeBodies: dedupeBodies,
            deferWork: deferWork,
            compactIds: false
        )
        recordInitialThreadHistory(
            threadID: thread.id,
            snapshotSequence: built.snapshotSequence,
            fullProjection: built.fullProjection,
            projectID: built.projectID
        )
        return try jsonResponse(built.snapshot)
    }

    func handleThreadHistory(
        threadIDRaw: String,
        queryItems: [String: String] = [:],
        headers: [String: String],
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try validateOrchestrationProtocolHeader(headers)
        try requireScope("orchestration:read", principal: principal)
        guard let rawCursor = queryItems["cursor"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let cursor = ThreadHistoryCursor.decode(rawCursor) else {
            let err = JSONValue.object([
                "_tag": .string("EnvironmentHttpInvalidRequestError"),
                "code": .string("invalid_request"),
                "reason": .string("invalid_history_cursor"),
                "traceId": .string(UUID().uuidString.lowercased()),
            ])
            return try jsonResponse(err, status: 400)
        }
        guard let threadUUID = UUID(uuidString: threadIDRaw),
              let thread = await bridge.orchestration?.thread(id: threadUUID) else {
            return try jsonResponse(Self.makeEnvironmentNotFoundErrorJSON(reason: "thread_not_found"), status: 404)
        }
        let throughEntryID = queryItems["throughEntryId"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let view = queryItems["view"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let deferWork = (queryItems["deferWork"] == "1") && (throughEntryID == nil) && (view != "work")
        let page = try await buildThreadHistoryPage(
            thread: thread,
            cursor: cursor,
            throughEntryID: throughEntryID,
            view: view,
            deferWork: deferWork
        )
        return try jsonResponse(page)
    }

    private static let activeContentMimeTypes: Set<String> = [
        "image/svg+xml",
        "text/html",
        "application/xhtml+xml",
        "text/xml",
        "application/xml",
        "text/javascript",
        "application/javascript",
    ]

    /// Serves signed asset URLs (`/api/assets/<token>/<filename>`) for project favicons and chat attachments.
    func resolveSignedAssetResponse(path: String) async -> ConnectHTTPResponsePayload {
        let prefix = "/api/assets/"
        guard path.hasPrefix(prefix) else {
            return plainTextResponse("Not Found", status: 404)
        }
        let suffix = String(path.dropFirst(prefix.count))
        guard let slashIdx = suffix.firstIndex(of: "/"), slashIdx > suffix.startIndex else {
            return plainTextResponse("Not Found", status: 404)
        }
        let token = String(suffix[..<slashIdx])
        let requestedFileName = String(suffix[suffix.index(after: slashIdx)...])
        guard !requestedFileName.isEmpty,
              let claims = assetSigner.verifyToken(token) else {
            return plainTextResponse("Not Found", status: 404)
        }

        switch claims.kind {
        case "project-favicon":
            guard requestedFileName != ConnectProjectFaviconResolver.fallbackMarker else {
                return plainTextResponse("Not Found", status: 404)
            }
            let customIcon = await resolveCustomIconData(forWorkspaceRoot: claims.cwd)
            guard let resolved = ConnectProjectFaviconResolver.resolve(
                workspaceRoot: claims.cwd,
                customIconData: customIcon,
                preferredFaviconPath: claims.path
            ) else {
                return plainTextResponse("Not Found", status: 404)
            }
            var headers: [String: String] = [
                "Content-Type": resolved.mimeType,
                "Cache-Control": "private, max-age=3600",
                "X-Content-Type-Options": "nosniff",
            ]
            if resolved.mimeType.lowercased().hasPrefix("image/svg+xml") {
                headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
            }
            return ConnectHTTPResponsePayload(status: 200, headers: headers, body: resolved.data)

        case "attachment":
            guard let attachmentId = claims.attachmentId,
                  let fileURL = ConnectAttachmentStore.resolveExistingAttachmentURL(attachmentId: attachmentId),
                  let fileData = try? Data(contentsOf: fileURL) else {
                return plainTextResponse("Not Found", status: 404)
            }
            let resolvedMime = claims.mimeType?.nilIfEmpty
                ?? ConnectAttachmentStore.mimeType(forFileExtension: fileURL.pathExtension)
            let normalizedMime = resolvedMime.split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let isActiveContent = Self.activeContentMimeTypes.contains(normalizedMime)
            var headers: [String: String] = [
                "Content-Type": resolvedMime,
                "Cache-Control": "private, max-age=3600",
                "X-Content-Type-Options": "nosniff",
            ]
            if isActiveContent {
                headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
            }
            if claims.download == true || isActiveContent {
                let dlName = ConnectAttachmentStore.sanitizeDownloadFileName(
                    claims.fileName ?? fileURL.lastPathComponent,
                    fallbackExtension: fileURL.pathExtension.nilIfEmpty ?? "bin"
                )
                headers["Content-Disposition"] = "attachment; filename=\"\(dlName)\""
            }
            return ConnectHTTPResponsePayload(status: 200, headers: headers, body: fileData)

        default:
            return plainTextResponse("Not Found", status: 404)
        }
    }

    /// Handles raw binary `POST /api/attachments/upload/<token>` uploads from `t3code` mobile/web clients.
    func handleAttachmentUploadHTTP(
        path: String,
        headers: [String: String],
        body: Data
    ) async -> ConnectHTTPResponsePayload {
        let prefix = "/api/attachments/upload/"
        guard path.hasPrefix(prefix) else {
            return plainTextResponse("Not Found", status: 404)
        }
        let token = String(path.dropFirst(prefix.count))
        guard !token.isEmpty,
              let claims = assetSigner.verifyToken(token),
              claims.kind == "attachment-upload",
              let attachmentId = claims.attachmentId else {
            return plainTextResponse("Not Found", status: 404)
        }

        if let rawContentLength = headers["content-length"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawContentLength.isEmpty {
            guard let contentLength = Int(rawContentLength),
                  let expected = claims.sizeBytes,
                  contentLength == expected else {
                return plainTextResponse("Content-Length must match the upload size.", status: 400)
            }
        }

        do {
            _ = try ConnectAttachmentStore.persistUploadedBytes(
                body,
                attachmentId: attachmentId,
                attachmentType: claims.attachmentType ?? "image",
                fileName: claims.fileName ?? "attachment",
                mimeType: claims.mimeType ?? "application/octet-stream",
                expectedSizeBytes: claims.sizeBytes
            )
            return ConnectHTTPResponsePayload(status: 204, headers: [:], body: Data())
        } catch let storeError as ConnectAttachmentStoreError {
            switch storeError {
            case let .sizeMismatch(actual, expected):
                return plainTextResponse("Body was \(actual) bytes, expected \(expected).", status: 400)
            case let .payloadTooLarge(maxBytes):
                return plainTextResponse("Attachment exceeds maximum size of \(maxBytes) bytes.", status: 413)
            case .unsupportedMimeType:
                return plainTextResponse("Unsupported image MIME type.", status: 400)
            case .conflict:
                return plainTextResponse("Attachment already uploaded.", status: 409)
            case .invalidAttachmentID, .invalidDataURL:
                return plainTextResponse("Invalid attachment upload.", status: 400)
            case .writeFailed:
                return plainTextResponse("Failed to persist upload.", status: 500)
            }
        } catch {
            return plainTextResponse("Failed to persist upload.", status: 500)
        }
    }

    // MARK: - Mobile-Assisted Cloud Link REST Handlers (`/api/connect/*`)

    private func requireRelayService() throws -> CloudRelayAndNotifyService {
        guard let relayService = bridge.relayService else {
            throw ConnectAuthError.internalError(reason: "relay_unavailable")
        }
        return relayService
    }

    func handleConnectLinkState(principal: ConnectAuthenticatedPrincipal) async throws -> ConnectHTTPResponsePayload {
        try requireScope("relay:read", principal: principal)
        let relayService = try requireRelayService()
        return try jsonResponse(await relayService.currentLinkState())
    }

    func handleConnectPreferences(
        body: Data,
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try requireScope("relay:write", principal: principal)
        let relayService = try requireRelayService()
        let payload = try JSONDecoder().decode(JSONValue.self, from: body)
        guard let obj = payload.objectValue,
              let publish = obj["publishAgentActivity"]?.boolValue else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_preferences_payload")
        }
        let hold = obj["holdWebhooksWhileOffline"]?.boolValue
        let state = await relayService.updateCloudPreferences(
            publishAgentActivity: publish,
            holdWebhooksWhileOffline: hold
        )
        return try jsonResponse(state)
    }

    func handleConnectLiveActivityPreference(
        body: Data,
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try requireScope("relay:write", principal: principal)
        let relayService = try requireRelayService()
        let payload = try JSONDecoder().decode(JSONValue.self, from: body)
        guard let enabled = payload.objectValue?["liveActivitiesEnabled"]?.boolValue else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_live_activity_payload")
        }
        return try jsonResponse(await relayService.updateLiveActivityPreference(enabled: enabled))
    }

    func handleConnectLinkProof(
        body: Data,
        principal: ConnectAuthenticatedPrincipal,
        fallbackPort: UInt16? = nil
    ) async throws -> ConnectHTTPResponsePayload {
        try requireScope("relay:configure", principal: principal)
        let relayService = try requireRelayService()
        let payload = try JSONDecoder().decode(JSONValue.self, from: body)
        guard let obj = payload.objectValue,
              let challenge = obj["challenge"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !challenge.isEmpty,
              let relayIssuer = obj["relayIssuer"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !relayIssuer.isEmpty,
              let endpoint = obj["endpoint"],
              endpoint.objectValue != nil else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_link_proof_request")
        }
        let effectivePort = listenPort ?? fallbackPort ?? 3773
        let descriptor = await environmentDescriptor()
        let proof = try await relayService.buildEnvironmentLinkProof(
            challenge: challenge,
            relayIssuer: relayIssuer,
            endpoint: endpoint,
            descriptor: descriptor,
            listenPort: effectivePort
        )
        return try jsonResponse(proof, extraHeaders: ["Cache-Control": "no-store"])
    }

    func handleConnectRelayConfig(
        body: Data,
        principal: ConnectAuthenticatedPrincipal
    ) async throws -> ConnectHTTPResponsePayload {
        try requireScope("relay:configure", principal: principal)
        let relayService = try requireRelayService()
        let payload = try JSONDecoder().decode(JSONValue.self, from: body)
        guard let obj = payload.objectValue,
              let rawRelayUrl = obj["relayUrl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRelayUrl.isEmpty,
              let cloudUserId = obj["cloudUserId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !cloudUserId.isEmpty,
              let envCredential = obj["environmentCredential"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !envCredential.isEmpty,
              let mintPublicKey = obj["cloudMintPublicKey"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !mintPublicKey.isEmpty else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_relay_config_request")
        }
        guard let validRelayUrl = CloudRelayAndNotifyService.validateRelayURL(rawRelayUrl) else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_relay_url")
        }
        let rawIssuer = obj["relayIssuer"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let rawIssuer, CloudRelayAndNotifyService.validateRelayURL(rawIssuer) == nil {
            throw ConnectAuthError.invalidRequest(reason: "invalid_relay_issuer")
        }
        let result = await relayService.applyMobileRelayConfig(
            relayUrl: validRelayUrl,
            relayIssuer: rawIssuer,
            cloudUserId: cloudUserId,
            environmentCredential: envCredential,
            cloudMintPublicKey: mintPublicKey,
            endpointRuntime: obj["endpointRuntime"]
        )
        if let orchestration = bridge.orchestration {
            let allThreads = await orchestration.listThreads(includeArchived: true)
            await relayService.reconcileAgentActivities(threads: allThreads)
        }
        return try jsonResponse(result)
    }

    func handleConnectUnlink(principal: ConnectAuthenticatedPrincipal) async throws -> ConnectHTTPResponsePayload {
        try requireScope("relay:configure", principal: principal)
        let relayService = try requireRelayService()
        return try jsonResponse(await relayService.unlinkCloudRelay())
    }

    private var lastClientConnectRelayReconcileAt: Date?
    private static let clientConnectRelayReconcileCooldownSeconds: TimeInterval = 30

    private func triggerRelayReconcileOnClientConnect() {
        guard let relayService = bridge.relayService,
              bridge.orchestration != nil else {
            return
        }
        let now = Date()
        if let last = lastClientConnectRelayReconcileAt,
           now.timeIntervalSince(last) < Self.clientConnectRelayReconcileCooldownSeconds {
            return
        }
        lastClientConnectRelayReconcileAt = now
        Task { [weak self] in
            guard let self else { return }
            let entries = await self.listThreadIndexEntries(includeArchived: true)
            await relayService.reconcileAgentActivities(entries: entries)
        }
    }

    private func validateOrchestrationProtocolHeader(_ headers: [String: String]) throws {
        guard let raw = ConnectAuthService.headerValue(Self.orchestrationProtocolHeader, in: headers),
              raw.trimmingCharacters(in: .whitespacesAndNewlines) == "\(Self.orchestrationProtocolVersion)" else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_orchestration_protocol")
        }
    }

    // MARK: - Effect RPC Dispatch

    private nonisolated static let streamingRPCTags: Set<String> = [
        "subscribeServerConfig",
        "subscribeServerLifecycle",
        "scheduledTasks.subscribe",
        "orchestration.subscribeShell",
        "orchestration.subscribeThread",
        "subscribeTerminalMetadata",
        "terminal.attach",
        "terminal.observe",
        "subscribeVcsStatus",
        "subscribeVcsBranch",
        "git.runStackedAction",
        "subscribeWorktreeSetup",
    ]

    nonisolated static func isStreamingRPCTag(_ tag: String) -> Bool {
        streamingRPCTags.contains(tag)
    }

    func handleRPCMessage(
        _ message: EffectRPCMessage,
        principal: ConnectAuthenticatedPrincipal,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void,
        registerStreamTask: @escaping @Sendable (_ requestId: EffectRPCRequestID, _ task: Task<Void, Never>) async -> Void,
        cancelStreamTask: @escaping @Sendable (_ requestId: EffectRPCRequestID) async -> Void,
        viewerId: String = "default"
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
                    await self.handleStreamingRPC(
                        id: id,
                        tag: tag,
                        payload: payload,
                        principal: principal,
                        viewerId: viewerId,
                        send: send
                    )
                }
                await registerStreamTask(id, task)
                return
            }
            do {
                let value = try await handleUnaryRPC(tag: tag, payload: payload, principal: principal, viewerId: viewerId)
                if discard == true {
                    await send(.exit(requestId: id, exit: .success(value: .null)))
                } else {
                    await send(.exit(requestId: id, exit: .success(value: value)))
                }
            } catch let terminalError as ConnectTerminalError {
                ConnectDiagLog.error("WS Terminal RPC failed tag=\(tag): \(terminalError)")
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: terminalError.rpcErrorJSON())])))
            } catch let vcsError as ConnectVCSError {
                ConnectDiagLog.error("WS VCS RPC failed tag=\(tag): \(vcsError)")
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: vcsError.rpcErrorJSON())])))
            } catch let projectError as ConnectProjectEntryError {
                ConnectDiagLog.error("WS Project RPC failed tag=\(tag): \(projectError)")
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: projectError.rpcErrorJSON())])))
            } catch let assetError as ConnectAssetRPCError {
                ConnectDiagLog.error("WS Asset RPC failed tag=\(tag): \(assetError)")
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: assetError.rpcErrorJSON())])))
            } catch let authError as ConnectAuthError {
                ConnectDiagLog.error("WS RPC failed tag=\(tag): \(authError)")
                let defaultScope = Self.defaultScopeForRPC(tag)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON(defaultScope: defaultScope))])))
            } catch {
                ConnectDiagLog.error("WS RPC error tag=\(tag): \(error.localizedDescription)")
                let defaultScope = Self.defaultScopeForRPC(tag)
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON(defaultScope: defaultScope)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
        }
    }

    private static func defaultScopeForRPC(_ tag: String) -> String {
        switch tag {
        case "orchestration.dispatchCommand", "orchestration.launchThread", "orchestration.forceStopThread",
             "attachments.createUploadUrl", "attachments.delete",
             "scheduledTasks.upsert", "scheduledTasks.delete", "scheduledTasks.runNow":
            return "orchestration:operate"
        case "server.listTextGeneratorModels":
            return "settings:write"
        case "subscribeTerminalMetadata", "terminal.observe":
            return "terminal:read"
        case "terminal.open", "terminal.attach", "terminal.write", "terminal.resize", "terminal.clear", "terminal.close":
            return "terminal:operate"
        case "projects.searchEntries", "projects.listEntries", "projects.readFile", "projects.searchContents",
             "filesystem.getMetadata", "review.getBranchCommits", "review.getDiffPreview", "review.getDiffFileContents":
            return "filesystem:read"
        case "vcs.pull", "vcs.switchRef", "vcs.createRef", "vcs.createWorktree", "vcs.removeWorktree",
             "vcs.init", "git.runStackedAction":
            return "source-control:write"
        case "worktreeSetup.cancel":
            return "orchestration:operate"
        default:
            return "orchestration:read"
        }
    }

    private func handleUnaryRPC(
        tag: String,
        payload: JSONValue,
        principal: ConnectAuthenticatedPrincipal,
        viewerId: String
    ) async throws -> JSONValue {
        switch tag {
        case "orchestration.dispatchCommand":
            try requireScope("orchestration:operate", principal: principal)
            guard let orchestration = bridge.orchestration else {
                return .object(["sequence": .int(nextSequence())])
            }
            let parsed = try await parseOrchestrationCommandWithPendingCleanup(payload)
            _ = try await orchestration.execute(parsed.command)
            for rawID in parsed.claimedPendingRawIDs {
                ConnectAttachmentStore.removeClaimedPendingSource(rawID: rawID)
            }
            return .object(["sequence": .int(nextSequence())])

        case "orchestration.launchThread":
            try requireScope("orchestration:operate", principal: principal)
            return try await handleLaunchThread(payload: payload)

        case "orchestration.forceStopThread":
            try requireScope("orchestration:operate", principal: principal)
            let threadID = try requireUUID("threadId", in: payload.objectValue)
            try await bridge.forceStopThread(threadID)
            return .object(["stopped": .bool(true)])

        case "orchestration.getTurnDiff":
            try requireScope("orchestration:read", principal: principal)
            let obj = payload.objectValue
            let threadID = try requireUUID("threadId", in: obj)
            guard let fromTurn = obj?["fromTurnCount"]?.intValue,
                  let toTurn = obj?["toTurnCount"]?.intValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let diff = try await bridge.getTurnDiff(threadID, fromTurn, toTurn)
            return try JSONValue.fromEncodable(diff)

        case "orchestration.getFullThreadDiff":
            try requireScope("orchestration:read", principal: principal)
            let obj = payload.objectValue
            let threadID = try requireUUID("threadId", in: obj)
            guard let toTurn = obj?["toTurnCount"]?.intValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let diff = try await bridge.getFullThreadDiff(threadID, toTurn)
            return try JSONValue.fromEncodable(diff)

        case "orchestration.getArchivedShellSnapshot":
            try requireScope("orchestration:read", principal: principal)
            return try await buildArchivedShellSnapshot()

        case "orchestration.getThreadFamily":
            try requireScope("orchestration:read", principal: principal)
            return .object([
                "snapshotSequence": .int(nextSequence()),
                "threads": .array([]),
            ])

        case "orchestration.getThreadTitles":
            try requireScope("orchestration:read", principal: principal)
            let requestedIDs = payload.objectValue?["threadIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var titles: [String: JSONValue] = [:]
            if bridge.orchestration != nil {
                let entries = await listThreadIndexEntries(includeArchived: true)
                let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id.uuidString.lowercased(), $0) })
                for rawID in requestedIDs {
                    let key = rawID.lowercased()
                    if let entry = byID[key] {
                        titles[rawID] = .string(entry.title)
                    }
                }
            }
            return .object(titles)

        case "orchestration.getThreadLinkMetadata":
            try requireScope("orchestration:read", principal: principal)
            let requestedIDs = payload.objectValue?["threadIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var metadata: [String: JSONValue] = [:]
            if bridge.orchestration != nil {
                let entries = await listThreadIndexEntries(includeArchived: true)
                let resolved = await resolveProjectsAndThreadMappings(entries: entries)
                let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id.uuidString.lowercased(), $0) })
                for rawID in requestedIDs {
                    let key = rawID.lowercased()
                    if let entry = byID[key] {
                        let resolvedPID = resolved.projectIDByThreadID[entry.id]
                            ?? entry.projectID?.uuidString.lowercased()
                        metadata[rawID] = .object([
                            "title": .string(entry.title),
                            "projectId": resolvedPID.map { .string($0) } ?? .null,
                        ])
                    }
                }
            }
            return .object(metadata)

        case "orchestration.getWorktreeThreadIds":
            try requireScope("orchestration:read", principal: principal)
            let worktreePath = payload.objectValue?["worktreePath"]?.stringValue ?? ""
            let entries = await listThreadIndexEntries(includeArchived: false)
            let matchingIDs = entries
                .filter { !$0.isArchived && $0.worktreePath == worktreePath }
                .map { JSONValue.string($0.id.uuidString.lowercased()) }
            return .object(["threadIds": .array(matchingIDs)])

        case "orchestration.getOlderSettledThreads":
            try requireScope("orchestration:read", principal: principal)
            return try await buildOlderSettledThreadsResponse(payload: payload)

        case "orchestration.getThreadProjection":
            try requireScope("orchestration:read", principal: principal)
            guard let threadID = try? requireUUID("threadId", in: payload.objectValue),
                  let thread = await bridge.orchestration?.thread(id: threadID) else {
                throw ConnectAuthError.invalidRequest(reason: "thread_not_found")
            }
            return try await buildV2ThreadProjection(thread: thread)

        case "orchestration.getTurnItem":
            try requireScope("orchestration:read", principal: principal)
            guard let obj = payload.objectValue,
                  let threadID = try? requireUUID("threadId", in: obj),
                  let itemID = obj["itemId"]?.stringValue,
                  let thread = await bridge.orchestration?.thread(id: threadID) else {
                throw ConnectAuthError.invalidRequest(reason: "thread_not_found")
            }
            let projection = try await buildV2ThreadProjection(thread: thread)
            let turnItems = projection["turnItems"]?.arrayValue ?? []
            guard let matched = turnItems.first(where: { $0["id"]?.stringValue == itemID }) else {
                throw ConnectAuthError.invalidRequest(reason: "turn_item_not_found")
            }
            return .object(["item": matched])

        case "projects.list":
            try requireScope("orchestration:read", principal: principal)
            let entries = (await listThreadIndexEntries(includeArchived: true))
                .filter { !Self.isEmptySideChatPlaceholder($0) }
            let resolved = await resolveProjectsAndThreadMappings(entries: entries)
            return .object([
                "projects": try JSONValue.fromEncodable(resolved.projects),
                "updatedAt": .string(ConnectAuthService.isoString(Date())),
            ])

        case "assets.createUrl":
            try requireScope("orchestration:read", principal: principal)
            return try await handleAssetsCreateURL(payload: payload)

        case "attachments.createUploadUrl":
            try requireScope("orchestration:operate", principal: principal)
            return try handleAttachmentsCreateUploadURL(payload: payload)

        case "attachments.delete":
            try requireScope("orchestration:operate", principal: principal)
            return try handleAttachmentsDelete(payload: payload)

        case "provider.list":
            try requireScope("orchestration:read", principal: principal)
            let providers = await buildServerProvidersJSON(nonBlockingCacheOnly: true)
            return .object(["providers": .array(providers)])

        case "scheduledTasks.list":
            try requireScope("orchestration:read", principal: principal)
            return await wireScheduledTasksPayload(await bridge.listScheduledTasks())

        case "scheduledTasks.upsert":
            try requireScope("orchestration:operate", principal: principal)
            let task = try await parseScheduledTaskUpsert(payload)
            let saved = try await bridge.upsertScheduledTask(task)
            let projects = await bridge.listProjects()
            let defaultProjectID = projects.first?.id ?? "00000000-0000-0000-0000-000000000000"
            return Self.wireScheduledTaskJSON(saved, projects: projects, defaultProjectID: defaultProjectID)

        case "scheduledTasks.delete":
            try requireScope("orchestration:operate", principal: principal)
            let id = try requireUUID("id", in: payload.objectValue)
            let deleted = try await bridge.deleteScheduledTask(id)
            return .object(["deleted": .bool(deleted)])

        case "scheduledTasks.runNow":
            try requireScope("orchestration:operate", principal: principal)
            let id = try requireUUID("id", in: payload.objectValue)
            let started = try await bridge.runScheduledTaskNow(id)
            return .object(["started": .bool(started)])

        case "server.getConfig":
            try requireScope("orchestration:read", principal: principal)
            return await buildServerConfigJSON(nonBlockingCacheOnly: true)

        case "server.getSettings":
            try requireScope("orchestration:read", principal: principal)
            return await buildServerSettingsJSON()

        case "server.refreshProviders":
            try requireScope("orchestration:read", principal: principal)
            let obj = payload.objectValue ?? [:]
            let instanceID = obj["instanceId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let cwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let fresh = obj["fresh"]?.boolValue ?? false
            let machineCatalog = obj["machineCatalog"]?.boolValue ?? false
            let workspaceSnapshotsOnDemand = obj["workspaceSnapshotsOnDemand"]?.boolValue ?? false
            let providerCatalogsOnDemand = obj["providerCatalogsOnDemand"]?.boolValue ?? false
            let usageLimitsCommand = obj["usageLimitsCommand"]?.boolValue ?? false
            let modelCatalogOnly = obj["modelCatalogOnly"]?.boolValue ?? false
            if obj["omitProviders"]?.boolValue == true, instanceID == nil || cwd == nil {
                notifyProviderConfigChanged()
                return .object(["providers": .array([])])
            }
            let providers = await buildServerProvidersJSON(
                instanceIDFilter: instanceID,
                cwd: cwd,
                forceRefresh: fresh,
                workspaceSnapshotsOnDemand: workspaceSnapshotsOnDemand,
                machineCatalog: machineCatalog,
                providerCatalogsOnDemand: providerCatalogsOnDemand && instanceID == nil,
                providerCatalogDigests: false,
                usageLimitsCommand: usageLimitsCommand,
                nonBlockingCacheOnly: !fresh && (modelCatalogOnly || (instanceID == nil && cwd == nil))
            )
            notifyProviderConfigChanged()
            return .object(["providers": .array(providers)])

        case "server.listTextGeneratorModels":
            guard principal.scopes.contains("settings:write") || principal.scopes.contains("orchestration:read") else {
                throw ConnectAuthError.insufficientScope(requiredScope: "settings:write")
            }
            return .object(["models": .array([])])

        case "server.reportClientActivity":
            try requireScope("orchestration:read", principal: principal)
            return .null

        case "server.probe":
            try requireScope("orchestration:read", principal: principal)
            return .object(["serverTime": .string(ConnectAuthService.isoString(Date()))])

        case "terminal.open":
            try requireScope("terminal:operate", principal: principal)
            let (threadId, terminalId) = try Self.parseTerminalSessionIDs(payload)
            guard let cwd = payload.objectValue?["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_terminal_open_cwd")
            }
            try await authorizeWorkspacePath(cwd)
            let worktreePath = payload.objectValue?["worktreePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if let worktreePath {
                try await authorizeWorkspacePath(worktreePath)
            }
            let cols = payload.objectValue?["cols"]?.intValue
            let rows = payload.objectValue?["rows"]?.intValue
            let env = Self.parseTerminalEnv(payload.objectValue?["env"])
            let manager = await resolveTerminalManager()
            return try await MainActor.run {
                try manager.open(
                    threadId: threadId,
                    terminalId: terminalId,
                    cwd: cwd,
                    worktreePath: worktreePath,
                    cols: cols,
                    rows: rows,
                    env: env
                )
            }

        case "terminal.write":
            try requireScope("terminal:operate", principal: principal)
            let (threadId, terminalId) = try Self.parseTerminalSessionIDs(payload)
            guard let obj = payload.objectValue,
                  let data = obj["data"]?.stringValue else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_terminal_write")
            }
            let binary = obj["binary"]?.boolValue ?? false
            let reply = obj["reply"]?.boolValue ?? false
            let expectedPid = obj["expectedPid"]?.intValue
            let plainWrite = obj["plainWrite"]?.stringValue
            if plainWrite == "abort" && data.isEmpty {
                return .null
            }
            let manager = await resolveTerminalManager()
            try await MainActor.run {
                try manager.write(
                    threadId: threadId,
                    terminalId: terminalId,
                    data: data,
                    binary: binary,
                    reply: reply,
                    expectedPid: expectedPid,
                    viewerId: viewerId
                )
            }
            return .null

        case "terminal.resize":
            try requireScope("terminal:operate", principal: principal)
            let (threadId, terminalId) = try Self.parseTerminalSessionIDs(payload)
            guard let obj = payload.objectValue,
                  let cols = obj["cols"]?.intValue,
                  let rows = obj["rows"]?.intValue,
                  cols >= 1, cols <= 1000, rows >= 1, rows <= 500 else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_terminal_resize")
            }
            let manager = await resolveTerminalManager()
            try await MainActor.run {
                try manager.resize(
                    threadId: threadId,
                    terminalId: terminalId,
                    cols: cols,
                    rows: rows,
                    viewerId: viewerId
                )
            }
            return .null

        case "terminal.clear":
            try requireScope("terminal:operate", principal: principal)
            let (threadId, terminalId) = try Self.parseTerminalSessionIDs(payload)
            let manager = await resolveTerminalManager()
            try await MainActor.run {
                try manager.clear(threadId: threadId, terminalId: terminalId)
            }
            return .null

        case "terminal.close":
            try requireScope("terminal:operate", principal: principal)
            guard let obj = payload.objectValue,
                  let threadId = obj["threadId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !threadId.isEmpty else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_terminal_close")
            }
            let terminalId = obj["terminalId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let manager = await resolveTerminalManager()
            try await MainActor.run {
                try manager.close(threadId: threadId, terminalId: terminalId)
            }
            return .null

        case "vcs.listRefs":
            try requireScope("orchestration:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await vcsService.listRefs(payload: payload)

        case "vcs.refreshStatus":
            try requireScope("orchestration:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await vcsService.refreshStatus(payload: payload)

        case "vcs.refreshBranch":
            try requireScope("orchestration:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await vcsService.refreshBranch(payload: payload)

        case "vcs.pull":
            try requireScope("source-control:write", principal: principal)
            let cwd = try await authorizePayloadCwd(payload)
            let result = try await vcsService.pull(payload: payload)
            if let cwd { invalidateDirectoryCaches(for: cwd) }
            return result

        case "vcs.switchRef":
            try requireScope("source-control:write", principal: principal)
            let cwd = try await authorizePayloadCwd(payload)
            let result = try await vcsService.switchRef(payload: payload)
            if let cwd { invalidateDirectoryCaches(for: cwd) }
            return result

        case "vcs.createRef":
            try requireScope("source-control:write", principal: principal)
            let cwd = try await authorizePayloadCwd(payload)
            let result = try await vcsService.createRef(payload: payload)
            if let cwd { invalidateDirectoryCaches(for: cwd) }
            return result

        case "vcs.createWorktree":
            try requireScope("source-control:write", principal: principal)
            let cwd = try await authorizePayloadCwd(payload)!
            if let requestedPath = payload.objectValue?["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                try await authorizeWorktreeDestinationPath(requestedPath, parentRepoCwd: cwd)
            }
            let result = try await vcsService.createWorktree(payload: payload)
            if let createdPath = result["worktree"]?["path"]?.stringValue {
                recordRegisteredWorktreeRoot(createdPath)
            }
            invalidateDirectoryCaches(for: cwd)
            return result

        case "vcs.removeWorktree":
            try requireScope("source-control:write", principal: principal)
            let cwd = try await authorizePayloadCwd(payload)!
            let result = try await vcsService.removeWorktree(payload: payload)
            invalidateDirectoryCaches(for: cwd)
            return result

        case "vcs.init":
            try requireScope("source-control:write", principal: principal)
            let cwd = try await authorizePayloadCwd(payload)!
            let result = try await vcsService.initRepo(payload: payload)
            invalidateDirectoryCaches(for: cwd)
            return result

        case "worktreeSetup.cancel":
            try requireScope("orchestration:operate", principal: principal)
            return .object(["cancelled": .bool(false)])

        case "review.getBranchCommits":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await vcsService.getBranchCommits(payload: payload)

        case "review.getDiffPreview":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await vcsService.getDiffPreview(payload: payload)

        case "review.getDiffFileContents":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await vcsService.getDiffFileContents(payload: payload)

        case "projects.searchEntries":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await workspaceEntriesService.searchEntries(payload: payload)

        case "projects.listEntries":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await workspaceEntriesService.listEntries(payload: payload)

        case "projects.readFile":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await workspaceEntriesService.readFile(payload: payload)

        case "projects.searchContents":
            try requireScope("filesystem:read", principal: principal)
            try await authorizePayloadCwd(payload)
            return try await workspaceEntriesService.searchContents(payload: payload)

        case "filesystem.getMetadata":
            try requireScope("filesystem:read", principal: principal)
            let paths = payload.objectValue?["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
            for rawPath in paths {
                let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                try await authorizeWorkspacePath(trimmed)
            }
            return await workspaceEntriesService.getMetadata(payload: payload)

        default:
            throw ConnectAuthError.invalidRequest(reason: "unsupported_method:\(tag)")
        }
    }

    private static func parseTerminalSessionIDs(_ payload: JSONValue) throws -> (threadId: String, terminalId: String) {
        guard let obj = payload.objectValue,
              let threadId = obj["threadId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !threadId.isEmpty,
              let terminalId = obj["terminalId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !terminalId.isEmpty,
              terminalId.count <= 128 else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_terminal_session_id")
        }
        return (threadId, terminalId)
    }

    private static func parseTerminalEnv(_ value: JSONValue?) -> [String: String]? {
        guard let obj = value?.objectValue else { return nil }
        var env: [String: String] = [:]
        for (key, val) in obj.prefix(128) {
            if let str = val.stringValue {
                env[key] = str
            }
        }
        return env
    }

    private func forwardSubscriptionStream(
        requestID: EffectRPCRequestID,
        initialEvent: JSONValue,
        stream: AsyncStream<JSONValue>,
        cancel: @escaping @Sendable () async -> Void,
        shouldEmit: (@Sendable (JSONValue) -> Bool)? = nil,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void
    ) async {
        await send(.chunk(requestId: requestID, values: [initialEvent]))
        await withTaskCancellationHandler {
            for await event in stream {
                if Task.isCancelled { break }
                if let shouldEmit, !shouldEmit(event) {
                    continue
                }
                await send(.chunk(requestId: requestID, values: [event]))
            }
        } onCancel: {
            Task { await cancel() }
        }
        await cancel()
        if !Task.isCancelled {
            await send(.exit(requestId: requestID, exit: .success(value: .null)))
        }
    }

    private func handleStreamingRPC(
        id: EffectRPCRequestID,
        tag: String,
        payload: JSONValue,
        principal: ConnectAuthenticatedPrincipal,
        viewerId: String,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void
    ) async {
        let requiredScope = Self.defaultScopeForRPC(tag)
        guard principal.scopes.contains(requiredScope) else {
            let errJSON = ConnectAuthError.insufficientScope(requiredScope: requiredScope).rpcErrorJSON(defaultScope: requiredScope)
            await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            return
        }

        if tag == "subscribeTerminalMetadata" {
            let manager = await resolveTerminalManager()
            let subscription = await MainActor.run { manager.subscribeMetadata() }
            await forwardSubscriptionStream(
                requestID: id,
                initialEvent: subscription.initialEvent,
                stream: subscription.stream,
                cancel: subscription.cancel,
                send: send
            )
            return
        }

        if tag == "terminal.attach" || tag == "terminal.observe" {
            do {
                let (threadId, terminalId) = try Self.parseTerminalSessionIDs(payload)
                let obj = payload.objectValue ?? [:]
                let maxHistoryBytes = obj["maxHistoryBytes"]?.intValue
                let manager = await resolveTerminalManager()
                let attachResult: ConnectTerminalAttachResult
                if tag == "terminal.attach" {
                    let cwd = obj["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    if let cwd {
                        try await authorizeWorkspacePath(cwd)
                    }
                    let worktreePath = obj["worktreePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    if let worktreePath {
                        try await authorizeWorkspacePath(worktreePath)
                    }
                    let cols = obj["cols"]?.intValue
                    let rows = obj["rows"]?.intValue
                    let env = Self.parseTerminalEnv(obj["env"])
                    let restartIfNotRunning = obj["restartIfNotRunning"]?.boolValue ?? false
                    let resume = obj["resume"]?.boolValue ?? false
                    attachResult = try await MainActor.run {
                        try manager.attach(
                            threadId: threadId,
                            terminalId: terminalId,
                            cwd: cwd,
                            worktreePath: worktreePath,
                            cols: cols,
                            rows: rows,
                            env: env,
                            restartIfNotRunning: restartIfNotRunning,
                            resume: resume,
                            maxHistoryBytes: maxHistoryBytes,
                            viewerId: viewerId
                        )
                    }
                } else {
                    attachResult = try await MainActor.run {
                        try manager.observe(
                            threadId: threadId,
                            terminalId: terminalId,
                            maxHistoryBytes: maxHistoryBytes
                        )
                    }
                }
                let snapshotSeq = attachResult.snapshotSequence
                let shouldEmitFilter: (@Sendable (JSONValue) -> Bool)? = snapshotSeq.map { snapSeq in
                    { @Sendable event in
                        if let seq = event["sequence"]?.intValue,
                           let type = event["type"]?.stringValue,
                           type != "restarted", type != "closed", type != "error",
                           seq <= snapSeq {
                            return false
                        }
                        return true
                    }
                }
                await forwardSubscriptionStream(
                    requestID: id,
                    initialEvent: attachResult.initialEvent,
                    stream: attachResult.stream,
                    cancel: attachResult.cancel,
                    shouldEmit: shouldEmitFilter,
                    send: send
                )
            } catch let terminalError as ConnectTerminalError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: terminalError.rpcErrorJSON())])))
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON(defaultScope: requiredScope))])))
            } catch {
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON(defaultScope: requiredScope)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
            return
        }

        if tag == "subscribeServerConfig" {
            let obj = payload.objectValue ?? [:]
            let workspaceSnapshotsOnDemand = obj["workspaceSnapshotsOnDemand"]?.boolValue ?? false
            let providerCatalogsOnDemand = obj["providerCatalogsOnDemand"]?.boolValue ?? false
            let providerCatalogDigests = obj["providerCatalogDigests"]?.boolValue ?? false
            let providerStatusDeltas = obj["providerStatusDeltas"]?.boolValue ?? false
            let usageLimitsCommand = obj["usageLimitsCommand"]?.boolValue ?? false

            let listenerID = UUID()
            let (wakeups, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            serverConfigStreamListeners[listenerID] = continuation
            defer {
                serverConfigStreamListeners.removeValue(forKey: listenerID)
                continuation.finish()
            }

            let config = await buildServerConfigJSON(
                workspaceSnapshotsOnDemand: workspaceSnapshotsOnDemand,
                providerCatalogsOnDemand: providerCatalogsOnDemand,
                providerCatalogDigests: providerCatalogDigests,
                usageLimitsCommand: usageLimitsCommand,
                nonBlockingCacheOnly: true
            )
            var lastProviders = config["providers"]?.arrayValue ?? []
            let providerCount = lastProviders.count
            let modelCount = lastProviders.reduce(0) { $0 + ($1["models"]?.arrayValue?.count ?? 0) }
            ConnectDiagLog.info("WS subscribeServerConfig snapshot -> providers=\(providerCount) totalModels=\(modelCount)")
            await send(.chunk(requestId: id, values: [
                .object([
                    "version": .int(1),
                    "type": .string("snapshot"),
                    "config": config,
                ]),
            ]))

            await withTaskCancellationHandler {
                for await _ in wakeups {
                    if Task.isCancelled { break }
                    let nextProviders = await buildServerProvidersJSON(
                        workspaceSnapshotsOnDemand: workspaceSnapshotsOnDemand,
                        providerCatalogsOnDemand: providerCatalogsOnDemand,
                        providerCatalogDigests: providerCatalogDigests,
                        usageLimitsCommand: usageLimitsCommand,
                        nonBlockingCacheOnly: true
                    )
                    guard nextProviders != lastProviders else { continue }
                    let event: JSONValue
                    if providerStatusDeltas {
                        let deltas = Self.buildServerProviderDeltasJSON(
                            previous: lastProviders,
                            next: nextProviders
                        )
                        event = .object([
                            "version": .int(1),
                            "type": .string("providerStatusDeltas"),
                            "payload": .object([
                                "providers": .array(deltas),
                            ]),
                        ])
                    } else {
                        event = .object([
                            "version": .int(1),
                            "type": .string("providerStatuses"),
                            "payload": .object([
                                "providers": .array(nextProviders),
                            ]),
                        ])
                    }
                    lastProviders = nextProviders
                    await send(.chunk(requestId: id, values: [event]))
                }
            } onCancel: {
                continuation.finish()
            }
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
            let payloadJSON = await wireScheduledTasksPayload(await bridge.listScheduledTasks())
            await send(.chunk(requestId: id, values: [payloadJSON]))
            await waitUntilCancelled()
            return
        }

        if tag == "orchestration.subscribeShell" {
            let obj = payload.objectValue ?? [:]
            let afterSequence = obj["afterSequence"]?.intValue
            let knownProjectIdentities = obj["knownProjectIdentities"]?.stringValue?.nilIfEmpty
            let httpSnapshotFallback = obj["httpSnapshotFallback"]?.boolValue ?? false
            let omitIdleSubagents = obj["omitIdleSubagents"]?.boolValue ?? false
            let omitOlderSettled = obj["omitOlderSettled"]?.boolValue ?? false
            let requestCompletionMarker = obj["requestCompletionMarker"]?.boolValue ?? true
            do {
                try await streamShellSubscription(
                    requestID: id,
                    afterSequence: afterSequence,
                    knownProjectIdentities: knownProjectIdentities,
                    httpSnapshotFallback: httpSnapshotFallback,
                    omitIdleSubagents: omitIdleSubagents,
                    omitOlderSettled: omitOlderSettled,
                    requestCompletionMarker: requestCompletionMarker,
                    send: send
                )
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
            let obj = payload.objectValue ?? [:]
            guard let threadIDStr = obj["threadId"]?.stringValue,
                  let threadID = UUID(uuidString: threadIDStr) else {
                let errJSON = ConnectAuthError.invalidRequest(reason: "Missing threadId").rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                return
            }
            let options = ThreadSubscriptionOptions(
                afterSequence: obj["afterSequence"]?.intValue,
                requestCompletionMarker: obj["requestCompletionMarker"]?.boolValue ?? true,
                acceptBoundedSnapshot: obj["acceptBoundedSnapshot"]?.boolValue ?? false,
                acceptDeferredWork: obj["acceptDeferredWork"]?.boolValue ?? false,
                acceptCompactTurnItems: obj["acceptCompactTurnItems"]?.boolValue ?? false,
                acceptDedupedBodies: obj["acceptDedupedBodies"]?.boolValue ?? false,
                compactIds: obj["acceptCompactIds"]?.boolValue ?? false
            )
            do {
                let shouldWait = try await streamThreadUpdates(
                    threadID: threadID,
                    options: options,
                    requestID: id,
                    send: send
                )
                if shouldWait {
                    await waitUntilCancelled()
                }
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON())])))
            } catch let notFoundError as ConnectThreadProjectionNotFoundError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: notFoundError.rpcErrorJSON())])))
            } catch {
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
            return
        }

        if tag == "subscribeVcsStatus" {
            guard let cwd = payload.objectValue?["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else {
                let errJSON = ConnectVCSError.gitManager(operation: "subscribeVcsStatus", cwd: "", detail: "Missing cwd.").rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                return
            }
            do {
                try await authorizeWorkspacePath(cwd)
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON(defaultScope: requiredScope))])))
                return
            } catch {
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON(defaultScope: requiredScope)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                return
            }
            let includeRemote = payload.objectValue?["includeRemote"]?.boolValue ?? true
            let subscription = await vcsService.subscribeStatus(cwd: cwd, includeRemote: includeRemote)
            await forwardSubscriptionStream(
                requestID: id,
                initialEvent: subscription.initialSnapshot,
                stream: subscription.stream,
                cancel: subscription.cancel,
                send: send
            )
            return
        }

        if tag == "subscribeVcsBranch" {
            guard let cwd = payload.objectValue?["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else {
                let errJSON = ConnectVCSError.gitManager(operation: "subscribeVcsBranch", cwd: "", detail: "Missing cwd.").rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                return
            }
            do {
                try await authorizeWorkspacePath(cwd)
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON(defaultScope: requiredScope))])))
                return
            } catch {
                let errJSON = ConnectAuthError.internalError(reason: error.localizedDescription).rpcErrorJSON(defaultScope: requiredScope)
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
                return
            }
            let subscription = await vcsService.subscribeBranch(cwd: cwd)
            await forwardSubscriptionStream(
                requestID: id,
                initialEvent: subscription.initialStatus,
                stream: subscription.stream,
                cancel: subscription.cancel,
                send: send
            )
            return
        }

        if tag == "git.runStackedAction" {
            do {
                let cwd = try await authorizePayloadCwd(payload)
                try await vcsService.runStackedAction(payload: payload) { event in
                    await send(.chunk(requestId: id, values: [event]))
                }
                if let cwd {
                    invalidateDirectoryCaches(for: cwd)
                }
                if !Task.isCancelled {
                    await send(.exit(requestId: id, exit: .success(value: .null)))
                }
            } catch let authError as ConnectAuthError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: authError.rpcErrorJSON(defaultScope: requiredScope))])))
            } catch let vcsError as ConnectVCSError {
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: vcsError.rpcErrorJSON())])))
            } catch {
                let errJSON = ConnectVCSError.gitManager(
                    operation: "git.runStackedAction",
                    cwd: payload.objectValue?["cwd"]?.stringValue ?? "",
                    detail: error.localizedDescription
                ).rpcErrorJSON()
                await send(.exit(requestId: id, exit: .failure(cause: [.fail(error: errJSON)])))
            }
            return
        }

        if tag == "subscribeWorktreeSetup" {
            await waitUntilCancelled()
            return
        }
    }

    private func waitUntilCancelled() async {
        if Task.isCancelled { return }
        let waiter = ConnectCancellationWaiter()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.install(continuation)
            }
        } onCancel: {
            waiter.cancel()
        }
    }

    private struct ConnectThreadProjectionNotFoundError: Error, Sendable {
        var threadID: UUID

        func rpcErrorJSON() -> JSONValue {
            .object([
                "_tag": .string("OrchestrationV2GetThreadProjectionError"),
                "threadId": .string(threadID.uuidString.lowercased()),
                "message": .string("Failed to load orchestration V2 thread \(threadID.uuidString.lowercased())"),
            ])
        }
    }

    private struct ThreadSubscriptionOptions: Sendable {
        var afterSequence: Int?
        var requestCompletionMarker: Bool
        var acceptBoundedSnapshot: Bool
        var acceptDeferredWork: Bool
        var acceptCompactTurnItems: Bool
        var acceptDedupedBodies: Bool
        var compactIds: Bool
    }

    // MARK: - Shared Orchestration Event Fan-out & Sequence Replay

    private enum ThreadStreamWakeup: Sendable {
        case event(OrchestrationEvent)
        case flushDelta
    }

    private enum ShellStreamWakeup: Sendable {
        case event(OrchestrationEvent)
        case flushDelta(threadID: UUID)
    }

    private func ensureEventObserverStarted() async {
        guard !eventObserverStarted, let orchestration = bridge.orchestration else { return }
        eventObserverStarted = true
        let stream = await orchestration.eventStream(for: nil)
        eventObserverTask = Task { [weak self] in
            for await event in stream {
                if Task.isCancelled { break }
                await self?.ingestOrchestrationEvent(event)
            }
        }
    }

    private static func eventThreadID(_ event: OrchestrationEvent) -> UUID {
        switch event {
        case let .threadCreated(thread), let .threadUpdated(thread), let .threadSnapshot(thread):
            return thread.id
        case let .threadDeleted(threadID):
            return threadID
        case let .turnStarted(threadID, _),
             let .turnFinished(threadID, _),
             let .turnDelta(threadID, _, _),
             let .runtimeRequestOpened(threadID, _, _, _, _, _),
             let .runtimeRequestResolved(threadID, _, _),
             let .checkpointRestored(threadID, _, _):
            return threadID
        }
    }

    private func ingestOrchestrationEvent(_ event: OrchestrationEvent) async {
        let threadID = Self.eventThreadID(event)
        if case .turnDelta = event {
            for cont in shellStreamListeners.values {
                cont.yield(.event(event))
            }
            if let listeners = threadStreamListeners[threadID] {
                for cont in listeners.values {
                    cont.yield(.event(event))
                }
            }
            return
        }

        let seq = nextSequence()
        if case .threadDeleted = event {
            shellDeltaRing.append(ShellDeltaEntry(sequence: seq, threadID: threadID, event: event))
        } else {
            shellDeltaRing.removeAll { entry in
                if case .threadDeleted = entry.event { return false }
                return entry.threadID == threadID
            }
            shellDeltaRing.append(ShellDeltaEntry(sequence: seq, threadID: threadID, event: event))
        }
        if shellDeltaRing.count > Self.maxShellDeltaRingEntries {
            let overflow = shellDeltaRing.count - Self.maxShellDeltaRingEntries
            for dropped in shellDeltaRing.prefix(overflow) {
                shellOldestPrunedSequence = max(shellOldestPrunedSequence, dropped.sequence)
            }
            shellDeltaRing.removeFirst(overflow)
        }

        for cont in shellStreamListeners.values {
            cont.yield(.event(event))
        }
        let hasActiveThreadListeners = !(threadStreamListeners[threadID]?.isEmpty ?? true)
        if let listeners = threadStreamListeners[threadID] {
            for cont in listeners.values {
                cont.yield(.event(event))
            }
        }
        if !hasActiveThreadListeners, threadHistoryByID[threadID] != nil {
            await recordBackgroundThreadEvent(event, threadID: threadID, sequence: seq)
        }
    }

    private func canResumeShell(afterSequence: Int) -> Bool {
        guard afterSequence >= 1, afterSequence <= sequenceCounter else { return false }
        return afterSequence >= shellOldestPrunedSequence
    }

    private func recordInitialThreadHistory(
        threadID: UUID,
        snapshotSequence: Int,
        fullProjection: JSONValue,
        projectID: String?
    ) {
        let now = Date()
        if threadHistoryByID.count >= Self.maxThreadSequenceEntries,
           threadHistoryByID[threadID] == nil,
           let oldest = threadHistoryByID.min(by: { $0.value.lastAccessAt < $1.value.lastAccessAt })?.key {
            threadHistoryByID.removeValue(forKey: oldest)
        }
        threadHistoryByID[threadID] = ThreadSequenceHistory(
            baseSequence: snapshotSequence,
            latestSequence: snapshotSequence,
            oldestPrunedSequence: snapshotSequence,
            lastDiffState: ProjectionDiffState(projection: fullProjection),
            cachedProjectID: projectID,
            bufferedEvents: [],
            bufferedBytes: 0,
            lastAccessAt: now
        )
    }

    private func appendBufferedThreadEvents(
        _ domainEvents: [JSONValue],
        threadID: UUID,
        nextState: ProjectionDiffState,
        sequenceOverride: Int? = nil
    ) {
        guard var history = threadHistoryByID[threadID] else { return }
        history.lastAccessAt = Date()
        history.lastDiffState = nextState
        if domainEvents.isEmpty {
            if let seq = sequenceOverride {
                history.latestSequence = max(history.latestSequence, seq)
            }
            threadHistoryByID[threadID] = history
            return
        }
        for ev in domainEvents {
            let evSeq = ev["sequence"]?.intValue ?? sequenceOverride ?? history.latestSequence
            let byteCount = (try? JSONEncoder().encode(ev).count) ?? 256
            history.bufferedEvents.append(BufferedThreadEvent(sequence: evSeq, json: ev, byteCount: byteCount))
            history.bufferedBytes += byteCount
            history.latestSequence = max(history.latestSequence, evSeq)
        }
        while history.bufferedEvents.count > Self.maxThreadReplayEvents || history.bufferedBytes > Self.maxThreadReplayBytes {
            let dropped = history.bufferedEvents.removeFirst()
            history.bufferedBytes -= dropped.byteCount
            history.oldestPrunedSequence = max(history.oldestPrunedSequence, dropped.sequence)
        }
        threadHistoryByID[threadID] = history
    }

    private func invalidateThreadHistoryReplay(threadID: UUID, sequence: Int) {
        guard var history = threadHistoryByID[threadID] else { return }
        history.bufferedEvents.removeAll()
        history.bufferedBytes = 0
        history.oldestPrunedSequence = max(history.oldestPrunedSequence, sequence)
        history.latestSequence = max(history.latestSequence, sequence)
        history.lastAccessAt = Date()
        threadHistoryByID[threadID] = history
    }

    private func recordBackgroundThreadEvent(
        _ event: OrchestrationEvent,
        threadID: UUID,
        sequence: Int
    ) async {
        guard let history = threadHistoryByID[threadID] else { return }
        let now = Date()
        switch event {
        case .threadDeleted:
            let isoNow = ConnectAuthService.isoString(now)
            let deletedEvent: JSONValue = .object([
                "kind": .string("event"),
                "sequence": .int(sequence),
                "event": .object([
                    "id": .string(UUID().uuidString.lowercased()),
                    "threadId": .string(threadID.uuidString.lowercased()),
                    "occurredAt": .string(isoNow),
                    "type": .string("thread.deleted"),
                    "payload": history.lastDiffState.threadJSON,
                ]),
            ])
            appendBufferedThreadEvents([deletedEvent], threadID: threadID, nextState: history.lastDiffState, sequenceOverride: sequence)
        case let .threadCreated(thread), let .threadUpdated(thread), let .threadSnapshot(thread):
            guard let projection = try? await buildV2ThreadProjection(
                thread: thread,
                now: now,
                preResolvedProjectID: history.cachedProjectID
            ) else {
                invalidateThreadHistoryReplay(threadID: threadID, sequence: sequence)
                return
            }
            let nextState = ProjectionDiffState(projection: projection)
            if let domainEvents = diffProjectionEvents(
                from: history.lastDiffState,
                to: nextState,
                threadID: threadID,
                occurredAt: now
            ) {
                appendBufferedThreadEvents(domainEvents, threadID: threadID, nextState: nextState, sequenceOverride: sequence)
            } else {
                invalidateThreadHistoryReplay(threadID: threadID, sequence: sequence)
            }
        case .turnStarted, .turnFinished, .runtimeRequestOpened, .runtimeRequestResolved, .checkpointRestored:
            guard let latest = await bridge.orchestration?.thread(id: threadID),
                  let projection = try? await buildV2ThreadProjection(
                      thread: latest,
                      now: now,
                      preResolvedProjectID: history.cachedProjectID
                  ) else {
                invalidateThreadHistoryReplay(threadID: threadID, sequence: sequence)
                return
            }
            let nextState = ProjectionDiffState(projection: projection)
            if let domainEvents = diffProjectionEvents(
                from: history.lastDiffState,
                to: nextState,
                threadID: threadID,
                occurredAt: now
            ) {
                appendBufferedThreadEvents(domainEvents, threadID: threadID, nextState: nextState, sequenceOverride: sequence)
            } else {
                invalidateThreadHistoryReplay(threadID: threadID, sequence: sequence)
            }
        case .turnDelta:
            break
        }
    }

    private func streamShellSubscription(
        requestID: EffectRPCRequestID,
        afterSequence: Int?,
        knownProjectIdentities: String?,
        httpSnapshotFallback: Bool,
        omitIdleSubagents: Bool,
        omitOlderSettled: Bool,
        requestCompletionMarker: Bool,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void
    ) async throws {
        await ensureEventObserverStarted()
        let listenerID = UUID()
        let (wakeups, continuation) = AsyncStream<ShellStreamWakeup>.makeStream(bufferingPolicy: .bufferingNewest(256))
        shellStreamListeners[listenerID] = continuation
        var pendingFlushTasks: [UUID: Task<Void, Never>] = [:]
        defer {
            shellStreamListeners.removeValue(forKey: listenerID)
            for task in pendingFlushTasks.values { task.cancel() }
            continuation.finish()
        }

        var knownProjectIDs: Set<String> = []
        if let afterSequence, canResumeShell(afterSequence: afterSequence) {
            var needsIdentityRefresh = false
            if let knownProjectIdentities {
                let projects = await resolveCurrentProjectsForIdentities()
                if Self.projectIdentitiesDigest(projects: projects) != knownProjectIdentities {
                    needsIdentityRefresh = true
                }
                knownProjectIDs = Set(projects.map { $0.id.lowercased() })
            }
            if !needsIdentityRefresh {
                let missed = shellDeltaRing.filter { $0.sequence > afterSequence }
                var replayChunks: [JSONValue] = []
                for entry in missed {
                    if let result = try? await serializeShellEvents(
                        entry.event,
                        knownProjectIDs: knownProjectIDs,
                        sequenceOverride: entry.sequence,
                        omitIdleSubagents: omitIdleSubagents
                    ) {
                        knownProjectIDs = result.knownProjectIDs
                        replayChunks.append(contentsOf: result.events)
                    }
                }
                if requestCompletionMarker {
                    replayChunks.append(.object(["kind": .string("synchronized")]))
                }
                if !replayChunks.isEmpty {
                    await send(.chunk(requestId: requestID, values: replayChunks))
                }
            } else if httpSnapshotFallback {
                await send(.chunk(requestId: requestID, values: [.object(["kind": .string("snapshot-required")])]))
                return
            } else {
                let snapshot = try await buildShellSnapshot(
                    omitIdleSubagents: omitIdleSubagents,
                    omitOlderSettled: omitOlderSettled,
                    includeProjectIdentities: false
                )
                knownProjectIDs = Set(snapshot["projects"]?.arrayValue?.compactMap { $0["id"]?.stringValue?.lowercased() } ?? [])
                var initialChunks: [JSONValue] = [.object(["kind": .string("snapshot"), "snapshot": snapshot])]
                if requestCompletionMarker {
                    initialChunks.append(.object(["kind": .string("synchronized")]))
                }
                await send(.chunk(requestId: requestID, values: initialChunks))
            }
        } else if afterSequence != nil && httpSnapshotFallback {
            await send(.chunk(requestId: requestID, values: [.object(["kind": .string("snapshot-required")])]))
            return
        } else {
            let snapshot = try await buildShellSnapshot(
                omitIdleSubagents: omitIdleSubagents,
                omitOlderSettled: omitOlderSettled,
                includeProjectIdentities: false
            )
            knownProjectIDs = Set(snapshot["projects"]?.arrayValue?.compactMap { $0["id"]?.stringValue?.lowercased() } ?? [])
            var initialChunks: [JSONValue] = [.object(["kind": .string("snapshot"), "snapshot": snapshot])]
            if requestCompletionMarker {
                initialChunks.append(.object(["kind": .string("synchronized")]))
            }
            await send(.chunk(requestId: requestID, values: initialChunks))
        }

        guard let orchestration = bridge.orchestration else { return }
        // Reconcile stranded Relay Live Activities right after delivering the initial shell snapshot on client reconnect.
        triggerRelayReconcileOnClientConnect()
        var lastDeltaPushAtByThread: [UUID: Date] = [:]

        for await wakeup in wakeups {
            if Task.isCancelled { break }
            switch wakeup {
            case let .event(event):
                switch event {
                case .threadCreated, .threadUpdated, .threadSnapshot, .threadDeleted:
                    if let result = try? await serializeShellEvents(
                        event,
                        knownProjectIDs: knownProjectIDs,
                        omitIdleSubagents: omitIdleSubagents
                    ) {
                        knownProjectIDs = result.knownProjectIDs
                        if !result.events.isEmpty {
                            await send(.chunk(requestId: requestID, values: result.events))
                        }
                    }
                case let .turnStarted(threadID, _),
                     let .turnFinished(threadID, _),
                     let .runtimeRequestOpened(threadID, _, _, _, _, _),
                     let .runtimeRequestResolved(threadID, _, _),
                     let .checkpointRestored(threadID, _, _):
                    pendingFlushTasks.removeValue(forKey: threadID)?.cancel()
                    lastDeltaPushAtByThread[threadID] = Date()
                    if let thread = await orchestration.thread(id: threadID),
                       let result = try? await serializeShellEvents(
                           .threadUpdated(thread),
                           knownProjectIDs: knownProjectIDs,
                           omitIdleSubagents: omitIdleSubagents
                       ) {
                        knownProjectIDs = result.knownProjectIDs
                        if !result.events.isEmpty {
                            await send(.chunk(requestId: requestID, values: result.events))
                        }
                    }
                case let .turnDelta(threadID, _, _):
                    let now = Date()
                    let last = lastDeltaPushAtByThread[threadID] ?? .distantPast
                    if now.timeIntervalSince(last) >= 0.45 {
                        pendingFlushTasks.removeValue(forKey: threadID)?.cancel()
                        lastDeltaPushAtByThread[threadID] = now
                        if let thread = await orchestration.thread(id: threadID),
                           let result = try? await serializeShellEvents(
                               .threadUpdated(thread),
                               knownProjectIDs: knownProjectIDs,
                               omitIdleSubagents: omitIdleSubagents
                           ) {
                            knownProjectIDs = result.knownProjectIDs
                            if !result.events.isEmpty {
                                await send(.chunk(requestId: requestID, values: result.events))
                            }
                        }
                    } else if pendingFlushTasks[threadID] == nil {
                        pendingFlushTasks[threadID] = Task {
                            try? await Task.sleep(nanoseconds: 450_000_000)
                            if !Task.isCancelled {
                                continuation.yield(.flushDelta(threadID: threadID))
                            }
                        }
                    }
                }

            case let .flushDelta(threadID):
                pendingFlushTasks.removeValue(forKey: threadID)
                lastDeltaPushAtByThread[threadID] = Date()
                if let thread = await orchestration.thread(id: threadID),
                   let result = try? await serializeShellEvents(
                       .threadUpdated(thread),
                       knownProjectIDs: knownProjectIDs,
                       omitIdleSubagents: omitIdleSubagents
                   ) {
                    knownProjectIDs = result.knownProjectIDs
                    if !result.events.isEmpty {
                        await send(.chunk(requestId: requestID, values: result.events))
                    }
                }
            }
        }
    }

    private func streamThreadUpdates(
        threadID: UUID,
        options: ThreadSubscriptionOptions,
        requestID: EffectRPCRequestID,
        send: @escaping @Sendable (EffectRPCMessage) async -> Void
    ) async throws -> Bool {
        guard let orchestration = bridge.orchestration else { return true }
        await ensureEventObserverStarted()
        let listenerID = UUID()
        let (wakeups, continuation) = AsyncStream<ThreadStreamWakeup>.makeStream(bufferingPolicy: .bufferingNewest(256))
        threadStreamListeners[threadID, default: [:]][listenerID] = continuation
        var pendingDeltaFlush: Task<Void, Never>?
        defer {
            pendingDeltaFlush?.cancel()
            threadStreamListeners[threadID]?.removeValue(forKey: listenerID)
            if threadStreamListeners[threadID]?.isEmpty == true {
                threadStreamListeners.removeValue(forKey: threadID)
            }
            continuation.finish()
        }

        var emittedState: ProjectionDiffState?
        var hasSentSynchronized = false

        struct ThreadStreamProjectCache: Sendable {
            var projectIDKey: UUID?
            var repoRootKey: String?
            var worktreeKey: String?
            var resolvedProjectID: String?
        }
        var projectCache = ThreadStreamProjectCache()
        var prefixCache: FrozenTurnPrefixCache?

        func resolveCachedProjectID(
            for thread: AgentThreadRecord,
            cache: ThreadStreamProjectCache
        ) async -> (projectID: String, cache: ThreadStreamProjectCache) {
            if let existing = cache.resolvedProjectID,
               cache.projectIDKey == thread.projectID,
               cache.repoRootKey == thread.repoRootPath,
               cache.worktreeKey == thread.worktreePath {
                return (existing, cache)
            }
            let resolved = await resolveThreadProjectAssignment(
                for: thread,
                includeSynthesizedSummary: false
            ).projectID
            var updated = cache
            updated.projectIDKey = thread.projectID
            updated.repoRootKey = thread.repoRootPath
            updated.worktreeKey = thread.worktreePath
            updated.resolvedProjectID = resolved
            return (resolved, updated)
        }

        if let afterSeq = options.afterSequence,
           let history = threadHistoryByID[threadID],
           afterSeq >= history.baseSequence,
           afterSeq >= history.oldestPrunedSequence,
           afterSeq <= history.latestSequence {
            var chunks: [JSONValue] = history.bufferedEvents
                .filter { $0.sequence > afterSeq }
                .map(\.json)
            if options.requestCompletionMarker {
                chunks.append(.object(["kind": .string("synchronized")]))
            }
            if !chunks.isEmpty {
                await send(.chunk(requestId: requestID, values: chunks))
            }
            emittedState = history.lastDiffState
            hasSentSynchronized = true
        } else {
            guard let initialThread = await orchestration.thread(id: threadID) else {
                throw ConnectThreadProjectionNotFoundError(threadID: threadID)
            }
            let now = Date()
            let (projectID, updatedCache) = await resolveCachedProjectID(for: initialThread, cache: projectCache)
            projectCache = updatedCache
            let built = try await buildThreadSnapshotForStream(
                thread: initialThread,
                options: options,
                now: now,
                preResolvedProjectID: projectID
            )
            var chunkObj = built.snapshot.objectValue ?? [:]
            chunkObj["kind"] = .string("snapshot")
            var initialChunks: [JSONValue] = [.object(chunkObj)]
            if options.requestCompletionMarker {
                initialChunks.append(.object(["kind": .string("synchronized")]))
            }
            await send(.chunk(requestId: requestID, values: initialChunks))
            let diffState = ProjectionDiffState(projection: built.fullProjection)
            emittedState = diffState
            hasSentSynchronized = true
            recordInitialThreadHistory(
                threadID: threadID,
                snapshotSequence: built.snapshotSequence,
                fullProjection: built.fullProjection,
                projectID: projectID
            )
        }

        var lastDeltaEmitAt = Date.distantPast

        func emitSnapshotOrEvents(
            for thread: AgentThreadRecord,
            now: Date,
            emittedState: ProjectionDiffState?,
            hasSentSynchronized: Bool,
            projectCache: ThreadStreamProjectCache,
            prefixCache currentPrefixCache: FrozenTurnPrefixCache?
        ) async throws -> (ProjectionDiffState?, Bool, ThreadStreamProjectCache, FrozenTurnPrefixCache?) {
            let (projectID, nextCache) = await resolveCachedProjectID(for: thread, cache: projectCache)
            if !hasSentSynchronized || emittedState == nil {
                let built = try await buildThreadSnapshotForStream(
                    thread: thread,
                    options: options,
                    now: now,
                    preResolvedProjectID: projectID
                )
                var chunkObj = built.snapshot.objectValue ?? [:]
                chunkObj["kind"] = .string("snapshot")
                var chunks: [JSONValue] = [.object(chunkObj)]
                if !hasSentSynchronized && options.requestCompletionMarker {
                    chunks.append(.object(["kind": .string("synchronized")]))
                }
                await send(.chunk(requestId: requestID, values: chunks))
                let nextState = ProjectionDiffState(projection: built.fullProjection)
                recordInitialThreadHistory(
                    threadID: threadID,
                    snapshotSequence: built.snapshotSequence,
                    fullProjection: built.fullProjection,
                    projectID: projectID
                )
                return (nextState, true, nextCache, currentPrefixCache)
            }

            let nextResult = try await buildV2ThreadProjectionWithPrefixCache(
                thread: thread,
                now: now,
                preResolvedProjectID: projectID,
                prefixCache: currentPrefixCache
            )
            let updatedPrefixCache = nextResult.updatedPrefixCache
            let nextState = ProjectionDiffState(projection: nextResult.projection)
            if let previous = emittedState,
               let domainEvents = diffProjectionEvents(
                   from: previous,
                   to: nextState,
                   threadID: threadID,
                   occurredAt: now
               ) {
                appendBufferedThreadEvents(domainEvents, threadID: threadID, nextState: nextState)
                if !domainEvents.isEmpty {
                    await send(.chunk(requestId: requestID, values: domainEvents))
                }
                return (nextState, hasSentSynchronized, nextCache, updatedPrefixCache)
            } else {
                // Fallback to snapshot when items were removed or reordered (e.g. rollback).
                let built = try await buildThreadSnapshotForStream(
                    thread: thread,
                    options: options,
                    now: now,
                    preResolvedProjectID: projectID
                )
                var chunkObj = built.snapshot.objectValue ?? [:]
                chunkObj["kind"] = .string("snapshot")
                await send(.chunk(requestId: requestID, values: [.object(chunkObj)]))
                recordInitialThreadHistory(
                    threadID: threadID,
                    snapshotSequence: built.snapshotSequence,
                    fullProjection: built.fullProjection,
                    projectID: projectID
                )
                return (ProjectionDiffState(projection: built.fullProjection), hasSentSynchronized, nextCache, nil)
            }
        }

        for await wakeup in wakeups {
            if Task.isCancelled { break }
            switch wakeup {
            case let .event(event):
                switch event {
                case let .threadSnapshot(thread),
                     let .threadCreated(thread),
                     let .threadUpdated(thread):
                    pendingDeltaFlush?.cancel()
                    pendingDeltaFlush = nil
                    lastDeltaEmitAt = Date()
                    (emittedState, hasSentSynchronized, projectCache, prefixCache) = try await emitSnapshotOrEvents(
                        for: thread,
                        now: lastDeltaEmitAt,
                        emittedState: emittedState,
                        hasSentSynchronized: hasSentSynchronized,
                        projectCache: projectCache,
                        prefixCache: prefixCache
                    )
                case .turnDelta:
                    let now = Date()
                    if now.timeIntervalSince(lastDeltaEmitAt) >= 0.16 {
                        pendingDeltaFlush?.cancel()
                        pendingDeltaFlush = nil
                        lastDeltaEmitAt = now
                        if let latest = await orchestration.thread(id: threadID) {
                            (emittedState, hasSentSynchronized, projectCache, prefixCache) = try await emitSnapshotOrEvents(
                                for: latest,
                                now: now,
                                emittedState: emittedState,
                                hasSentSynchronized: hasSentSynchronized,
                                projectCache: projectCache,
                                prefixCache: prefixCache
                            )
                        }
                    } else if pendingDeltaFlush == nil {
                        pendingDeltaFlush = Task {
                            try? await Task.sleep(nanoseconds: 160_000_000)
                            if !Task.isCancelled {
                                continuation.yield(.flushDelta)
                            }
                        }
                    }
                case .turnStarted, .turnFinished, .runtimeRequestOpened, .runtimeRequestResolved, .checkpointRestored:
                    pendingDeltaFlush?.cancel()
                    pendingDeltaFlush = nil
                    let now = Date()
                    lastDeltaEmitAt = now
                    if let latest = await orchestration.thread(id: threadID) {
                        (emittedState, hasSentSynchronized, projectCache, prefixCache) = try await emitSnapshotOrEvents(
                            for: latest,
                            now: now,
                            emittedState: emittedState,
                            hasSentSynchronized: hasSentSynchronized,
                            projectCache: projectCache,
                            prefixCache: prefixCache
                        )
                    }
                case .threadDeleted:
                    pendingDeltaFlush?.cancel()
                    pendingDeltaFlush = nil
                    if let previous = emittedState {
                        let isoNow = ConnectAuthService.isoString(Date())
                        let seq = nextSequence()
                        let deletedEvent: JSONValue = .object([
                            "kind": .string("event"),
                            "sequence": .int(seq),
                            "event": .object([
                                "id": .string(UUID().uuidString.lowercased()),
                                "threadId": .string(threadID.uuidString.lowercased()),
                                "occurredAt": .string(isoNow),
                                "type": .string("thread.deleted"),
                                "payload": previous.threadJSON,
                            ]),
                        ])
                        appendBufferedThreadEvents([deletedEvent], threadID: threadID, nextState: previous, sequenceOverride: seq)
                        await send(.chunk(requestId: requestID, values: [deletedEvent]))
                    }
                    return false
                }

            case .flushDelta:
                pendingDeltaFlush = nil
                let now = Date()
                lastDeltaEmitAt = now
                if let latest = await orchestration.thread(id: threadID) {
                    (emittedState, hasSentSynchronized, projectCache, prefixCache) = try await emitSnapshotOrEvents(
                        for: latest,
                        now: now,
                        emittedState: emittedState,
                        hasSentSynchronized: hasSentSynchronized,
                        projectCache: projectCache,
                        prefixCache: prefixCache
                    )
                }
            }
        }
        return true
    }

    private struct ProjectionDiffState {
        var threadJSON: JSONValue
        var runs: [(id: String, json: JSONValue)]
        var runsByID: [String: JSONValue]
        var attempts: [(id: String, json: JSONValue)]
        var attemptsByID: [String: JSONValue]
        var providerSessions: [(id: String, json: JSONValue)]
        var providerSessionsByID: [String: JSONValue]
        var providerThreads: [(id: String, json: JSONValue)]
        var providerThreadsByID: [String: JSONValue]
        var providerTurns: [(id: String, json: JSONValue)]
        var providerTurnsByID: [String: JSONValue]
        var messages: [(id: String, json: JSONValue)]
        var messagesByID: [String: JSONValue]
        var plans: [(id: String, json: JSONValue)]
        var plansByID: [String: JSONValue]
        var runtimeRequests: [(id: String, json: JSONValue)]
        var runtimeRequestsByID: [String: JSONValue]
        var turnItems: [(id: String, json: JSONValue)]
        var turnItemsByID: [String: JSONValue]
        var turnItemOrder: [String]

        init(projection: JSONValue) {
            let obj = projection.objectValue ?? [:]
            self.threadJSON = obj["thread"] ?? .object([:])
            let parsedRuns = Self.keyedEntries(from: obj["runs"]?.arrayValue ?? [])
            self.runs = parsedRuns.entries
            self.runsByID = parsedRuns.byID
            let parsedAttempts = Self.keyedEntries(from: obj["attempts"]?.arrayValue ?? [])
            self.attempts = parsedAttempts.entries
            self.attemptsByID = parsedAttempts.byID
            let parsedSessions = Self.keyedEntries(from: obj["providerSessions"]?.arrayValue ?? [])
            self.providerSessions = parsedSessions.entries
            self.providerSessionsByID = parsedSessions.byID
            let parsedProviderThreads = Self.keyedEntries(from: obj["providerThreads"]?.arrayValue ?? [])
            self.providerThreads = parsedProviderThreads.entries
            self.providerThreadsByID = parsedProviderThreads.byID
            let parsedProviderTurns = Self.keyedEntries(from: obj["providerTurns"]?.arrayValue ?? [])
            self.providerTurns = parsedProviderTurns.entries
            self.providerTurnsByID = parsedProviderTurns.byID
            let parsedMessages = Self.keyedEntries(from: obj["messages"]?.arrayValue ?? [])
            self.messages = parsedMessages.entries
            self.messagesByID = parsedMessages.byID
            let parsedPlans = Self.keyedEntries(from: obj["plans"]?.arrayValue ?? [])
            self.plans = parsedPlans.entries
            self.plansByID = parsedPlans.byID
            let parsedRequests = Self.keyedEntries(from: obj["runtimeRequests"]?.arrayValue ?? [])
            self.runtimeRequests = parsedRequests.entries
            self.runtimeRequestsByID = parsedRequests.byID
            let parsedItems = Self.keyedEntries(from: obj["turnItems"]?.arrayValue ?? [])
            self.turnItems = parsedItems.entries
            self.turnItemsByID = parsedItems.byID
            self.turnItemOrder = parsedItems.entries.map(\.id)
        }

        private static func keyedEntries(from array: [JSONValue]) -> (
            entries: [(id: String, json: JSONValue)],
            byID: [String: JSONValue]
        ) {
            var entries: [(id: String, json: JSONValue)] = []
            var byID: [String: JSONValue] = [:]
            entries.reserveCapacity(array.count)
            for item in array {
                guard let id = item["id"]?.stringValue else { continue }
                entries.append((id: id, json: item))
                byID[id] = item
            }
            return (entries, byID)
        }
    }

    /// Computes incremental `OrchestrationV2ThreadStreamItem` (`kind: "event"`) diffs between two projections.
    /// Returns `nil` when items were removed or reordered so the caller falls back to a full snapshot.
    private func diffProjectionEvents(
        from previous: ProjectionDiffState,
        to next: ProjectionDiffState,
        threadID: UUID,
        occurredAt: Date
    ) -> [JSONValue]? {
        // Ensure existing turn items were only appended or updated in place (no deletions/reorders).
        if next.turnItemOrder.count < previous.turnItemOrder.count {
            return nil
        }
        for (idx, prevID) in previous.turnItemOrder.enumerated() where next.turnItemOrder[idx] != prevID {
            return nil
        }
        // Also fall back to snapshot if any message/run/attempt/provider/plan/request was removed (e.g. dequeued/rollback).
        for (prevID, _) in previous.runs where next.runsByID[prevID] == nil { return nil }
        for (prevID, _) in previous.attempts where next.attemptsByID[prevID] == nil { return nil }
        for (prevID, _) in previous.providerSessions where next.providerSessionsByID[prevID] == nil { return nil }
        for (prevID, _) in previous.providerThreads where next.providerThreadsByID[prevID] == nil { return nil }
        for (prevID, _) in previous.providerTurns where next.providerTurnsByID[prevID] == nil { return nil }
        for (prevID, _) in previous.messages where next.messagesByID[prevID] == nil { return nil }
        for (prevID, _) in previous.plans where next.plansByID[prevID] == nil { return nil }
        for (prevID, _) in previous.runtimeRequests where next.runtimeRequestsByID[prevID] == nil { return nil }

        let threadIDStr = threadID.uuidString.lowercased()
        let isoNow = ConnectAuthService.isoString(occurredAt)
        var out: [JSONValue] = []

        func makeEventItem(type: String, payload: JSONValue) -> JSONValue {
            .object([
                "kind": .string("event"),
                "sequence": .int(nextSequence()),
                "event": .object([
                    "id": .string(UUID().uuidString.lowercased()),
                    "threadId": .string(threadIDStr),
                    "occurredAt": .string(isoNow),
                    "type": .string(type),
                    "payload": payload,
                ]),
            ])
        }

        if next.threadJSON != previous.threadJSON {
            out.append(makeEventItem(type: "thread.metadata-updated", payload: next.threadJSON))
        }
        for (id, sessionJSON) in next.providerSessions where previous.providerSessionsByID[id] != sessionJSON {
            let eventType = previous.providerSessionsByID[id] == nil ? "provider-session.attached" : "provider-session.updated"
            out.append(makeEventItem(type: eventType, payload: sessionJSON))
        }
        for (id, pThreadJSON) in next.providerThreads where previous.providerThreadsByID[id] != pThreadJSON {
            out.append(makeEventItem(type: "provider-thread.updated", payload: pThreadJSON))
        }
        for (id, runJSON) in next.runs where previous.runsByID[id] != runJSON {
            let eventType = previous.runsByID[id] == nil ? "run.created" : "run.updated"
            out.append(makeEventItem(type: eventType, payload: runJSON))
        }
        for (id, attemptJSON) in next.attempts where previous.attemptsByID[id] != attemptJSON {
            let eventType = previous.attemptsByID[id] == nil ? "run-attempt.created" : "run-attempt.updated"
            out.append(makeEventItem(type: eventType, payload: attemptJSON))
        }
        for (id, pTurnJSON) in next.providerTurns where previous.providerTurnsByID[id] != pTurnJSON {
            out.append(makeEventItem(type: "provider-turn.updated", payload: pTurnJSON))
        }
        for (id, msgJSON) in next.messages where previous.messagesByID[id] != msgJSON {
            out.append(makeEventItem(type: "message.updated", payload: msgJSON))
        }
        for (id, planJSON) in next.plans where previous.plansByID[id] != planJSON {
            out.append(makeEventItem(type: "plan.updated", payload: planJSON))
        }
        for (id, reqJSON) in next.runtimeRequests where previous.runtimeRequestsByID[id] != reqJSON {
            out.append(makeEventItem(type: "runtime-request.updated", payload: reqJSON))
        }
        for (id, itemJSON) in next.turnItems where previous.turnItemsByID[id] != itemJSON {
            out.append(makeEventItem(type: "turn-item.updated", payload: itemJSON))
        }

        return out
    }

    // MARK: - ServerConfig & ServerProvider Builders

    func buildServerConfigJSON(
        workspaceSnapshotsOnDemand: Bool = false,
        providerCatalogsOnDemand: Bool = false,
        providerCatalogDigests: Bool = false,
        usageLimitsCommand: Bool = false,
        nonBlockingCacheOnly: Bool = true
    ) async -> JSONValue {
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

        let providersJSON = await buildServerProvidersJSON(
            workspaceSnapshotsOnDemand: workspaceSnapshotsOnDemand,
            providerCatalogsOnDemand: providerCatalogsOnDemand,
            providerCatalogDigests: providerCatalogDigests,
            usageLimitsCommand: usageLimitsCommand,
            nonBlockingCacheOnly: nonBlockingCacheOnly
        )
        let settingsJSON = await buildServerSettingsJSON(from: bridgeConfig, providers: providersJSON)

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
            "threadSnapshotPagination": .bool(true),
            "serverTime": .string(ConnectAuthService.isoString(Date())),
        ])
    }

    private func buildServerSettingsJSON(
        from preloadedBridgeConfig: JSONValue? = nil,
        providers preloadedProviders: [JSONValue]? = nil
    ) async -> JSONValue {
        let bridgeConfig = if let preloadedBridgeConfig {
            preloadedBridgeConfig
        } else {
            await bridge.getServerConfig()
        }
        var settingsObj = bridgeConfig.objectValue?["settings"]?.objectValue ?? [:]
        // T3 clients check `settings.providerInstances` in `resolveProjectProviderInstanceEnabled`;
        // unconfigured instance IDs default to disabled unless literally `"codex"` or `"claudeAgent"`.
        if settingsObj["providerInstances"] == nil {
            let providers = if let preloadedProviders {
                preloadedProviders
            } else {
                await buildServerProvidersJSON(nonBlockingCacheOnly: true)
            }
            var instancesObj: [String: JSONValue] = [:]
            for provider in providers {
                guard let obj = provider.objectValue,
                      let instanceId = obj["instanceId"]?.stringValue,
                      let driver = obj["driver"]?.stringValue else {
                    continue
                }
                var entry: [String: JSONValue] = [
                    "driver": .string(driver),
                    "enabled": .bool(obj["enabled"]?.boolValue ?? true),
                ]
                if let displayName = obj["displayName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    entry["displayName"] = .string(displayName)
                }
                instancesObj[instanceId] = .object(entry)
            }
            settingsObj["providerInstances"] = .object(instancesObj)
        }
        return .object(settingsObj)
    }

    private func scheduleBackgroundProviderWarmup(provider: T3ProviderKind, instanceID: String?) {
        let key = "\(provider.rawValue):\(instanceID ?? "")"
        guard backgroundWarmupInFlightKeys.insert(key).inserted else { return }
        Task.detached(priority: .utility) { [weak self] in
            let cfg = await ProviderRegistry.shared.config(for: provider, instanceID: instanceID)
            _ = try? await ProviderRegistry.shared.listModels(for: provider, config: cfg, forceRefresh: false)
            await self?.finishBackgroundProviderWarmup(key: key)
        }
    }

    private func finishBackgroundProviderWarmup(key: String) {
        backgroundWarmupInFlightKeys.remove(key)
    }

    func buildServerProvidersJSON(
        instanceIDFilter: String? = nil,
        cwd: String? = nil,
        forceRefresh: Bool = false,
        workspaceSnapshotsOnDemand: Bool = false,
        machineCatalog: Bool = false,
        providerCatalogsOnDemand: Bool = false,
        providerCatalogDigests: Bool = false,
        usageLimitsCommand: Bool = false,
        nonBlockingCacheOnly: Bool = false
    ) async -> [JSONValue] {
        let statuses = await bridge.listProviders()
        let quotasByInstanceID = await (bridge.listProviderQuotas?() ?? [:])
        let providerConfigs = await (bridge.listProviderConfigs?() ?? [])
        var configsByID: [String: ProviderInstanceConfig] = [:]
        for config in providerConfigs {
            configsByID[config.id] = config
        }
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let skipCatalogOnInitialSync = providerCatalogsOnDemand && instanceIDFilter == nil && cwd == nil

        let skills: [SkillDefinition]
        if !skipCatalogOnInitialSync, let customSkillLoader = bridge.listSkills {
            skills = await customSkillLoader(cwd)
        } else {
            skills = []
        }

        let filteredStatuses: [(index: Int, status: ProviderHealthStatus, instanceID: String)] = statuses.enumerated().compactMap { idx, status in
            // Skip API-only DiffCode drivers (`openaiApi`, `anthropicApi`) that are absent from T3's ProviderDriverKind schema,
            // because strict Swift Codable clients fail decoding the providers array if an unknown driver is present.
            guard Self.isT3ConnectCompatibleDriver(status.provider) else {
                return nil
            }
            let driver = Self.wireDriverKind(status.provider)
            let instanceID = Self.sanitizeProviderInstanceID(status.instanceID, fallbackDriver: driver)
            if let instanceIDFilter, instanceID != instanceIDFilter {
                return nil
            }
            return (idx, status, instanceID)
        }

        let customModelLoader = bridge.listProviderModels
        let customSlashLoader = bridge.listProviderSlashCommands
        let cwdURL = cwd.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let resolvedQuotasByInstanceID = quotasByInstanceID
        let resolvedConfigsByID = configsByID

        struct ProviderBuildOutcome: Sendable {
            var index: Int
            var json: JSONValue
            var needsWarmupProvider: T3ProviderKind?
            var needsWarmupInstanceID: String?
        }

        let outcomes = await withTaskGroup(of: ProviderBuildOutcome.self) { group in
            for item in filteredStatuses {
                let status = item.status
                let idx = item.index
                let sanitizedInstanceID = item.instanceID
                group.addTask {
                    var warmupProvider: T3ProviderKind?
                    var warmupInstanceID: String?
                    let models: [ProviderModelDescriptor]
                    if workspaceSnapshotsOnDemand && instanceIDFilter != nil && cwd != nil {
                        models = []
                    } else if let customModelLoader {
                        models = await customModelLoader(status)
                    } else if status.isInstalled, !AppEnvironment.isAppStore, !isRunningTests {
                        if nonBlockingCacheOnly && !forceRefresh {
                            models = await ProviderRegistry.shared.cachedModels(
                                for: status.provider,
                                instanceID: status.instanceID
                            )
                            let hasCached = await ProviderRegistry.shared.hasCachedModels(
                                for: status.provider,
                                instanceID: status.instanceID
                            )
                            if !hasCached {
                                warmupProvider = status.provider
                                warmupInstanceID = status.instanceID
                            }
                        } else {
                            let cfg = await ProviderRegistry.shared.config(for: status.provider, instanceID: status.instanceID)
                            models = (try? await ProviderRegistry.shared.listModels(for: status.provider, config: cfg, forceRefresh: forceRefresh)) ?? []
                        }
                    } else {
                        models = []
                    }

                    let rawInstanceID = status.instanceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    let matchedConfig = rawInstanceID.flatMap { resolvedConfigsByID[$0] } ?? resolvedConfigsByID[sanitizedInstanceID]
                    let quotaSnapshot: ProviderQuotaSnapshot? = {
                        if let rawInstanceID, let snap = resolvedQuotasByInstanceID[rawInstanceID] {
                            return snap
                        }
                        if let snap = resolvedQuotasByInstanceID[sanitizedInstanceID] {
                            return snap
                        }
                        if rawInstanceID == nil,
                           let defaultID = ProviderRegistry.defaultInstanceID(for: status.provider),
                           let snap = resolvedQuotasByInstanceID[defaultID] {
                            return snap
                        }
                        return nil
                    }()
                    let usageLimits = Self.wireServerProviderUsageLimitsJSON(quotaSnapshot, config: matchedConfig)
                    let advertiseUsageLimitsCommand = usageLimitsCommand
                        && status.isInstalled
                        && status.isAuthenticated
                        && usageLimits != nil

                    let rawSlashCommands: [ProviderSlashCommandDescriptor]
                    let rawDigestCommands: [ProviderSlashCommandDescriptor]
                    if skipCatalogOnInitialSync {
                        rawSlashCommands = []
                        if providerCatalogDigests && !AppEnvironment.isAppStore && !isRunningTests {
                            rawDigestCommands = await ProviderRegistry.shared.cachedSlashCommands(
                                for: status.provider,
                                instanceID: status.instanceID,
                                cwd: cwdURL
                            )
                        } else {
                            rawDigestCommands = []
                        }
                    } else if nonBlockingCacheOnly && !forceRefresh && cwd == nil && !isRunningTests {
                        rawSlashCommands = await ProviderRegistry.shared.cachedSlashCommands(
                            for: status.provider,
                            instanceID: status.instanceID,
                            cwd: nil
                        )
                        rawDigestCommands = rawSlashCommands
                    } else if let customSlashLoader {
                        rawSlashCommands = await customSlashLoader(status, cwd, forceRefresh)
                        rawDigestCommands = rawSlashCommands
                    } else {
                        rawSlashCommands = []
                        rawDigestCommands = []
                    }

                    let slashCommands = Self.appendingUsageLimitsCommandIfNeeded(
                        to: rawSlashCommands,
                        enabled: advertiseUsageLimitsCommand
                    )
                    let digestCommands = Self.appendingUsageLimitsCommandIfNeeded(
                        to: rawDigestCommands,
                        enabled: advertiseUsageLimitsCommand
                    )

                    var workspaceSnapshots: [JSONValue]? = nil
                    if let cwd, instanceIDFilter != nil {
                        let wiredCommands = Self.wireSlashCommandsJSON(slashCommands)
                        let wiredSkills = Self.wireSkillsJSON(skills)
                        workspaceSnapshots = [
                            .object([
                                "cwd": .string(cwd),
                                "checkedAt": .string(ConnectAuthService.isoString(Date())),
                                "slashCommands": .array(wiredCommands),
                                "skills": .array(wiredSkills),
                            ]),
                        ]
                    }

                    let digest: String? = (machineCatalog || (providerCatalogDigests && !digestCommands.isEmpty))
                        ? Self.computeCatalogDigest(slashCommands: digestCommands, skills: skills)
                        : nil

                    let wired = Self.wireServerProviderJSON(
                        status,
                        models: models,
                        slashCommands: slashCommands,
                        skills: skills,
                        workspaceSnapshots: workspaceSnapshots,
                        catalogDigest: digest,
                        usageLimits: usageLimits,
                        displayNameOverride: matchedConfig?.label
                    )
                    return ProviderBuildOutcome(
                        index: idx,
                        json: wired,
                        needsWarmupProvider: warmupProvider,
                        needsWarmupInstanceID: warmupInstanceID
                    )
                }
            }

            var collected: [ProviderBuildOutcome] = []
            collected.reserveCapacity(filteredStatuses.count)
            for await outcome in group {
                collected.append(outcome)
            }
            return collected.sorted { $0.index < $1.index }
        }

        for outcome in outcomes {
            if let provider = outcome.needsWarmupProvider {
                scheduleBackgroundProviderWarmup(provider: provider, instanceID: outcome.needsWarmupInstanceID)
            }
        }
        return outcomes.map(\.json)
    }

    static func wireSlashCommandsJSON(_ commands: [ProviderSlashCommandDescriptor]) -> [JSONValue] {
        var seen: Set<String> = []
        var out: [JSONValue] = []
        out.reserveCapacity(commands.count)
        for command in commands {
            var name = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
            while name.hasPrefix("/") { name.removeFirst() }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            var obj: [String: JSONValue] = [
                "name": .string(name),
            ]
            if let desc = command.description.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                obj["description"] = .string(desc)
            }
            if let hint = command.inputHint?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                obj["input"] = .object(["hint": .string(hint)])
            }
            out.append(.object(obj))
        }
        return out
    }

    static func wireSkillsJSON(_ skills: [SkillDefinition]) -> [JSONValue] {
        var seen: Set<String> = []
        var out: [JSONValue] = []
        out.reserveCapacity(skills.count)
        for skill in skills {
            let name = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            let path = skill.skillFilePath.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "builtin://\(name)"
            let scope: String = {
                switch skill.source {
                case .builtIn: return "system"
                case .workspaceLocal: return "project"
                case .agentsDir, .claudeDir, .geminiDir, .almaDir: return "personal"
                }
            }()
            var obj: [String: JSONValue] = [
                "name": .string(name),
                "path": .string(path),
                "scope": .string(scope),
                "enabled": .bool(skill.isEnabled),
                "userInvocable": .bool(true),
            ]
            if let desc = skill.description.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                obj["description"] = .string(desc)
            }
            out.append(.object(obj))
        }
        return out
    }

    private static func computeCatalogDigest(
        slashCommands: [ProviderSlashCommandDescriptor],
        skills: [SkillDefinition]
    ) -> String {
        let joined = slashCommands.map(\.name).joined(separator: "\0")
            + "\u{001F}"
            + skills.map { "\($0.name):\($0.isEnabled)" }.joined(separator: "\0")
        return ConnectAttachmentStore.sha256Hex(for: Data(joined.utf8))
    }

    private static func appendingUsageLimitsCommandIfNeeded(
        to commands: [ProviderSlashCommandDescriptor],
        enabled: Bool
    ) -> [ProviderSlashCommandDescriptor] {
        guard enabled else { return commands }
        if commands.contains(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "usage-limits" }) {
            return commands
        }
        return commands + [
            ProviderSlashCommandDescriptor(
                name: "usage-limits",
                description: "Show this provider's usage limits"
            ),
        ]
    }

    static func buildServerProviderDeltasJSON(
        previous: [JSONValue],
        next: [JSONValue]
    ) -> [JSONValue] {
        var previousByID: [String: [String: JSONValue]] = [:]
        for entry in previous {
            if let obj = entry.objectValue, let id = obj["instanceId"]?.stringValue {
                previousByID[id] = obj
            }
        }
        return next.map { entry in
            guard var obj = entry.objectValue,
                  let id = obj["instanceId"]?.stringValue,
                  let prevObj = previousByID[id] else {
                return entry
            }
            if prevObj["models"] == obj["models"] {
                obj.removeValue(forKey: "models")
            }
            if prevObj["slashCommands"] == obj["slashCommands"] {
                obj.removeValue(forKey: "slashCommands")
            }
            if prevObj["skills"] == obj["skills"] {
                obj.removeValue(forKey: "skills")
            }
            return .object(obj)
        }
    }

    /// Converts desktop `ProviderQuotaSnapshot` into t3code's `ServerProviderUsageLimits` JSON.
    /// Returns `nil` when desktop has no snapshot or when a snapshot carries neither measurable windows nor an error.
    static func wireServerProviderUsageLimitsJSON(
        _ snapshot: ProviderQuotaSnapshot?,
        config: ProviderInstanceConfig? = nil
    ) -> JSONValue? {
        guard let snapshot else { return nil }
        let visibleItems = ProviderQuotaService.visibleItems(from: snapshot, config: config)
        var windowsJSON: [JSONValue] = []
        var seenIDs: Set<String> = []

        for (index, item) in visibleItems.enumerated() {
            let rawUsed: Double? = {
                if let used = item.usedPercent, used.isFinite {
                    return used
                }
                if let remaining = item.remainingPercent, remaining.isFinite {
                    return 100.0 - remaining
                }
                return nil
            }()
            guard let rawUsed else { continue }
            let clampedUsed = min(100.0, max(0.0, rawUsed))
            let normalizedUsed = abs(clampedUsed) < 1e-9 ? 0.0 : clampedUsed

            let meta = wireUsageWindowMetadata(
                for: item,
                provider: snapshot.provider,
                seenIDs: seenIDs,
                fallbackIndex: index
            )
            var uniqueID = meta.id
            if !seenIDs.insert(uniqueID).inserted {
                var suffix = 2
                while !seenIDs.insert("\(meta.id)-\(suffix)").inserted {
                    suffix += 1
                }
                uniqueID = "\(meta.id)-\(suffix)"
            }

            let baseTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? item.shortLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? uniqueID
            let label: String = {
                if let valueText = item.valueText?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    return "\(baseTitle) (\(valueText))"
                }
                return baseTitle
            }()

            var winObj: [String: JSONValue] = [
                "id": .string(uniqueID),
                "kind": .string(meta.kind),
                "label": .string(label),
                "usedPercent": .double(normalizedUsed),
            ]
            if let resetAt = item.resetAt, resetAt.timeIntervalSince1970 > 0 {
                winObj["resetsAt"] = .string(ConnectAuthService.isoString(resetAt))
            }
            if let durationMins = meta.windowDurationMins, durationMins >= 0 {
                winObj["windowDurationMins"] = .int(durationMins)
            }
            windowsJSON.append(.object(winObj))
        }

        let checkedAt = ConnectAuthService.isoString(snapshot.fetchedAt)
        if !windowsJSON.isEmpty {
            return .object([
                "checkedAt": .string(checkedAt),
                "windows": .array(windowsJSON),
            ])
        }

        if let errorMessage = snapshot.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return .object([
                "checkedAt": .string(checkedAt),
                "windows": .array([]),
                "unavailable": .object([
                    "reason": .string("probeFailed"),
                    "message": .string(errorMessage),
                ]),
            ])
        }

        return nil
    }

    private static func wireUsageWindowMetadata(
        for item: ProviderQuotaItem,
        provider: T3ProviderKind,
        seenIDs: Set<String>,
        fallbackIndex: Int
    ) -> (id: String, kind: String, windowDurationMins: Int?) {
        let trimmedID = item.id.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "window-\(fallbackIndex + 1)"
        let lowerID = trimmedID.lowercased()
        let lowerShort = (item.shortLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch provider {
        case .codex:
            switch lowerID {
            case "session":
                return ("primary", "session", 300)
            case "weekly":
                return ("secondary", "weekly", 10_080)
            case "monthly":
                let mappedID = seenIDs.contains("primary") ? "monthly" : "primary"
                return (mappedID, "monthly", 43_200)
            case "individual":
                return ("individual", "monthly", nil)
            default:
                break
            }
        case .claude:
            switch lowerID {
            case "five_hour":
                return ("five_hour", "session", 300)
            case "seven_day":
                return ("seven_day", "weekly", 10_080)
            case "monthly_spend":
                return ("monthly_spend", "monthly", nil)
            default:
                break
            }
        case .agy:
            switch lowerID {
            case "gemini-5h", "3p-5h":
                return (trimmedID, "session", 300)
            case "gemini-weekly", "3p-weekly":
                return (trimmedID, "weekly", 10_080)
            default:
                break
            }
        case .opencode:
            switch lowerID {
            case "go_rolling":
                return ("go_rolling", "session", 300)
            case "go_weekly":
                return ("go_weekly", "weekly", 10_080)
            case "go_monthly":
                return ("go_monthly", "monthly", 43_200)
            default:
                break
            }
        case .grok:
            if lowerID == "subscription" {
                if lowerShort == "7d" || lowerShort == "周" {
                    return ("subscription", "weekly", 10_080)
                }
                if lowerShort == "30d" || lowerShort == "月" {
                    return ("subscription", "monthly", 43_200)
                }
                return ("subscription", "other", nil)
            }
        case .codebuddy:
            if lowerID == "model_quota" {
                return ("model_quota", "session", nil)
            }
            if lowerID == "credits_today" {
                return ("credits_today", "other", nil)
            }
        case .pi, .kiro, .fx, .acpCustom, .openAIAPI, .anthropicAPI:
            break
        }

        if lowerID.contains("5h") || lowerID.contains("session") || lowerID == "five_hour" || lowerID == "rolling" || lowerShort == "5h" {
            let duration: Int? = (lowerShort == "5h" || lowerID.contains("5h") || lowerID == "five_hour") ? 300 : nil
            return (trimmedID, "session", duration)
        }
        if lowerID.contains("weekly") || lowerID == "seven_day" || lowerShort == "7d" || lowerShort == "周" {
            return (trimmedID, "weekly", 10_080)
        }
        if lowerID.contains("monthly") || lowerShort == "30d" || lowerShort == "月" {
            let duration: Int? = (lowerID == "monthly_spend" || lowerID == "individual") ? nil : 43_200
            return (trimmedID, "monthly", duration)
        }
        return (trimmedID, "other", nil)
    }

    static func wireServerProviderJSON(
        _ status: ProviderHealthStatus,
        models: [ProviderModelDescriptor] = [],
        slashCommands: [ProviderSlashCommandDescriptor] = [],
        skills: [SkillDefinition] = [],
        workspaceSnapshots: [JSONValue]? = nil,
        catalogDigest: String? = nil,
        usageLimits: JSONValue? = nil,
        displayNameOverride: String? = nil
    ) -> JSONValue {
        let driver = wireDriverKind(status.provider)
        let instanceID = sanitizeProviderInstanceID(status.instanceID, fallbackDriver: driver)
        let displayName = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? status.provider.displayName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? driver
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
                "capabilities": wireModelCapabilitiesJSON(for: model),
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
            "setup": .object([
                "canAuthenticate": .bool(false),
                "canInstall": .bool(false),
            ]),
            "availability": .string((status.isInstalled && status.isAuthenticated) ? "available" : "unavailable"),
            "checkedAt": .string(ConnectAuthService.isoString(status.checkedAt)),
            "models": .array(modelEntries),
            "slashCommands": .array(wireSlashCommandsJSON(slashCommands)),
            "skills": .array(wireSkillsJSON(skills)),
        ]
        if let workspaceSnapshots {
            providerObj["workspaceSnapshots"] = .array(workspaceSnapshots)
        }
        if let catalogDigest {
            providerObj["catalogDigest"] = .string(catalogDigest)
        }
        if let usageLimits {
            providerObj["usageLimits"] = usageLimits
        }
        if let detail = status.detail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            providerObj["message"] = .string(detail)
        }
        if let installedVersion = status.installedVersion?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            providerObj["installedVersion"] = .string(installedVersion)
        }
        if let advisory = status.versionAdvisory {
            let advisoryObj: [String: JSONValue] = [
                "status": .string(advisory.status.rawValue),
                "currentVersion": advisory.currentVersion.map { .string($0) } ?? .null,
                "latestVersion": advisory.latestVersion.map { .string($0) } ?? .null,
                "updateCommand": advisory.updateCommand.map { .string($0) } ?? .null,
                "canUpdate": .bool(advisory.canUpdate),
                "canInstallVersion": .bool(advisory.canInstallVersion),
                "checkedAt": advisory.checkedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
                "message": advisory.message.map { .string($0) } ?? .null,
            ]
            providerObj["versionAdvisory"] = .object(advisoryObj)
        }
        if let updateState = status.updateState {
            providerObj["updateState"] = .object([
                "status": .string(updateState.status.rawValue),
                "startedAt": updateState.startedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
                "finishedAt": updateState.finishedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
                "message": updateState.message.map { .string($0) } ?? .null,
                "output": updateState.output.map { .string($0) } ?? .null,
            ])
        }
        return .object(providerObj)
    }

    static func isReasoningOptionID(_ id: String, category: String? = nil) -> Bool {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cat = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return key == "effort"
            || key.contains("thought")
            || key.contains("reason")
            || cat.contains("thought")
            || cat.contains("reason")
    }

    static func friendlyReasoningEffortLabel(_ raw: String, fallback: String? = nil) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none": return "Off"
        case "minimal", "min": return "Minimal"
        case "low": return "Low"
        case "medium", "med": return "Medium"
        case "high": return "High"
        case "xhigh", "very_high", "very-high", "veryhigh": return "Extra High"
        case "max": return "Max"
        default:
            if let fallback = fallback?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                return fallback
            }
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).capitalized
        }
    }

    static func wireModelCapabilitiesJSON(for model: ProviderModelDescriptor) -> JSONValue {
        var optionDescriptors: [JSONValue] = []
        var emittedReasoning = false

        for opt in model.options {
            let optID = opt.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !optID.isEmpty, !opt.choices.isEmpty else { continue }
            let isReasoning = isReasoningOptionID(optID, category: opt.category)
            if isReasoning && emittedReasoning {
                continue
            }
            if isReasoning {
                emittedReasoning = true
            }
            let choicesJSON: [JSONValue] = opt.choices.compactMap { choice in
                let val = choice.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !val.isEmpty else { return nil }
                let label = isReasoning
                    ? friendlyReasoningEffortLabel(val, fallback: choice.label)
                    : (choice.label.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? val)
                var choiceObj: [String: JSONValue] = [
                    "id": .string(val),
                    "label": .string(label),
                ]
                if let desc = choice.description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    choiceObj["description"] = .string(desc)
                }
                let isDefault = choice.isDefault
                    || (isReasoning && model.defaultReasoningEffort?.caseInsensitiveCompare(val) == .orderedSame)
                if isDefault {
                    choiceObj["isDefault"] = .bool(true)
                }
                return .object(choiceObj)
            }
            guard !choicesJSON.isEmpty else { continue }
            var descObj: [String: JSONValue] = [
                "id": .string(optID),
                "label": .string(opt.label.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? (isReasoning ? "Reasoning" : optID)),
                "type": .string("select"),
                "options": .array(choicesJSON),
            ]
            if isReasoning {
                descObj["role"] = .string("reasoning")
            }
            let currentVal = opt.currentValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? (isReasoning ? model.defaultReasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil)
                ?? opt.choices.first(where: \.isDefault)?.value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if let currentVal {
                descObj["currentValue"] = .string(currentVal)
            }
            optionDescriptors.append(.object(descObj))
        }

        if !emittedReasoning, !model.supportedReasoningEfforts.isEmpty {
            let defaultEffort = model.defaultReasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            var seenEfforts: Set<String> = []
            var choicesJSON: [JSONValue] = []
            for rawEffort in model.supportedReasoningEfforts {
                let effort = rawEffort.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !effort.isEmpty, seenEfforts.insert(effort.lowercased()).inserted else { continue }
                var choiceObj: [String: JSONValue] = [
                    "id": .string(effort),
                    "label": .string(friendlyReasoningEffortLabel(effort)),
                ]
                if let defaultEffort, effort.caseInsensitiveCompare(defaultEffort) == .orderedSame {
                    choiceObj["isDefault"] = .bool(true)
                }
                choicesJSON.append(.object(choiceObj))
            }
            if !choicesJSON.isEmpty {
                var descObj: [String: JSONValue] = [
                    "id": .string("reasoningEffort"),
                    "label": .string("Reasoning"),
                    "type": .string("select"),
                    "role": .string("reasoning"),
                    "options": .array(choicesJSON),
                ]
                if let defaultEffort,
                   let matchedDefault = model.supportedReasoningEfforts.first(where: { $0.caseInsensitiveCompare(defaultEffort) == .orderedSame }) {
                    descObj["currentValue"] = .string(matchedDefault)
                }
                optionDescriptors.insert(.object(descObj), at: 0)
            }
        }

        guard !optionDescriptors.isEmpty else {
            return .null
        }
        return .object([
            "optionDescriptors": .array(optionDescriptors),
        ])
    }

    static func isT3ConnectCompatibleDriver(_ provider: T3ProviderKind) -> Bool {
        switch provider {
        case .openAIAPI, .anthropicAPI:
            return false
        case .agy, .claude, .codex, .opencode, .pi, .grok, .kiro, .fx, .codebuddy, .acpCustom:
            return true
        }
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
        case .codebuddy: return "codebuddy"
        case .acpCustom: return "acpRegistry"
        case .openAIAPI: return "openaiApi"
        case .anthropicAPI: return "anthropicApi"
        }
    }

    static func defaultWireInstanceID(for provider: T3ProviderKind) -> String {
        ProviderRegistry.defaultInstanceID(for: provider) ?? wireDriverKind(provider)
    }

    static func wireThreadInstanceID(for thread: AgentThreadRecord) -> String {
        let fallback = defaultWireInstanceID(for: thread.modelSelection.provider)
        let rawID = thread.providerInstanceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? thread.modelSelection.instanceID
        return sanitizeProviderInstanceID(rawID, fallbackDriver: fallback)
    }

    static func wireRunInstanceID(selection: ModelSelection, thread: AgentThreadRecord) -> String {
        let fallback = defaultWireInstanceID(for: selection.provider)
        let explicitID = selection.instanceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let sameProviderThreadID = (selection.provider == thread.modelSelection.provider)
            ? thread.providerInstanceID
            : nil
        return sanitizeProviderInstanceID(explicitID ?? sameProviderThreadID, fallbackDriver: fallback)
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

    private func wireScheduledTasksPayload(_ tasks: [ScheduledTaskRecord]) async -> JSONValue {
        let projects = await bridge.listProjects()
        let defaultProjectID = projects.first?.id ?? "00000000-0000-0000-0000-000000000000"
        let mapped = tasks.map { Self.wireScheduledTaskJSON($0, projects: projects, defaultProjectID: defaultProjectID) }
        return .object([
            "tasks": .array(mapped),
            "timeZone": .string(TimeZone.current.identifier),
        ])
    }

    private func parseScheduledTaskUpsert(_ payload: JSONValue) async throws -> ScheduledTaskRecord {
        if let direct = try? payload.decodeAs(ScheduledTaskRecord.self) {
            return direct
        }
        let rawObj = payload.objectValue?["task"]?.objectValue ?? payload.objectValue
        guard let obj = rawObj,
              let prompt = obj["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_scheduled_task")
        }
        let id = obj["id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
        let name = (obj["title"]?.stringValue ?? obj["name"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Scheduled Task"
        let isEnabled = obj["enabled"]?.boolValue ?? obj["isEnabled"]?.boolValue ?? true
        let projects = await bridge.listProjects()
        let repoRootPath: String? = {
            if let explicitRoot = obj["repoRootPath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                return explicitRoot
            }
            if let projectId = obj["projectId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                return projects.first(where: { $0.id.caseInsensitiveCompare(projectId) == .orderedSame })?.workspaceRoot
            }
            return nil
        }()
        let targetThreadID = obj["threadId"]?.stringValue.flatMap(UUID.init(uuidString:))
            ?? obj["targetThreadID"]?.stringValue.flatMap(UUID.init(uuidString:))
        let threadMode: ScheduleThreadMode = {
            switch (obj["threadMode"]?.stringValue ?? "").lowercased() {
            case "continue", "continuethread":
                return .continueThread
            default:
                return .newThread
            }
        }()

        let scheduleObj = obj["schedule"]?.objectValue
        let scheduleType = scheduleObj?["type"]?.stringValue?.lowercased() ?? "interval"
        var kind: ScheduleKind = .interval
        var intervalSeconds: Int? = 3600
        var fixedTimeHHMM: String?
        var onceAt: Date?
        var cronExpression: String?

        switch scheduleType {
        case "interval":
            kind = .interval
            if let everyMs = scheduleObj?["everyMs"]?.intValue {
                intervalSeconds = max(1, everyMs / 1000)
            } else if let secs = scheduleObj?["intervalSeconds"]?.intValue {
                intervalSeconds = max(1, secs)
            }
        case "fixed_time", "fixedtime":
            kind = .fixedTime
            intervalSeconds = nil
            fixedTimeHHMM = (scheduleObj?["timeOfDay"]?.stringValue ?? scheduleObj?["fixedTimeHHMM"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "09:00"
        case "once":
            kind = .once
            intervalSeconds = nil
            if let runAtRaw = scheduleObj?["runAt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !runAtRaw.isEmpty {
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                onceAt = parser.date(from: runAtRaw) ?? ISO8601DateFormatter().date(from: runAtRaw)
            }
        case "cron":
            kind = .cron
            intervalSeconds = nil
            cronExpression = (scheduleObj?["expression"]?.stringValue ?? scheduleObj?["cron"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        default:
            kind = .interval
        }

        let modelSelection = parseModelSelection(obj["modelSelection"])
        let runtimeMode = Self.parseRuntimeMode(obj["runtimeMode"]?.stringValue ?? "") ?? .approvalRequired

        return ScheduledTaskRecord(
            id: id,
            name: name,
            isEnabled: isEnabled,
            kind: kind,
            intervalSeconds: intervalSeconds,
            fixedTimeHHMM: fixedTimeHHMM,
            onceAt: onceAt,
            cronExpression: cronExpression,
            timeZoneIdentifier: obj["timeZone"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            threadMode: threadMode,
            targetThreadID: targetThreadID,
            repoRootPath: repoRootPath,
            prompt: prompt,
            modelSelection: modelSelection,
            runtimeMode: runtimeMode
        )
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
        let fallbackInstanceID = defaultWireInstanceID(for: modelSelection.provider)
        let instanceID = sanitizeProviderInstanceID(modelSelection.instanceID, fallbackDriver: fallbackInstanceID)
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

    // MARK: - Assets (`assets.createUrl` & Project Resolution)

    private func resolveCustomIconData(forWorkspaceRoot workspaceRoot: String) async -> Data? {
        let canonical = ConnectProjectFaviconResolver.canonicalPath(workspaceRoot)
        let projects = await bridge.listProjects()
        if let matched = projects.first(where: { ConnectProjectFaviconResolver.canonicalPath($0.workspaceRoot) == canonical }),
           let data = matched.customIconData, !data.isEmpty {
            return data
        }
        if let loader = bridge.projectCustomIconData,
           let data = await loader(canonical), !data.isEmpty {
            return data
        }
        return nil
    }

    private func handleAttachmentsCreateUploadURL(payload: JSONValue) throws -> JSONValue {
        guard let obj = payload.objectValue,
              let rawName = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty,
              rawName.count <= 255,
              let rawMime = obj["mimeType"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawMime.isEmpty,
              rawMime.count <= 100,
              let sizeBytes = obj["sizeBytes"]?.intValue,
              sizeBytes >= 1 else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_attachment_upload_request")
        }
        let attachmentType = obj["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "image"
        guard attachmentType == "image" || attachmentType == "file" else {
            throw ConnectAuthError.invalidRequest(reason: "unsupported_attachment_type")
        }
        let resolvedMime: String
        if attachmentType == "image" {
            guard let normalized = ConnectAttachmentStore.normalizedImageMimeType(rawMime),
                  sizeBytes <= ConnectAttachmentStore.maxImageBytes else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_image_upload_parameters")
            }
            resolvedMime = normalized
        } else {
            guard sizeBytes <= ConnectAttachmentStore.maxFileBytes else {
                throw ConnectAuthError.invalidRequest(reason: "attachment_too_large")
            }
            resolvedMime = rawMime
        }

        let attachmentID = "\(ConnectAttachmentStore.pendingPrefix)\(UUID().uuidString.lowercased())"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let expiresAt = nowMs + ConnectAttachmentStore.uploadTTLMs
        let claims = ConnectAssetClaims(
            v: 1,
            kind: "attachment-upload",
            exp: expiresAt,
            attachmentId: attachmentID,
            fileName: rawName,
            mimeType: resolvedMime,
            sizeBytes: sizeBytes,
            attachmentType: attachmentType
        )
        let token = try assetSigner.issueToken(for: claims)
        return .object([
            "attachmentId": .string(attachmentID),
            "relativeUrl": .string("/api/attachments/upload/\(token)"),
            "expiresAt": .int(Int(expiresAt)),
        ])
    }

    private func handleAttachmentsDelete(payload: JSONValue) throws -> JSONValue {
        guard let attachmentID = payload.objectValue?["attachmentId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              ConnectAttachmentStore.isValidAttachmentID(attachmentID) else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_attachment_id")
        }
        ConnectAttachmentStore.deletePendingAttachment(attachmentId: attachmentID)
        return .null
    }

    private func handleAssetsCreateURL(payload: JSONValue) async throws -> JSONValue {
        guard let resource = payload.objectValue?["resource"]?.objectValue,
              let tag = resource["_tag"]?.stringValue else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_asset_resource")
        }

        switch tag {
        case "project-favicon":
            guard let cwd = resource["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else {
                throw ConnectAuthError.invalidRequest(reason: "missing_project_cwd")
            }
            try await authorizeWorkspacePath(cwd)
            let preferredPath = resource["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let customIcon = await resolveCustomIconData(forWorkspaceRoot: cwd)
            let resolved = ConnectProjectFaviconResolver.resolve(
                workspaceRoot: cwd,
                customIconData: customIcon,
                preferredFaviconPath: preferredPath
            )

            let expiresAt = ConnectProjectFaviconResolver.bucketedExpiryMs()
            let claims = ConnectAssetClaims(
                v: 1,
                kind: "project-favicon",
                cwd: cwd,
                path: resolved?.sourcePath ?? preferredPath,
                exp: expiresAt
            )
            let token = try assetSigner.issueToken(for: claims)
            let fileName = resolved?.fileName ?? ConnectProjectFaviconResolver.fallbackMarker
            let encodedFileName = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileName
            var response: [String: JSONValue] = [
                "relativeUrl": .string("/api/assets/\(token)/\(encodedFileName)"),
                "expiresAt": .int(Int(expiresAt)),
            ]
            if let resolved {
                response["sourcePath"] = .string(resolved.sourcePath)
                response["fileRevision"] = .string(resolved.fileRevision)
            }
            return .object(response)

        case "attachment":
            guard let attachmentID = resource["attachmentId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  ConnectAttachmentStore.isValidAttachmentID(attachmentID) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_attachment_id")
            }
            guard let fileURL = ConnectAttachmentStore.resolveExistingAttachmentURL(attachmentId: attachmentID) else {
                throw ConnectAssetRPCError.attachmentNotFound(resource: .object(resource))
            }
            let rawFileName = resource["fileName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? fileURL.lastPathComponent
            let safeFileName = ConnectAttachmentStore.sanitizeDownloadFileName(
                rawFileName,
                fallbackExtension: fileURL.pathExtension.nilIfEmpty ?? "bin"
            )
            let encodedFileName = safeFileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? safeFileName
            let declaredMime = resource["mimeType"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let resolvedMime = declaredMime ?? ConnectAttachmentStore.mimeType(forFileExtension: fileURL.pathExtension)
            let disposition = resource["disposition"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isImage = resolvedMime.lowercased().hasPrefix("image/")
            let download = (disposition == "attachment") || (!isImage && disposition != "inline")

            let expiresAt = ConnectProjectFaviconResolver.bucketedExpiryMs()
            let claims = ConnectAssetClaims(
                v: 1,
                kind: "attachment",
                exp: expiresAt,
                attachmentId: attachmentID,
                fileName: safeFileName,
                mimeType: resolvedMime,
                download: download ? true : nil
            )
            let token = try assetSigner.issueToken(for: claims)
            var response: [String: JSONValue] = [
                "relativeUrl": .string("/api/assets/\(token)/\(encodedFileName)"),
                "expiresAt": .int(Int(expiresAt)),
            ]
            if isImage, let dims = ConnectAttachmentStore.imageDimensions(at: fileURL) {
                response["imageDimensions"] = .object([
                    "width": .int(dims.width),
                    "height": .int(dims.height),
                ])
            }
            if let revision = ConnectAttachmentStore.cachedSHA256Hex(for: fileURL) {
                response["fileRevision"] = .string(revision)
            }
            return .object(response)

        default:
            throw ConnectAuthError.invalidRequest(reason: "unsupported_asset_resource")
        }
    }

    private func enrichProjectSummary(_ summary: ConnectProjectSummary) async -> ConnectProjectSummary {
        var copy = Self.sanitizedProjectSummary(summary)
        if copy.customIconData == nil, let loader = bridge.projectCustomIconData {
            copy.customIconData = await loader(copy.workspaceRoot)
        }
        if let resolved = ConnectProjectFaviconResolver.resolve(
            workspaceRoot: copy.workspaceRoot,
            customIconData: copy.customIconData,
            preferredFaviconPath: copy.faviconPath
        ) {
            copy.faviconPath = resolved.sourcePath
        }
        return copy
    }

    private struct ThreadProjectInput: Sendable {
        var id: UUID
        var projectID: UUID?
        var repoRootPath: String?
        var worktreePath: String?
        var createdAt: Date
        var updatedAt: Date

        init(_ record: AgentThreadRecord) {
            self.id = record.id
            self.projectID = record.projectID
            self.repoRootPath = record.repoRootPath
            self.worktreePath = record.worktreePath
            self.createdAt = record.createdAt
            self.updatedAt = record.updatedAt
        }

        init(_ entry: ThreadIndexEntry) {
            self.id = entry.id
            self.projectID = entry.projectID
            self.repoRootPath = entry.repoRootPath
            self.worktreePath = entry.worktreePath
            self.createdAt = entry.createdAt
            self.updatedAt = entry.updatedAt
        }
    }

    private func resolveCurrentProjectsForIdentities() async -> [ConnectProjectSummary] {
        let entries = (await listThreadIndexEntries(includeArchived: true))
            .filter { !Self.isEmptySideChatPlaceholder($0) }
        return await resolveProjectsAndThreadMappings(entries: entries).projects
    }

    private func resolveProjectsAndThreadMappings(
        entries: [ThreadIndexEntry]
    ) async -> (projects: [ConnectProjectSummary], projectIDByThreadID: [UUID: String]) {
        await resolveProjectsAndThreadMappings(inputs: entries.map(ThreadProjectInput.init))
    }

    private func resolveProjectsAndThreadMappings(
        threads: [AgentThreadRecord]
    ) async -> (projects: [ConnectProjectSummary], projectIDByThreadID: [UUID: String]) {
        await resolveProjectsAndThreadMappings(inputs: threads.map(ThreadProjectInput.init))
    }

    private func resolveProjectsAndThreadMappings(
        inputs: [ThreadProjectInput]
    ) async -> (projects: [ConnectProjectSummary], projectIDByThreadID: [UUID: String]) {
        let baseRaw = await bridge.listProjects()
        var projects: [ConnectProjectSummary] = []
        projects.reserveCapacity(baseRaw.count)
        for summary in baseRaw {
            projects.append(await enrichProjectSummary(summary))
        }

        var projectByID: [String: ConnectProjectSummary] = [:]
        var projectByCanonicalRoot: [String: ConnectProjectSummary] = [:]
        for project in projects {
            let pid = project.id.lowercased()
            if projectByID[pid] == nil {
                projectByID[pid] = project
            }
            let canonical = ConnectProjectFaviconResolver.canonicalPath(project.workspaceRoot)
            if projectByCanonicalRoot[canonical] == nil {
                projectByCanonicalRoot[canonical] = project
            }
        }

        let fallbackProjectID = "00000000-0000-0000-0000-000000000000"
        var needsFallbackProject = false
        var projectIDByThreadID: [UUID: String] = [:]
        projectIDByThreadID.reserveCapacity(inputs.count)

        for thread in inputs {
            if let pid = thread.projectID?.uuidString.lowercased(),
               projectByID[pid] != nil {
                projectIDByThreadID[thread.id] = pid
                continue
            }

            if let wt = thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let canonicalWT = ConnectProjectFaviconResolver.canonicalPath(wt)
                if let matched = projectByCanonicalRoot[canonicalWT] {
                    projectIDByThreadID[thread.id] = matched.id.lowercased()
                    continue
                }
            }

            if let repo = thread.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let canonicalRepo = ConnectProjectFaviconResolver.canonicalPath(repo)
                if let matched = projectByCanonicalRoot[canonicalRepo] {
                    projectIDByThreadID[thread.id] = matched.id.lowercased()
                    continue
                }
            }

            if let rootPath = thread.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let canonicalRoot = ConnectProjectFaviconResolver.canonicalPath(rootPath)
                if let existing = projectByCanonicalRoot[canonicalRoot] {
                    projectIDByThreadID[thread.id] = existing.id.lowercased()
                    continue
                }
                let syntheticID = Project.stableID(forCanonicalPath: canonicalRoot).uuidString.lowercased()
                let title = URL(fileURLWithPath: rootPath).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? "Project"
                let rawSynthetic = ConnectProjectSummary(
                    id: syntheticID,
                    title: title,
                    workspaceRoot: rootPath,
                    createdAt: ConnectAuthService.isoString(thread.createdAt),
                    updatedAt: ConnectAuthService.isoString(thread.updatedAt)
                )
                let enriched = await enrichProjectSummary(rawSynthetic)
                projects.append(enriched)
                projectByID[syntheticID] = enriched
                projectByCanonicalRoot[canonicalRoot] = enriched
                projectIDByThreadID[thread.id] = syntheticID
                continue
            }

            needsFallbackProject = true
            projectIDByThreadID[thread.id] = fallbackProjectID
        }

        if needsFallbackProject && projectByID[fallbackProjectID] == nil {
            let bridgeConfig = await bridge.getServerConfig()
            let fallbackRoot = Self.resolveServerCwd(bridgeConfig: bridgeConfig, projects: projects)
            let fallback = ConnectProjectSummary(
                id: fallbackProjectID,
                title: "Workspace",
                workspaceRoot: fallbackRoot
            )
            projects.append(fallback)
        }

        return (projects, projectIDByThreadID)
    }

    private func resolveThreadProjectAssignment(
        for thread: AgentThreadRecord,
        includeSynthesizedSummary: Bool = true
    ) async -> (projectID: String, synthesizedProject: ConnectProjectSummary?) {
        let baseRaw = await bridge.listProjects()
        let baseProjects = baseRaw.map(Self.sanitizedProjectSummary)
        if let pid = thread.projectID?.uuidString.lowercased(),
           baseProjects.contains(where: { $0.id.lowercased() == pid }) {
            return (pid, nil)
        }
        if let wt = thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let canonicalWT = ConnectProjectFaviconResolver.canonicalPath(wt)
            if let matched = baseProjects.first(where: { ConnectProjectFaviconResolver.canonicalPath($0.workspaceRoot) == canonicalWT }) {
                return (matched.id.lowercased(), nil)
            }
        }
        if let repo = thread.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let canonicalRepo = ConnectProjectFaviconResolver.canonicalPath(repo)
            if let matched = baseProjects.first(where: { ConnectProjectFaviconResolver.canonicalPath($0.workspaceRoot) == canonicalRepo }) {
                return (matched.id.lowercased(), nil)
            }
        }
        if let rootPath = thread.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let canonicalRoot = ConnectProjectFaviconResolver.canonicalPath(rootPath)
            let syntheticID = Project.stableID(forCanonicalPath: canonicalRoot).uuidString.lowercased()
            guard includeSynthesizedSummary else {
                return (syntheticID, nil)
            }
            let title = URL(fileURLWithPath: rootPath).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "Project"
            let rawSynthetic = ConnectProjectSummary(
                id: syntheticID,
                title: title,
                workspaceRoot: rootPath,
                createdAt: ConnectAuthService.isoString(thread.createdAt),
                updatedAt: ConnectAuthService.isoString(thread.updatedAt)
            )
            let enriched = await enrichProjectSummary(rawSynthetic)
            return (syntheticID, enriched)
        }
        let fallbackID = "00000000-0000-0000-0000-000000000000"
        guard includeSynthesizedSummary else {
            return (fallbackID, nil)
        }
        let bridgeConfig = await bridge.getServerConfig()
        let fallbackRoot = Self.resolveServerCwd(bridgeConfig: bridgeConfig, projects: baseProjects)
        let fallback = ConnectProjectSummary(id: fallbackID, title: "Workspace", workspaceRoot: fallbackRoot)
        return (fallbackID, fallback)
    }

    // MARK: - Snapshot & Command Translation

    private static func isEmptySideChatPlaceholder(_ thread: AgentThreadRecord) -> Bool {
        thread.origin == .sideChat && thread.turns.isEmpty && !thread.isRunning
    }

    private static func isEmptySideChatPlaceholder(_ entry: ThreadIndexEntry) -> Bool {
        entry.origin == .sideChat && entry.turnCount == 0 && !entry.isRunning
    }

    private func activeRunIDSet() async -> Set<UUID>? {
        await bridge.orchestration?.activeRunThreadIDs()
    }

    private struct BranchLookupCandidate: Sendable {
        var isArchived: Bool
        var branch: String?
        var worktreePath: String?
        var repoRootPath: String?
    }

    private func resolveBranchesByThreadDirectory(for threads: [AgentThreadRecord]) async -> [String: String] {
        await resolveBranches(for: threads.map {
            BranchLookupCandidate(
                isArchived: $0.isArchived,
                branch: $0.branch,
                worktreePath: $0.worktreePath,
                repoRootPath: $0.repoRootPath
            )
        })
    }

    private func resolveBranchesByThreadDirectory(for entries: [ThreadIndexEntry]) async -> [String: String] {
        await resolveBranches(for: entries.map {
            BranchLookupCandidate(
                isArchived: $0.isArchived,
                branch: $0.branch,
                worktreePath: $0.worktreePath,
                repoRootPath: $0.repoRootPath
            )
        })
    }

    private func resolveBranches(for candidates: [BranchLookupCandidate]) async -> [String: String] {
        var uniqueDirs: [String] = []
        var seenDirs: Set<String> = []
        for candidate in candidates where !candidate.isArchived {
            guard candidate.branch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true else { continue }
            if let path = (candidate.worktreePath ?? candidate.repoRootPath)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               seenDirs.insert(path).inserted {
                uniqueDirs.append(path)
            }
        }
        guard !uniqueDirs.isEmpty else { return [:] }

        let now = Date()
        var out: [String: String] = [:]
        var uncached: [String] = []
        for path in uniqueDirs {
            let canonical = Self.canonicalWorkspacePath(path)
            if let cached = branchCacheByDir[canonical],
               now.timeIntervalSince(cached.fetchedAt) < Self.branchCacheTTL {
                if let branch = cached.branch {
                    out[path] = branch
                }
            } else {
                uncached.append(path)
            }
        }
        if uncached.isEmpty {
            return out
        }

        let fetched: [(path: String, canonical: String, branch: String?)] = await withTaskGroup(
            of: (String, String, String?).self
        ) { group in
            let maxConcurrent = 6
            var iterator = uncached.makeIterator()
            for _ in 0..<min(maxConcurrent, uncached.count) {
                if let path = iterator.next() {
                    let canonical = Self.canonicalWorkspacePath(path)
                    group.addTask {
                        let branch = await ConnectVCSService.currentBranchName(in: URL(fileURLWithPath: path, isDirectory: true))
                        return (path, canonical, branch)
                    }
                }
            }
            var results: [(String, String, String?)] = []
            while let item = await group.next() {
                results.append(item)
                if let nextPath = iterator.next() {
                    let canonical = Self.canonicalWorkspacePath(nextPath)
                    group.addTask {
                        let branch = await ConnectVCSService.currentBranchName(in: URL(fileURLWithPath: nextPath, isDirectory: true))
                        return (nextPath, canonical, branch)
                    }
                }
            }
            return results
        }

        for item in fetched {
            if branchCacheByDir.count >= Self.maxBranchCacheEntries {
                let cutoff = now.addingTimeInterval(-Self.branchCacheTTL)
                branchCacheByDir = branchCacheByDir.filter { $0.value.fetchedAt > cutoff }
                if branchCacheByDir.count >= Self.maxBranchCacheEntries,
                   let oldestKey = branchCacheByDir.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                    branchCacheByDir.removeValue(forKey: oldestKey)
                }
            }
            branchCacheByDir[item.canonical] = (branch: item.branch, fetchedAt: now)
            if let branch = item.branch {
                out[item.path] = branch
            }
        }
        return out
    }

    private func buildShellSnapshot(
        omitIdleSubagents: Bool = false,
        omitOlderSettled: Bool = false,
        includeProjectIdentities: Bool = false
    ) async throws -> JSONValue {
        _ = omitIdleSubagents
        await ensureEventObserverStarted()
        let snapSeq = nextSequence()
        let allEntries = (await listThreadIndexEntries(includeArchived: true))
            .filter { $0.origin != .subagent && !Self.isEmptySideChatPlaceholder($0) }
        let activeRunIDs = await activeRunIDSet()
        let resolved = await resolveProjectsAndThreadMappings(entries: allEntries)
        let activeEntries = allEntries.filter { !$0.isArchived }
        let branchesByDir = await resolveBranchesByThreadDirectory(for: activeEntries)

        // Hydrate only legacy index entries written before the 11 summary fields existed.
        let candidateEntries = omitOlderSettled ? activeEntries : allEntries
        var hydratedByID: [UUID: AgentThreadRecord] = [:]
        for entry in candidateEntries where entry.turnCount > 0 && entry.latestTurnID == nil {
            if let record = await bridge.orchestration?.thread(id: entry.id) {
                hydratedByID[entry.id] = record
            }
        }

        func branchFor(_ entry: ThreadIndexEntry) -> String? {
            if let explicit = entry.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                return explicit
            }
            guard !entry.isArchived,
                  let dir = (entry.worktreePath ?? entry.repoRootPath)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
                return nil
            }
            return branchesByDir[dir]
        }

        func makeShellItem(for entry: ThreadIndexEntry) -> JSONValue {
            let pid = resolved.projectIDByThreadID[entry.id]
            let branch = branchFor(entry)
            if let record = hydratedByID[entry.id] {
                return shellThreadJSON(record, resolvedProjectID: pid, activeRunIDs: activeRunIDs, resolvedBranch: branch)
            }
            return shellThreadJSON(entry, resolvedProjectID: pid, activeRunIDs: activeRunIDs, resolvedBranch: branch)
        }

        var keptActiveEntries = activeEntries
        var olderSettledPayload: JSONValue? = nil

        if omitOlderSettled {
            let settledTimes = activeEntries
                .filter { $0.isSettled }
                .compactMap { $0.settledAt ?? $0.updatedAt }
                .sorted(by: >)
            let cutoffDate: Date? = if settledTimes.count >= Self.newestSettledKeptCount {
                settledTimes[Self.newestSettledKeptCount - 1]
            } else {
                settledTimes.last
            }

            var omittedCountsByProject: [String: Int] = [:]
            if let cutoffDate {
                var filtered: [ThreadIndexEntry] = []
                filtered.reserveCapacity(activeEntries.count)
                for entry in activeEntries {
                    let isRunning = activeRunIDs?.contains(entry.id) ?? entry.isRunning
                    let settledDate = entry.settledAt ?? entry.updatedAt
                    let isOlderSettled = entry.isSettled && !entry.isPinned && !isRunning && settledDate < cutoffDate
                    if isOlderSettled {
                        let pid = resolved.projectIDByThreadID[entry.id]
                            ?? (entry.projectID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")!).uuidString.lowercased()
                        omittedCountsByProject[pid, default: 0] += 1
                    } else {
                        filtered.append(entry)
                    }
                }
                keptActiveEntries = filtered
            }
            let countsArray: [JSONValue] = omittedCountsByProject
                .sorted { $0.key < $1.key }
                .map { pid, count in
                    .object(["projectId": .string(pid), "count": .int(count)])
                }
            olderSettledPayload = .object([
                "before": .string(ConnectAuthService.isoString(cutoffDate ?? Date())),
                "asOfSequence": .int(snapSeq),
                "counts": .array(countsArray),
            ])
        }

        let activeThreads = keptActiveEntries.map(makeShellItem(for:))
        let archivedThreads: [JSONValue] = omitOlderSettled
            ? []
            : allEntries.filter { $0.isArchived }.map(makeShellItem(for:))

        var out: [String: JSONValue] = [
            "schemaVersion": .int(1),
            "snapshotSequence": .int(snapSeq),
            "projects": try JSONValue.fromEncodable(resolved.projects),
            "threads": .array(activeThreads),
            "archivedThreads": .array(archivedThreads),
        ]
        if let olderSettledPayload {
            out["olderSettled"] = olderSettledPayload
        }
        if includeProjectIdentities {
            out["projectIdentities"] = .string(Self.projectIdentitiesDigest(projects: resolved.projects))
        }
        return .object(out)
    }

    private func buildArchivedShellSnapshot() async throws -> JSONValue {
        let allEntries = (await listThreadIndexEntries(includeArchived: true))
            .filter { $0.origin != .subagent && !Self.isEmptySideChatPlaceholder($0) }
        let activeRunIDs = await activeRunIDSet()
        let resolved = await resolveProjectsAndThreadMappings(entries: allEntries)
        let archivedOnly = allEntries.filter { $0.isArchived }
        var hydratedByID: [UUID: AgentThreadRecord] = [:]
        for entry in archivedOnly where entry.turnCount > 0 && entry.latestTurnID == nil {
            if let record = await bridge.orchestration?.thread(id: entry.id) {
                hydratedByID[entry.id] = record
            }
        }
        let archivedThreads = archivedOnly.map { entry -> JSONValue in
            let pid = resolved.projectIDByThreadID[entry.id]
            let branch = entry.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if let record = hydratedByID[entry.id] {
                return shellThreadJSON(record, resolvedProjectID: pid, activeRunIDs: activeRunIDs, resolvedBranch: branch)
            }
            return shellThreadJSON(entry, resolvedProjectID: pid, activeRunIDs: activeRunIDs, resolvedBranch: branch)
        }
        return .object([
            "schemaVersion": .int(1),
            "snapshotSequence": .int(nextSequence()),
            "projects": try JSONValue.fromEncodable(resolved.projects),
            "threads": .array(archivedThreads),
        ])
    }

    private func buildOlderSettledThreadsResponse(payload: JSONValue) async throws -> JSONValue {
        let obj = payload.objectValue ?? [:]
        let snapSeq = nextSequence()
        let activeEntries = (await listThreadIndexEntries(includeArchived: false))
            .filter { $0.origin != .subagent && !Self.isEmptySideChatPlaceholder($0) }
        let activeRunIDs = await activeRunIDSet()
        let resolved = await resolveProjectsAndThreadMappings(entries: activeEntries)

        let beforeDate: Date? = obj["olderSettledBefore"]?.stringValue.flatMap(Self.parseISO8601Date)
        let filterProjectIDs: Set<String>? = {
            guard let raw = obj["projectIds"]?.arrayValue?.compactMap(\.stringValue), !raw.isEmpty else {
                return nil
            }
            return Set(raw.map { $0.lowercased() })
        }()
        let limit = min(200, max(1, obj["limit"]?.intValue ?? 50))

        var matching: [ThreadIndexEntry] = []
        var countsByProject: [String: Int] = [:]
        for entry in activeEntries {
            let isRunning = activeRunIDs?.contains(entry.id) ?? entry.isRunning
            guard entry.isSettled, !entry.isPinned, !isRunning else { continue }
            let settledDate = entry.settledAt ?? entry.updatedAt
            if let beforeDate, settledDate >= beforeDate { continue }
            let pid = resolved.projectIDByThreadID[entry.id]
                ?? (entry.projectID ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")!).uuidString.lowercased()
            if let filterProjectIDs, !filterProjectIDs.contains(pid) { continue }
            countsByProject[pid, default: 0] += 1
            matching.append(entry)
        }

        let sorted = matching.sorted {
            ($0.settledAt ?? $0.updatedAt) > ($1.settledAt ?? $1.updatedAt)
        }
        let pageEntries = Array(sorted.prefix(limit))
        var hydratedByID: [UUID: AgentThreadRecord] = [:]
        for entry in pageEntries where entry.turnCount > 0 && entry.latestTurnID == nil {
            if let record = await bridge.orchestration?.thread(id: entry.id) {
                hydratedByID[entry.id] = record
            }
        }
        let wiredThreads = pageEntries.map { entry -> JSONValue in
            let pid = resolved.projectIDByThreadID[entry.id]
            let branch = entry.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if let record = hydratedByID[entry.id] {
                return shellThreadJSON(record, resolvedProjectID: pid, activeRunIDs: activeRunIDs, resolvedBranch: branch)
            }
            return shellThreadJSON(entry, resolvedProjectID: pid, activeRunIDs: activeRunIDs, resolvedBranch: branch)
        }
        let countsJSON: [JSONValue] = countsByProject
            .sorted { $0.key < $1.key }
            .map { pid, count in
                .object(["projectId": .string(pid), "count": .int(count)])
            }
        return .object([
            "snapshotSequence": .int(snapSeq),
            "threads": .array(wiredThreads),
            "counts": .array(countsJSON),
        ])
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: trimmed) { return d }
        return ISO8601DateFormatter().date(from: trimmed)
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

    private static let deferrableWorkItemTypes: Set<String> = [
        "command_execution",
        "reasoning",
        "file_change",
        "file_search",
        "web_search",
        "dynamic_tool",
    ]

    private struct ProviderRegistrationSnapshot: Sendable {
        var instanceID: String
        var providerThreadID: String
        var selection: ModelSelection
        var isActive: Bool
        var isWaitingApproval: Bool
        var hasExecutedTurn: Bool
        var firstOrdinal: Int?
        var lastOrdinal: Int?
    }

    private struct FrozenTurnPrefixCache: Sendable {
        var threadID: UUID
        var turns: [AgentTurnRecord]
        var threadUpdatedAt: Date
        var allTurnsHaveFinishedAt: Bool
        var modelSelection: ModelSelection
        var threadOrigin: AgentThreadOrigin
        var primaryProviderThreadID: String?
        var runs: [JSONValue]
        var attempts: [JSONValue]
        var providerTurns: [JSONValue]
        var messages: [JSONValue]
        var plans: [JSONValue]
        var turnItems: [JSONValue]
        var visibleTurnItems: [JSONValue]
        var runtimeRequests: [JSONValue]
        var ordinal: Int
        var providerOrder: [String]
        var providersByInstanceID: [String: ProviderRegistrationSnapshot]
    }

    private struct HistoryPageResult: Sendable {
        var items: [JSONValue]
        var nextCursor: String?
        var hasMoreHistory: Bool
        var oldestSelectedOriginalIndex: Int?
    }

    private func buildThreadBoundedSnapshot(
        thread: AgentThreadRecord,
        compactTurnItems: Bool = false,
        dedupeBodies: Bool = false,
        deferWork: Bool = false,
        compactIds: Bool = false,
        now: Date = Date(),
        preResolvedProjectID: String? = nil
    ) async throws -> (snapshot: JSONValue, snapshotSequence: Int, fullProjection: JSONValue, projectID: String) {
        let projectID: String
        if let preResolvedProjectID {
            projectID = preResolvedProjectID
        } else {
            projectID = await resolveThreadProjectAssignment(
                for: thread,
                includeSynthesizedSummary: false
            ).projectID
        }
        let fullProjection = try await buildV2ThreadProjection(
            thread: thread,
            now: now,
            preResolvedProjectID: projectID
        )
        let snapshotSequence = nextSequence()
        let bounded = Self.makeBoundedSnapshotPayload(
            fullProjection: fullProjection,
            turnCount: thread.turns.count,
            snapshotSequence: snapshotSequence,
            compactTurnItems: compactTurnItems,
            dedupeBodies: dedupeBodies,
            deferWork: deferWork,
            compactIds: compactIds
        )
        return (bounded, snapshotSequence, fullProjection, projectID)
    }

    private func buildThreadSnapshotForStream(
        thread: AgentThreadRecord,
        options: ThreadSubscriptionOptions,
        now: Date = Date(),
        preResolvedProjectID: String? = nil
    ) async throws -> (snapshot: JSONValue, snapshotSequence: Int, fullProjection: JSONValue, projectID: String) {
        if options.acceptBoundedSnapshot {
            return try await buildThreadBoundedSnapshot(
                thread: thread,
                compactTurnItems: options.acceptCompactTurnItems,
                dedupeBodies: options.acceptDedupedBodies,
                deferWork: options.acceptDeferredWork,
                compactIds: options.compactIds,
                now: now,
                preResolvedProjectID: preResolvedProjectID
            )
        }
        let projectID: String
        if let preResolvedProjectID {
            projectID = preResolvedProjectID
        } else {
            projectID = await resolveThreadProjectAssignment(
                for: thread,
                includeSynthesizedSummary: false
            ).projectID
        }
        let fullProjection = try await buildV2ThreadProjection(
            thread: thread,
            now: now,
            preResolvedProjectID: projectID
        )
        let snapshotSequence = nextSequence()
        var projected = fullProjection
        if options.acceptDedupedBodies || options.acceptCompactTurnItems {
            var projObj = fullProjection.objectValue ?? [:]
            if options.acceptDedupedBodies {
                let messageIDs = Set((projObj["messages"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
                let dedupedVisible = (projObj["visibleTurnItems"]?.arrayValue ?? []).map {
                    Self.applyDedupeToVisibleRow($0, messageIDs: messageIDs)
                }
                projObj["visibleTurnItems"] = .array(dedupedVisible)
                if !options.acceptCompactTurnItems {
                    projObj["turnItems"] = .array(dedupedVisible.compactMap { $0.objectValue?["item"] })
                }
            }
            if options.acceptCompactTurnItems {
                projObj["turnItems"] = .array([])
                projObj["turnItemsOmitLocalVisible"] = .bool(true)
            }
            projected = .object(projObj)
        }
        var snapshot: [String: JSONValue] = [
            "snapshotSequence": .int(snapshotSequence),
            "projection": projected,
            "historyCursor": .null,
            "hasMoreHistory": .bool(false),
            "latestLocalTurnOrdinal": thread.turns.isEmpty ? .null : .int(thread.turns.count - 1),
        ]
        if options.compactIds {
            snapshot["ids"] = .array([])
        }
        return (.object(snapshot), snapshotSequence, fullProjection, projectID)
    }

    private func buildThreadHistoryPage(
        thread: AgentThreadRecord,
        cursor: ThreadHistoryCursor,
        throughEntryID: String?,
        view: String?,
        deferWork: Bool
    ) async throws -> JSONValue {
        let fullProjection = try await buildV2ThreadProjection(thread: thread)
        let snapSeq = (cursor.seq > 0) ? cursor.seq : nextSequence()
        return Self.makeThreadHistoryPagePayload(
            fullProjection: fullProjection,
            cursor: cursor,
            snapshotSequence: snapSeq,
            throughEntryID: throughEntryID,
            view: view,
            deferWork: deferWork
        )
    }

    private static func makeBoundedSnapshotPayload(
        fullProjection: JSONValue,
        turnCount: Int,
        snapshotSequence: Int,
        compactTurnItems: Bool,
        dedupeBodies: Bool,
        deferWork: Bool,
        compactIds: Bool
    ) -> JSONValue {
        let projObj = fullProjection.objectValue ?? [:]
        let rawVisible = projObj["visibleTurnItems"]?.arrayValue ?? []
        let runsArray = projObj["runs"]?.arrayValue ?? []
        let runsByID = Dictionary(
            runsArray.compactMap { run -> (String, JSONValue)? in
                guard let id = run["id"]?.stringValue else { return nil }
                return (id, run)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let effectiveRows = deferWork ? applyDeferWork(rawVisible, runsByID: runsByID) : rawVisible
        let messageIDs = dedupeBodies
            ? Set((projObj["messages"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
            : nil

        let page = selectHistoryWindow(
            from: effectiveRows,
            exclusiveEndIndex: effectiveRows.count,
            snapshotSequence: snapshotSequence,
            maxUserTurns: boundedMaxUserTurns,
            maxItems: boundedMaxItems,
            maxTurnItems: boundedMaxTurnItems,
            maxEncodedBytes: boundedMaxEncodedBytes,
            dedupeMessageIDs: messageIDs
        )

        var selectedRows = page.items
        if let oldestIdx = page.oldestSelectedOriginalIndex, oldestIdx > 0 {
            let pendingReqIDs = Set(
                (projObj["runtimeRequests"]?.arrayValue ?? [])
                    .filter { $0["status"]?.stringValue == "pending" }
                    .compactMap { $0["id"]?.stringValue }
            )
            if !pendingReqIDs.isEmpty {
                var extraPending: [JSONValue] = []
                for idx in 0..<oldestIdx {
                    let row = effectiveRows[idx]
                    guard let item = row["item"]?.objectValue,
                          let reqID = item["requestId"]?.stringValue,
                          pendingReqIDs.contains(reqID) else {
                        continue
                    }
                    let rowToKeep = messageIDs.map { applyDedupeToVisibleRow(row, messageIDs: $0) } ?? row
                    extraPending.append(rowToKeep)
                }
                if !extraPending.isEmpty {
                    selectedRows = renumberVisibleRows(extraPending + selectedRows)
                }
            }
        }

        let boundedProjection = filterBoundedProjection(
            projObj: projObj,
            selectedVisibleRows: selectedRows,
            compactTurnItems: compactTurnItems
        )

        var snapshot: [String: JSONValue] = [
            "snapshotSequence": .int(snapshotSequence),
            "projection": boundedProjection,
            "historyCursor": page.nextCursor.map { .string($0) } ?? .null,
            "hasMoreHistory": .bool(page.hasMoreHistory),
            "latestLocalTurnOrdinal": turnCount == 0 ? .null : .int(turnCount - 1),
        ]
        if compactIds {
            snapshot["ids"] = .array([])
        }
        return .object(snapshot)
    }

    private static func makeThreadHistoryPagePayload(
        fullProjection: JSONValue,
        cursor: ThreadHistoryCursor,
        snapshotSequence: Int,
        throughEntryID: String?,
        view: String?,
        deferWork: Bool
    ) -> JSONValue {
        let projObj = fullProjection.objectValue ?? [:]
        let rawVisible = projObj["visibleTurnItems"]?.arrayValue ?? []
        let runsByID = Dictionary(
            (projObj["runs"]?.arrayValue ?? []).compactMap { run -> (String, JSONValue)? in
                guard let id = run["id"]?.stringValue else { return nil }
                return (id, run)
            },
            uniquingKeysWith: { first, _ in first }
        )

        if view == "work" {
            let endIdx = findCursorEndIndex(in: rawVisible, cursor: cursor)
            if let throughEntryID,
               let startIdx = rawVisible.firstIndex(where: { $0["sourceItemId"]?.stringValue == throughEntryID }),
               startIdx < endIdx {
                let anchor = rawVisible[startIdx]
                let anchorSourceThreadID = anchor["sourceThreadId"]?.stringValue
                let anchorRunID = anchor["item"]?["runId"]?.stringValue
                let workRows = rawVisible[startIdx..<endIdx].filter { row in
                    let item = row["item"]
                    let itemType = item?["type"]?.stringValue ?? ""
                    let itemStatus = item?["status"]?.stringValue ?? ""
                    return row["sourceThreadId"]?.stringValue == anchorSourceThreadID
                        && item?["runId"]?.stringValue == anchorRunID
                        && itemStatus == "completed"
                        && item?["persistentOutput"]?.boolValue != true
                        && deferrableWorkItemTypes.contains(itemType)
                }
                let page = selectHistoryWindow(
                    from: Array(workRows),
                    exclusiveEndIndex: workRows.count,
                    snapshotSequence: snapshotSequence,
                    maxUserTurns: boundedMaxUserTurns,
                    maxItems: boundedMaxItems,
                    maxTurnItems: boundedMaxTurnItems,
                    maxEncodedBytes: boundedMaxEncodedBytes,
                    dedupeMessageIDs: nil
                )
                return .object([
                    "snapshotSequence": .int(snapshotSequence),
                    "items": .array(page.items),
                    "nextCursor": page.nextCursor.map { .string($0) } ?? .null,
                    "hasMoreHistory": .bool(page.hasMoreHistory),
                    "subagents": .array([]),
                ])
            }
            return .object([
                "snapshotSequence": .int(snapshotSequence),
                "items": .array([]),
                "nextCursor": .null,
                "hasMoreHistory": .bool(false),
                "subagents": .array([]),
            ])
        }

        let effectiveRows = (deferWork && throughEntryID == nil)
            ? applyDeferWork(rawVisible, runsByID: runsByID)
            : rawVisible
        let endIdx = findCursorEndIndex(in: effectiveRows, cursor: cursor)

        var maxUserTurns = boundedMaxUserTurns
        var maxItems = boundedMaxItems
        var maxTurnItems = boundedMaxTurnItems
        if let throughEntryID,
           let targetIdx = effectiveRows.firstIndex(where: {
               let item = $0["item"]
               return (item?["messageId"]?.stringValue ?? item?["id"]?.stringValue) == throughEntryID
           }),
           targetIdx < endIdx {
            let userTurnsInSpan = effectiveRows[targetIdx..<endIdx].filter { isHistoryUserTurn($0["item"]) }.count
            let targetIsUserTurn = isHistoryUserTurn(effectiveRows[targetIdx]["item"]) ? 0 : 1
            maxUserTurns = min(boundedMaxUserTurns * 2, max(boundedMaxUserTurns, userTurnsInSpan + targetIsUserTurn))
            maxItems = boundedMaxItems * 2
            maxTurnItems = boundedMaxTurnItems * 2
        }

        let page = selectHistoryWindow(
            from: effectiveRows,
            exclusiveEndIndex: endIdx,
            snapshotSequence: snapshotSequence,
            maxUserTurns: maxUserTurns,
            maxItems: maxItems,
            maxTurnItems: maxTurnItems,
            maxEncodedBytes: boundedMaxEncodedBytes,
            dedupeMessageIDs: nil
        )
        return .object([
            "snapshotSequence": .int(snapshotSequence),
            "items": .array(page.items),
            "nextCursor": page.nextCursor.map { .string($0) } ?? .null,
            "hasMoreHistory": .bool(page.hasMoreHistory),
            "subagents": .array([]),
        ])
    }

    private static func findCursorEndIndex(in rows: [JSONValue], cursor: ThreadHistoryCursor) -> Int {
        if let idx = rows.firstIndex(where: {
            $0["sourceThreadId"]?.stringValue == cursor.st && $0["sourceItemId"]?.stringValue == cursor.si
        }) {
            return (cursor.inclusive == true) ? min(rows.count, idx + 1) : idx
        }
        if cursor.inclusive == true {
            if let lastLE = rows.lastIndex(where: { rowOrdinalOrPosition($0) <= cursor.p }) {
                return min(rows.count, lastLE + 1)
            }
            return 0
        }
        return rows.firstIndex(where: { rowOrdinalOrPosition($0) >= cursor.p }) ?? rows.count
    }

    private static func rowOrdinalOrPosition(_ row: JSONValue) -> Int {
        row["item"]?["ordinal"]?.intValue ?? row["position"]?.intValue ?? 0
    }

    private static func isHistoryUserTurn(_ item: JSONValue?) -> Bool {
        guard let obj = item?.objectValue else { return false }
        return obj["type"]?.stringValue == "user_message"
            && obj["createdBy"]?.stringValue == "user"
            && obj["inputIntent"]?.stringValue != "steer"
    }

    private static func applyDeferWork(
        _ rows: [JSONValue],
        runsByID: [String: JSONValue]
    ) -> [JSONValue] {
        var blockedRuns: Set<String> = []
        for row in rows {
            guard let item = row["item"]?.objectValue,
                  let runID = item["runId"]?.stringValue else {
                continue
            }
            let type = item["type"]?.stringValue ?? ""
            if type == "run_interrupt_request"
                || type == "run_interrupt_result"
                || (type == "error" && item["status"]?.stringValue == "failed" && (item["parentItemId"] == nil || item["parentItemId"] == .null)) {
                blockedRuns.insert(runID)
            }
        }

        var segmentsByRun: [String: Int] = [:]
        var groups: [String: [Int]] = [:]
        var groupOrder: [String] = []
        for (idx, row) in rows.enumerated() {
            guard let item = row["item"]?.objectValue,
                  let runID = item["runId"]?.stringValue else {
                continue
            }
            let type = item["type"]?.stringValue ?? ""
            if type == "user_message" {
                segmentsByRun[runID, default: 0] += 1
            }
            let runStatus = runsByID[runID]?["status"]?.stringValue ?? ""
            let isFoldable = !blockedRuns.contains(runID)
                && (runStatus == "completed" || runStatus == "superseded")
                && item["status"]?.stringValue == "completed"
                && item["persistentOutput"]?.boolValue != true
                && deferrableWorkItemTypes.contains(type)
            guard isFoldable else { continue }
            let sourceThreadID = row["sourceThreadId"]?.stringValue ?? ""
            let key = "\(sourceThreadID):\(runID):\(segmentsByRun[runID] ?? 0)"
            if groups[key] == nil {
                groupOrder.append(key)
            }
            groups[key, default: []].append(idx)
        }

        var omittedIndices: Set<Int> = []
        var replacementAnchors: [Int: JSONValue] = [:]
        for key in groupOrder {
            guard let indices = groups[key], indices.count > inlineWorkItemLimit,
                  let firstIdx = indices.first, let lastIdx = indices.last else {
                continue
            }
            for idx in indices.dropFirst() {
                omittedIndices.insert(idx)
            }
            let lastRow = rows[lastIdx]
            let lastOrdinal = rowOrdinalOrPosition(lastRow)
            let workCursor = ThreadHistoryCursor.encode(ThreadHistoryCursor(
                v: 1,
                seq: 0,
                st: lastRow["sourceThreadId"]?.stringValue ?? "",
                si: lastRow["sourceItemId"]?.stringValue ?? "",
                p: lastOrdinal,
                inclusive: true
            )) ?? ""
            var firstObj = rows[firstIdx].objectValue ?? [:]
            var firstItemObj = firstObj["item"]?.objectValue ?? [:]
            firstItemObj["deferredWork"] = .object([
                "cursor": .string(workCursor),
                "itemCount": .int(indices.count),
                "lastOrdinal": .int(lastOrdinal),
            ])
            firstObj["item"] = .object(firstItemObj)
            replacementAnchors[firstIdx] = .object(firstObj)
        }

        guard !omittedIndices.isEmpty else { return rows }
        var result: [JSONValue] = []
        result.reserveCapacity(rows.count - omittedIndices.count)
        for (idx, row) in rows.enumerated() where !omittedIndices.contains(idx) {
            result.append(replacementAnchors[idx] ?? row)
        }
        return result
    }

    private static func applyDedupeToVisibleRow(
        _ row: JSONValue,
        messageIDs: Set<String>
    ) -> JSONValue {
        guard var rowObj = row.objectValue,
              var itemObj = rowObj["item"]?.objectValue,
              let type = itemObj["type"]?.stringValue,
              (type == "user_message" || type == "assistant_message"),
              let messageID = itemObj["messageId"]?.stringValue,
              messageIDs.contains(messageID) else {
            return row
        }
        itemObj["text"] = .string("")
        itemObj["textOmitted"] = .bool(true)
        rowObj["item"] = .object(itemObj)
        return .object(rowObj)
    }

    private static func encodedJSONByteCount(_ value: JSONValue) -> Int {
        let encoder = JSONEncoder()
        return (try? encoder.encode(value).count) ?? 256
    }

    private static func renumberVisibleRows(_ rows: [JSONValue]) -> [JSONValue] {
        rows.enumerated().map { idx, row in
            guard var obj = row.objectValue else { return row }
            obj["position"] = .int(idx)
            return .object(obj)
        }
    }

    private static func selectHistoryWindow(
        from rows: [JSONValue],
        exclusiveEndIndex: Int,
        snapshotSequence: Int,
        maxUserTurns: Int,
        maxItems: Int,
        maxTurnItems: Int,
        maxEncodedBytes: Int,
        dedupeMessageIDs: Set<String>?
    ) -> HistoryPageResult {
        let end = min(max(exclusiveEndIndex, 0), rows.count)
        guard end > 0 else {
            return HistoryPageResult(items: [], nextCursor: nil, hasMoreHistory: false, oldestSelectedOriginalIndex: nil)
        }

        var startedRuns: Set<String> = []
        var turnStarts = Array(repeating: false, count: end)
        var hasAnyUserTurn = false
        for idx in 0..<end {
            let item = rows[idx]["item"]
            let itemType = item?["type"]?.stringValue ?? ""
            if itemType == "user_message" || itemType == "notification" {
                if let runID = item?["runId"]?.stringValue {
                    let isFirst = startedRuns.insert(runID).inserted
                    turnStarts[idx] = (itemType == "notification") ? isFirst : isHistoryUserTurn(item)
                } else {
                    turnStarts[idx] = isHistoryUserTurn(item)
                }
            }
            if isHistoryUserTurn(item) {
                hasAnyUserTurn = true
            }
        }

        let turnLimit: Int? = hasAnyUserTurn ? maxUserTurns : nil
        let effectiveMaxItems = (turnLimit == nil) ? maxItems : maxTurnItems
        var selected: [(originalIndex: Int, row: JSONValue)] = []
        var encodedBytes = 0
        var userTurns = 0
        var rawTurns = 0

        for idx in stride(from: end - 1, through: 0, by: -1) {
            if !selected.isEmpty,
               selected.count >= effectiveMaxItems
                || (turnLimit != nil && (userTurns >= turnLimit! || rawTurns >= 256)) {
                break
            }
            let row = rows[idx]
            let prepared = dedupeMessageIDs.map { applyDedupeToVisibleRow(row, messageIDs: $0) } ?? row
            let rowBytes = encodedJSONByteCount(prepared)
            if !selected.isEmpty && encodedBytes + rowBytes > maxEncodedBytes {
                break
            }
            selected.append((idx, prepared))
            encodedBytes += rowBytes
            if isHistoryUserTurn(row["item"]) {
                userTurns += 1
            }
            if turnStarts[idx] {
                rawTurns += 1
            }
        }

        if userTurns == 0 && selected.count > maxItems {
            selected = Array(selected.prefix(maxItems))
        }
        selected.reverse()

        let oldestIndex = selected.first?.originalIndex
        let hasMoreHistory = (oldestIndex ?? 0) > 0
        let nextCursor: String?
        if hasMoreHistory, let oldestIndex {
            let oldestRow = rows[oldestIndex]
            nextCursor = ThreadHistoryCursor.encode(ThreadHistoryCursor(
                v: 1,
                seq: snapshotSequence,
                st: oldestRow["sourceThreadId"]?.stringValue ?? "",
                si: oldestRow["sourceItemId"]?.stringValue ?? "",
                p: oldestRow["position"]?.intValue ?? oldestIndex,
                inclusive: false
            ))
        } else {
            nextCursor = nil
        }

        return HistoryPageResult(
            items: renumberVisibleRows(selected.map(\.row)),
            nextCursor: nextCursor,
            hasMoreHistory: hasMoreHistory,
            oldestSelectedOriginalIndex: oldestIndex
        )
    }

    private static func filterBoundedProjection(
        projObj: [String: JSONValue],
        selectedVisibleRows: [JSONValue],
        compactTurnItems: Bool
    ) -> JSONValue {
        var next = projObj
        let keptMessageIDs = Set(selectedVisibleRows.compactMap { $0["item"]?["messageId"]?.stringValue })
        let keptPlanIDs = Set(selectedVisibleRows.compactMap { $0["item"]?["planId"]?.stringValue })
        let queuedRunIDs = Set(
            (projObj["runs"]?.arrayValue ?? [])
                .filter { $0["status"]?.stringValue == "queued" }
                .compactMap { $0["id"]?.stringValue }
        )

        let allMessages = projObj["messages"]?.arrayValue ?? []
        next["messages"] = .array(allMessages.filter { msg in
            if let id = msg["id"]?.stringValue, keptMessageIDs.contains(id) {
                return true
            }
            if let runID = msg["runId"]?.stringValue, queuedRunIDs.contains(runID) {
                return true
            }
            return false
        })

        let allPlans = projObj["plans"]?.arrayValue ?? []
        let latestTodoPlanID = allPlans.last(where: { $0["kind"]?.stringValue == "todo_list" })?["id"]?.stringValue
        next["plans"] = .array(allPlans.filter { plan in
            if plan["status"]?.stringValue == "active" {
                return true
            }
            if let planID = plan["id"]?.stringValue {
                return planID == latestTodoPlanID || keptPlanIDs.contains(planID)
            }
            return false
        })

        next["visibleTurnItems"] = .array(selectedVisibleRows)
        if compactTurnItems {
            next["turnItems"] = .array([])
            next["turnItemsOmitLocalVisible"] = .bool(true)
        } else {
            next["turnItems"] = .array(selectedVisibleRows.compactMap { $0["item"] })
        }
        return .object(next)
    }

    private func buildV2ThreadProjection(
        thread: AgentThreadRecord,
        now: Date = Date(),
        preResolvedProjectID: String? = nil
    ) async throws -> JSONValue {
        try await buildV2ThreadProjectionWithPrefixCache(
            thread: thread,
            now: now,
            preResolvedProjectID: preResolvedProjectID,
            prefixCache: nil
        ).projection
    }

    private func buildV2ThreadProjectionWithPrefixCache(
        thread: AgentThreadRecord,
        now: Date = Date(),
        preResolvedProjectID: String? = nil,
        prefixCache: FrozenTurnPrefixCache?
    ) async throws -> (projection: JSONValue, updatedPrefixCache: FrozenTurnPrefixCache?) {
        let activeRunIDs = await activeRunIDSet()
        let isThreadActivelyRunning = activeRunIDs?.contains(thread.id) ?? thread.isRunning
        let threadID = thread.id.uuidString.lowercased()
        let projectID: String
        if let preResolvedProjectID {
            projectID = preResolvedProjectID
        } else {
            projectID = await resolveThreadProjectAssignment(
                for: thread,
                includeSynthesizedSummary: false
            ).projectID
        }
        let instanceID = Self.wireThreadInstanceID(for: thread)
        let createdAt = ConnectAuthService.isoString(thread.createdAt)
        let updatedAt = ConnectAuthService.isoString(thread.updatedAt)
        let nowISO = ConnectAuthService.isoString(now)
        let archivedAt: JSONValue = thread.isArchived ? .string(updatedAt) : .null
        let modelJSON = wireModelSelectionJSON(thread.modelSelection, instanceID: instanceID)
        let threadTitle = thread.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Untitled Thread"
        let worktreePath: JSONValue = thread.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null
        let primaryProviderThreadID = Self.wireProviderThreadID(for: thread, isActivelyRunning: isThreadActivelyRunning)
        let activeProviderThreadId: JSONValue = primaryProviderThreadID.map { .string($0) } ?? .null
        let resolvedBranch: String? = if let explicit = thread.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            explicit
        } else if let path = (thread.worktreePath ?? thread.repoRootPath)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            await cachedBranchName(in: path, now: now)
        } else {
            nil
        }

        let settledFields = Self.settlementAndPinWireFields(for: thread)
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
            "branch": resolvedBranch.map { .string($0) } ?? .null,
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
            "settledOverride": settledFields.settledOverride,
            "settledAt": settledFields.settledAt,
            "unsettledAt": settledFields.unsettledAt,
            "pinnedAt": settledFields.pinnedAt,
            "lastVisitedAt": .null,
            "deletedAt": .null,
        ])

        let frozenLimit = max(0, thread.turns.count - 1)
        let restoredCache: FrozenTurnPrefixCache? = {
            guard let cache = prefixCache,
                  cache.threadID == thread.id,
                  !cache.turns.isEmpty,
                  cache.turns.count <= frozenLimit,
                  cache.modelSelection == thread.modelSelection,
                  cache.threadOrigin == thread.origin,
                  cache.primaryProviderThreadID == primaryProviderThreadID,
                  (cache.allTurnsHaveFinishedAt || cache.threadUpdatedAt == thread.updatedAt),
                  Array(thread.turns.prefix(cache.turns.count)) == cache.turns,
                  cache.turns.allSatisfy({ !$0.status.isActive }) else {
                return nil
            }
            return cache
        }()

        var runs: [JSONValue] = restoredCache?.runs ?? []
        var attempts: [JSONValue] = restoredCache?.attempts ?? []
        var providerTurns: [JSONValue] = restoredCache?.providerTurns ?? []
        var messages: [JSONValue] = restoredCache?.messages ?? []
        var plans: [JSONValue] = restoredCache?.plans ?? []
        var turnItems: [JSONValue] = restoredCache?.turnItems ?? []
        var visibleTurnItems: [JSONValue] = restoredCache?.visibleTurnItems ?? []
        var runtimeRequests: [JSONValue] = restoredCache?.runtimeRequests ?? []
        var ordinal = restoredCache?.ordinal ?? 0

        var providerOrder: [String] = restoredCache?.providerOrder ?? []
        var providersByInstanceID: [String: ProviderRegistrationSnapshot] = restoredCache?.providersByInstanceID ?? [:]

        func recordProviderRegistration(
            instanceID targetInstanceID: String,
            providerThreadID targetProviderThreadID: String,
            selection: ModelSelection,
            isActive: Bool,
            isWaitingApproval: Bool,
            hasExecutedTurn: Bool,
            runOrdinal: Int?
        ) {
            if var existing = providersByInstanceID[targetInstanceID] {
                existing.isActive = existing.isActive || isActive
                existing.isWaitingApproval = existing.isWaitingApproval || isWaitingApproval
                existing.hasExecutedTurn = existing.hasExecutedTurn || hasExecutedTurn
                if let runOrdinal {
                    existing.firstOrdinal = existing.firstOrdinal.map { min($0, runOrdinal) } ?? runOrdinal
                    existing.lastOrdinal = existing.lastOrdinal.map { max($0, runOrdinal) } ?? runOrdinal
                }
                if isActive {
                    existing.selection = selection
                }
                providersByInstanceID[targetInstanceID] = existing
            } else {
                providerOrder.append(targetInstanceID)
                providersByInstanceID[targetInstanceID] = ProviderRegistrationSnapshot(
                    instanceID: targetInstanceID,
                    providerThreadID: targetProviderThreadID,
                    selection: selection,
                    isActive: isActive,
                    isWaitingApproval: isWaitingApproval,
                    hasExecutedTurn: hasExecutedTurn,
                    firstOrdinal: runOrdinal,
                    lastOrdinal: runOrdinal
                )
            }
        }

        func appendTurnItem(_ itemJSON: JSONValue, itemID: String) {
            turnItems.append(itemJSON)
            visibleTurnItems.append(.object([
                "position": .int(ordinal),
                "visibility": .string("local"),
                "sourceThreadId": .string(threadID),
                "sourceItemId": .string(itemID),
                "item": itemJSON,
            ]))
            ordinal += 1
        }

        var nextPrefixCache: FrozenTurnPrefixCache? = (restoredCache?.turns.count == frozenLimit && frozenLimit > 0)
            ? restoredCache
            : nil
        let startTurnIndex = restoredCache?.turns.count ?? 0
        let wireEnvID = authService.environmentID
        let turnsByID = Dictionary(thread.turns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func projectUserMessageForWire(_ rawText: String, context rawContext: JSONValue?) -> (text: String, context: JSONValue?) {
            let wireText = AssistantCitationCodec.projectCitationsForT3Wire(
                in: rawText,
                environmentID: wireEnvID,
                turnsByID: turnsByID
            )
            let wireContext = T3ComposerContextCodec.projectContextForT3Wire(
                text: wireText,
                context: rawContext,
                environmentID: wireEnvID
            )
            return (wireText, wireContext)
        }

        for turnIndex in startTurnIndex ..< thread.turns.count {
            let turn = thread.turns[turnIndex]
            let effectiveTurnStatus: AgentTurnStatus = (turn.status == .running && !isThreadActivelyRunning) ? .cancelled : turn.status
            let runID = turn.id.uuidString.lowercased()
            let nodeID = "node-\(runID)"
            let attemptID = "attempt-\(runID)"
            let providerTurnID = "pturn-\(runID)"
            let startedAt = ConnectAuthService.isoString(turn.startedAt)
            let finishedAt = turn.finishedAt.map { ConnectAuthService.isoString($0) }
                ?? (effectiveTurnStatus.isActive ? nil : ConnectAuthService.isoString(thread.updatedAt))
            let userMsgID = turn.clientMessageID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "msg-user-\(runID)"
            let turnModelSelection = turn.modelSelection ?? thread.modelSelection
            let turnInstanceID = Self.wireRunInstanceID(selection: turnModelSelection, thread: thread)
            let turnProviderThreadID = (turnInstanceID == instanceID ? primaryProviderThreadID : nil)
                ?? "pth-\(threadID)-\(turnInstanceID)"
            let turnModelJSON = wireModelSelectionJSON(turnModelSelection, instanceID: turnInstanceID)
            let turnAttachmentsJSON = Self.wireAttachmentsJSON(turn.attachments)

            recordProviderRegistration(
                instanceID: turnInstanceID,
                providerThreadID: turnProviderThreadID,
                selection: turnModelSelection,
                isActive: effectiveTurnStatus.isActive && isThreadActivelyRunning,
                isWaitingApproval: effectiveTurnStatus == .waitingApproval,
                hasExecutedTurn: true,
                runOrdinal: turnIndex + 1
            )

            runs.append(.object([
                "id": .string(runID),
                "threadId": .string(threadID),
                "ordinal": .int(turnIndex + 1),
                "providerInstanceId": .string(turnInstanceID),
                "modelSelection": turnModelJSON,
                "providerThreadId": .string(turnProviderThreadID),
                "userMessageId": .string(userMsgID),
                "rootNodeId": .string(nodeID),
                "activeAttemptId": .string(attemptID),
                "status": .string(Self.wireRunStatus(effectiveTurnStatus)),
                "requestedAt": .string(startedAt),
                "startedAt": .string(startedAt),
                "completedAt": finishedAt.map { .string($0) } ?? .null,
                "checkpointId": .null,
                "contextHandoffId": .null,
            ]))

            attempts.append(.object([
                "id": .string(attemptID),
                "runId": .string(runID),
                "attemptOrdinal": .int(1),
                "rootNodeId": .string(nodeID),
                "providerInstanceId": .string(turnInstanceID),
                "providerThreadId": .string(turnProviderThreadID),
                "providerTurnId": .string(providerTurnID),
                "reason": .string("initial"),
                "status": .string(Self.wireRunAttemptStatus(effectiveTurnStatus)),
                "startedAt": .string(startedAt),
                "completedAt": finishedAt.map { .string($0) } ?? .null,
            ]))

            providerTurns.append(.object([
                "id": .string(providerTurnID),
                "providerThreadId": .string(turnProviderThreadID),
                "nodeId": .string(nodeID),
                "runAttemptId": .string(attemptID),
                "nativeTurnRef": .null,
                "ordinal": .int(turnIndex + 1),
                "status": .string(Self.wireProviderTurnStatus(effectiveTurnStatus)),
                "startedAt": .string(startedAt),
                "completedAt": finishedAt.map { .string($0) } ?? .null,
            ]))

            let projectedUser = projectUserMessageForWire(turn.userMessage, context: turn.composerContext)
            var userMsgDict: [String: JSONValue] = [
                "createdBy": .string("user"),
                "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
                "id": .string(userMsgID),
                "threadId": .string(threadID),
                "runId": .string(runID),
                "nodeId": .string(nodeID),
                "role": .string("user"),
                "text": .string(projectedUser.text),
                "attachments": .array(turnAttachmentsJSON),
                "streaming": .bool(false),
                "createdAt": .string(startedAt),
                "updatedAt": .string(startedAt),
            ]
            if let composerContext = projectedUser.context {
                userMsgDict["context"] = composerContext
            }
            messages.append(.object(userMsgDict))

            let userItemID = "item-user-\(runID)"
            var userTurnItemDict: [String: JSONValue] = [
                "id": .string(userItemID),
                "threadId": .string(threadID),
                "runId": .string(runID),
                "nodeId": .string(nodeID),
                "providerThreadId": .string(turnProviderThreadID),
                "providerTurnId": .string(providerTurnID),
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
                "text": .string(projectedUser.text),
                "attachments": .array(turnAttachmentsJSON),
            ]
            if let composerContext = projectedUser.context {
                userTurnItemDict["context"] = composerContext
            }
            let userTurnItem: JSONValue = .object(userTurnItemDict)
            appendTurnItem(userTurnItem, itemID: userItemID)

            let markdownIndices = turn.items.indices.filter {
                if case .markdown = turn.items[$0].kind { return true }
                return false
            }
            let firstMarkdownIndex = markdownIndices.first
            let lastMarkdownIndex = markdownIndices.last

            for (itemIndex, item) in turn.items.enumerated() {
                let itemUUID = item.id.uuidString.lowercased()
                let itemCreatedAt = ConnectAuthService.isoString(item.createdAt)
                let settledTime = finishedAt ?? itemCreatedAt

                switch item.kind {
                case let .thinking(text, isStreaming, _):
                    let streamingNow = isStreaming && effectiveTurnStatus.isActive
                    let itemID = "item-thinking-\(itemUUID)"
                    let itemTime = streamingNow ? nowISO : settledTime
                    let reasoningItem: JSONValue = .object([
                        "id": .string(itemID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "providerThreadId": .string(turnProviderThreadID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeItemRef": .null,
                        "parentItemId": .null,
                        "ordinal": .int(ordinal),
                        "status": .string(streamingNow ? "running" : "completed"),
                        "title": .null,
                        "startedAt": .string(itemCreatedAt),
                        "completedAt": streamingNow ? .null : .string(itemTime),
                        "updatedAt": .string(itemTime),
                        "type": .string("reasoning"),
                        "text": .string(text),
                        "streaming": .bool(streamingNow),
                    ])
                    appendTurnItem(reasoningItem, itemID: itemID)

                case let .markdown(text):
                    let isFirst = (itemIndex == firstMarkdownIndex)
                    let isLast = (itemIndex == lastMarkdownIndex)
                    let streamingNow = isLast && effectiveTurnStatus.isActive
                    let asstMsgID = isFirst ? "msg-asst-\(runID)" : "msg-asst-\(runID)-\(itemUUID)"
                    let asstItemID = isFirst ? "item-asst-\(runID)" : "item-asst-\(runID)-\(itemUUID)"
                    let asstTime = streamingNow ? nowISO : settledTime
                    let phase = streamingNow ? "partial_answer" : (isLast ? "final_answer" : "commentary")

                    messages.append(.object([
                        "createdBy": .string("agent"),
                        "creationSource": .string("provider"),
                        "id": .string(asstMsgID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "role": .string("assistant"),
                        "text": .string(text),
                        "attachments": .array([]),
                        "streaming": .bool(streamingNow),
                        "createdAt": .string(itemCreatedAt),
                        "updatedAt": .string(asstTime),
                    ]))

                    let asstTurnItem: JSONValue = .object([
                        "id": .string(asstItemID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "providerThreadId": .string(turnProviderThreadID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeItemRef": .null,
                        "parentItemId": .null,
                        "ordinal": .int(ordinal),
                        "status": .string(streamingNow ? "running" : "completed"),
                        "title": .null,
                        "startedAt": .string(itemCreatedAt),
                        "completedAt": streamingNow ? .null : .string(asstTime),
                        "updatedAt": .string(asstTime),
                        "type": .string("assistant_message"),
                        "phase": .string(phase),
                        "messageId": .string(asstMsgID),
                        "text": .string(text),
                        "streaming": .bool(streamingNow),
                    ])
                    appendTurnItem(asstTurnItem, itemID: asstItemID)

                case let .toolCall(_, title, kind, input, output, status, _, _):
                    let itemID = "item-tool-\(itemUUID)"
                    let effectiveStatus: ToolCallStatus = (!effectiveTurnStatus.isActive && !status.isTerminal) ? .cancelled : status
                    let wireStatus = Self.wireTurnItemStatus(effectiveStatus)
                    let isActiveItem = !effectiveStatus.isTerminal && effectiveTurnStatus.isActive
                    let itemTime = isActiveItem ? nowISO : settledTime
                    let formatted = CommandToolFormatter.format(rawTitle: title, rawKind: kind, inputText: input)
                    let cleanTitle = formatted.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        ?? title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    let truncatedOutput = output.map { String($0.prefix(32_768)) }

                    if formatted.isCommandTool {
                        let cmdInput = (formatted.input?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                            ?? (input?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                            ?? (cleanTitle ?? "command")
                        var toolDict: [String: JSONValue] = [
                            "id": .string(itemID),
                            "threadId": .string(threadID),
                            "runId": .string(runID),
                            "nodeId": .string(nodeID),
                            "providerThreadId": .string(turnProviderThreadID),
                            "providerTurnId": .string(providerTurnID),
                            "nativeItemRef": .null,
                            "parentItemId": .null,
                            "ordinal": .int(ordinal),
                            "status": .string(wireStatus),
                            "title": cleanTitle.map { .string($0) } ?? .null,
                            "startedAt": .string(itemCreatedAt),
                            "completedAt": isActiveItem ? .null : .string(itemTime),
                            "updatedAt": .string(itemTime),
                            "type": .string("command_execution"),
                            "input": .string(cmdInput),
                        ]
                        if let truncatedOutput {
                            toolDict["output"] = .string(truncatedOutput)
                        }
                        if effectiveStatus == .outputError {
                            toolDict["outputIndicatesFailure"] = .bool(true)
                        }
                        appendTurnItem(.object(toolDict), itemID: itemID)
                    } else {
                        let toolName = cleanTitle ?? "Tool"
                        let parsedInput: JSONValue = {
                            if let raw = (formatted.input ?? input)?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !raw.isEmpty {
                                if let data = raw.data(using: .utf8),
                                   let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) {
                                    return decoded
                                }
                                return .string(raw)
                            }
                            return .object([:])
                        }()
                        var toolDict: [String: JSONValue] = [
                            "id": .string(itemID),
                            "threadId": .string(threadID),
                            "runId": .string(runID),
                            "nodeId": .string(nodeID),
                            "providerThreadId": .string(turnProviderThreadID),
                            "providerTurnId": .string(providerTurnID),
                            "nativeItemRef": .null,
                            "parentItemId": .null,
                            "ordinal": .int(ordinal),
                            "status": .string(wireStatus),
                            "title": cleanTitle.map { .string($0) } ?? .null,
                            "startedAt": .string(itemCreatedAt),
                            "completedAt": isActiveItem ? .null : .string(itemTime),
                            "updatedAt": .string(itemTime),
                            "type": .string("dynamic_tool"),
                            "toolName": .string(toolName),
                            "input": parsedInput,
                        ]
                        if let truncatedOutput {
                            toolDict["output"] = .string(truncatedOutput)
                        }
                        appendTurnItem(.object(toolDict), itemID: itemID)
                    }

                case let .userSteerMessage(steerText, _, steerAttachments, timestamp):
                    let steerMsgID = "msg-steer-\(itemUUID)"
                    let steerItemID = "item-steer-\(itemUUID)"
                    let steerISO = ConnectAuthService.isoString(timestamp)
                    let steerAttachmentsJSON = Self.wireAttachmentsJSON(steerAttachments)
                    let projectedSteer = projectUserMessageForWire(steerText, context: item.composerContext)
                    var steerMsgDict: [String: JSONValue] = [
                        "createdBy": .string("user"),
                        "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
                        "id": .string(steerMsgID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "role": .string("user"),
                        "text": .string(projectedSteer.text),
                        "attachments": .array(steerAttachmentsJSON),
                        "streaming": .bool(false),
                        "createdAt": .string(steerISO),
                        "updatedAt": .string(steerISO),
                    ]
                    if let composerContext = projectedSteer.context {
                        steerMsgDict["context"] = composerContext
                    }
                    messages.append(.object(steerMsgDict))
                    var steerItemDict: [String: JSONValue] = [
                        "id": .string(steerItemID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "providerThreadId": .string(turnProviderThreadID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeItemRef": .null,
                        "parentItemId": .null,
                        "ordinal": .int(ordinal),
                        "status": .string("completed"),
                        "title": .null,
                        "startedAt": .string(steerISO),
                        "completedAt": .string(steerISO),
                        "updatedAt": .string(steerISO),
                        "createdBy": .string("user"),
                        "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
                        "type": .string("user_message"),
                        "messageId": .string(steerMsgID),
                        "inputIntent": .string("steer"),
                        "text": .string(projectedSteer.text),
                        "attachments": .array(steerAttachmentsJSON),
                    ]
                    if let composerContext = projectedSteer.context {
                        steerItemDict["context"] = composerContext
                    }
                    let steerTurnItem: JSONValue = .object(steerItemDict)
                    appendTurnItem(steerTurnItem, itemID: steerItemID)

                case let .statusNote(noteText, isError):
                    let cleanNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanNote.isEmpty else { continue }
                    let itemID = "item-notice-\(itemUUID)"
                    let noticeItem: JSONValue = .object([
                        "id": .string(itemID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "providerThreadId": .string(turnProviderThreadID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeItemRef": .null,
                        "parentItemId": .null,
                        "ordinal": .int(ordinal),
                        "status": .string(isError ? "failed" : "completed"),
                        "title": .null,
                        "startedAt": .string(itemCreatedAt),
                        "completedAt": .string(itemCreatedAt),
                        "updatedAt": .string(itemCreatedAt),
                        "type": .string("system_notice"),
                        "message": .string(cleanNote),
                        "level": .string(isError ? "error" : "info"),
                    ])
                    appendTurnItem(noticeItem, itemID: itemID)

                case let .error(errorText):
                    let cleanErr = String((errorText.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Turn error").prefix(4096))
                    let itemID = "item-error-\(itemUUID)"
                    let errorItem: JSONValue = .object([
                        "id": .string(itemID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "providerThreadId": .string(turnProviderThreadID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeItemRef": .null,
                        "parentItemId": .null,
                        "ordinal": .int(ordinal),
                        "status": .string("failed"),
                        "title": .null,
                        "startedAt": .string(itemCreatedAt),
                        "completedAt": .string(itemCreatedAt),
                        "updatedAt": .string(itemCreatedAt),
                        "type": .string("error"),
                        "failure": .object([
                            "class": .string("provider_error"),
                            "message": .string(cleanErr),
                            "code": .null,
                            "retryable": .null,
                        ]),
                    ])
                    appendTurnItem(errorItem, itemID: itemID)

                case let .runtimeRequest(reqID, reqTitle, detail, questions, resolution):
                    let isPending = (resolution == nil)
                    let resolvedAtISO: JSONValue = isPending ? .null : .string(settledTime)
                    var reqObj: [String: JSONValue] = [
                        "id": .string(reqID),
                        "nodeId": .string(nodeID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeRequestRef": .null,
                        "kind": .string(questions.isEmpty ? "command" : "user_input"),
                        "status": .string(isPending ? "pending" : "resolved"),
                        "responseCapability": .object(["type": .string("message")]),
                        "createdAt": .string(itemCreatedAt),
                        "resolvedAt": resolvedAtISO,
                    ]
                    if let resolution {
                        if let wireDecision = Self.wireApprovalDecision(resolution.decision) {
                            reqObj["decision"] = .string(wireDecision)
                        }
                        if !resolution.answers.isEmpty {
                            reqObj["answers"] = .object(resolution.answers.mapValues { .array($0.map { .string($0) }) })
                        }
                    }
                    runtimeRequests.append(.object(reqObj))

                    let itemID = "item-req-\(itemUUID)"
                    let itemTime = isPending ? nowISO : settledTime
                    if !questions.isEmpty {
                        let mappedQuestions: [JSONValue] = questions.enumerated().map { qIdx, q in
                            let qID = q.id.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "q-\(qIdx + 1)"
                            let qHeader = q.header?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Question"
                            let qPrompt = q.question.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? qHeader
                            let opts: [JSONValue] = q.options.map { opt in
                                let label = opt.label.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Option"
                                let desc = opt.description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? label
                                var optObj: [String: JSONValue] = [
                                    "label": .string(label),
                                    "description": .string(desc),
                                ]
                                if let val = opt.id.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                                    optObj["value"] = .string(val)
                                }
                                return .object(optObj)
                            }
                            return .object([
                                "id": .string(qID),
                                "header": .string(qHeader),
                                "question": .string(qPrompt),
                                "options": .array(opts),
                                "multiSelect": .bool(q.isMultiSelect),
                                "allowCustomAnswer": .bool(q.allowCustomAnswer),
                            ])
                        }
                        let inputReqItem: JSONValue = .object([
                            "id": .string(itemID),
                            "threadId": .string(threadID),
                            "runId": .string(runID),
                            "nodeId": .string(nodeID),
                            "providerThreadId": .string(turnProviderThreadID),
                            "providerTurnId": .string(providerTurnID),
                            "nativeItemRef": .null,
                            "parentItemId": .null,
                            "ordinal": .int(ordinal),
                            "status": .string(isPending ? "waiting" : "completed"),
                            "title": reqTitle.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null,
                            "startedAt": .string(itemCreatedAt),
                            "completedAt": isPending ? .null : .string(itemTime),
                            "updatedAt": .string(itemTime),
                            "type": .string("user_input_request"),
                            "requestId": .string(reqID),
                            "questions": .array(mappedQuestions),
                            "responseMode": .string("message"),
                        ])
                        appendTurnItem(inputReqItem, itemID: itemID)
                    } else {
                        var approvalObj: [String: JSONValue] = [
                            "id": .string(itemID),
                            "threadId": .string(threadID),
                            "runId": .string(runID),
                            "nodeId": .string(nodeID),
                            "providerThreadId": .string(turnProviderThreadID),
                            "providerTurnId": .string(providerTurnID),
                            "nativeItemRef": .null,
                            "parentItemId": .null,
                            "ordinal": .int(ordinal),
                            "status": .string(isPending ? "waiting" : "completed"),
                            "title": reqTitle.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null,
                            "startedAt": .string(itemCreatedAt),
                            "completedAt": isPending ? .null : .string(itemTime),
                            "updatedAt": .string(itemTime),
                            "type": .string("approval_request"),
                            "requestId": .string(reqID),
                            "requestKind": .string("command"),
                        ]
                        if let cleanTitle = reqTitle.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                            approvalObj["prompt"] = .string(cleanTitle)
                        }
                        if let cleanDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                            approvalObj["reason"] = .string(cleanDetail)
                        }
                        appendTurnItem(.object(approvalObj), itemID: itemID)
                    }

                case let .subagent(_, title, role, agentType, _, status, prompt, resultText, errorMessage, _, _, _, _):
                    let itemID = "item-subagent-\(itemUUID)"
                    let effectiveStatus: AgentSubagentStatus = (!effectiveTurnStatus.isActive && status.isActive) ? .cancelled : status
                    let wireStatus = Self.wireSubagentTurnItemStatus(effectiveStatus)
                    let isActiveItem = effectiveStatus.isActive && effectiveTurnStatus.isActive
                    let itemTime = isActiveItem ? nowISO : settledTime
                    let displayTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        ?? role?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        ?? "Subagent"
                    var inputDict: [String: JSONValue] = ["title": .string(displayTitle)]
                    if let role = role?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                        inputDict["role"] = .string(role)
                    }
                    if let agentType = agentType?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                        inputDict["type"] = .string(agentType)
                    }
                    if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                        inputDict["prompt"] = .string(String(prompt.prefix(4096)))
                    }
                    var toolDict: [String: JSONValue] = [
                        "id": .string(itemID),
                        "threadId": .string(threadID),
                        "runId": .string(runID),
                        "nodeId": .string(nodeID),
                        "providerThreadId": .string(turnProviderThreadID),
                        "providerTurnId": .string(providerTurnID),
                        "nativeItemRef": .null,
                        "parentItemId": .null,
                        "ordinal": .int(ordinal),
                        "status": .string(wireStatus),
                        "title": .string(displayTitle),
                        "startedAt": .string(itemCreatedAt),
                        "completedAt": isActiveItem ? .null : .string(itemTime),
                        "updatedAt": .string(itemTime),
                        "type": .string("dynamic_tool"),
                        "toolName": .string("Subagent: \(displayTitle)"),
                        "input": .object(inputDict),
                    ]
                    if let out = (errorMessage ?? resultText)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                        toolDict["output"] = .string(String(out.prefix(16_384)))
                    }
                    appendTurnItem(.object(toolDict), itemID: itemID)
                }
            }

            if markdownIndices.isEmpty, !turn.assistantMarkdown.isEmpty {
                let asstMsgID = "msg-asst-\(runID)"
                let asstTime = effectiveTurnStatus.isActive ? nowISO : (finishedAt ?? startedAt)
                let streaming = effectiveTurnStatus.isActive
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
                    "providerThreadId": .string(turnProviderThreadID),
                    "providerTurnId": .string(providerTurnID),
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
                appendTurnItem(asstTurnItem, itemID: asstItemID)
            }

            if !turn.taskSteps.isEmpty {
                let planID = "plan-\(runID)"
                let todoItemID = "item-todo-\(runID)"
                let stepValues: [JSONValue] = turn.taskSteps.enumerated().map { sIdx, step in
                    let stepTitle = step.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Step \(sIdx + 1)"
                    let stepStatus: String = switch step.status {
                    case .done: "completed"
                    case .inProgress: "running"
                    case .pending, .skipped, .failed: "pending"
                    }
                    return .object([
                        "id": .string("step-\(runID)-\(sIdx + 1)"),
                        "text": .string(stepTitle),
                        "status": .string(stepStatus),
                    ])
                }
                let hasActiveStep = turn.taskSteps.contains { $0.status == .inProgress } && effectiveTurnStatus.isActive
                let planTime = hasActiveStep ? nowISO : (finishedAt ?? startedAt)
                plans.append(.object([
                    "id": .string(planID),
                    "threadId": .string(threadID),
                    "runId": .string(runID),
                    "nodeId": .string(nodeID),
                    "status": .string(effectiveTurnStatus.isActive ? "active" : "completed"),
                    "detailInTurnItem": .bool(true),
                    "kind": .string("todo_list"),
                    "steps": .array(stepValues),
                ]))
                let todoTurnItem: JSONValue = .object([
                    "id": .string(todoItemID),
                    "threadId": .string(threadID),
                    "runId": .string(runID),
                    "nodeId": .string(nodeID),
                    "providerThreadId": .string(turnProviderThreadID),
                    "providerTurnId": .string(providerTurnID),
                    "nativeItemRef": .null,
                    "parentItemId": .null,
                    "ordinal": .int(ordinal),
                    "status": .string(hasActiveStep ? "running" : (effectiveTurnStatus.isActive ? "running" : "completed")),
                    "title": .null,
                    "startedAt": .string(startedAt),
                    "completedAt": effectiveTurnStatus.isActive ? .null : .string(planTime),
                    "updatedAt": .string(planTime),
                    "type": .string("todo_list"),
                    "planId": .string(planID),
                    "steps": .array(stepValues),
                ])
                appendTurnItem(todoTurnItem, itemID: todoItemID)
            }

            if frozenLimit > 0 && turnIndex + 1 == frozenLimit {
                let prefixSlice = Array(thread.turns.prefix(frozenLimit))
                if prefixSlice.allSatisfy({ !$0.status.isActive }) {
                    nextPrefixCache = FrozenTurnPrefixCache(
                        threadID: thread.id,
                        turns: prefixSlice,
                        threadUpdatedAt: thread.updatedAt,
                        allTurnsHaveFinishedAt: prefixSlice.allSatisfy { $0.finishedAt != nil },
                        modelSelection: thread.modelSelection,
                        threadOrigin: thread.origin,
                        primaryProviderThreadID: primaryProviderThreadID,
                        runs: runs,
                        attempts: attempts,
                        providerTurns: providerTurns,
                        messages: messages,
                        plans: plans,
                        turnItems: turnItems,
                        visibleTurnItems: visibleTurnItems,
                        runtimeRequests: runtimeRequests,
                        ordinal: ordinal,
                        providerOrder: providerOrder,
                        providersByInstanceID: providersByInstanceID
                    )
                }
            }
        }

        for (queuedIndex, queued) in thread.queuedMessages.enumerated() {
            let runID = queued.id.uuidString.lowercased()
            let queuedAt = ConnectAuthService.isoString(queued.createdAt)
            let queuedMsgID = queued.clientMessageID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "msg-queued-\(runID)"
            let queuedModelSelection = queued.modelSelection ?? thread.modelSelection
            let queuedInstanceID = Self.wireRunInstanceID(selection: queuedModelSelection, thread: thread)
            let queuedProviderThreadID = (queuedInstanceID == instanceID ? primaryProviderThreadID : nil)
                ?? "pth-\(threadID)-\(queuedInstanceID)"
            let queuedModelJSON = wireModelSelectionJSON(queuedModelSelection, instanceID: queuedInstanceID)
            recordProviderRegistration(
                instanceID: queuedInstanceID,
                providerThreadID: queuedProviderThreadID,
                selection: queuedModelSelection,
                isActive: false,
                isWaitingApproval: false,
                hasExecutedTurn: false,
                runOrdinal: thread.turns.count + queuedIndex + 1
            )
            runs.append(.object([
                "id": .string(runID),
                "threadId": .string(threadID),
                "ordinal": .int(thread.turns.count + queuedIndex + 1),
                "providerInstanceId": .string(queuedInstanceID),
                "modelSelection": queuedModelJSON,
                "providerThreadId": .string(queuedProviderThreadID),
                "userMessageId": .string(queuedMsgID),
                "rootNodeId": .null,
                "activeAttemptId": .null,
                "status": .string("queued"),
                "queuePosition": .int(queuedIndex + 1),
                "requestedAt": .string(queuedAt),
                "startedAt": .null,
                "completedAt": .null,
                "checkpointId": .null,
                "contextHandoffId": .null,
            ]))
            let projectedQueued = projectUserMessageForWire(queued.text, context: queued.composerContext)
            var queuedMsgDict: [String: JSONValue] = [
                "createdBy": .string("user"),
                "creationSource": .string(thread.origin == .t3Connect ? "mobile" : "server"),
                "id": .string(queuedMsgID),
                "threadId": .string(threadID),
                "runId": .string(runID),
                "nodeId": .null,
                "role": .string("user"),
                "text": .string(projectedQueued.text),
                "attachments": .array(Self.wireAttachmentsJSON(queued.attachments)),
                "streaming": .bool(false),
                "createdAt": .string(queuedAt),
                "updatedAt": .string(queuedAt),
            ]
            if let composerContext = projectedQueued.context {
                queuedMsgDict["context"] = composerContext
            }
            messages.append(.object(queuedMsgDict))
        }

        if let primaryProviderThreadID {
            recordProviderRegistration(
                instanceID: instanceID,
                providerThreadID: primaryProviderThreadID,
                selection: thread.modelSelection,
                isActive: isThreadActivelyRunning,
                isWaitingApproval: thread.turns.last?.status == .waitingApproval,
                hasExecutedTurn: !thread.turns.isEmpty,
                runOrdinal: nil
            )
        }

        let cwd = (thread.worktreePath ?? thread.repoRootPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "/"
        var providerSessions: [JSONValue] = []
        var providerThreads: [JSONValue] = []
        providerSessions.reserveCapacity(providerOrder.count)
        providerThreads.reserveCapacity(providerOrder.count)

        for key in providerOrder {
            guard let reg = providersByInstanceID[key] else { continue }
            let driver = Self.wireDriverKind(reg.selection.provider)
            let sessionID = "psess-\(threadID)-\(reg.instanceID)"
            let sessionStatus = reg.isActive ? (reg.isWaitingApproval ? "waiting" : "running") : "ready"
            let modelVal: JSONValue = reg.selection.modelID?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null

            providerSessions.append(.object([
                "id": .string(sessionID),
                "driver": .string(driver),
                "providerInstanceId": .string(reg.instanceID),
                "status": .string(sessionStatus),
                "cwd": .string(cwd),
                "model": modelVal,
                "capabilities": Self.wireProviderCapabilitiesJSON(for: reg.selection.provider),
                "createdAt": .string(createdAt),
                "updatedAt": .string(updatedAt),
                "lastError": .null,
            ]))

            let nativeRef: JSONValue
            if reg.instanceID == instanceID,
               let nativeSessionID = thread.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                nativeRef = .object([
                    "driver": .string(driver),
                    "nativeId": .string(nativeSessionID),
                    "strength": .string("strong"),
                ])
            } else {
                nativeRef = .null
            }

            providerThreads.append(.object([
                "id": .string(reg.providerThreadID),
                "driver": .string(driver),
                "providerInstanceId": .string(reg.instanceID),
                "providerSessionId": .string(sessionID),
                "appThreadId": .string(threadID),
                "ownerNodeId": .null,
                "nativeThreadRef": nativeRef,
                "nativeConversationHeadRef": .null,
                "status": .string(reg.isActive ? "active" : (reg.hasExecutedTurn ? "idle" : "not_loaded")),
                "firstRunOrdinal": reg.firstOrdinal.map { .int($0) } ?? .null,
                "lastRunOrdinal": reg.lastOrdinal.map { .int($0) } ?? .null,
                "handoffIds": .array([]),
                "forkedFrom": .null,
                "createdAt": .string(createdAt),
                "updatedAt": .string(updatedAt),
            ]))
        }

        let projection: JSONValue = .object([
            "thread": threadJSON,
            "runs": .array(runs),
            "attempts": .array(attempts),
            "nodes": .array([]),
            "subagents": .array([]),
            "providerSessions": .array(providerSessions),
            "providerThreads": .array(providerThreads),
            "providerTurns": .array(providerTurns),
            "runtimeRequests": .array(runtimeRequests),
            "messages": .array(messages),
            "plans": .array(plans),
            "turnItems": .array(turnItems),
            "checkpointScopes": .array([]),
            "checkpoints": .array([]),
            "contextHandoffs": .array([]),
            "contextTransfers": .array([]),
            "visibleTurnItems": .array(visibleTurnItems),
            "updatedAt": .string(updatedAt),
        ])
        return (projection, nextPrefixCache)
    }

    private static func wireTurnItemStatus(_ status: ToolCallStatus) -> String {
        switch status {
        case .inputStreaming, .inputAvailable, .approvalResponded:
            return "running"
        case .permissionRequested, .approvalRequested:
            return "waiting"
        case .outputAvailable:
            return "completed"
        case .outputError, .outputDenied, .permissionDenied:
            return "failed"
        case .cancelled:
            return "cancelled"
        }
    }

    private static func wireSubagentTurnItemStatus(_ status: AgentSubagentStatus) -> String {
        switch status {
        case .pending: return "pending"
        case .running: return "running"
        case .waiting: return "waiting"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    private static func wireApprovalDecision(_ decision: RuntimeRequestDecision) -> String? {
        switch decision {
        case .allowOnce: return "accept"
        case .allowAlways: return "acceptAlways"
        case .denyOnce, .denyAlways: return "decline"
        case .cancel: return "cancel"
        case .submitAnswers: return nil
        }
    }

    private static func truncateShellMessagePreview(_ text: String) -> String {
        guard text.count > maxShellMessagePreviewChars else { return text }
        return String(text.prefix(maxShellMessagePreviewChars))
    }

    private struct ShellRunWireState: Sendable {
        let status: String
        let activityRunStatus: String?
        let activityRunStartedAt: Date?
        let latestRunRequestedAt: Date?
        let latestRunStartedAt: Date?
        let latestRunCompletedAt: Date?
    }

    private static func resolveShellRunWireState(
        hasLatestRun: Bool,
        isActivelyRunning: Bool,
        rawLatestTurnStatus: AgentTurnStatus?,
        hasPendingRequest: Bool,
        latestTurnStartedAt: Date?,
        latestTurnFinishedAt: Date?,
        threadUpdatedAt: Date
    ) -> ShellRunWireState {
        guard hasLatestRun else {
            if isActivelyRunning {
                return ShellRunWireState(
                    status: "running",
                    activityRunStatus: "running",
                    activityRunStartedAt: latestTurnStartedAt ?? threadUpdatedAt,
                    latestRunRequestedAt: nil,
                    latestRunStartedAt: nil,
                    latestRunCompletedAt: nil
                )
            }
            return ShellRunWireState(
                status: "idle",
                activityRunStatus: nil,
                activityRunStartedAt: nil,
                latestRunRequestedAt: nil,
                latestRunStartedAt: nil,
                latestRunCompletedAt: nil
            )
        }

        let baseStatus = rawLatestTurnStatus ?? (isActivelyRunning ? .running : .completed)
        let effectiveTurnStatus: AgentTurnStatus
        if isActivelyRunning {
            effectiveTurnStatus = (baseStatus == .waitingApproval) ? .waitingApproval : .running
        } else {
            switch baseStatus {
            case .running:
                effectiveTurnStatus = .cancelled
            case .waitingApproval:
                effectiveTurnStatus = hasPendingRequest ? .waitingApproval : .cancelled
            case .completed, .failed, .cancelled:
                effectiveTurnStatus = baseStatus
            }
        }

        let wireStatus = Self.wireRunStatus(effectiveTurnStatus)
        let isActiveForShell = isActivelyRunning || effectiveTurnStatus == .waitingApproval
        let activityStatus: String? = isActiveForShell
            ? (effectiveTurnStatus == .waitingApproval ? "waiting" : "running")
            : nil
        let activityStartedAt: Date? = isActiveForShell
            ? (latestTurnStartedAt ?? threadUpdatedAt)
            : nil
        let completedAt: Date? = effectiveTurnStatus.isActive
            ? nil
            : (latestTurnFinishedAt ?? threadUpdatedAt)

        return ShellRunWireState(
            status: wireStatus,
            activityRunStatus: activityStatus,
            activityRunStartedAt: activityStartedAt,
            latestRunRequestedAt: latestTurnStartedAt,
            latestRunStartedAt: latestTurnStartedAt,
            latestRunCompletedAt: completedAt
        )
    }

    private func shellThreadJSON(
        _ thread: AgentThreadRecord,
        resolvedProjectID: String? = nil,
        activeRunIDs: Set<UUID>? = nil,
        resolvedBranch: String? = nil
    ) -> JSONValue {
        let isActivelyRunning = activeRunIDs?.contains(thread.id) ?? thread.isRunning
        let lastTurn = thread.turns.last
        let latestRunID = lastTurn.map { JSONValue.string($0.id.uuidString.lowercased()) } ?? .null

        var pendingRequest: JSONValue = .null
        if let lastTurn,
           lastTurn.status == .waitingApproval || isActivelyRunning {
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

        let runState = Self.resolveShellRunWireState(
            hasLatestRun: lastTurn != nil,
            isActivelyRunning: isActivelyRunning,
            rawLatestTurnStatus: lastTurn?.status ?? thread.latestTurnStatus,
            hasPendingRequest: pendingRequest != .null,
            latestTurnStartedAt: lastTurn?.startedAt,
            latestTurnFinishedAt: lastTurn?.finishedAt,
            threadUpdatedAt: thread.updatedAt
        )

        let latestMessage: JSONValue
        if let lastTurn {
            let runID = lastTurn.id.uuidString.lowercased()
            let hasAssistant = !lastTurn.assistantMarkdown.isEmpty
            let text = Self.truncateShellMessagePreview(hasAssistant ? lastTurn.assistantMarkdown : lastTurn.userMessage)
            let role = hasAssistant ? "assistant" : "user"
            let msgID = hasAssistant
                ? "msg-asst-\(runID)"
                : (lastTurn.clientMessageID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "msg-user-\(runID)")
            let msgTime = ConnectAuthService.isoString(
                lastTurn.finishedAt ?? (lastTurn.status.isActive ? thread.updatedAt : lastTurn.startedAt)
            )
            latestMessage = .object([
                "id": .string(msgID),
                "role": .string(role),
                "text": .string(text),
                "updatedAt": .string(msgTime),
            ])
        } else {
            latestMessage = .null
        }

        let totalItems = thread.turns.reduce(0) { $0 + 1 + ($1.assistantMarkdown.isEmpty ? 0 : 1) }
        return buildShellThreadJSONObject(
            id: thread.id,
            projectID: resolvedProjectID ?? thread.projectID?.uuidString.lowercased(),
            title: thread.title,
            origin: thread.origin,
            instanceID: Self.wireThreadInstanceID(for: thread),
            modelSelection: thread.modelSelection,
            runtimeMode: thread.runtimeMode,
            interactionMode: thread.interactionMode,
            branch: resolvedBranch ?? thread.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            worktreePath: thread.worktreePath,
            primaryProviderThreadID: Self.wireProviderThreadID(for: thread, isActivelyRunning: isActivelyRunning),
            latestRunID: latestRunID,
            isActivelyRunning: isActivelyRunning,
            runState: runState,
            pendingRequest: pendingRequest,
            latestMessage: latestMessage,
            latestUserMessageAt: lastTurn.map { JSONValue.string(ConnectAuthService.isoString($0.startedAt)) } ?? .null,
            totalItems: totalItems,
            createdAt: thread.createdAt,
            updatedAt: thread.updatedAt,
            isArchived: thread.isArchived,
            settledFields: Self.settlementAndPinWireFields(for: thread)
        )
    }

    private func shellThreadJSON(
        _ entry: ThreadIndexEntry,
        resolvedProjectID: String? = nil,
        activeRunIDs: Set<UUID>? = nil,
        resolvedBranch: String? = nil
    ) -> JSONValue {
        let isActivelyRunning = activeRunIDs?.contains(entry.id) ?? entry.isRunning
        let latestRunID = entry.latestTurnID.map { JSONValue.string($0.uuidString.lowercased()) } ?? .null

        let pendingRequest: JSONValue
        if (entry.latestTurnStatus == .waitingApproval || isActivelyRunning),
           let reqID = entry.pendingRequestID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            pendingRequest = .object([
                "id": .string(reqID),
                "kind": .string(entry.pendingRequestKind ?? "command"),
                "createdAt": .string(ConnectAuthService.isoString(entry.pendingRequestCreatedAt ?? entry.updatedAt)),
            ])
        } else {
            pendingRequest = .null
        }

        let runState = Self.resolveShellRunWireState(
            hasLatestRun: entry.latestTurnID != nil,
            isActivelyRunning: isActivelyRunning,
            rawLatestTurnStatus: entry.latestTurnStatus,
            hasPendingRequest: pendingRequest != .null,
            latestTurnStartedAt: entry.latestTurnStartedAt,
            latestTurnFinishedAt: entry.latestTurnFinishedAt,
            threadUpdatedAt: entry.updatedAt
        )

        let latestMessage: JSONValue
        if let latestTurnID = entry.latestTurnID {
            let runID = latestTurnID.uuidString.lowercased()
            let role = entry.latestMessageRole ?? "user"
            let msgID = (role == "assistant")
                ? "msg-asst-\(runID)"
                : (entry.latestClientMessageID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "msg-user-\(runID)")
            let text = Self.truncateShellMessagePreview(entry.latestMessagePreview ?? "")
            let msgTime = ConnectAuthService.isoString(
                entry.latestTurnFinishedAt
                    ?? (entry.latestTurnStatus?.isActive == true ? entry.updatedAt : (entry.latestTurnStartedAt ?? entry.updatedAt))
            )
            latestMessage = .object([
                "id": .string(msgID),
                "role": .string(role),
                "text": .string(text),
                "updatedAt": .string(msgTime),
            ])
        } else {
            latestMessage = .null
        }

        let modelSelection = entry.modelSelection ?? ModelSelection()
        let runtimeMode = entry.runtimeMode ?? .fullAccess
        let interactionMode = entry.interactionMode ?? .default
        let fallbackDriver = Self.defaultWireInstanceID(for: modelSelection.provider)
        let instanceID = Self.sanitizeProviderInstanceID(modelSelection.instanceID, fallbackDriver: fallbackDriver)
        let primaryProviderThreadID = entry.providerThreadID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? ((isActivelyRunning || entry.turnCount > 0 || (entry.queuedMessageCount ?? 0) > 0)
                ? "pth-\(entry.id.uuidString.lowercased())"
                : nil)
        let totalItems = entry.totalVisibleItemCount ?? entry.turnCount
        let settledFields = Self.settlementAndPinWireFields(
            isSettled: entry.isSettled,
            settledOverrideValue: entry.settledOverride,
            settledAt: entry.settledAt,
            unsettledAt: entry.unsettledAt,
            isPinned: entry.isPinned,
            updatedAt: entry.updatedAt
        )

        return buildShellThreadJSONObject(
            id: entry.id,
            projectID: resolvedProjectID ?? entry.projectID?.uuidString.lowercased(),
            title: entry.title,
            origin: entry.origin,
            instanceID: instanceID,
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            branch: resolvedBranch ?? entry.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            worktreePath: entry.worktreePath,
            primaryProviderThreadID: primaryProviderThreadID,
            latestRunID: latestRunID,
            isActivelyRunning: isActivelyRunning,
            runState: runState,
            pendingRequest: pendingRequest,
            latestMessage: latestMessage,
            latestUserMessageAt: entry.latestTurnStartedAt.map { JSONValue.string(ConnectAuthService.isoString($0)) } ?? .null,
            totalItems: totalItems,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            isArchived: entry.isArchived,
            settledFields: settledFields
        )
    }

    private func buildShellThreadJSONObject(
        id: UUID,
        projectID rawProjectID: String?,
        title: String,
        origin: AgentThreadOrigin,
        instanceID: String,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        branch: String?,
        worktreePath rawWorktreePath: String?,
        primaryProviderThreadID: String?,
        latestRunID: JSONValue,
        isActivelyRunning: Bool,
        runState: ShellRunWireState,
        pendingRequest: JSONValue,
        latestMessage: JSONValue,
        latestUserMessageAt: JSONValue,
        totalItems: Int,
        createdAt: Date,
        updatedAt: Date,
        isArchived: Bool,
        settledFields: (settledOverride: JSONValue, settledAt: JSONValue, unsettledAt: JSONValue, pinnedAt: JSONValue)
    ) -> JSONValue {
        let threadID = id.uuidString.lowercased()
        let projectID = rawProjectID ?? "00000000-0000-0000-0000-000000000000"
        let createdISO = ConnectAuthService.isoString(createdAt)
        let updatedISO = ConnectAuthService.isoString(updatedAt)
        let activeRunID: JSONValue = isActivelyRunning ? latestRunID : .null
        let worktreePath: JSONValue = rawWorktreePath?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { .string($0) } ?? .null
        let activeProviderThreadId: JSONValue = primaryProviderThreadID.map { .string($0) } ?? .null

        return .object([
            "createdBy": .string("user"),
            "creationSource": .string(origin == .t3Connect ? "mobile" : "server"),
            "id": .string(threadID),
            "projectId": .string(projectID),
            "title": .string(title),
            "providerInstanceId": .string(instanceID),
            "modelSelection": wireModelSelectionJSON(modelSelection, instanceID: instanceID),
            "runtimeMode": .string(wireRuntimeMode(runtimeMode)),
            "interactionMode": .string(interactionMode.rawValue),
            "branch": branch.map { .string($0) } ?? .null,
            "worktreePath": worktreePath,
            "lineage": .object([
                "parentThreadId": .null,
                "relationshipToParent": .null,
                "rootThreadId": .string(threadID),
            ]),
            "forkedFrom": .null,
            "activeProviderThreadId": activeProviderThreadId,
            "latestRunId": latestRunID,
            "latestRunRequestedAt": runState.latestRunRequestedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            "latestRunStartedAt": runState.latestRunStartedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            "latestRunCompletedAt": runState.latestRunCompletedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            "activeRunId": activeRunID,
            "activityRunStartedAt": runState.activityRunStartedAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null,
            "activityRunStatus": runState.activityRunStatus.map { .string($0) } ?? .null,
            "status": .string(runState.status),
            "pendingRuntimeRequest": pendingRequest,
            "latestVisibleMessage": latestMessage,
            "latestUserMessageAt": latestUserMessageAt,
            "hasActionableProposedPlan": .bool(false),
            "itemCount": .int(totalItems),
            "visibleItemCount": .int(totalItems),
            "createdAt": .string(createdISO),
            "updatedAt": .string(updatedISO),
            "archivedAt": isArchived ? .string(updatedISO) : .null,
            "settledOverride": settledFields.settledOverride,
            "settledAt": settledFields.settledAt,
            "unsettledAt": settledFields.unsettledAt,
            "pinnedAt": settledFields.pinnedAt,
            "deletedAt": .null,
        ])
    }

    private static func settlementAndPinWireFields(for thread: AgentThreadRecord) -> (
        settledOverride: JSONValue,
        settledAt: JSONValue,
        unsettledAt: JSONValue,
        pinnedAt: JSONValue
    ) {
        settlementAndPinWireFields(
            isSettled: thread.isSettled,
            settledOverrideValue: thread.settledOverride,
            settledAt: thread.settledAt,
            unsettledAt: thread.unsettledAt,
            isPinned: thread.isPinned,
            updatedAt: thread.updatedAt
        )
    }

    private static func settlementAndPinWireFields(
        isSettled: Bool,
        settledOverrideValue: AgentThreadSettledOverride?,
        settledAt: Date?,
        unsettledAt: Date?,
        isPinned: Bool,
        updatedAt: Date
    ) -> (
        settledOverride: JSONValue,
        settledAt: JSONValue,
        unsettledAt: JSONValue,
        pinnedAt: JSONValue
    ) {
        let settledOverride: JSONValue
        let settledAtJSON: JSONValue
        if isSettled {
            settledOverride = .string("settled")
            settledAtJSON = .string(ConnectAuthService.isoString(settledAt ?? updatedAt))
        } else if settledOverrideValue == .active {
            settledOverride = .string("active")
            settledAtJSON = .null
        } else {
            settledOverride = .null
            settledAtJSON = .null
        }
        let unsettledAtJSON: JSONValue = unsettledAt.map { .string(ConnectAuthService.isoString($0)) } ?? .null
        let pinnedAt: JSONValue = isPinned ? .string(ConnectAuthService.isoString(updatedAt)) : .null
        return (settledOverride, settledAtJSON, unsettledAtJSON, pinnedAt)
    }

    private func wireModelSelectionJSON(_ selection: ModelSelection, instanceID: String) -> JSONValue {
        let model = selection.modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackModel = Self.wireDriverKind(selection.provider)
        var obj: [String: JSONValue] = [
            "instanceId": .string(instanceID),
            "model": .string((model?.isEmpty == false ? model! : fallbackModel)),
        ]
        var optionEntries: [JSONValue] = []
        var hasReasoningOption = false
        for opt in selection.options {
            let optID = opt.optionID.trimmingCharacters(in: .whitespacesAndNewlines)
            let optVal = opt.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !optID.isEmpty, !optVal.isEmpty else { continue }
            if Self.isReasoningOptionID(optID) {
                hasReasoningOption = true
            }
            optionEntries.append(.object([
                "id": .string(optID),
                "value": .string(optVal),
            ]))
        }
        if !hasReasoningOption,
           let effort = selection.reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            optionEntries.insert(.object([
                "id": .string("reasoningEffort"),
                "value": .string(effort),
            ]), at: 0)
        }
        if !optionEntries.isEmpty {
            obj["options"] = .array(optionEntries)
        }
        return .object(obj)
    }

    private static func wireRunStatus(_ status: AgentTurnStatus) -> String {
        switch status {
        case .running: return "running"
        case .waitingApproval: return "waiting"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "interrupted"
        }
    }

    private static func wireRunAttemptStatus(_ status: AgentTurnStatus) -> String {
        switch status {
        case .running, .waitingApproval: return "running"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "interrupted"
        }
    }

    private static func wireProviderTurnStatus(_ status: AgentTurnStatus) -> String {
        switch status {
        case .running, .waitingApproval: return "running"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "interrupted"
        }
    }

    private static func wireProviderThreadID(for thread: AgentThreadRecord, isActivelyRunning: Bool) -> String? {
        if let explicit = thread.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return explicit
        }
        guard isActivelyRunning || !thread.turns.isEmpty || !thread.queuedMessages.isEmpty else {
            return nil
        }
        return "pth-\(thread.id.uuidString.lowercased())"
    }

    static func wireProviderCapabilitiesJSON(for provider: T3ProviderKind) -> JSONValue {
        .object([
            "sessions": .object([
                "supportsMultipleProviderThreadsPerSession": .bool(false),
                "supportsModelSwitchInSession": .bool(true),
                "supportsProviderSwitchingViaHandoff": .bool(true),
                "supportsRuntimeModeSwitchInSession": .bool(true),
                "pendingRequestsSurviveRestart": .bool(false),
            ]),
            "threads": .object([
                "canCreateEmptyThread": .bool(true),
                "canReadThreadSnapshot": .bool(true),
                "canRollbackThread": .bool(true),
                "canForkThread": .bool(true),
                "canForkFromTurn": .bool(true),
                "canForkWhileSourceRunning": .bool(true),
                "canForkFromSubagentThread": .bool(false),
                "exposesNativeThreadId": .bool(true),
            ]),
            "turns": .object([
                "supportsNativeGoals": .bool(false),
                "exposesNativeTurnId": .bool(false),
                "emitsTurnStarted": .bool(true),
                "emitsTurnCompleted": .bool(true),
                "supportsInterrupt": .bool(true),
                "supportsNativeResume": .bool(true),
                "supportsActiveSteering": .bool(supportsActiveSteering(for: provider)),
                "activeSteeringInterruptsTools": .bool(false),
                "activeSteeringAcceptsAttachments": .bool(provider == .agy),
                "activeSteeringDuringCompaction": .bool(false),
                "supportsSteeringByInterruptRestart": .bool(false),
                "supportsQueuedMessages": .bool(true),
                "terminalStatusQuality": .string("strong"),
            ]),
            "streaming": .object([
                "streamsAssistantText": .bool(true),
                "streamsReasoning": .bool(true),
                "streamsToolOutput": .bool(true),
                "streamsPlanText": .bool(true),
                "emitsMessageCompleted": .bool(true),
            ]),
            "tools": .object([
                "exposesToolItemIds": .bool(true),
                "emitsToolStarted": .bool(true),
                "emitsToolCompleted": .bool(true),
                "emitsToolOutput": .bool(true),
                "supportsMcpTools": .bool(true),
                "supportsDynamicToolCallbacks": .bool(false),
            ]),
            "approvals": .object([
                "supportsCommandApproval": .bool(true),
                "supportsFileReadApproval": .bool(true),
                "supportsFileChangeApproval": .bool(true),
                "supportsApplyPatchApproval": .bool(true),
                "approvalsHaveNativeRequestIds": .bool(true),
                "approvalCallbacksAreLiveOnly": .bool(true),
                "approvalsCanOriginateFromSubagents": .bool(false),
            ]),
            "planning": .object([
                "emitsPlanUpdated": .bool(true),
                "emitsTodoList": .bool(true),
                "emitsProposedPlan": .bool(true),
                "supportsStructuredQuestions": .bool(true),
                "planDeltasHaveItemIds": .bool(true),
            ]),
            "subagents": .object([
                "supportsSubagents": .bool(true),
                "exposesSubagentThreadIds": .bool(true),
                "emitsSubagentLifecycle": .bool(true),
                "canWaitForSubagents": .bool(true),
                "canCloseSubagents": .bool(true),
                "canForkSubagentThread": .bool(false),
            ]),
            "context": .object([
                "acceptsSystemContext": .bool(true),
                "acceptsDeveloperContext": .bool(true),
                "acceptsSyntheticUserContext": .bool(true),
                "canGenerateSummaries": .bool(true),
                "canConsumeHandoffSummaries": .bool(true),
                "supportsDeltaHandoff": .bool(true),
                "supportsFullThreadHandoff": .bool(true),
                "maxRecommendedHandoffChars": .null,
            ]),
            "checkpointing": .object([
                "appCanCheckpointFilesystem": .bool(true),
                "supportsNestedCheckpointScopes": .bool(false),
                "providerCanRollbackConversation": .bool(true),
                "providerRollbackReturnsSnapshot": .bool(false),
                "providerCanReadConversationSnapshot": .bool(false),
            ]),
            "identity": .object([
                "nativeThreadIds": .string("strong"),
                "nativeTurnIds": .string("weak"),
                "nativeItemIds": .string("weak"),
                "nativeRequestIds": .string("weak"),
            ]),
            "runtimePolicy": .object([
                "enforcement": .string("native"),
            ]),
        ])
    }

    private func wireRuntimeMode(_ mode: RuntimeMode) -> String {
        switch mode {
        case .disabled, .readOnly, .approvalRequired: return "approval-required"
        case .autoAcceptEdits: return "auto-accept-edits"
        case .fullAccess: return "full-access"
        }
    }

    private func serializeShellEvents(
        _ event: OrchestrationEvent,
        knownProjectIDs: Set<String>,
        sequenceOverride: Int? = nil,
        omitIdleSubagents: Bool = false
    ) async throws -> (events: [JSONValue], knownProjectIDs: Set<String>) {
        _ = omitIdleSubagents
        var nextKnown = knownProjectIDs
        switch event {
        case let .threadCreated(thread), let .threadUpdated(thread), let .threadSnapshot(thread):
            if thread.origin == .subagent || Self.isEmptySideChatPlaceholder(thread) {
                return ([], nextKnown)
            }
            let activeRunIDs = await activeRunIDSet()
            let assignment = await resolveThreadProjectAssignment(for: thread)
            var out: [JSONValue] = []
            if let synthesized = assignment.synthesizedProject,
               nextKnown.insert(synthesized.id.lowercased()).inserted {
                out.append(.object([
                    "kind": .string("project.updated"),
                    "sequence": .int(sequenceOverride ?? nextSequence()),
                    "project": try JSONValue.fromEncodable(synthesized),
                ]))
            }
            let branchesByDir = await resolveBranchesByThreadDirectory(for: [thread])
            let branch = thread.branch?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? (thread.worktreePath ?? thread.repoRootPath)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.flatMap { branchesByDir[$0] }
            out.append(.object([
                "kind": .string("thread.updated"),
                "sequence": .int(sequenceOverride ?? nextSequence()),
                "location": .string(thread.isArchived ? "archive" : "active"),
                "thread": shellThreadJSON(thread, resolvedProjectID: assignment.projectID, activeRunIDs: activeRunIDs, resolvedBranch: branch),
            ]))
            return (out, nextKnown)
        case let .threadDeleted(threadID):
            return ([.object([
                "kind": .string("thread.removed"),
                "sequence": .int(sequenceOverride ?? nextSequence()),
                "location": .string("active"),
                "threadId": .string(threadID.uuidString.lowercased()),
            ])], nextKnown)
        default:
            return ([], nextKnown)
        }
    }

    private func handleLaunchThread(payload: JSONValue) async throws -> JSONValue {
        guard let orchestration = bridge.orchestration else {
            throw ConnectAuthError.internalError(reason: "orchestration_unavailable")
        }
        guard let obj = payload.objectValue else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_command")
        }

        let commandID = obj["commandId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let commandID,
           let existingThreadID = launchedThreadIDByCommandID[commandID],
           let existing = await orchestration.thread(id: existingThreadID) {
            let projection = try await buildV2ThreadProjection(thread: existing)
            return .object([
                "threadId": .string(existing.id.uuidString.lowercased()),
                "projection": projection,
                "resumed": .bool(true),
                "sequence": .int(nextSequence()),
            ])
        }

        let requestedThreadID = obj["threadId"]?.stringValue.flatMap(UUID.init(uuidString:))
        let reuseExisting = obj["reuseExistingThread"]?.boolValue ?? false
        let projectIDStr = obj["projectId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let projectID = projectIDStr.flatMap(UUID.init(uuidString:))
        let projects = await bridge.listProjects()
        let matchedProject = projectIDStr.flatMap { pid in
            projects.first(where: { $0.id.caseInsensitiveCompare(pid) == .orderedSame })
        }

        let strategyObj = obj["workspaceStrategy"]?.objectValue
        let strategyType = strategyObj?["type"]?.stringValue
        var strategyWorktreePath: String? = strategyType == "existing_worktree"
            ? strategyObj?["worktreePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil
        var strategyBranch = strategyObj?["branch"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let repoRootPath = matchedProject?.workspaceRoot ?? strategyWorktreePath

        if strategyType == "worktree", let root = repoRootPath {
            let baseRef = strategyObj?["baseRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "HEAD"
            let newBranch = strategyBranch ?? "agent-\(UUID().uuidString.prefix(8).lowercased())"
            let wtResult = try await vcsService.createWorktree(payload: .object([
                "cwd": .string(root),
                "refName": .string(baseRef),
                "newRefName": .string(newBranch),
                "baseRefName": .string(baseRef),
                "path": .null,
            ]))
            if let wtPath = wtResult["worktree"]?["path"]?.stringValue {
                strategyWorktreePath = wtPath
                recordRegisteredWorktreeRoot(wtPath)
            }
            if let wtRef = wtResult["worktree"]?["refName"]?.stringValue {
                strategyBranch = wtRef
            }
            invalidateDirectoryCaches(for: root)
        } else if strategyType == "root", let root = repoRootPath, let requestedBranch = strategyBranch {
            let current = await cachedBranchName(in: root)
            if current != requestedBranch {
                _ = try? await vcsService.switchRef(payload: .object([
                    "cwd": .string(root),
                    "refName": .string(requestedBranch),
                ]))
                invalidateDirectoryCaches(for: root)
            }
        }

        let worktreePath = strategyWorktreePath ?? repoRootPath
        if strategyBranch == nil, let effectiveDir = worktreePath ?? repoRootPath {
            strategyBranch = await cachedBranchName(in: effectiveDir)
        }

        let modelSelection = parseModelSelection(obj["modelSelection"]) ?? ModelSelection(provider: .agy)
        let runtimeMode = Self.parseRuntimeMode(obj["runtimeMode"]?.stringValue ?? "") ?? .approvalRequired
        let interactionMode = InteractionMode(rawValue: obj["interactionMode"]?.stringValue ?? "") ?? .default
        let origin: AgentThreadOrigin = (obj["creationSource"]?.stringValue == "mobile") ? .t3Connect : .chat

        let threadID = requestedThreadID ?? UUID()
        let existingThread = await orchestration.thread(id: threadID)

        if let existing = existingThread, !reuseExisting, commandID != nil, existing.turns.count > 0 {
            let projection = try await buildV2ThreadProjection(thread: existing)
            return .object([
                "threadId": .string(existing.id.uuidString.lowercased()),
                "projection": projection,
                "resumed": .bool(true),
                "sequence": .int(nextSequence()),
            ])
        }

        let initialMsgObj = obj["initialMessage"]?.objectValue
        let initialText = initialMsgObj?["text"]?.stringValue ?? ""
        let parsedInitialAttachments = Self.parseAndClaimWireAttachmentsWithPendingIDs(initialMsgObj?["attachments"]?.arrayValue)
        let initialAttachments = parsedInitialAttachments.attachments
        let initialContext = T3ComposerContextCodec.remapAttachments(
            in: initialMsgObj?["context"],
            claimedIDByRawID: parsedInitialAttachments.claimedIDByRawID
        )
        let initialMessageID = initialMsgObj?["messageId"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let hasInitialText = !initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasInitialContent = hasInitialText || !initialAttachments.isEmpty
        let generateTitle = obj["generateTitle"]?.boolValue ?? true
        let rawTitle = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let resolvedTitle: String? = {
            if generateTitle, hasInitialContent, rawTitle == nil || AgentThreadRecord.isPlaceholderTitle(rawTitle!) {
                let titleSourceText = T3ComposerContextCodec.displayTextForDesktop(
                    initialText,
                    hasAttachments: !initialAttachments.isEmpty
                )
                return ThreadTitleService.inputPrefixFallbackTitle(
                    from: titleSourceText,
                    attachmentNames: initialAttachments.map(\.name)
                ) ?? rawTitle
            }
            return rawTitle
        }()

        if let existing = existingThread {
            if existing.modelSelection != modelSelection {
                _ = try await orchestration.execute(.setModelSelection(threadID: existing.id, modelSelection: modelSelection))
            }
            if existing.runtimeMode != runtimeMode {
                _ = try await orchestration.execute(.setRuntimeMode(threadID: existing.id, runtimeMode: runtimeMode))
            }
            if existing.interactionMode != interactionMode {
                _ = try await orchestration.execute(.setInteractionMode(threadID: existing.id, interactionMode: interactionMode))
            }
        } else {
            _ = try await orchestration.execute(
                .createThread(
                    id: threadID,
                    title: resolvedTitle,
                    origin: origin,
                    projectID: projectID,
                    repoRootPath: repoRootPath,
                    worktreePath: worktreePath,
                    modelSelection: modelSelection,
                    runtimeMode: runtimeMode,
                    interactionMode: interactionMode
                )
            )
            if let strategyBranch {
                _ = try? await orchestration.execute(
                    .updateThreadMetadata(
                        threadID: threadID,
                        title: nil,
                        updateBranch: true,
                        branch: strategyBranch,
                        updateWorktreePath: false,
                        worktreePath: nil
                    )
                )
            }
        }

        if hasInitialContent {
            _ = try await orchestration.execute(
                .dispatchMessage(
                    threadID: threadID,
                    text: initialText,
                    attachments: initialAttachments,
                    mode: .startImmediately,
                    clientMessageID: initialMessageID,
                    composerContext: initialContext
                )
            )
        }

        for rawID in parsedInitialAttachments.claimedPendingRawIDs {
            ConnectAttachmentStore.removeClaimedPendingSource(rawID: rawID)
        }

        if let commandID {
            recordLaunchedCommandID(commandID, threadID: threadID)
        }

        guard let finalThread = await orchestration.thread(id: threadID) else {
            throw ConnectAuthError.internalError(reason: "thread_not_found_after_launch")
        }
        let projection = try await buildV2ThreadProjection(thread: finalThread)
        return .object([
            "threadId": .string(finalThread.id.uuidString.lowercased()),
            "projection": projection,
            "resumed": .bool(false),
            "sequence": .int(nextSequence()),
        ])
    }

    private func parseOrchestrationCommandWithPendingCleanup(
        _ payload: JSONValue
    ) async throws -> (command: OrchestrationCommand, claimedPendingRawIDs: [String]) {
        if let obj = payload.objectValue, obj["type"]?.stringValue == "message.dispatch" {
            return try await parseMessageDispatchCommand(obj: obj)
        }
        let command = try await parseOrchestrationCommand(payload)
        return (command, [])
    }

    private func parseMessageDispatchCommand(
        obj: [String: JSONValue]
    ) async throws -> (command: OrchestrationCommand, claimedPendingRawIDs: [String]) {
        let threadID = try requireUUID("threadId", in: obj)
        let text = obj["text"]?.stringValue ?? ""
        let parsedAttachments = Self.parseAndClaimWireAttachmentsWithPendingIDs(obj["attachments"]?.arrayValue)
        let attachments = parsedAttachments.attachments
        let messageContext = T3ComposerContextCodec.remapAttachments(
            in: obj["context"],
            claimedIDByRawID: parsedAttachments.claimedIDByRawID
        )
        let clientMessageID = obj["messageId"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let requestedSelection = parseModelSelection(obj["modelSelection"])
        let dispatchMode = await resolveWireMessageDispatchMode(
            obj: obj,
            threadID: threadID,
            text: text,
            attachments: attachments,
            requestedSelection: requestedSelection
        )
        let command: OrchestrationCommand = .dispatchMessage(
            threadID: threadID,
            text: text,
            attachments: attachments,
            mode: dispatchMode,
            clientMessageID: clientMessageID,
            composerContext: messageContext,
            modelSelection: requestedSelection
        )
        return (command, parsedAttachments.claimedPendingRawIDs)
    }

    func parseOrchestrationCommand(_ payload: JSONValue) async throws -> OrchestrationCommand {
        // Accept native Swift Codable OrchestrationCommand directly if provided.
        if let direct = try? payload.decodeAs(OrchestrationCommand.self) {
            return direct
        }
        guard let obj = payload.objectValue,
              let type = obj["type"]?.stringValue else {
            throw ConnectAuthError.invalidRequest(reason: "invalid_command")
        }

        switch type {
        case "thread.create":
            let threadID = obj["threadId"]?.stringValue.flatMap(UUID.init(uuidString:))
            let projectID = obj["projectId"]?.stringValue.flatMap(UUID.init(uuidString:))
            let title = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let worktreePath = obj["worktreePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let projects = await bridge.listProjects()
            let matchedProject = projectID.flatMap { pid in
                projects.first(where: { $0.id.lowercased() == pid.uuidString.lowercased() })
            }
            let repoRootPath = matchedProject?.workspaceRoot ?? worktreePath
            let modelSelection = parseModelSelection(obj["modelSelection"]) ?? ModelSelection(provider: .agy)
            let runtimeMode = Self.parseRuntimeMode(obj["runtimeMode"]?.stringValue ?? "") ?? .approvalRequired
            let interactionMode = InteractionMode(rawValue: obj["interactionMode"]?.stringValue ?? "") ?? .default
            let origin: AgentThreadOrigin = (obj["creationSource"]?.stringValue == "mobile") ? .t3Connect : .chat
            return .createThread(
                id: threadID,
                title: title,
                origin: origin,
                projectID: projectID,
                repoRootPath: repoRootPath,
                worktreePath: worktreePath ?? repoRootPath,
                modelSelection: modelSelection,
                runtimeMode: runtimeMode,
                interactionMode: interactionMode
            )

        case "message.dispatch":
            return try await parseMessageDispatchCommand(obj: obj).command

        case "queued-run.cancel":
            let threadID = try requireUUID("threadId", in: obj)
            let runID = try requireUUID("runId", in: obj)
            return .removeQueuedMessage(threadID: threadID, messageID: runID)

        case "queued-run.edit":
            let threadID = try requireUUID("threadId", in: obj)
            let runID = try requireUUID("runId", in: obj)
            let text = obj["text"]?.stringValue ?? ""
            return .editQueuedMessage(threadID: threadID, messageID: runID, text: text)

        case "thread.stop":
            return .stopThread(threadID: try requireUUID("threadId", in: obj))

        case "thread.archive":
            return .archiveThread(threadID: try requireUUID("threadId", in: obj), archived: true)

        case "thread.unarchive":
            return .archiveThread(threadID: try requireUUID("threadId", in: obj), archived: false)

        case "thread.delete":
            return .deleteThread(threadID: try requireUUID("threadId", in: obj))

        case "thread.settle":
            return .settleThread(threadID: try requireUUID("threadId", in: obj))

        case "thread.unsettle":
            return .setThreadSettled(threadID: try requireUUID("threadId", in: obj), settled: false)

        case "thread.pin":
            return .pinThread(threadID: try requireUUID("threadId", in: obj), pinned: true)

        case "thread.unpin":
            return .pinThread(threadID: try requireUUID("threadId", in: obj), pinned: false)

        case "thread.runtime-mode.set":
            let threadID = try requireUUID("threadId", in: obj)
            guard let modeStr = obj["runtimeMode"]?.stringValue,
                  let mode = Self.parseRuntimeMode(modeStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .setRuntimeMode(threadID: threadID, runtimeMode: mode)

        case "thread.interaction-mode.set":
            let threadID = try requireUUID("threadId", in: obj)
            guard let modeStr = obj["interactionMode"]?.stringValue,
                  let mode = InteractionMode(rawValue: modeStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .setInteractionMode(threadID: threadID, interactionMode: mode)

        case "thread.model-selection.set", "provider.switch":
            let threadID = try requireUUID("threadId", in: obj)
            guard let selection = parseModelSelection(obj["modelSelection"]) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            return .setModelSelection(threadID: threadID, modelSelection: selection)

        case "thread.metadata.update":
            let threadID = try requireUUID("threadId", in: obj)
            let title = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let hasBranchKey = obj.keys.contains("branch")
            let branchVal = obj["branch"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let hasWorktreeKey = obj.keys.contains("worktreePath")
            let worktreeVal = obj["worktreePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            return .updateThreadMetadata(
                threadID: threadID,
                title: title,
                updateBranch: hasBranchKey,
                branch: branchVal,
                updateWorktreePath: hasWorktreeKey,
                worktreePath: worktreeVal
            )

        case "run.interrupt":
            let threadID = try requireUUID("threadId", in: obj)
            let clearQueue = !(obj["holdQueue"]?.boolValue ?? false)
            return .interruptRun(threadID: threadID, clearQueue: clearQueue)

        case "runtime-request.respond":
            let threadID = try requireUUID("threadId", in: obj)
            guard let requestID = obj["requestId"]?.stringValue else {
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
            let threadID = try requireUUID("threadId", in: obj)
            guard let turnIDStr = (obj["checkpointId"]?.stringValue ?? obj["turnId"]?.stringValue),
                  let turnID = UUID(uuidString: turnIDStr) else {
                throw ConnectAuthError.invalidRequest(reason: "invalid_command")
            }
            let filesOnly = obj["restoreFiles"]?.boolValue ?? true
            return .rollbackCheckpoint(threadID: threadID, turnID: turnID, filesOnly: filesOnly)

        default:
            throw ConnectAuthError.invalidRequest(reason: "invalid_command")
        }
    }

    private func resolveWireMessageDispatchMode(
        obj: [String: JSONValue],
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        requestedSelection: ModelSelection?
    ) async -> MessageDispatchMode {
        if obj["explicitQueue"]?.boolValue == true {
            return .queueAfterActive
        }
        let requestedType = obj["dispatchMode"]?.objectValue?["type"]?.stringValue
            ?? obj["dispatchMode"]?.stringValue
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSlashCommand = attachments.isEmpty && trimmedText.hasPrefix("/")

        switch requestedType {
        case "steer_active", "steer":
            return isSlashCommand ? .queueAfterActive : .steerActive
        case "restart_active", "restart":
            return .restartActive
        case "queue_after_active", "queue":
            return .queueAfterActive
        default:
            break
        }

        let thread = await bridge.orchestration?.thread(id: threadID)
        let activeRunIDs = await activeRunIDSet()
        let isBusy = (activeRunIDs?.contains(threadID) ?? false) || (thread?.isRunning ?? false)
        guard isBusy else {
            return .startImmediately
        }

        let deliveryIntent = obj["deliveryIntent"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let switchesProvider = Self.switchesProviderOnActiveThread(
            thread: thread,
            requestedSelection: requestedSelection
        )

        switch deliveryIntent {
        case "steer":
            return (isSlashCommand || switchesProvider) ? .queueAfterActive : .steerActive
        case "restart":
            return .restartActive
        case "auto":
            if isSlashCommand || switchesProvider {
                return .queueAfterActive
            }
            if let thread, Self.supportsActiveSteering(for: thread.modelSelection.provider) {
                return .steerActive
            }
            return .queueAfterActive
        default:
            // Mirror t3code Orchestrator: start_immediately on a busy thread queues behind the active run.
            return .queueAfterActive
        }
    }

    private static func switchesProviderOnActiveThread(
        thread: AgentThreadRecord?,
        requestedSelection: ModelSelection?
    ) -> Bool {
        guard let thread, let requestedSelection else { return false }
        let currentInstanceID = ProviderRegistry.effectiveInstanceID(
            thread.providerInstanceID ?? thread.modelSelection.instanceID,
            for: thread.modelSelection.provider
        )
        let nextInstanceID = ProviderRegistry.effectiveInstanceID(
            requestedSelection.instanceID,
            for: requestedSelection.provider
        )
        return thread.modelSelection.provider != requestedSelection.provider
            || currentInstanceID != nextInstanceID
    }

    static func supportsActiveSteering(for provider: T3ProviderKind) -> Bool {
        switch provider {
        case .openAIAPI, .anthropicAPI:
            return false
        case .agy, .claude, .codex, .opencode, .pi, .grok, .kiro, .fx, .codebuddy, .acpCustom:
            return true
        }
    }

    private func parseModelSelection(_ raw: JSONValue?) -> ModelSelection? {
        guard let obj = raw?.objectValue,
              let instanceID = obj["instanceId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            return nil
        }
        let provider = Self.providerKind(fromInstanceID: instanceID)
        let modelID = obj["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        var options: [ProviderOptionSelection] = []
        var reasoningEffort = obj["reasoningEffort"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let rawOptions = obj["options"]?.arrayValue {
            for item in rawOptions {
                guard let optObj = item.objectValue,
                      let optID = optObj["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
                    continue
                }
                let optVal: String
                if let strVal = optObj["value"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    optVal = strVal
                } else if let boolVal = optObj["value"]?.boolValue {
                    optVal = boolVal ? "true" : "false"
                } else {
                    continue
                }
                if Self.isReasoningOptionID(optID) {
                    reasoningEffort = optVal
                }
                options.append(ProviderOptionSelection(optionID: optID, value: optVal))
            }
        }
        return ModelSelection(
            provider: provider,
            instanceID: instanceID,
            modelID: modelID,
            reasoningEffort: reasoningEffort,
            options: options
        )
    }

    static func providerKind(fromInstanceID instanceID: String) -> T3ProviderKind {
        let lower = instanceID.lowercased()
        if lower.hasPrefix("codex") { return .codex }
        if lower.hasPrefix("claude") { return .claude }
        if lower.hasPrefix("opencode") { return .opencode }
        if lower.hasPrefix("pi") { return .pi }
        if lower.hasPrefix("grok") { return .grok }
        if lower.hasPrefix("kiro") { return .kiro }
        if lower.hasPrefix("fx") { return .fx }
        if lower.hasPrefix("codebuddy") { return .codebuddy }
        if lower.hasPrefix("acp") { return .acpCustom }
        return .agy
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

    static func parseWireAttachments(_ rawAttachments: [JSONValue]?) -> [ChatAttachment] {
        parseAndClaimWireAttachments(rawAttachments).attachments
    }

    static func parseAndClaimWireAttachments(
        _ rawAttachments: [JSONValue]?
    ) -> (attachments: [ChatAttachment], claimedIDByRawID: [String: String]) {
        let parsed = parseAndClaimWireAttachmentsWithPendingIDs(rawAttachments)
        return (parsed.attachments, parsed.claimedIDByRawID)
    }

    private static func parseAndClaimWireAttachmentsWithPendingIDs(
        _ rawAttachments: [JSONValue]?
    ) -> (attachments: [ChatAttachment], claimedIDByRawID: [String: String], claimedPendingRawIDs: [String]) {
        guard let rawAttachments, !rawAttachments.isEmpty else { return ([], [:], []) }
        var out: [ChatAttachment] = []
        var claimedIDByRawID: [String: String] = [:]
        var claimedPendingRawIDs: [String] = []
        var seenPendingRawIDs = Set<String>()
        out.reserveCapacity(rawAttachments.count)
        for entry in rawAttachments {
            guard let obj = entry.objectValue else { continue }
            let rawType = obj["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "image"
            let kind: ChatAttachment.Kind = (rawType == "file") ? .file : .image
            let name = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? (kind == .image ? "image.png" : "attachment")
            let declaredMime = obj["mimeType"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let declaredSize = obj["sizeBytes"]?.intValue ?? 0
            let rawID = obj["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

            if let rawID,
               let claimed = ConnectAttachmentStore.claimAttachment(rawID: rawID) {
                let claimedIDString = claimed.attachmentUUID.uuidString.lowercased()
                let diskSize = ((try? FileManager.default.attributesOfItem(atPath: claimed.fileURL.path)[.size]) as? NSNumber)?.intValue ?? 0
                let resolvedMime = declaredMime ?? ConnectAttachmentStore.mimeType(forFileExtension: claimed.fileURL.pathExtension)
                claimedIDByRawID[rawID] = claimedIDString
                claimedIDByRawID[rawID.lowercased()] = claimedIDString
                if ConnectAttachmentStore.isPendingAttachmentID(rawID),
                   seenPendingRawIDs.insert(rawID.lowercased()).inserted {
                    claimedPendingRawIDs.append(rawID)
                }
                out.append(ChatAttachment(
                    id: claimed.attachmentUUID,
                    kind: kind,
                    name: name,
                    path: claimed.fileURL.path,
                    mimeType: resolvedMime,
                    byteSize: declaredSize > 0 ? declaredSize : max(0, diskSize)
                ))
            } else if let dataUrl = obj["dataUrl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let attachmentUUID = rawID.flatMap(UUID.init(uuidString:)) ?? UUID()
                let idString = attachmentUUID.uuidString.lowercased()
                if let saved = try? ConnectAttachmentStore.persistInlineDataURL(
                    dataUrl,
                    attachmentId: idString,
                    fileName: name,
                    declaredMimeType: declaredMime
                ) {
                    ConnectAttachmentStore.registerPath(saved.url.path, forAttachmentID: idString)
                    ConnectAttachmentStore.markClaimed(attachmentID: idString)
                    if let rawID {
                        claimedIDByRawID[rawID] = idString
                        claimedIDByRawID[rawID.lowercased()] = idString
                    }
                    out.append(ChatAttachment(
                        id: attachmentUUID,
                        kind: .image,
                        name: name,
                        path: saved.url.path,
                        mimeType: saved.mimeType,
                        byteSize: saved.byteSize
                    ))
                }
            }
        }
        return (out, claimedIDByRawID, claimedPendingRawIDs)
    }

    static func wireAttachmentsJSON(_ attachments: [ChatAttachment]) -> [JSONValue] {
        var out: [JSONValue] = []
        for attachment in attachments {
            guard attachment.kind == .image || attachment.kind == .file else { continue }
            let idStr = attachment.id.uuidString.lowercased()
            ConnectAttachmentStore.registerPath(attachment.path, forAttachmentID: idStr)
            ConnectAttachmentStore.markClaimed(attachmentID: idStr)
            let name = attachment.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? (attachment.kind == .image ? "image.png" : "attachment")
            let ext = (attachment.path as NSString?)?.pathExtension ?? (name as NSString).pathExtension
            let fallbackMime = attachment.kind == .image
                ? "image/png"
                : ConnectAttachmentStore.mimeType(forFileExtension: ext)
            let mimeType = attachment.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? fallbackMime
            let resolvedSize: Int = {
                if attachment.byteSize > 0 { return attachment.byteSize }
                if let path = attachment.path,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                   let sizeNum = attrs[.size] as? NSNumber,
                   sizeNum.intValue > 0 {
                    return sizeNum.intValue
                }
                return 1
            }()
            out.append(.object([
                "type": .string(attachment.kind == .image ? "image" : "file"),
                "id": .string(idStr),
                "name": .string(name),
                "mimeType": .string(mimeType),
                "sizeBytes": .int(resolvedSize),
            ]))
        }
        return out
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
