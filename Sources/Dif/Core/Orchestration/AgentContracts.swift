import Foundation

/// Thread-safe memoized canonical path resolver avoiding repeated `realpath()` syscalls in UI and sidebar lookups.
enum CanonicalPathCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    static func resolve(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        lock.lock()
        if let cached = cache[trimmed] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        lock.lock()
        if cache.count >= 2048 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[trimmed] = resolved
        lock.unlock()
        return resolved
    }
}

// MARK: - Providers & Runtime Policies

/// Supported local AI agent provider backends in DiffCode's Direct edition.
enum T3ProviderKind: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case agy
    case codex
    case claude
    case opencode
    case pi
    case grok
    case kiro
    case fx
    case acpCustom
    case openAIAPI
    case anthropicAPI

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agy: return "Antigravity (ACP)"
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .opencode: return "OpenCode"
        case .pi: return "Pi"
        case .grok: return "Grok"
        case .kiro: return "Kiro"
        case .fx: return "fx"
        case .acpCustom: return "Custom ACP"
        case .openAIAPI: return "OpenAI / ChatGPT API"
        case .anthropicAPI: return "Anthropic API"
        }
    }

    /// Maps to the legacy 3-provider enum used by AI Commit / Hunk Grouping / Review.
    var legacyAgentProvider: AgentProvider? {
        switch self {
        case .agy: return .agy
        case .codex: return .codex
        case .claude: return .claude
        default: return nil
        }
    }

    init(legacy provider: AgentProvider) {
        switch provider {
        case .agy: self = .agy
        case .claude: self = .claude
        case .codex: self = .codex
        }
    }
}

/// Wire transport protocol spoken with a local agent process or daemon.
enum ProviderTransportKind: String, Codable, Hashable, Sendable {
    case acp
    case jsonRpcStdio
    case cliStreamJson
    case httpSse
    case jsonlRpc
}

/// Wire request/response schema used by HTTP API providers (`.openAIAPI`, `.anthropicAPI`).
enum ProviderAPIWireProtocol: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case auto
    case openAIChat
    case openAIResponses
    case anthropicMessages

    var id: String { rawValue }

    func resolved(for kind: T3ProviderKind) -> ProviderAPIWireProtocol {
        switch self {
        case .auto:
            return kind == .anthropicAPI ? .anthropicMessages : .openAIResponses
        case .openAIChat, .openAIResponses, .anthropicMessages:
            return self
        }
    }
}

/// Authentication mechanism configured for a provider instance.
enum ProviderAuthMethod: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case oauthPersonal
    case oauthBusiness
    case geminiApiKey
    case agentPlatform
    case apiKey
    case cliLogin
    case none

    var id: String { rawValue }
}

/// Persisted configuration for one local provider instance (supports isolated homes/profiles).
struct ProviderInstanceConfig: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var kind: T3ProviderKind
    var label: String
    var executablePath: String?
    var customArguments: [String]
    var authMethod: ProviderAuthMethod
    var isolatedHomePath: String?
    var environmentOverrides: [String: String]
    var isEnabled: Bool
    var endpointURL: URL?
    var apiKey: String?
    var gcpProject: String?
    var gcpLocation: String?
    var shadowHomePath: String?
    var autoCompactWindow: Int?
    var idleCompaction: String?
    var serverPassword: String?
    var acpSource: String?
    var acpRegistryAgentID: String?
    var acpAuthMethodID: String?
    var customModelIDs: [String]
    var apiProtocol: ProviderAPIWireProtocol?
    var disabledModelIDs: [String]
    var customIconData: Data?
    var modelDisplayNames: [String: String]
    var websiteURL: URL?
    var usageScript: String?
    var hiddenQuotaItemIDs: [String]

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case executablePath
        case customArguments
        case authMethod
        case isolatedHomePath
        case environmentOverrides
        case isEnabled
        case endpointURL
        case apiKey
        case gcpProject
        case gcpLocation
        case shadowHomePath
        case autoCompactWindow
        case idleCompaction
        case serverPassword
        case acpSource
        case acpRegistryAgentID
        case acpAuthMethodID
        case customModelIDs
        case apiProtocol
        case disabledModelIDs
        case customIconData
        case modelDisplayNames
        case websiteURL
        case usageScript
        case hiddenQuotaItemIDs
    }

    init(
        id: String = UUID().uuidString,
        kind: T3ProviderKind,
        label: String? = nil,
        executablePath: String? = nil,
        customArguments: [String] = [],
        authMethod: ProviderAuthMethod = .cliLogin,
        isolatedHomePath: String? = nil,
        environmentOverrides: [String: String] = [:],
        isEnabled: Bool = true,
        endpointURL: URL? = nil,
        apiKey: String? = nil,
        gcpProject: String? = nil,
        gcpLocation: String? = nil,
        shadowHomePath: String? = nil,
        autoCompactWindow: Int? = nil,
        idleCompaction: String? = nil,
        serverPassword: String? = nil,
        acpSource: String? = nil,
        acpRegistryAgentID: String? = nil,
        acpAuthMethodID: String? = nil,
        customModelIDs: [String] = [],
        apiProtocol: ProviderAPIWireProtocol? = nil,
        disabledModelIDs: [String] = [],
        customIconData: Data? = nil,
        modelDisplayNames: [String: String] = [:],
        websiteURL: URL? = nil,
        usageScript: String? = nil,
        hiddenQuotaItemIDs: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.label = label ?? kind.displayName
        self.executablePath = executablePath
        self.customArguments = customArguments
        self.authMethod = authMethod
        self.isolatedHomePath = isolatedHomePath
        self.environmentOverrides = environmentOverrides
        self.isEnabled = isEnabled
        self.endpointURL = endpointURL
        self.apiKey = apiKey
        self.gcpProject = gcpProject
        self.gcpLocation = gcpLocation
        self.shadowHomePath = shadowHomePath
        self.autoCompactWindow = autoCompactWindow
        self.idleCompaction = idleCompaction
        self.serverPassword = serverPassword
        self.acpSource = acpSource
        self.acpRegistryAgentID = acpRegistryAgentID
        self.acpAuthMethodID = acpAuthMethodID
        self.customModelIDs = customModelIDs
        self.apiProtocol = apiProtocol
        self.disabledModelIDs = disabledModelIDs
        self.customIconData = customIconData
        self.modelDisplayNames = modelDisplayNames
        self.websiteURL = websiteURL
        self.usageScript = usageScript
        self.hiddenQuotaItemIDs = hiddenQuotaItemIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKind = try container.decode(T3ProviderKind.self, forKey: .kind)
        id = try container.decode(String.self, forKey: .id)
        kind = decodedKind
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? decodedKind.displayName
        executablePath = try container.decodeIfPresent(String.self, forKey: .executablePath)
        customArguments = try container.decodeIfPresent([String].self, forKey: .customArguments) ?? []
        authMethod = try container.decodeIfPresent(ProviderAuthMethod.self, forKey: .authMethod) ?? .cliLogin
        isolatedHomePath = try container.decodeIfPresent(String.self, forKey: .isolatedHomePath)
        environmentOverrides = try container.decodeIfPresent([String: String].self, forKey: .environmentOverrides) ?? [:]
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        endpointURL = try container.decodeIfPresent(URL.self, forKey: .endpointURL)
        apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey)
        gcpProject = try container.decodeIfPresent(String.self, forKey: .gcpProject)
        gcpLocation = try container.decodeIfPresent(String.self, forKey: .gcpLocation)
        shadowHomePath = try container.decodeIfPresent(String.self, forKey: .shadowHomePath)
        autoCompactWindow = try container.decodeIfPresent(Int.self, forKey: .autoCompactWindow)
        idleCompaction = try container.decodeIfPresent(String.self, forKey: .idleCompaction)
        serverPassword = try container.decodeIfPresent(String.self, forKey: .serverPassword)
        acpSource = try container.decodeIfPresent(String.self, forKey: .acpSource)
        acpRegistryAgentID = try container.decodeIfPresent(String.self, forKey: .acpRegistryAgentID)
        acpAuthMethodID = try container.decodeIfPresent(String.self, forKey: .acpAuthMethodID)
        customModelIDs = try container.decodeIfPresent([String].self, forKey: .customModelIDs) ?? []
        apiProtocol = try container.decodeIfPresent(ProviderAPIWireProtocol.self, forKey: .apiProtocol)
        disabledModelIDs = try container.decodeIfPresent([String].self, forKey: .disabledModelIDs) ?? []
        customIconData = try container.decodeIfPresent(Data.self, forKey: .customIconData)
        modelDisplayNames = try container.decodeIfPresent([String: String].self, forKey: .modelDisplayNames) ?? [:]
        websiteURL = try container.decodeIfPresent(URL.self, forKey: .websiteURL)
        usageScript = try container.decodeIfPresent(String.self, forKey: .usageScript)
        hiddenQuotaItemIDs = try container.decodeIfPresent([String].self, forKey: .hiddenQuotaItemIDs) ?? []
    }

    var resolvedAPIProtocol: ProviderAPIWireProtocol {
        (apiProtocol ?? .auto).resolved(for: kind)
    }

    /// Preferred domain URL used when fetching a custom provider's website icon (`websiteURL` takes precedence over `endpointURL`).
    var resolvedFaviconSourceURL: URL? {
        websiteURL ?? endpointURL
    }

    func isModelEnabled(_ modelID: String) -> Bool {
        !disabledModelIDs.contains(modelID)
    }

    /// Returns user-configured custom display alias for `modelID` (or its effort-stripped base ID), or `defaultName` when unset.
    func displayName(forModelID modelID: String, defaultName: String) -> String {
        if let alias = Self.nonEmpty(modelDisplayNames[modelID]) {
            return alias
        }
        let strippedID = ProviderRegistry.stripEffortSuffix(id: modelID, name: modelID).baseID
        if strippedID != modelID, let baseAlias = Self.nonEmpty(modelDisplayNames[strippedID]) {
            return baseAlias
        }
        return defaultName
    }

    /// True when this instance points at a custom HTTP/ACP endpoint or explicit website URL whose domain should attempt favicon lookup before monogram fallback.
    var isCustomEndpointInstance: Bool {
        if websiteURL != nil {
            return true
        }
        let host = endpointURL?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch kind {
        case .acpCustom:
            return true
        case .openAIAPI:
            guard let host, !host.isEmpty else { return false }
            return host != "api.openai.com" && host != "openai.com"
        case .anthropicAPI:
            guard let host, !host.isEmpty else { return false }
            return host != "api.anthropic.com" && host != "anthropic.com"
        case .agy, .codex, .claude, .opencode, .pi, .grok, .kiro, .fx:
            return false
        }
    }

    /// Trims a configured path and expands a leading `~` against `homeDirectory` (defaults to `Sandbox.realHome`).
    static func expandTildePath(_ raw: String?, homeDirectory: String = Sandbox.realHome) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed == "~" {
            return homeDirectory
        }
        if trimmed.hasPrefix("~/") {
            return (homeDirectory as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    /// Returns trimmed string when non-empty, or `nil` otherwise.
    static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Execution permission policy governing file edits and tool invocations in a thread.
enum RuntimeMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case disabled
    case readOnly
    case approvalRequired
    case autoAcceptEdits
    case fullAccess

    var id: String { rawValue }

    var allowsFileEdits: Bool {
        switch self {
        case .disabled, .readOnly:
            return false
        case .approvalRequired, .autoAcceptEdits, .fullAccess:
            return true
        }
    }

    var requiresApprovalForMutatingTools: Bool {
        switch self {
        case .approvalRequired:
            return true
        case .disabled, .readOnly, .autoAcceptEdits, .fullAccess:
            return false
        }
    }

    /// Maps to legacy `AgentToolAccess` for single-turn read-only callers (`LocalAgentService`).
    var agentToolAccess: AgentToolAccess {
        switch self {
        case .disabled:
            return .disabled
        case .readOnly, .approvalRequired, .autoAcceptEdits, .fullAccess:
            return .readOnly
        }
    }

    init(toolAccess: AgentToolAccess) {
        switch toolAccess {
        case .disabled:
            self = .disabled
        case .readOnly:
            self = .readOnly
        }
    }
}

/// Interaction mode controlling whether the agent only plans or executes changes.
enum InteractionMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case `default`
    case plan

    var id: String { rawValue }
}

/// One selectable value inside a provider/model configuration option (e.g. `thought_level`).
struct ProviderOptionChoice: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var value: String
    var label: String
    var description: String?
    var isDefault: Bool

    init(
        id: String? = nil,
        value: String,
        label: String,
        description: String? = nil,
        isDefault: Bool = false
    ) {
        self.id = id ?? value
        self.value = value
        self.label = label
        self.description = description
        self.isDefault = isDefault
    }
}

/// Dynamic model/session configuration option exposed by a provider (e.g. reasoning effort, mode).
struct ProviderOptionDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var category: String?
    var label: String
    var choices: [ProviderOptionChoice]
    var currentValue: String?

    init(
        id: String,
        category: String? = nil,
        label: String,
        choices: [ProviderOptionChoice] = [],
        currentValue: String? = nil
    ) {
        self.id = id
        self.category = category
        self.label = label
        self.choices = choices
        self.currentValue = currentValue
    }
}

/// Chosen value for a provider option (`optionID` -> `value`).
struct ProviderOptionSelection: Codable, Equatable, Hashable, Sendable {
    var optionID: String
    var value: String

    init(optionID: String, value: String) {
        self.optionID = optionID
        self.value = value
    }
}

/// Selectable model advertised by a provider driver, along with its reasoning/config metadata.
struct ProviderModelDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var provider: T3ProviderKind
    var isDefault: Bool
    var supportedReasoningEfforts: [String]
    var defaultReasoningEffort: String?
    var options: [ProviderOptionDescriptor]
    var contextWindow: Int?

    init(
        id: String,
        name: String,
        provider: T3ProviderKind,
        isDefault: Bool = false,
        supportedReasoningEfforts: [String] = [],
        defaultReasoningEffort: String? = nil,
        options: [ProviderOptionDescriptor] = [],
        contextWindow: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.isDefault = isDefault
        self.supportedReasoningEfforts = supportedReasoningEfforts
        self.defaultReasoningEffort = defaultReasoningEffort
        self.options = options
        self.contextWindow = contextWindow
    }
}

/// Active model, reasoning effort, and provider-specific options selected for a thread or turn.
struct ModelSelection: Codable, Equatable, Hashable, Sendable {
    var provider: T3ProviderKind
    var instanceID: String?
    var modelID: String?
    var reasoningEffort: String?
    var options: [ProviderOptionSelection]

    init(
        provider: T3ProviderKind = .agy,
        instanceID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        options: [ProviderOptionSelection] = []
    ) {
        self.provider = provider
        self.instanceID = instanceID
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.options = options
    }
}

/// Availability, version, and authentication status of a local provider backend.
struct ProviderHealthStatus: Codable, Equatable, Hashable, Sendable {
    var provider: T3ProviderKind
    var instanceID: String?
    var isInstalled: Bool
    var isAuthenticated: Bool
    var version: String?
    var executablePath: String?
    var transportKind: ProviderTransportKind
    var activeAuthMethod: ProviderAuthMethod?
    var detail: String?
    var checkedAt: Date

    init(
        provider: T3ProviderKind,
        instanceID: String? = nil,
        isInstalled: Bool,
        isAuthenticated: Bool = false,
        version: String? = nil,
        executablePath: String? = nil,
        transportKind: ProviderTransportKind,
        activeAuthMethod: ProviderAuthMethod? = nil,
        detail: String? = nil,
        checkedAt: Date = Date()
    ) {
        self.provider = provider
        self.instanceID = instanceID
        self.isInstalled = isInstalled
        self.isAuthenticated = isAuthenticated
        self.version = version
        self.executablePath = executablePath
        self.transportKind = transportKind
        self.activeAuthMethod = activeAuthMethod
        self.detail = detail
        self.checkedAt = checkedAt
    }
}

/// Execution lifecycle state of a native provider subagent or swarm worker.
enum AgentSubagentStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case running
    case waiting
    case completed
    case failed
    case cancelled

    var isActive: Bool {
        switch self {
        case .pending, .running, .waiting:
            return true
        case .completed, .failed, .cancelled:
            return false
        }
    }

    var isTerminal: Bool { !isActive }
}

/// Persisted lineage and status metadata stored on `.subagent` child `AgentThreadRecord`s.
struct AgentSubagentMetadata: Codable, Equatable, Hashable, Sendable {
    var providerSubagentID: String
    var parentToolCallID: String?
    var childSessionID: String?
    var agentType: String?
    var role: String?
    var modelID: String?
    var status: AgentSubagentStatus
    var prompt: String?
    var resultText: String?
    var errorMessage: String?
    var startedAt: Date?
    var finishedAt: Date?

    init(
        providerSubagentID: String,
        parentToolCallID: String? = nil,
        childSessionID: String? = nil,
        agentType: String? = nil,
        role: String? = nil,
        modelID: String? = nil,
        status: AgentSubagentStatus = .running,
        prompt: String? = nil,
        resultText: String? = nil,
        errorMessage: String? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil
    ) {
        self.providerSubagentID = providerSubagentID
        self.parentToolCallID = parentToolCallID
        self.childSessionID = childSessionID
        self.agentType = agentType
        self.role = role
        self.modelID = modelID
        self.status = status
        self.prompt = prompt
        self.resultText = resultText
        self.errorMessage = errorMessage
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

/// Lifecycle update payload emitted by providers when a native subagent is created, updated, or settled.
struct SubagentUpdatePayload: Codable, Equatable, Hashable, Sendable {
    var subagentID: String
    var parentToolCallID: String?
    var childSessionID: String?
    var title: String?
    var role: String?
    var agentType: String?
    var modelID: String?
    var status: AgentSubagentStatus
    var prompt: String?
    var resultText: String?
    var errorMessage: String?
    var usage: MessageTraceUsage?
    var durationMs: Int?

    init(
        subagentID: String,
        parentToolCallID: String? = nil,
        childSessionID: String? = nil,
        title: String? = nil,
        role: String? = nil,
        agentType: String? = nil,
        modelID: String? = nil,
        status: AgentSubagentStatus = .running,
        prompt: String? = nil,
        resultText: String? = nil,
        errorMessage: String? = nil,
        usage: MessageTraceUsage? = nil,
        durationMs: Int? = nil
    ) {
        self.subagentID = subagentID
        self.parentToolCallID = parentToolCallID
        self.childSessionID = childSessionID
        self.title = title
        self.role = role
        self.agentType = agentType
        self.modelID = modelID
        self.status = status
        self.prompt = prompt
        self.resultText = resultText
        self.errorMessage = errorMessage
        self.usage = usage
        self.durationMs = durationMs
    }
}

/// Idempotent timeline snapshot read from a subagent's native on-disk transcript (e.g. Antigravity `transcript.jsonl`).
struct SubagentChildSnapshot: Codable, Equatable, Hashable, Sendable {
    var items: [AgentTurnItem]
    var assistantMarkdown: String
    var thinkingText: String
    var prompt: String?
    var modelID: String?
    var usage: MessageTraceUsage?
    var statusOverride: AgentSubagentStatus?
    var resultText: String?
    var errorMessage: String?
    var startedAt: Date?
    var finishedAt: Date?

    init(
        items: [AgentTurnItem] = [],
        assistantMarkdown: String = "",
        thinkingText: String = "",
        prompt: String? = nil,
        modelID: String? = nil,
        usage: MessageTraceUsage? = nil,
        statusOverride: AgentSubagentStatus? = nil,
        resultText: String? = nil,
        errorMessage: String? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil
    ) {
        self.items = items
        self.assistantMarkdown = assistantMarkdown
        self.thinkingText = thinkingText
        self.prompt = prompt
        self.modelID = modelID
        self.usage = usage
        self.statusOverride = statusOverride
        self.resultText = resultText
        self.errorMessage = errorMessage
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

/// Non-recursive stream/snapshot event targeting a child subagent thread.
enum SubagentChildEventPayload: Codable, Equatable, Hashable, Sendable {
    case sessionStarted(sessionID: String)
    case thinkingDelta(String)
    case thinkingFinished(durationSeconds: TimeInterval)
    case messageDelta(String)
    case toolCallStarted(id: String, title: String, kind: String?, input: String?, segmentKey: String?)
    case toolCallUpdated(id: String, title: String?, status: ToolCallStatus, input: String?, output: String?)
    case usageUpdated(MessageTraceUsage)
    case statusNote(String)
    case turnCompleted(stopReason: String?)
    case turnFailed(String)
    case snapshot(SubagentChildSnapshot)
}

/// One message posted on an Antigravity Swarm shared board (`board.jsonl`).
struct SwarmBoardMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    var seq: Int
    var agent: String
    var text: String
    var timestamp: Date?
    var kind: String?
    var channel: String?
    var requestID: String?
    var mentions: [String]
    var referencedSeqs: [Int]
    var inferredParentSeq: Int?
    var statusTag: String?

    var id: Int { seq }

    init(
        seq: Int,
        agent: String,
        text: String,
        timestamp: Date? = nil,
        kind: String? = nil,
        channel: String? = nil,
        requestID: String? = nil,
        mentions: [String] = [],
        referencedSeqs: [Int] = [],
        inferredParentSeq: Int? = nil,
        statusTag: String? = nil
    ) {
        self.seq = seq
        self.agent = agent
        self.text = text
        self.timestamp = timestamp
        self.kind = kind
        self.channel = channel
        self.requestID = requestID
        self.mentions = mentions
        self.referencedSeqs = referencedSeqs
        self.inferredParentSeq = inferredParentSeq
        self.statusTag = statusTag
    }
}

/// One member entry from an Antigravity Swarm roster (`members.json`).
struct SwarmMemberSnapshot: Identifiable, Codable, Equatable, Hashable, Sendable {
    var name: String
    var conversationID: String?
    var role: String
    var phase: String
    var desiredState: String
    var model: String?
    var wakeMode: String?
    var lastReadSeq: Int?
    var lastPostSeq: Int?
    var killed: Bool

    var id: String { name }

    init(
        name: String,
        conversationID: String? = nil,
        role: String = "worker",
        phase: String = "",
        desiredState: String = "",
        model: String? = nil,
        wakeMode: String? = nil,
        lastReadSeq: Int? = nil,
        lastPostSeq: Int? = nil,
        killed: Bool = false
    ) {
        self.name = name
        self.conversationID = conversationID
        self.role = role
        self.phase = phase
        self.desiredState = desiredState
        self.model = model
        self.wakeMode = wakeMode
        self.lastReadSeq = lastReadSeq
        self.lastPostSeq = lastPostSeq
        self.killed = killed
    }

    var isCoordinator: Bool {
        let normalizedRole = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedRole == "coordinator" {
            return true
        }
        var normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedName.hasPrefix("@") {
            normalizedName.removeFirst()
        }
        return normalizedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "coordinator"
    }

    var isKilledState: Bool {
        killed
            || phase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "KILLED"
            || desiredState.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "KILLED"
    }

    var isStoppedState: Bool {
        let normalizedPhase = phase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalizedDesired = desiredState.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalizedWake = wakeMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return normalizedPhase == "STOPPED"
            || normalizedDesired == "STOPPED"
            || normalizedWake == "stopped"
    }

    var isWaitingState: Bool {
        let normalizedWake = wakeMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return normalizedWake == "mentions"
            || normalizedWake == "anything"
            || normalizedWake == "waiting"
            || normalizedWake == "idle"
    }

    /// True only when this member is actively executing a turn (not killed, stopped, or waiting/parked on the board).
    var isActivelyWorking: Bool {
        guard !isKilledState, !isStoppedState, !isWaitingState else {
            return false
        }
        let normalizedWake = wakeMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if normalizedWake == "working" {
            return true
        }
        if normalizedWake.isEmpty {
            return phase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "RUNNING"
        }
        return false
    }

    /// Returns a settled copy for ended/recovered Swarm sessions, preserving `killed` members.
    func settledForEndedSession() -> SwarmMemberSnapshot {
        guard !isKilledState else { return self }
        var settled = self
        let phaseUpper = settled.phase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let desiredUpper = settled.desiredState.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if phaseUpper.isEmpty || phaseUpper == "RUNNING" {
            settled.phase = "STOPPED"
        }
        if desiredUpper.isEmpty || desiredUpper == "RUNNING" {
            settled.desiredState = "STOPPED"
        }
        settled.wakeMode = nil
        return settled
    }
}

/// Outcome-grouped topic thread declared in an Antigravity Swarm `plan.json`.
struct SwarmPlanThread: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var goal: String?
    var tasks: [String]

    init(id: String, title: String, goal: String? = nil, tasks: [String] = []) {
        self.id = id
        self.title = title
        self.goal = goal
        self.tasks = tasks
    }
}

/// Overview plan parsed from an Antigravity Swarm `plan.json`.
struct SwarmPlanSnapshot: Codable, Equatable, Hashable, Sendable {
    var goalTitle: String?
    var goalLine: String?
    var tasks: [String: String]
    var threads: [SwarmPlanThread]

    init(
        goalTitle: String? = nil,
        goalLine: String? = nil,
        tasks: [String: String] = [:],
        threads: [SwarmPlanThread] = []
    ) {
        self.goalTitle = goalTitle
        self.goalLine = goalLine
        self.tasks = tasks
        self.threads = threads
    }
}

/// Complete snapshot of an Antigravity Swarm session's shared board, roster, and plan.
struct SwarmBoardState: Codable, Equatable, Hashable, Sendable {
    var swarmID: String
    var title: String?
    var createdAt: Date?
    var plan: SwarmPlanSnapshot?
    var members: [SwarmMemberSnapshot]
    var messages: [SwarmBoardMessage]

    init(
        swarmID: String,
        title: String? = nil,
        createdAt: Date? = nil,
        plan: SwarmPlanSnapshot? = nil,
        members: [SwarmMemberSnapshot] = [],
        messages: [SwarmBoardMessage] = []
    ) {
        self.swarmID = swarmID
        self.title = title
        self.createdAt = createdAt
        self.plan = plan
        self.members = members
        self.messages = messages
    }

    /// True when at least one non-coordinator Swarm worker is actively executing a turn.
    var hasActiveWorkers: Bool {
        members.contains { !$0.isCoordinator && $0.isActivelyWorking }
    }

    /// True only when the host thread is actively running and at least one Swarm worker is actively working.
    func isRunning(in hostThread: AgentThreadRecord?) -> Bool {
        guard let hostThread, hostThread.isSwarmHostActive else { return false }
        return hasActiveWorkers
    }

    /// True when any non-killed member still retains in-flight/parked state (`RUNNING`/`working`/`mentions`) to settle.
    var needsFinalization: Bool {
        members.contains { $0.settledForEndedSession() != $0 }
    }

    /// Returns a copy whose non-killed members are transitioned to `STOPPED` when the host session has ended.
    func finalizedForEndedSession() -> SwarmBoardState {
        var copy = self
        copy.members = members.map { $0.settledForEndedSession() }
        return copy
    }
}

/// Incremental runtime events emitted by a `T3ProviderSession`.
enum ProviderStreamDelta: Codable, Equatable, Hashable, Sendable {
    case sessionStarted(sessionID: String, metadata: [String: String])
    case turnCursor(turnID: String?, assistantMessageID: String?)
    case thinkingDelta(String)
    case thinkingFinished(durationSeconds: TimeInterval)
    case messageDelta(String)
    case toolCallStarted(id: String, title: String, kind: String?, input: String?, segmentKey: String?)
    case toolCallUpdated(id: String, title: String?, status: ToolCallStatus, input: String?, output: String?)
    case permissionRequested(id: String, title: String, kind: String?, detail: String?, rawCommand: String?, targetPaths: [String])
    case userInputRequested(id: String, title: String?, questions: [UserInputQuestion])
    case usageUpdated(MessageTraceUsage)
    case slashCommandsUpdated([ProviderSlashCommandDescriptor])
    case taskStepsUpdated([AgentTaskStep])
    case subagentUpdated(SubagentUpdatePayload)
    case subagentChildEvent(subagentID: String, childSessionID: String?, event: SubagentChildEventPayload)
    case swarmBoardUpdated(SwarmBoardState)
    case statusNote(String)
    case turnCompleted(stopReason: String?)
    case turnFailed(String)

    /// Maps streamable deltas into their child subagent event counterpart, or `nil` for root-only control deltas.
    var subagentChildEvent: SubagentChildEventPayload? {
        switch self {
        case .thinkingDelta(let text): return .thinkingDelta(text)
        case .thinkingFinished(let dur): return .thinkingFinished(durationSeconds: dur)
        case .messageDelta(let text): return .messageDelta(text)
        case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
            return .toolCallStarted(id: id, title: title, kind: kind, input: input, segmentKey: segmentKey)
        case .toolCallUpdated(let id, let title, let status, let input, let output):
            return .toolCallUpdated(id: id, title: title, status: status, input: input, output: output)
        case .usageUpdated(let usage): return .usageUpdated(usage)
        case .statusNote(let note): return .statusNote(note)
        case .turnCompleted(let reason): return .turnCompleted(stopReason: reason)
        case .turnFailed(let err): return .turnFailed(err)
        default: return nil
        }
    }
}

/// Slash command or skill advertised by a provider runtime (e.g. ACP `available_commands_update`).
struct ProviderSlashCommandDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    enum Source: String, Codable, Hashable, Sendable {
        case providerCommand
        case skill
    }

    var name: String
    var description: String
    var inputHint: String?
    var source: Source

    var id: String { "\(source.rawValue):\(name.lowercased())" }

    init(
        name: String,
        description: String = "",
        inputHint: String? = nil,
        source: Source = .providerCommand
    ) {
        self.name = name
        self.description = description
        self.inputHint = inputHint
        self.source = source
    }
}

/// Long-lived, interactive provider session supporting streaming, steering, interrupt, and approval callbacks.
protocol T3ProviderSession: Sendable {
    var sessionID: String { get }
    var provider: T3ProviderKind { get }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws

    func steer(_ prompt: String) async throws
    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws
    func interrupt() async throws
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws
    func updateModelSelection(_ selection: ModelSelection) async throws
    func close() async
}

extension T3ProviderSession {
    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {
        try await steer(prompt)
    }
}

/// Declares a provider driver's native fork/rollback capabilities matching `t3code`'s `CommandPolicy` negotiation.
struct ProviderNativeCapabilities: Equatable, Hashable, Sendable {
    var supportsNativeFork: Bool
    var supportsNativeForkFromTurn: Bool
    var supportsNativeRollback: Bool
    var supportsForkWhileRunning: Bool

    static let none = ProviderNativeCapabilities(
        supportsNativeFork: false,
        supportsNativeForkFromTurn: false,
        supportsNativeRollback: false,
        supportsForkWhileRunning: false
    )
}

/// Outcome of a provider-native rollback attempt on an existing thread session.
enum ProviderNativeRollbackOutcome: Equatable, Sendable {
    /// Driver does not support native rollback; engine falls back to `PortableContextHandoff` on a fresh session.
    case unsupported
    /// Driver truncated or forked conversation state natively (optionally returning a replacement session ID).
    case succeeded(updatedSessionID: String?)
    /// Driver will resume natively at `resumeAtMessageID` on the next turn (e.g. Claude `--resume-session-at`).
    case deferredResumeAt(sessionID: String, resumeAtMessageID: String)
}

/// Provider driver responsible for health probing, model discovery, and spawning `T3ProviderSession`s.
protocol T3ProviderDriver: Sendable {
    var kind: T3ProviderKind { get }
    var transportKind: ProviderTransportKind { get }
    var nativeCapabilities: ProviderNativeCapabilities { get }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus
    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor]
    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession
    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession
    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor]

    /// Forks a provider-native conversation session at an optional turn boundary, or returns `nil` if unsupported.
    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)?

    /// Attempts a provider-native conversation rollback before `beforeTurnID` / `upToAssistantMessageID`.
    func rollbackSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sessionID: String,
        beforeTurnID: String?,
        upToAssistantMessageID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeRollbackOutcome
}

extension T3ProviderDriver {
    var nativeCapabilities: ProviderNativeCapabilities { .none }

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        []
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        resumeAtMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        nil
    }

    func rollbackSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sessionID: String,
        beforeTurnID: String?,
        upToAssistantMessageID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeRollbackOutcome {
        .unsupported
    }
}

// MARK: - Threads, Turns & Alma Conversation UX

/// Attachment or file/text context reference included with a user message.
struct ChatAttachment: Identifiable, Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case image
        case file
        case pastedText
        case repoPath
    }

    var id: UUID
    var kind: Kind
    var name: String
    var path: String?
    var mimeType: String?
    var byteSize: Int
    var inlineText: String?
    var startLine: Int?
    var endLine: Int?

    init(
        id: UUID = UUID(),
        kind: Kind,
        name: String,
        path: String? = nil,
        mimeType: String? = nil,
        byteSize: Int = 0,
        inlineText: String? = nil,
        startLine: Int? = nil,
        endLine: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.inlineText = inlineText
        self.startLine = startLine
        self.endLine = endLine
    }
}

/// Lifecycle state of an individual tool call card (aligned with Alma UI states).
enum ToolCallStatus: String, Codable, Hashable, Sendable {
    case inputStreaming = "input-streaming"
    case inputAvailable = "input-available"
    case outputAvailable = "output-available"
    case outputError = "output-error"
    case outputDenied = "output-denied"
    case permissionRequested = "permission-requested"
    case permissionDenied = "permission-denied"
    case approvalRequested = "approval-requested"
    case approvalResponded = "approval-responded"
    case cancelled

    var isTerminal: Bool {
        switch self {
        case .outputAvailable, .outputError, .outputDenied, .permissionDenied, .cancelled:
            return true
        case .inputStreaming, .inputAvailable, .permissionRequested, .approvalRequested, .approvalResponded:
            return false
        }
    }
}

/// Execution status of a structured task-progress step (Antigravity `update_steps` or ACP `plan`).
enum AgentTaskStepStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case inProgress = "in_progress"
    case done
    case skipped
    case failed

    init?(rawACPStatus: String?) {
        guard let raw = rawACPStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_"),
              !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "pending", "todo", "queued", "not_started":
            self = .pending
        case "in_progress", "inprogress", "running", "active", "working":
            self = .inProgress
        case "done", "completed", "complete", "finished", "success":
            self = .done
        case "skipped", "skip", "cancelled", "canceled":
            self = .skipped
        case "failed", "fail", "error":
            self = .failed
        default:
            return nil
        }
    }

    var isTerminal: Bool {
        switch self {
        case .done, .skipped, .failed: return true
        case .pending, .inProgress: return false
        }
    }
}

/// Priority level optionally supplied by ACP `plan` entries.
enum AgentTaskStepPriority: String, Codable, Equatable, Hashable, Sendable {
    case high
    case medium
    case low

    init?(rawValueInsensitive: String?) {
        guard let raw = rawValueInsensitive?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return nil
        }
        self.init(rawValue: raw)
    }
}

/// One structured step in a turn's live task-progress checklist.
struct AgentTaskStep: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var status: AgentTaskStepStatus
    var priority: AgentTaskStepPriority?

    init(
        id: String? = nil,
        title: String,
        status: AgentTaskStepStatus = .pending,
        priority: AgentTaskStepPriority? = nil
    ) {
        self.id = id ?? title
        self.title = title
        self.status = status
        self.priority = priority
    }
}

/// Structured elicitation question presented to the user (from ACP `ask_question` / `interaction_*`).
struct UserInputQuestion: Identifiable, Codable, Equatable, Hashable, Sendable {
    struct Option: Identifiable, Codable, Equatable, Hashable, Sendable {
        var id: String
        var label: String
        var description: String?

        init(id: String? = nil, label: String, description: String? = nil) {
            self.id = id ?? label
            self.label = label
            self.description = description
        }
    }

    var id: String
    var header: String?
    var question: String
    var isMultiSelect: Bool
    var isSecret: Bool
    var options: [Option]
    var allowCustomAnswer: Bool
    var isRequired: Bool
    var companionOtherFieldID: String?

    private enum CodingKeys: String, CodingKey {
        case id, header, question, isMultiSelect, isSecret, options, allowCustomAnswer, isRequired, companionOtherFieldID
    }

    init(
        id: String,
        header: String? = nil,
        question: String,
        isMultiSelect: Bool = false,
        isSecret: Bool = false,
        options: [Option] = [],
        allowCustomAnswer: Bool = true,
        isRequired: Bool = true,
        companionOtherFieldID: String? = nil
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.isMultiSelect = isMultiSelect
        self.isSecret = isSecret
        self.options = options
        self.allowCustomAnswer = allowCustomAnswer
        self.isRequired = isRequired
        self.companionOtherFieldID = companionOtherFieldID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        header = try container.decodeIfPresent(String.self, forKey: .header)
        question = try container.decode(String.self, forKey: .question)
        isMultiSelect = try container.decodeIfPresent(Bool.self, forKey: .isMultiSelect) ?? false
        isSecret = try container.decodeIfPresent(Bool.self, forKey: .isSecret) ?? false
        options = try container.decodeIfPresent([Option].self, forKey: .options) ?? []
        allowCustomAnswer = try container.decodeIfPresent(Bool.self, forKey: .allowCustomAnswer) ?? true
        isRequired = try container.decodeIfPresent(Bool.self, forKey: .isRequired) ?? true
        companionOtherFieldID = try container.decodeIfPresent(String.self, forKey: .companionOtherFieldID)
    }
}

/// Ordered timeline element rendered inside an assistant turn.
struct AgentTurnItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    enum Kind: Codable, Equatable, Hashable, Sendable {
        case thinking(text: String, isStreaming: Bool, durationSeconds: TimeInterval?)
        case toolCall(
            id: String,
            title: String,
            kind: String?,
            input: String?,
            output: String?,
            status: ToolCallStatus,
            segmentKey: String?,
            durationMs: Int?
        )
        case markdown(text: String)
        case userSteerMessage(
            text: String,
            fullPrompt: String?,
            attachments: [ChatAttachment],
            timestamp: Date
        )
        case statusNote(text: String, isError: Bool)
        case runtimeRequest(
            requestID: String,
            title: String,
            detail: String?,
            questions: [UserInputQuestion],
            resolution: RuntimeRequestResolution?
        )
        case subagent(
            id: String,
            title: String,
            role: String?,
            agentType: String?,
            modelID: String?,
            status: AgentSubagentStatus,
            prompt: String?,
            resultText: String?,
            errorMessage: String?,
            childThreadID: UUID?,
            childSessionID: String?,
            usage: MessageTraceUsage?,
            durationMs: Int?
        )
        case error(String)
    }

    var id: UUID
    var createdAt: Date
    var kind: Kind
    var composerContext: JSONValue?

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, kind, composerContext
    }

    init(id: UUID = UUID(), createdAt: Date = Date(), kind: Kind, composerContext: JSONValue? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.composerContext = composerContext
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        kind = try container.decode(Kind.self, forKey: .kind)
        composerContext = try container.decodeIfPresent(JSONValue.self, forKey: .composerContext)
    }
}

/// Token, cache hit, step, and latency metrics displayed in the message trace bar.
struct MessageTraceUsage: Codable, Equatable, Hashable, Sendable {
    var inputTokens: Int?
    var outputTokens: Int?
    var cachedInputTokens: Int?
    var cacheWriteInputTokens: Int?
    var reasoningTokens: Int?
    var totalTokens: Int?
    var contextWindowTokens: Int?
    var toolCallsCount: Int
    var stepsCount: Int
    var durationMs: Int?
    var stopReason: String?
    var firstTokenLatencyMs: Int?
    var usedContextTokens: Int?
    var inputIncludesCachedTokens: Bool?

    /// Resolves whether `inputTokens` already includes `cachedInputTokens` (OpenAI/Codex) vs excludes them (Anthropic/Claude/Antigravity).
    var resolvedInputIncludesCachedTokens: Bool {
        if let inputIncludesCachedTokens {
            return inputIncludesCachedTokens
        }
        guard let cached = cachedInputTokens, let input = inputTokens else {
            return false
        }
        if cached > input {
            return false
        }
        if (cacheWriteInputTokens ?? 0) > 0 {
            return false
        }
        if let total = totalTokens, let out = outputTokens {
            let inclusiveDiff = abs((input + out) - total)
            let disjointDiff = abs((input + cached + out) - total)
            if disjointDiff < inclusiveDiff {
                return false
            }
            if inclusiveDiff < disjointDiff {
                return true
            }
        }
        return false
    }

    /// Total prompt input tokens used as denominator when computing cache hit rate.
    var totalInputTokensForCacheRate: Int? {
        guard let cached = cachedInputTokens else { return nil }
        let rawInput = inputTokens ?? 0
        if resolvedInputIncludesCachedTokens {
            let total = max(rawInput, cached)
            return total > 0 ? total : nil
        }
        let total = rawInput + cached + (cacheWriteInputTokens ?? 0)
        return total > 0 ? total : nil
    }

    var cacheHitRate: Double? {
        guard let cached = cachedInputTokens,
              let totalInput = totalInputTokensForCacheRate,
              totalInput > 0 else {
            return nil
        }
        return min(1.0, max(0.0, Double(cached) / Double(totalInput)))
    }

    /// Best available count of tokens occupying the context window.
    var effectiveUsedContextTokens: Int? {
        if let usedContextTokens { return usedContextTokens }
        if let totalTokens { return totalTokens }
        if inputTokens != nil || cachedInputTokens != nil || outputTokens != nil {
            if resolvedInputIncludesCachedTokens {
                return max(inputTokens ?? 0, cachedInputTokens ?? 0) + (outputTokens ?? 0)
            }
            return (inputTokens ?? 0) + (cachedInputTokens ?? 0) + (outputTokens ?? 0)
        }
        return nil
    }

    /// Fraction of `contextWindowTokens` currently consumed (`0...1`), or `nil` when context window is unknown.
    var contextUsageFraction: Double? {
        guard let limit = contextWindowTokens, limit > 0 else { return nil }
        guard let used = effectiveUsedContextTokens else { return nil }
        return min(1.0, max(0.0, Double(used) / Double(limit)))
    }

    init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        cacheWriteInputTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        totalTokens: Int? = nil,
        contextWindowTokens: Int? = nil,
        toolCallsCount: Int = 0,
        stepsCount: Int = 0,
        durationMs: Int? = nil,
        stopReason: String? = nil,
        firstTokenLatencyMs: Int? = nil,
        usedContextTokens: Int? = nil,
        inputIncludesCachedTokens: Bool? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens
        self.reasoningTokens = reasoningTokens
        self.totalTokens = totalTokens
        self.contextWindowTokens = contextWindowTokens
        self.toolCallsCount = toolCallsCount
        self.stepsCount = stepsCount
        self.durationMs = durationMs
        self.stopReason = stopReason
        self.firstTokenLatencyMs = firstTokenLatencyMs
        self.usedContextTokens = usedContextTokens
        self.inputIncludesCachedTokens = inputIncludesCachedTokens
    }

    /// Merges non-nil usage fields from an incoming partial update without clobbering earlier metrics.
    func merging(
        _ incoming: MessageTraceUsage,
        fallbackToolCallsCount: Int? = nil,
        fallbackStopReason: String? = nil
    ) -> MessageTraceUsage {
        var merged = self
        if let v = incoming.inputTokens { merged.inputTokens = v }
        if let v = incoming.outputTokens { merged.outputTokens = v }
        if let v = incoming.cachedInputTokens { merged.cachedInputTokens = v }
        if let v = incoming.cacheWriteInputTokens { merged.cacheWriteInputTokens = v }
        if let v = incoming.reasoningTokens { merged.reasoningTokens = v }
        if let v = incoming.totalTokens { merged.totalTokens = v }
        if let v = incoming.contextWindowTokens { merged.contextWindowTokens = v }
        if let v = incoming.usedContextTokens { merged.usedContextTokens = v }
        if let v = incoming.inputIncludesCachedTokens { merged.inputIncludesCachedTokens = v }
        if let v = incoming.durationMs { merged.durationMs = v }
        if let v = incoming.firstTokenLatencyMs { merged.firstTokenLatencyMs = v }
        if incoming.toolCallsCount > 0 {
            merged.toolCallsCount = incoming.toolCallsCount
        } else if merged.toolCallsCount == 0, let fallbackToolCallsCount {
            merged.toolCallsCount = fallbackToolCallsCount
        }
        if incoming.stepsCount > 0 {
            merged.stepsCount = incoming.stepsCount
        }
        if let v = incoming.stopReason {
            merged.stopReason = v
        } else if merged.stopReason == nil {
            merged.stopReason = fallbackStopReason
        }
        return merged
    }
}

/// Git file diff summary captured for a single orchestration turn.
struct TurnChangedFile: Identifiable, Codable, Equatable, Hashable, Sendable {
    var path: String
    var oldPath: String?
    var statusCode: String // "A", "M", "D", "R"
    var additions: Int
    var deletions: Int
    var fromTreeOID: String?
    var toTreeOID: String?
    var isUntracked: Bool

    var id: String { "\(fromTreeOID ?? "head")->\(toTreeOID ?? "wt"):\(path)" }

    private enum CodingKeys: String, CodingKey {
        case path
        case oldPath
        case statusCode
        case additions
        case deletions
        case fromTreeOID
        case toTreeOID
        case isUntracked
    }

    init(
        path: String,
        oldPath: String? = nil,
        statusCode: String,
        additions: Int = 0,
        deletions: Int = 0,
        fromTreeOID: String? = nil,
        toTreeOID: String? = nil,
        isUntracked: Bool = false
    ) {
        self.path = path
        self.oldPath = oldPath
        self.statusCode = statusCode
        self.additions = additions
        self.deletions = deletions
        self.fromTreeOID = fromTreeOID
        self.toTreeOID = toTreeOID
        self.isUntracked = isUntracked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        oldPath = try container.decodeIfPresent(String.self, forKey: .oldPath)
        statusCode = try container.decode(String.self, forKey: .statusCode)
        additions = try container.decodeIfPresent(Int.self, forKey: .additions) ?? 0
        deletions = try container.decodeIfPresent(Int.self, forKey: .deletions) ?? 0
        fromTreeOID = try container.decodeIfPresent(String.self, forKey: .fromTreeOID)
        toTreeOID = try container.decodeIfPresent(String.self, forKey: .toTreeOID)
        isUntracked = try container.decodeIfPresent(Bool.self, forKey: .isUntracked) ?? false
    }

    /// Combines an earlier and a later turn's diff entry for the same `path`, preserving the earliest `fromTreeOID`
    /// and latest `toTreeOID` while accumulating line counts across turns.
    static func mergingSessionChange(previous: TurnChangedFile, next: TurnChangedFile) -> TurnChangedFile {
        let prevCode = previous.statusCode.uppercased()
        let nextCode = next.statusCode.uppercased()
        let resolvedOldPath = previous.oldPath ?? next.oldPath
        let mergedStatus: String = {
            if prevCode == "A" && nextCode == "M" { return "A" }
            if resolvedOldPath != nil && nextCode == "M" { return "R" }
            return next.statusCode
        }()
        let mergedUntracked = (next.isUntracked || (previous.isUntracked && mergedStatus.uppercased() == "A"))
            && nextCode != "D"
        return TurnChangedFile(
            path: next.path,
            oldPath: resolvedOldPath,
            statusCode: mergedStatus,
            additions: previous.additions + next.additions,
            deletions: previous.deletions + next.deletions,
            fromTreeOID: previous.fromTreeOID ?? next.fromTreeOID,
            toTreeOID: next.toTreeOID,
            isUntracked: mergedUntracked
        )
    }

    /// Aggregates ordered per-turn file records by `path`, preserving first-seen display order.
    static func mergeOrdered(_ files: [TurnChangedFile]) -> [TurnChangedFile] {
        var byPath: [String: TurnChangedFile] = [:]
        var orderedPaths: [String] = []
        for file in files {
            if let existing = byPath[file.path] {
                byPath[file.path] = mergingSessionChange(previous: existing, next: file)
            } else {
                orderedPaths.append(file.path)
                byPath[file.path] = file
            }
        }
        return orderedPaths.compactMap { byPath[$0] }
    }
}

/// Lifecycle state of an orchestration turn.
enum AgentTurnStatus: Codable, Equatable, Hashable, Sendable {
    case running
    case waitingApproval
    case completed
    case failed(String)
    case cancelled

    var isActive: Bool {
        switch self {
        case .running, .waitingApproval: return true
        case .completed, .failed, .cancelled: return false
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Classifies a mid-thread context/model handover divider rendered ahead of a user turn.
enum TurnHandoverKind: String, Codable, Equatable, Hashable, Sendable {
    /// Same underlying provider session continued, but model or reasoning effort changed.
    case modelSwitch
    /// Underlying provider session was newly created/rebuilt (not resumed from the previous session), even if the model stayed the same.
    case sessionRebuilt
    /// Underlying provider session was rebuilt AND provider/model/effort also changed.
    case providerAndModelSwitch
}

/// Structured handover metadata persisted on a turn when switching models or rebuilding the underlying session mid-thread.
struct TurnHandoverInfo: Codable, Equatable, Hashable, Sendable {
    var kind: TurnHandoverKind
    var fromProvider: T3ProviderKind?
    var fromModelID: String?
    var fromReasoningEffort: String?
    var toProvider: T3ProviderKind?
    var toModelID: String?
    var toReasoningEffort: String?
    /// Optional machine-readable reason when a new underlying session was created (e.g. `provider_switch`, `worktree_changed`, `fork`, `rollback`, `rewind`, `session_recreated`).
    var reason: String?

    static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Computes handover metadata between a previous turn and the current turn.
    /// Returns `nil` when there is no model/effort change and the underlying session continued without rebuild.
    static func resolve(
        previousModel: ModelSelection?,
        currentModel: ModelSelection?,
        sessionWasRecreated: Bool,
        rebuildReason: String? = nil
    ) -> TurnHandoverInfo? {
        let prevProvider = previousModel?.provider
        let currProvider = currentModel?.provider
        let prevModel = normalizedNonEmpty(previousModel?.modelID)
        let currModel = normalizedNonEmpty(currentModel?.modelID)
        let prevEffort = normalizedNonEmpty(previousModel?.reasoningEffort)
        let currEffort = normalizedNonEmpty(currentModel?.reasoningEffort)

        let providerChanged = prevProvider != nil && currProvider != nil && prevProvider != currProvider
        let prevInstance = previousModel.flatMap { ProviderRegistry.effectiveInstanceID($0.instanceID, for: $0.provider) }
        let currInstance = currentModel.flatMap { ProviderRegistry.effectiveInstanceID($0.instanceID, for: $0.provider) }
        let instanceChanged = previousModel != nil && currentModel != nil && prevInstance != currInstance
        let modelChanged = prevModel != currModel && (prevModel != nil || currModel != nil)
        let effortChanged = prevEffort != currEffort && (prevEffort != nil || currEffort != nil)
        let selectionChanged = providerChanged || instanceChanged || modelChanged || effortChanged

        let effectiveRecreated = sessionWasRecreated || providerChanged || instanceChanged
        guard effectiveRecreated || selectionChanged else { return nil }

        let kind: TurnHandoverKind
        if effectiveRecreated && selectionChanged {
            kind = .providerAndModelSwitch
        } else if effectiveRecreated {
            kind = .sessionRebuilt
        } else {
            kind = .modelSwitch
        }

        return TurnHandoverInfo(
            kind: kind,
            fromProvider: prevProvider,
            fromModelID: prevModel,
            fromReasoningEffort: prevEffort,
            toProvider: currProvider,
            toModelID: currModel,
            toReasoningEffort: currEffort,
            reason: effectiveRecreated ? (normalizedNonEmpty(rebuildReason) ?? (providerChanged ? "provider_switch" : "session_recreated")) : nil
        )
    }

    /// Fallback inference for legacy persisted turns that predate `TurnHandoverInfo`.
    static func inferHistoricalSwitch(previous: AgentTurnRecord?, current: AgentTurnRecord) -> TurnHandoverInfo? {
        guard let previous else { return nil }
        let prevSession = normalizedNonEmpty(previous.providerSessionID)
        let currSession = normalizedNonEmpty(current.providerSessionID)
        let sessionChanged = prevSession != nil && currSession != nil && prevSession != currSession
        return resolve(
            previousModel: previous.modelSelection,
            currentModel: current.modelSelection,
            sessionWasRecreated: sessionChanged,
            rebuildReason: sessionChanged ? "session_recreated" : nil
        )
    }
}

/// Persisted record of one user -> agent turn with timeline items, metrics, and rollback checkpoint.
struct AgentTurnRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var clientMessageID: String?
    var userMessage: String
    var fullPrompt: String?
    var attachments: [ChatAttachment]
    var composerContext: JSONValue?
    var interactionMode: InteractionMode
    var runtimeMode: RuntimeMode
    var modelSelection: ModelSelection?
    var providerSessionID: String?
    var handover: TurnHandoverInfo?
    var items: [AgentTurnItem]
    var assistantMarkdown: String
    var thinkingText: String
    var thinkingDurationSeconds: TimeInterval?
    var trace: MessageTraceUsage?
    var checkpointID: UUID?
    var status: AgentTurnStatus
    var startedAt: Date
    var finishedAt: Date?
    var changedFiles: [TurnChangedFile]
    var isAutoResumeContinuation: Bool
    var taskSteps: [AgentTaskStep]
    var providerTurnID: String?
    var providerAssistantMessageID: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case clientMessageID
        case userMessage
        case fullPrompt
        case attachments
        case composerContext
        case interactionMode
        case runtimeMode
        case modelSelection
        case providerSessionID
        case handover
        case items
        case assistantMarkdown
        case thinkingText
        case thinkingDurationSeconds
        case trace
        case checkpointID
        case status
        case startedAt
        case finishedAt
        case changedFiles
        case isAutoResumeContinuation
        case taskSteps
        case providerTurnID
        case providerAssistantMessageID
    }

    init(
        id: UUID = UUID(),
        clientMessageID: String? = nil,
        userMessage: String,
        fullPrompt: String? = nil,
        attachments: [ChatAttachment] = [],
        composerContext: JSONValue? = nil,
        interactionMode: InteractionMode = .default,
        runtimeMode: RuntimeMode = .approvalRequired,
        modelSelection: ModelSelection? = nil,
        providerSessionID: String? = nil,
        handover: TurnHandoverInfo? = nil,
        items: [AgentTurnItem] = [],
        assistantMarkdown: String = "",
        thinkingText: String = "",
        thinkingDurationSeconds: TimeInterval? = nil,
        trace: MessageTraceUsage? = nil,
        checkpointID: UUID? = nil,
        status: AgentTurnStatus = .running,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        changedFiles: [TurnChangedFile] = [],
        isAutoResumeContinuation: Bool = false,
        taskSteps: [AgentTaskStep] = [],
        providerTurnID: String? = nil,
        providerAssistantMessageID: String? = nil
    ) {
        self.id = id
        self.clientMessageID = clientMessageID
        self.userMessage = userMessage
        self.fullPrompt = fullPrompt
        self.attachments = attachments
        self.composerContext = composerContext
        self.interactionMode = interactionMode
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
        self.providerSessionID = providerSessionID
        self.handover = handover
        self.items = items
        self.assistantMarkdown = assistantMarkdown
        self.thinkingText = thinkingText
        self.thinkingDurationSeconds = thinkingDurationSeconds
        self.trace = trace
        self.checkpointID = checkpointID
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.changedFiles = changedFiles
        self.isAutoResumeContinuation = isAutoResumeContinuation
        self.taskSteps = taskSteps
        self.providerTurnID = providerTurnID
        self.providerAssistantMessageID = providerAssistantMessageID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        clientMessageID = try container.decodeIfPresent(String.self, forKey: .clientMessageID)
        userMessage = try container.decode(String.self, forKey: .userMessage)
        fullPrompt = try container.decodeIfPresent(String.self, forKey: .fullPrompt)
        attachments = try container.decodeIfPresent([ChatAttachment].self, forKey: .attachments) ?? []
        composerContext = try container.decodeIfPresent(JSONValue.self, forKey: .composerContext)
        interactionMode = try container.decodeIfPresent(InteractionMode.self, forKey: .interactionMode) ?? .default
        runtimeMode = try container.decodeIfPresent(RuntimeMode.self, forKey: .runtimeMode) ?? .approvalRequired
        modelSelection = try container.decodeIfPresent(ModelSelection.self, forKey: .modelSelection)
        providerSessionID = try container.decodeIfPresent(String.self, forKey: .providerSessionID)
        handover = try container.decodeIfPresent(TurnHandoverInfo.self, forKey: .handover)
        items = try container.decodeIfPresent([AgentTurnItem].self, forKey: .items) ?? []
        assistantMarkdown = try container.decodeIfPresent(String.self, forKey: .assistantMarkdown) ?? ""
        thinkingText = try container.decodeIfPresent(String.self, forKey: .thinkingText) ?? ""
        thinkingDurationSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .thinkingDurationSeconds)
        trace = try container.decodeIfPresent(MessageTraceUsage.self, forKey: .trace)
        checkpointID = try container.decodeIfPresent(UUID.self, forKey: .checkpointID)
        status = try container.decode(AgentTurnStatus.self, forKey: .status)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        changedFiles = try container.decodeIfPresent([TurnChangedFile].self, forKey: .changedFiles) ?? []
        isAutoResumeContinuation = try container.decodeIfPresent(Bool.self, forKey: .isAutoResumeContinuation) ?? false
        taskSteps = try container.decodeIfPresent([AgentTaskStep].self, forKey: .taskSteps) ?? []
        providerTurnID = try container.decodeIfPresent(String.self, forKey: .providerTurnID)
        providerAssistantMessageID = try container.decodeIfPresent(String.self, forKey: .providerAssistantMessageID)
    }
}

/// Pending follow-up message queued while a thread turn is active.
struct QueuedThreadMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var clientMessageID: String?
    var text: String
    var attachments: [ChatAttachment]
    var composerContext: JSONValue?
    var interactionMode: InteractionMode
    var modelSelection: ModelSelection?
    var createdAt: Date
    var isPinned: Bool

    private enum CodingKeys: String, CodingKey {
        case id, clientMessageID, text, attachments, composerContext, interactionMode, modelSelection, createdAt, isPinned
    }

    init(
        id: UUID = UUID(),
        clientMessageID: String? = nil,
        text: String,
        attachments: [ChatAttachment] = [],
        composerContext: JSONValue? = nil,
        interactionMode: InteractionMode = .default,
        modelSelection: ModelSelection? = nil,
        createdAt: Date = Date(),
        isPinned: Bool = false
    ) {
        self.id = id
        self.clientMessageID = clientMessageID
        self.text = text
        self.attachments = attachments
        self.composerContext = composerContext
        self.interactionMode = interactionMode
        self.modelSelection = modelSelection
        self.createdAt = createdAt
        self.isPinned = isPinned
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        clientMessageID = try container.decodeIfPresent(String.self, forKey: .clientMessageID)
        text = try container.decode(String.self, forKey: .text)
        attachments = try container.decodeIfPresent([ChatAttachment].self, forKey: .attachments) ?? []
        composerContext = try container.decodeIfPresent(JSONValue.self, forKey: .composerContext)
        interactionMode = try container.decodeIfPresent(InteractionMode.self, forKey: .interactionMode) ?? .default
        modelSelection = try container.decodeIfPresent(ModelSelection.self, forKey: .modelSelection)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }
}

/// Origin category of a persisted agent thread.
enum AgentThreadOrigin: String, Codable, Hashable, Sendable {
    case chat
    case review
    case grouping
    case scheduledTask
    case t3Connect
    case planWeave
    case sideChat
    case subagent

    /// True when the thread is scoped inside a parent thread rather than top-level project chat history.
    var isChildThread: Bool {
        self == .sideChat || self == .subagent
    }
}

/// Interactive input blocking state on an active thread turn (`questionmark.bubble.fill` / `hand.raised.fill`).
enum AgentThreadPendingInputKind: Equatable, Sendable {
    case question
    case approval
}

/// Explicit manual override for whether an agent thread is considered settled or active.
enum AgentThreadSettledOverride: String, Codable, Hashable, Sendable {
    case settled
    case active
}

/// Layout presentation mode for the Agent workspace relative to the diff viewer.
enum AgentWorkspaceLayoutMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case rightPane
    case replaceViewer
    case detachedWindow

    var id: String { rawValue }
}

/// Content width presets for Agent chat timeline and composer, modeled after t3code (`narrow` / `comfortable` / `full`).
enum AgentChatWidthMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case narrow
    case comfortable
    case full

    var id: String { rawValue }

    /// Maximum content column width in points, or `nil` for edge-to-edge / inset full width.
    var maxContentWidthPoints: Double? {
        switch self {
        case .narrow: return 880
        case .comfortable: return nil
        case .full: return nil
        }
    }

    /// Leading margin inside the thread/composer column.
    var leadingInsetPoints: Double {
        switch self {
        case .narrow: return 14
        case .comfortable: return 96
        case .full: return 32
        }
    }

    /// Trailing margin matched to `leadingInsetPoints` across timeline, queued strip, and composer so left/right gaps stay symmetrical while the minimap floats on top.
    var trailingInsetPoints: Double {
        switch self {
        case .narrow: return 14
        case .comfortable: return 96
        case .full: return 32
        }
    }

    /// Horizontal side margin alias preserved for legacy callers.
    var horizontalInsetPoints: Double {
        leadingInsetPoints
    }

    /// Scales side margins smoothly on narrower panes so timeline cards and composer bars always keep usable width.
    func resolvedHorizontalInsets(for availableWidth: Double) -> (leading: Double, trailing: Double) {
        let baseLeading = leadingInsetPoints
        let baseTrailing = trailingInsetPoints
        guard availableWidth > 1, availableWidth < 860 else {
            return (baseLeading, baseTrailing)
        }
        let ratio = max(0.0, min(1.0, (availableWidth - 420.0) / (860.0 - 420.0)))
        let floorInset = 14.0
        let scaledLeading = floorInset + max(0.0, baseLeading - floorInset) * ratio
        let scaledTrailing = floorInset + max(0.0, baseTrailing - floorInset) * ratio
        return (min(baseLeading, scaledLeading.rounded()), min(baseTrailing, scaledTrailing.rounded()))
    }
}

/// Encodes and extracts hidden injected persona/skill/side-chat context from dispatched user prompts.
enum AgentPromptContextEnvelope {
    static let startTag = "<!--DIFFCODE_CONTEXT-->"
    static let endTag = "<!--/DIFFCODE_CONTEXT-->"

    /// Wraps hidden `context` ahead of `userMessage` using marker tags stripped by `OrchestrationEngine`.
    static func wrap(context: String, userMessage: String) -> String {
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContext.isEmpty else { return userMessage }
        return "\(startTag)\n\(trimmedContext)\n\(endTag)\n\(userMessage)"
    }

    /// Splits an enveloped prompt into clean display `userMessage` and marker-free `fullPrompt` for provider execution.
    static func extract(from rawText: String, composerContext: JSONValue? = nil) -> (userMessage: String, fullPrompt: String?) {
        let context: String
        let userPart: String
        if rawText.hasPrefix(startTag),
           let afterStart = rawText.index(rawText.startIndex, offsetBy: startTag.count, limitedBy: rawText.endIndex),
           let endRange = rawText.range(of: endTag, range: afterStart..<rawText.endIndex) {
            context = String(rawText[afterStart..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var extractedUser = String(rawText[endRange.upperBound...])
            if extractedUser.hasPrefix("\r\n") {
                extractedUser.removeFirst(2)
            } else if extractedUser.hasPrefix("\n") || extractedUser.hasPrefix("\r") {
                extractedUser.removeFirst(1)
            }
            userPart = extractedUser
        } else {
            context = ""
            userPart = rawText
        }

        let sessionRefs = SessionReferenceCodec.extractReferences(from: userPart)
        let sessionContext = SessionReferenceCodec.agentPromptContext(for: sessionRefs)
        let combinedContext = [context, sessionContext]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n---\n\n")

        let sessionExpandedUser = sessionRefs.isEmpty ? userPart : SessionReferenceCodec.agentPromptUserText(from: userPart)
        let citationProjected = AssistantCitationCodec.projectCitationsForProvider(in: sessionExpandedUser)
        let t3ExpandedUser = T3ComposerContextCodec.projectForProvider(text: citationProjected.text, context: composerContext)
        let hasExpandedContext = !combinedContext.isEmpty || citationProjected.hasCitations || t3ExpandedUser != userPart
        guard hasExpandedContext else {
            return (userPart, nil)
        }
        if combinedContext.isEmpty {
            return (userPart, t3ExpandedUser)
        }
        let fullPrompt = t3ExpandedUser.isEmpty ? combinedContext : "\(combinedContext)\n\n---\n\n\(t3ExpandedUser)"
        return (userPart, fullPrompt)
    }
}

/// O(1) Copy-on-Write storage identity fast path for value-type arrays.
/// Returns `true` only when both arrays have the same count and back onto the exact same heap buffer
/// (or are both empty), avoiding megabyte-scale deep `Equatable` walks on unchanged snapshots.
@inline(__always)
func arraysShareIdenticalStorage<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    if lhs.isEmpty { return true }
    return lhs.withUnsafeBufferPointer { lb in
        rhs.withUnsafeBufferPointer { rb in
            lb.baseAddress == rb.baseAddress
        }
    }
}

/// Fast `AgentTurnRecord` equality check with O(1) COW storage short-circuiting on `items` / `changedFiles`.
func turnsEqualFast(_ lhs: AgentTurnRecord, _ rhs: AgentTurnRecord) -> Bool {
    guard lhs.id == rhs.id,
          lhs.status == rhs.status,
          lhs.items.count == rhs.items.count,
          lhs.changedFiles.count == rhs.changedFiles.count,
          lhs.userMessage.utf8.count == rhs.userMessage.utf8.count,
          lhs.assistantMarkdown.utf8.count == rhs.assistantMarkdown.utf8.count,
          lhs.thinkingText.utf8.count == rhs.thinkingText.utf8.count,
          lhs.finishedAt == rhs.finishedAt,
          lhs.startedAt == rhs.startedAt,
          lhs.checkpointID == rhs.checkpointID else {
        return false
    }
    if arraysShareIdenticalStorage(lhs.items, rhs.items),
       arraysShareIdenticalStorage(lhs.changedFiles, rhs.changedFiles),
       arraysShareIdenticalStorage(lhs.attachments, rhs.attachments),
       lhs.userMessage == rhs.userMessage,
       lhs.fullPrompt == rhs.fullPrompt,
       lhs.assistantMarkdown == rhs.assistantMarkdown,
       lhs.thinkingText == rhs.thinkingText,
       lhs.thinkingDurationSeconds == rhs.thinkingDurationSeconds,
       lhs.interactionMode == rhs.interactionMode,
       lhs.runtimeMode == rhs.runtimeMode,
       lhs.modelSelection == rhs.modelSelection,
       lhs.providerSessionID == rhs.providerSessionID,
       lhs.handover == rhs.handover,
       lhs.trace == rhs.trace,
       lhs.taskSteps == rhs.taskSteps {
        return true
    }
    return lhs == rhs
}

/// Fast `AgentThreadRecord` equality check with O(1) COW storage short-circuiting on `turns`.
func threadsEqualFast(_ lhs: AgentThreadRecord?, _ rhs: AgentThreadRecord?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil):
        return true
    case let (l?, r?):
        guard l.id == r.id,
              l.updatedAt == r.updatedAt,
              l.isRunning == r.isRunning,
              l.hasUnread == r.hasUnread,
              l.isPinned == r.isPinned,
              l.isArchived == r.isArchived,
              l.settledOverride == r.settledOverride,
              l.latestTurnStatus == r.latestTurnStatus,
              l.turns.count == r.turns.count,
              l.title == r.title else {
            return false
        }
        if arraysShareIdenticalStorage(l.turns, r.turns),
           l.queuedMessages == r.queuedMessages,
           l.questionDraftsByRequestID == r.questionDraftsByRequestID,
           l.swarmBoardState == r.swarmBoardState,
           l.modelSelection == r.modelSelection,
           l.interactionMode == r.interactionMode,
           l.runtimeMode == r.runtimeMode,
           l.worktreePath == r.worktreePath,
           l.repoRootPath == r.repoRootPath,
           l.projectID == r.projectID,
           l.personaID == r.personaID,
           l.providerSessionID == r.providerSessionID {
            return true
        }
        return l == r
    default:
        return false
    }
}

/// Persistent thread aggregate combining provider session state, turns, queue, and DiffCode project/worktree links.
struct AgentThreadRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var title: String
    var origin: AgentThreadOrigin
    var projectID: UUID?
    var repoRootPath: String?
    var worktreePath: String?
    var branch: String?
    var providerSessionID: String?
    var providerInstanceID: String?
    var modelSelection: ModelSelection
    var runtimeMode: RuntimeMode
    var interactionMode: InteractionMode
    var turns: [AgentTurnRecord]
    var queuedMessages: [QueuedThreadMessage]
    var isPinned: Bool
    var isArchived: Bool
    var hasUnread: Bool
    var isRunning: Bool
    var latestTurnStatus: AgentTurnStatus?
    var createdAt: Date
    var updatedAt: Date
    var scheduledTaskID: UUID?
    var settledOverride: AgentThreadSettledOverride?
    var settledAt: Date?
    var unsettledAt: Date?
    var parentThreadID: UUID?
    var sideChatSourceQuote: String?
    var subagentMetadata: AgentSubagentMetadata?
    var personaID: String?
    var hasCustomTitle: Bool
    var titleNeedsRefinement: Bool
    var questionDraftsByRequestID: [String: RuntimeRequestDraft]
    /// Non-nil when the underlying provider session was explicitly cleared and the next turn will create a fresh session.
    var pendingSessionRebuildReason: String?
    /// Number of parent turns already inherited when a `.sideChat` thread forked (used to slice post-fork parent delta).
    var sideChatForkBoundaryTurnCount: Int?
    /// Whether this `.sideChat` thread already succeeded in native session forking (`true`) or needs portable history (`false`/`nil`).
    var sideChatUsedNativeFork: Bool?
    /// Provider-native assistant message UUID to pass to `--resume-session-at` on the next turn after a Claude rollback.
    var pendingNativeRollbackAssistantMessageID: String?
    /// Latest Antigravity Swarm board state captured for this parent thread.
    var swarmBoardState: SwarmBoardState?

    var isChildThread: Bool { origin.isChildThread }

    /// True while this thread itself has an active in-flight turn capable of hosting live Swarm workers.
    var isSwarmHostActive: Bool {
        guard isRunning, !isArchived else { return false }
        if let lastTurn = turns.last {
            return lastTurn.status.isActive
        }
        return true
    }

    /// Structured task-progress steps from the latest turn in this thread (automatically reset when a new turn begins).
    var currentTurnTaskSteps: [AgentTaskStep] {
        turns.last?.taskSteps ?? []
    }

    /// Deduplicated subagent summary item across all turns in this thread (preserving first-seen order).
    struct SubagentEntry: Identifiable, Equatable, Hashable, Sendable {
        var id: String
        var title: String
        var role: String?
        var agentType: String?
        var modelID: String?
        var status: AgentSubagentStatus
        var prompt: String?
        var resultText: String?
        var errorMessage: String?
        var childThreadID: UUID?
        var childSessionID: String?
        var usage: MessageTraceUsage?
        var durationMs: Int?
        var turnID: UUID
    }

    private final class SubagentEntriesCache: @unchecked Sendable {
        static let shared = SubagentEntriesCache()
        private let lock = NSLock()
        private var entriesByThreadID: [UUID: (turns: [AgentTurnRecord], entries: [SubagentEntry])] = [:]
        private var order: [UUID] = []
        private let maxEntries = 256

        private static func turnsMatchForSubagents(_ lhs: [AgentTurnRecord], _ rhs: [AgentTurnRecord]) -> Bool {
            if arraysShareIdenticalStorage(lhs, rhs) { return true }
            guard lhs.count == rhs.count else { return false }
            for idx in lhs.indices {
                let l = lhs[idx]
                let r = rhs[idx]
                guard l.id == r.id, l.items.count == r.items.count else { return false }
                if arraysShareIdenticalStorage(l.items, r.items) { continue }
                for iIdx in l.items.indices {
                    let li = l.items[iIdx]
                    let ri = r.items[iIdx]
                    guard li.id == ri.id else { return false }
                    if case .subagent = li.kind {
                        if li.kind != ri.kind { return false }
                    } else if case .subagent = ri.kind {
                        return false
                    }
                }
            }
            return true
        }

        func get(threadID: UUID, turns: [AgentTurnRecord]) -> [SubagentEntry]? {
            lock.lock()
            defer { lock.unlock() }
            guard let cached = entriesByThreadID[threadID],
                  Self.turnsMatchForSubagents(cached.turns, turns) else {
                return nil
            }
            return cached.entries
        }

        func set(_ result: [SubagentEntry], threadID: UUID, turns: [AgentTurnRecord]) {
            lock.lock()
            defer { lock.unlock() }
            if entriesByThreadID[threadID] == nil {
                if order.count >= maxEntries {
                    let oldest = order.removeFirst()
                    entriesByThreadID.removeValue(forKey: oldest)
                }
                order.append(threadID)
            }
            entriesByThreadID[threadID] = (turns, result)
        }
    }

    var subagentEntries: [SubagentEntry] {
        guard !turns.isEmpty else { return [] }
        if let cached = SubagentEntriesCache.shared.get(threadID: id, turns: turns) {
            return cached
        }
        var orderedIDs: [String] = []
        var byID: [String: SubagentEntry] = [:]
        for turn in turns {
            for item in turn.items {
                if case let .subagent(
                    id, title, role, agentType, modelID, status, prompt, resultText, errorMessage,
                    childThreadID, childSessionID, usage, durationMs
                ) = item.kind {
                    if byID[id] == nil {
                        orderedIDs.append(id)
                    }
                    byID[id] = SubagentEntry(
                        id: id,
                        title: title,
                        role: role,
                        agentType: agentType,
                        modelID: modelID,
                        status: status,
                        prompt: prompt,
                        resultText: resultText,
                        errorMessage: errorMessage,
                        childThreadID: childThreadID,
                        childSessionID: childSessionID,
                        usage: usage,
                        durationMs: durationMs,
                        turnID: turn.id
                    )
                }
            }
        }
        let result = orderedIDs.compactMap { byID[$0] }
        SubagentEntriesCache.shared.set(result, threadID: id, turns: turns)
        return result
    }

    var isSettled: Bool {
        if isRunning || hasUnread || latestTurnStatus == .waitingApproval || !queuedMessages.isEmpty {
            return false
        }
        return settledOverride == .settled
    }

    var activePendingInteractiveQuestion: (requestID: String, title: String, detail: String?, questions: [UserInputQuestion])? {
        for turn in turns.reversed() where turn.status.isActive {
            for item in turn.items.reversed() {
                if case let .runtimeRequest(reqID, title, detail, questions, resolution) = item.kind,
                   resolution == nil,
                   !questions.isEmpty {
                    return (reqID, title, detail, questions)
                }
            }
        }
        return nil
    }

    /// Distinguishes an active turn blocked on user answers or approvals from actively streaming work.
    var pendingInputKind: AgentThreadPendingInputKind? {
        for turn in turns.reversed() where turn.status.isActive {
            for item in turn.items.reversed() {
                if case let .runtimeRequest(_, _, _, questions, resolution) = item.kind,
                   resolution == nil {
                    return questions.isEmpty ? .approval : .question
                }
            }
        }
        if latestTurnStatus == .waitingApproval || turns.last?.status == .waitingApproval {
            return .approval
        }
        return nil
    }

    var latestContextUsage: (used: Int, limit: Int, fraction: Double)? {
        for turn in turns.reversed() {
            guard let trace = turn.trace,
                  let limit = trace.contextWindowTokens,
                  limit > 0,
                  let used = trace.effectiveUsedContextTokens,
                  let fraction = trace.contextUsageFraction else {
                continue
            }
            return (used: used, limit: limit, fraction: fraction)
        }
        return nil
    }

    static func isPlaceholderTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        switch trimmed.lowercased() {
        case "new thread", "new agent thread", "新建会话", "新建 agent 会话", "side chat", "subagent":
            return true
        default:
            return false
        }
    }

    /// Resolves an immediate display title for a `.subagent` thread and indicates whether AI/heuristic refinement should still run.
    static func resolvedSubagentFallbackTitle(
        title: String?,
        role: String?,
        prompt: String?,
        agentType: String?,
        ordinal: Int = 1
    ) -> (title: String, needsRefinement: Bool) {
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanRole = role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanType = agentType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !cleanTitle.isEmpty, !isPlaceholderTitle(cleanTitle) {
            let singleLine = cleanTitle.replacingOccurrences(of: "\n", with: " ")
            let clipped = singleLine.count > 60 ? String(singleLine.prefix(57)) + "..." : singleLine
            return (clipped, false)
        }
        if !cleanRole.isEmpty, cleanRole.lowercased() != "subagent" {
            let singleLine = cleanRole.replacingOccurrences(of: "\n", with: " ")
            let clipped = singleLine.count > 60 ? String(singleLine.prefix(57)) + "..." : singleLine
            // Keep explicit short role visible right away, while allowing prompt-based refinement if prompt is richer.
            return (clipped, !cleanPrompt.isEmpty)
        }
        if !cleanPrompt.isEmpty {
            let singleLine = cleanPrompt
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !singleLine.isEmpty {
                let clipped = singleLine.count > 44 ? String(singleLine.prefix(41)) + "..." : singleLine
                return (clipped, true)
            }
        }
        if !cleanType.isEmpty {
            return ("Subagent (\(cleanType)) #\(max(1, ordinal))", true)
        }
        return ("Subagent #\(max(1, ordinal))", true)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case origin
        case projectID
        case repoRootPath
        case worktreePath
        case branch
        case providerSessionID
        case providerInstanceID
        case modelSelection
        case runtimeMode
        case interactionMode
        case turns
        case queuedMessages
        case isPinned
        case isArchived
        case hasUnread
        case isRunning
        case latestTurnStatus
        case createdAt
        case updatedAt
        case scheduledTaskID
        case settledOverride
        case settledAt
        case unsettledAt
        case parentThreadID
        case sideChatSourceQuote
        case subagentMetadata
        case personaID
        case hasCustomTitle
        case titleNeedsRefinement
        case questionDraftsByRequestID
        case pendingSessionRebuildReason
        case sideChatForkBoundaryTurnCount
        case sideChatUsedNativeFork
        case pendingNativeRollbackAssistantMessageID
        case swarmBoardState
    }

    init(
        id: UUID = UUID(),
        title: String,
        origin: AgentThreadOrigin = .chat,
        projectID: UUID? = nil,
        repoRootPath: String? = nil,
        worktreePath: String? = nil,
        branch: String? = nil,
        providerSessionID: String? = nil,
        providerInstanceID: String? = nil,
        modelSelection: ModelSelection = ModelSelection(),
        runtimeMode: RuntimeMode = .approvalRequired,
        interactionMode: InteractionMode = .default,
        turns: [AgentTurnRecord] = [],
        queuedMessages: [QueuedThreadMessage] = [],
        isPinned: Bool = false,
        isArchived: Bool = false,
        hasUnread: Bool = false,
        isRunning: Bool = false,
        latestTurnStatus: AgentTurnStatus? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        scheduledTaskID: UUID? = nil,
        settledOverride: AgentThreadSettledOverride? = nil,
        settledAt: Date? = nil,
        unsettledAt: Date? = nil,
        parentThreadID: UUID? = nil,
        sideChatSourceQuote: String? = nil,
        subagentMetadata: AgentSubagentMetadata? = nil,
        personaID: String? = nil,
        hasCustomTitle: Bool = false,
        titleNeedsRefinement: Bool = false,
        questionDraftsByRequestID: [String: RuntimeRequestDraft] = [:],
        pendingSessionRebuildReason: String? = nil,
        sideChatForkBoundaryTurnCount: Int? = nil,
        sideChatUsedNativeFork: Bool? = nil,
        pendingNativeRollbackAssistantMessageID: String? = nil,
        swarmBoardState: SwarmBoardState? = nil
    ) {
        self.id = id
        self.title = title
        self.origin = origin
        self.projectID = projectID
        self.repoRootPath = repoRootPath
        self.worktreePath = worktreePath
        self.branch = branch
        self.providerSessionID = providerSessionID
        self.providerInstanceID = providerInstanceID
        self.modelSelection = modelSelection
        self.runtimeMode = runtimeMode
        self.interactionMode = interactionMode
        self.turns = turns
        self.queuedMessages = queuedMessages
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.hasUnread = hasUnread
        self.isRunning = isRunning
        self.latestTurnStatus = latestTurnStatus
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.scheduledTaskID = scheduledTaskID
        self.settledOverride = settledOverride
        self.settledAt = settledAt
        self.unsettledAt = unsettledAt
        self.parentThreadID = parentThreadID
        self.sideChatSourceQuote = sideChatSourceQuote
        self.subagentMetadata = subagentMetadata
        self.personaID = personaID
        self.hasCustomTitle = hasCustomTitle
        self.titleNeedsRefinement = titleNeedsRefinement
        self.questionDraftsByRequestID = questionDraftsByRequestID
        self.pendingSessionRebuildReason = pendingSessionRebuildReason
        self.sideChatForkBoundaryTurnCount = sideChatForkBoundaryTurnCount
        self.sideChatUsedNativeFork = sideChatUsedNativeFork
        self.pendingNativeRollbackAssistantMessageID = pendingNativeRollbackAssistantMessageID
        self.swarmBoardState = swarmBoardState
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        origin = try container.decodeIfPresent(AgentThreadOrigin.self, forKey: .origin) ?? .chat
        projectID = try container.decodeIfPresent(UUID.self, forKey: .projectID)
        repoRootPath = try container.decodeIfPresent(String.self, forKey: .repoRootPath)
        worktreePath = try container.decodeIfPresent(String.self, forKey: .worktreePath)
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        providerSessionID = try container.decodeIfPresent(String.self, forKey: .providerSessionID)
        providerInstanceID = try container.decodeIfPresent(String.self, forKey: .providerInstanceID)
        modelSelection = try container.decodeIfPresent(ModelSelection.self, forKey: .modelSelection) ?? ModelSelection()
        runtimeMode = try container.decodeIfPresent(RuntimeMode.self, forKey: .runtimeMode) ?? .approvalRequired
        interactionMode = try container.decodeIfPresent(InteractionMode.self, forKey: .interactionMode) ?? .default
        turns = try container.decodeIfPresent([AgentTurnRecord].self, forKey: .turns) ?? []
        queuedMessages = try container.decodeIfPresent([QueuedThreadMessage].self, forKey: .queuedMessages) ?? []
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        hasUnread = try container.decodeIfPresent(Bool.self, forKey: .hasUnread) ?? false
        isRunning = try container.decodeIfPresent(Bool.self, forKey: .isRunning) ?? false
        latestTurnStatus = try container.decodeIfPresent(AgentTurnStatus.self, forKey: .latestTurnStatus)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        scheduledTaskID = try container.decodeIfPresent(UUID.self, forKey: .scheduledTaskID)
        settledOverride = try container.decodeIfPresent(AgentThreadSettledOverride.self, forKey: .settledOverride)
        settledAt = try container.decodeIfPresent(Date.self, forKey: .settledAt)
        unsettledAt = try container.decodeIfPresent(Date.self, forKey: .unsettledAt)
        parentThreadID = try container.decodeIfPresent(UUID.self, forKey: .parentThreadID)
        sideChatSourceQuote = try container.decodeIfPresent(String.self, forKey: .sideChatSourceQuote)
        subagentMetadata = try container.decodeIfPresent(AgentSubagentMetadata.self, forKey: .subagentMetadata)
        personaID = try container.decodeIfPresent(String.self, forKey: .personaID)
        hasCustomTitle = try container.decodeIfPresent(Bool.self, forKey: .hasCustomTitle) ?? false
        titleNeedsRefinement = try container.decodeIfPresent(Bool.self, forKey: .titleNeedsRefinement) ?? false
        questionDraftsByRequestID = try container.decodeIfPresent([String: RuntimeRequestDraft].self, forKey: .questionDraftsByRequestID) ?? [:]
        pendingSessionRebuildReason = try container.decodeIfPresent(String.self, forKey: .pendingSessionRebuildReason)
        sideChatForkBoundaryTurnCount = try container.decodeIfPresent(Int.self, forKey: .sideChatForkBoundaryTurnCount)
        sideChatUsedNativeFork = try container.decodeIfPresent(Bool.self, forKey: .sideChatUsedNativeFork)
        pendingNativeRollbackAssistantMessageID = try container.decodeIfPresent(String.self, forKey: .pendingNativeRollbackAssistantMessageID)
        swarmBoardState = try container.decodeIfPresent(SwarmBoardState.self, forKey: .swarmBoardState)
    }
}

/// Persisted in-progress user selections and custom text for an unresolved interactive question prompt.
struct RuntimeRequestDraft: Codable, Equatable, Hashable, Sendable {
    var selectedOptions: [String: [String]]
    var freeTextAnswers: [String: String]
    var activeCustomOtherIDs: [String]
    var currentQuestionIndex: Int

    init(
        selectedOptions: [String: [String]] = [:],
        freeTextAnswers: [String: String] = [:],
        activeCustomOtherIDs: [String] = [],
        currentQuestionIndex: Int = 0
    ) {
        self.selectedOptions = selectedOptions
        self.freeTextAnswers = freeTextAnswers
        self.activeCustomOtherIDs = activeCustomOtherIDs
        self.currentQuestionIndex = max(0, currentQuestionIndex)
    }

    var isEmpty: Bool {
        let hasSelections = selectedOptions.values.contains { !$0.isEmpty }
        let hasText = freeTextAnswers.values.contains { !$0.isEmpty }
        return !hasSelections && !hasText && activeCustomOtherIDs.isEmpty && currentQuestionIndex == 0
    }
}

/// User or mobile client decision for a pending permission or structured input request.
enum RuntimeRequestDecision: String, Codable, Hashable, Sendable {
    case allowOnce
    case allowAlways
    case denyOnce
    case denyAlways
    case submitAnswers
    case cancel
}

/// Resolution payload recorded when a permission/question prompt is answered.
struct RuntimeRequestResolution: Codable, Equatable, Hashable, Sendable {
    var decision: RuntimeRequestDecision
    var answers: [String: [String]]
    var resolvedByClientID: String?
    var resolvedAt: Date

    init(
        decision: RuntimeRequestDecision,
        answers: [String: [String]] = [:],
        resolvedByClientID: String? = nil,
        resolvedAt: Date = Date()
    ) {
        self.decision = decision
        self.answers = answers
        self.resolvedByClientID = resolvedByClientID
        self.resolvedAt = resolvedAt
    }
}

/// Strategy when dispatching a user message to a thread that may already have an active turn.
enum MessageDispatchMode: String, Codable, Hashable, Sendable {
    case startImmediately
    case steerActive
    case restartActive
    case queueAfterActive
}

/// Persisted composer mid-turn send toggle (`Steer` vs `Queue`).
enum ActiveTurnSendPreference: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case steer
    case queue

    var id: String { rawValue }

    var dispatchMode: MessageDispatchMode {
        switch self {
        case .steer: return .steerActive
        case .queue: return .queueAfterActive
        }
    }
}

/// Visual icon badge family for provider quota windows (for icon-only Gemini/Claude tags).
enum ProviderQuotaIconBrand: String, Codable, Hashable, Sendable {
    case gemini
    case claude
    case openai
    case grok
    case opencode
    case custom
}

/// Normalized quota or balance metric fetched for a provider instance.
struct ProviderQuotaItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var shortLabel: String?
    var brandIcon: ProviderQuotaIconBrand?
    var remainingPercent: Double?
    var usedPercent: Double?
    var valueText: String?
    var resetAt: Date?
    var detail: String?

    var effectiveRemainingPercent: Double? {
        if let remainingPercent, remainingPercent.isFinite {
            return min(100, max(0, remainingPercent))
        }
        if let usedPercent, usedPercent.isFinite {
            return min(100, max(0, 100 - usedPercent))
        }
        return nil
    }
}

/// Snapshot of a provider instance's fetched quota limits or custom script metrics.
struct ProviderQuotaSnapshot: Equatable, Sendable {
    var instanceID: String
    var provider: T3ProviderKind
    var items: [ProviderQuotaItem]
    var fetchedAt: Date
    var sourceDescription: String?
    var errorMessage: String?

    init(
        instanceID: String,
        provider: T3ProviderKind,
        items: [ProviderQuotaItem],
        fetchedAt: Date = Date(),
        sourceDescription: String? = nil,
        errorMessage: String? = nil
    ) {
        self.instanceID = instanceID
        self.provider = provider
        self.items = items
        self.fetchedAt = fetchedAt
        self.sourceDescription = sourceDescription
        self.errorMessage = errorMessage
    }
}

/// Unified command envelope shared between DiffCode desktop UI, Scheduler, and `t3-connect` RPC.
enum OrchestrationCommand: Codable, Equatable, Sendable {
    case createThread(
        id: UUID?,
        title: String?,
        origin: AgentThreadOrigin,
        projectID: UUID?,
        repoRootPath: String?,
        worktreePath: String?,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode
    )
    case forkThread(sourceThreadID: UUID, upToTurnID: UUID?, newWorktreePath: String?)
    case archiveThread(threadID: UUID, archived: Bool)
    case pinThread(threadID: UUID, pinned: Bool)
    case renameThread(threadID: UUID, title: String, isManual: Bool)
    case deleteThread(threadID: UUID)
    case settleThread(threadID: UUID)
    case setThreadSettled(threadID: UUID, settled: Bool)
    case setThreadPersona(threadID: UUID, personaID: String?)
    case setThreadWorktree(threadID: UUID, projectID: UUID?, repoRootPath: String?, worktreePath: String?)
    case updateThreadMetadata(
        threadID: UUID,
        title: String?,
        updateBranch: Bool,
        branch: String?,
        updateWorktreePath: Bool,
        worktreePath: String?
    )
    case switchProvider(threadID: UUID, modelSelection: ModelSelection)
    case dispatchMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        clientMessageID: String? = nil,
        composerContext: JSONValue? = nil,
        modelSelection: ModelSelection? = nil
    )
    case interruptRun(threadID: UUID, clearQueue: Bool)
    case stopThread(threadID: UUID)
    case editQueuedMessage(threadID: UUID, messageID: UUID, text: String)
    case reorderQueuedMessage(threadID: UUID, messageID: UUID, toIndex: Int)
    case removeQueuedMessage(threadID: UUID, messageID: UUID)
    case setRuntimeMode(threadID: UUID, runtimeMode: RuntimeMode)
    case setInteractionMode(threadID: UUID, interactionMode: InteractionMode)
    case setModelSelection(threadID: UUID, modelSelection: ModelSelection)
    case resolveRuntimeRequest(threadID: UUID, requestID: String, resolution: RuntimeRequestResolution)
    case rollbackCheckpoint(threadID: UUID, turnID: UUID, filesOnly: Bool)
    case rewindThread(threadID: UUID, upToTurnID: UUID)
}

/// Streaming domain events broadcast to desktop UI and `t3-connect` WebSocket subscribers.
enum OrchestrationEvent: Codable, Equatable, Sendable {
    case threadSnapshot(AgentThreadRecord)
    case threadCreated(AgentThreadRecord)
    case threadUpdated(AgentThreadRecord)
    case threadDeleted(threadID: UUID)
    case turnStarted(threadID: UUID, turn: AgentTurnRecord)
    case turnDelta(threadID: UUID, turnID: UUID, delta: ProviderStreamDelta)
    case turnFinished(threadID: UUID, turn: AgentTurnRecord)
    case runtimeRequestOpened(
        threadID: UUID,
        turnID: UUID,
        requestID: String,
        title: String,
        detail: String?,
        questions: [UserInputQuestion]
    )
    case runtimeRequestResolved(threadID: UUID, requestID: String, resolution: RuntimeRequestResolution)
    case checkpointRestored(threadID: UUID, turnID: UUID, filesOnly: Bool)
}

/// Engine interface decoupling UI/Connect/Scheduler from orchestration internals.
protocol OrchestrationServiceProtocol: Sendable {
    func listThreads(includeArchived: Bool) async -> [AgentThreadRecord]
    func thread(id: UUID) async -> AgentThreadRecord?
    @discardableResult
    func execute(_ command: OrchestrationCommand) async throws -> AgentThreadRecord?
    func eventStream(for threadID: UUID?) async -> AsyncStream<OrchestrationEvent>
    func activeRunThreadIDs() async -> Set<UUID>?
}

extension OrchestrationServiceProtocol {
    func activeRunThreadIDs() async -> Set<UUID>? { nil }
}

// MARK: - Scheduling, Device Capabilities, Skills & Connect

/// Trigger kind for local scheduled agent tasks.
enum ScheduleKind: String, CaseIterable, Codable, Hashable, Sendable {
    case interval
    case fixedTime
    case once
    case cron
}

/// Thread targeting behavior when a scheduled task fires.
enum ScheduleThreadMode: String, CaseIterable, Codable, Hashable, Sendable {
    case newThread
    case continueThread
    case freshSession
}

/// Persisted local scheduled task or heartbeat rule.
struct ScheduledTaskRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var isEnabled: Bool
    var kind: ScheduleKind
    var intervalSeconds: Int?
    var fixedTimeHHMM: String?
    var weekdayMask: Int?
    var onceAt: Date?
    var cronExpression: String?
    var timeZoneIdentifier: String?
    var threadMode: ScheduleThreadMode
    var targetThreadID: UUID?
    var repoRootPath: String?
    var prompt: String
    var modelSelection: ModelSelection?
    var runtimeMode: RuntimeMode
    var isHeartbeat: Bool
    var timeoutSeconds: Int
    var lastRunAt: Date?
    var nextRunAt: Date?
    var lastStatus: String?
    var lastError: String?

    init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        kind: ScheduleKind,
        intervalSeconds: Int? = nil,
        fixedTimeHHMM: String? = nil,
        weekdayMask: Int? = nil,
        onceAt: Date? = nil,
        cronExpression: String? = nil,
        timeZoneIdentifier: String? = nil,
        threadMode: ScheduleThreadMode = .newThread,
        targetThreadID: UUID? = nil,
        repoRootPath: String? = nil,
        prompt: String,
        modelSelection: ModelSelection? = nil,
        runtimeMode: RuntimeMode = .readOnly,
        isHeartbeat: Bool = false,
        timeoutSeconds: Int = 300,
        lastRunAt: Date? = nil,
        nextRunAt: Date? = nil,
        lastStatus: String? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.kind = kind
        self.intervalSeconds = intervalSeconds
        self.fixedTimeHHMM = fixedTimeHHMM
        self.weekdayMask = weekdayMask
        self.onceAt = onceAt
        self.cronExpression = cronExpression
        self.timeZoneIdentifier = timeZoneIdentifier
        self.threadMode = threadMode
        self.targetThreadID = targetThreadID
        self.repoRootPath = repoRootPath
        self.prompt = prompt
        self.modelSelection = modelSelection
        self.runtimeMode = runtimeMode
        self.isHeartbeat = isHeartbeat
        self.timeoutSeconds = timeoutSeconds
        self.lastRunAt = lastRunAt
        self.nextRunAt = nextRunAt
        self.lastStatus = lastStatus
        self.lastError = lastError
    }
}

/// Snapshot of macOS TCC and notification permission states surfaced in Settings.
struct MacTCCPermissionStatus: Codable, Equatable, Hashable, Sendable {
    enum State: String, Codable, Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case unavailable
    }

    var screenRecording: State
    var accessibility: State
    var notifications: State
    var localNetwork: State

    init(
        screenRecording: State = .notDetermined,
        accessibility: State = .notDetermined,
        notifications: State = .notDetermined,
        localNetwork: State = .notDetermined
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.notifications = notifications
        self.localNetwork = localNetwork
    }
}

/// Notification category emitted to direct push channels (`DirectNotifyHook` / `CloudRelayAndNotifyService`).
enum DirectNotifyEventKind: String, Codable, Equatable, Hashable, Sendable {
    case completed
    case failed
    case approvalRequested = "approval_requested"
    case userInputRequested = "user_input_requested"
}

/// Zero-account direct mobile push notification channels used alongside or instead of T3 Connect Relay.
enum DirectNotifyChannel: String, CaseIterable, Codable, Hashable, Sendable {
    case bark
    case ntfy
    case pushover
    case webhook
}

/// User-configured direct notification target for run completion, failure, and approval alerts.
struct DirectNotifyConfig: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var channel: DirectNotifyChannel
    var isEnabled: Bool
    var endpointURL: String
    var authToken: String?
    var topicOrKey: String?
    var notifyOnCompletion: Bool
    var notifyOnFailure: Bool
    var notifyOnApproval: Bool

    init(
        id: UUID = UUID(),
        channel: DirectNotifyChannel,
        isEnabled: Bool = false,
        endpointURL: String = "",
        authToken: String? = nil,
        topicOrKey: String? = nil,
        notifyOnCompletion: Bool = true,
        notifyOnFailure: Bool = true,
        notifyOnApproval: Bool = true
    ) {
        self.id = id
        self.channel = channel
        self.isEnabled = isEnabled
        self.endpointURL = endpointURL
        self.authToken = authToken
        self.topicOrKey = topicOrKey
        self.notifyOnCompletion = notifyOnCompletion
        self.notifyOnFailure = notifyOnFailure
        self.notifyOnApproval = notifyOnApproval
    }
}

/// Supplies elapsed seconds since the user's last system-wide keyboard, mouse, or trackpad input event.
protocol SystemIdleTimeProviding: Sendable {
    func systemIdleSeconds() -> TimeInterval?
}

/// Policy controlling how agent alerts are routed between local macOS desktop notifications and mobile push channels.
struct NotificationRoutingConfig: Codable, Equatable, Hashable, Sendable {
    static let defaultIdleThresholdSeconds: TimeInterval = 60
    static let minimumIdleThresholdSeconds: TimeInterval = 5
    static let maximumIdleThresholdSeconds: TimeInterval = 3600

    /// When `true`, routes alerts by system keyboard/mouse idle time:
    /// - `idle < idleThresholdSeconds`: desktop notification only (suppresses mobile push).
    /// - `idle >= idleThresholdSeconds`: switches to mobile push (and skips desktop when a mobile target is active).
    var routeBySystemIdle: Bool
    /// Minimum system input idle duration (in seconds) before switching alerts from desktop to mobile push.
    var idleThresholdSeconds: TimeInterval

    init(
        routeBySystemIdle: Bool = false,
        idleThresholdSeconds: TimeInterval = NotificationRoutingConfig.defaultIdleThresholdSeconds
    ) {
        self.routeBySystemIdle = routeBySystemIdle
        self.idleThresholdSeconds = Self.clampedThreshold(idleThresholdSeconds)
    }

    static func clampedThreshold(_ raw: TimeInterval) -> TimeInterval {
        guard raw.isFinite else { return defaultIdleThresholdSeconds }
        return min(maximumIdleThresholdSeconds, max(minimumIdleThresholdSeconds, raw))
    }

    private enum CodingKeys: String, CodingKey {
        case routeBySystemIdle
        case idleThresholdSeconds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.routeBySystemIdle = try c.decodeIfPresent(Bool.self, forKey: .routeBySystemIdle) ?? false
        let rawThreshold = try c.decodeIfPresent(TimeInterval.self, forKey: .idleThresholdSeconds)
            ?? Self.defaultIdleThresholdSeconds
        self.idleThresholdSeconds = Self.clampedThreshold(rawThreshold)
    }
}

/// Outcome of evaluating desktop vs. mobile notification delivery for a single agent event.
struct NotificationRoutingDecision: Equatable, Sendable {
    var deliverDesktop: Bool
    var deliverMobile: Bool
    var resolvedIdleSeconds: TimeInterval?

    init(
        deliverDesktop: Bool,
        deliverMobile: Bool,
        resolvedIdleSeconds: TimeInterval? = nil
    ) {
        self.deliverDesktop = deliverDesktop
        self.deliverMobile = deliverMobile
        self.resolvedIdleSeconds = resolvedIdleSeconds
    }
}

/// Stateless evaluator for desktop vs. mobile notification routing decisions.
enum NotificationRoutingEvaluator {
    /// Returns `true` when at least one mobile push target (Direct Notify or linked T3 Relay) would handle `eventKind`.
    static func hasActiveMobileChannel(
        directNotifyConfigs: [DirectNotifyConfig],
        relayConfig: RelayConfiguration,
        eventKind: DirectNotifyEventKind
    ) -> Bool {
        let hasDirect = directNotifyConfigs.contains { config in
            guard config.isEnabled else { return false }
            let kindEnabled: Bool
            switch eventKind {
            case .completed:
                kindEnabled = config.notifyOnCompletion
            case .failed:
                kindEnabled = config.notifyOnFailure
            case .approvalRequested, .userInputRequested:
                kindEnabled = config.notifyOnApproval
            }
            guard kindEnabled else { return false }
            if config.channel == .pushover {
                return true
            }
            return !config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if hasDirect { return true }

        let hasRelayURL = !(relayConfig.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasRelayCred = !(relayConfig.environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return relayConfig.isEnabled && relayConfig.publishAgentActivity && hasRelayURL && hasRelayCred
    }

    /// Evaluates whether an alert should fire locally on desktop, push to mobile, or both.
    static func evaluate(
        config: NotificationRoutingConfig,
        idleSeconds: TimeInterval?,
        hasActiveMobileChannel: Bool = true
    ) -> NotificationRoutingDecision {
        guard config.routeBySystemIdle else {
            return NotificationRoutingDecision(
                deliverDesktop: true,
                deliverMobile: true,
                resolvedIdleSeconds: idleSeconds
            )
        }
        guard let idleSeconds, idleSeconds.isFinite, idleSeconds >= 0 else {
            // If system idle time cannot be determined, preserve delivery on both paths rather than silently dropping alerts.
            return NotificationRoutingDecision(
                deliverDesktop: true,
                deliverMobile: true,
                resolvedIdleSeconds: nil
            )
        }

        let threshold = NotificationRoutingConfig.clampedThreshold(config.idleThresholdSeconds)
        if idleSeconds < threshold {
            return NotificationRoutingDecision(
                deliverDesktop: true,
                deliverMobile: false,
                resolvedIdleSeconds: idleSeconds
            )
        }

        return NotificationRoutingDecision(
            deliverDesktop: !hasActiveMobileChannel,
            deliverMobile: hasActiveMobileChannel,
            resolvedIdleSeconds: idleSeconds
        )
    }
}

/// Discovery source of a programming skill (`SKILL.md`).
enum SkillSourceKind: String, Codable, Hashable, Sendable {
    case builtIn
    case agentsDir
    case claudeDir
    case geminiDir
    case almaDir
    case workspaceLocal
}

/// Discovered or built-in skill metadata and optional loaded markdown body.
struct SkillDefinition: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String
    var source: SkillSourceKind
    var directoryPath: String
    var skillFilePath: String
    var bodyMarkdown: String?
    var isEnabled: Bool

    init(
        id: String? = nil,
        name: String,
        description: String,
        source: SkillSourceKind,
        directoryPath: String,
        skillFilePath: String,
        bodyMarkdown: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id ?? "\(source.rawValue):\(name)"
        self.name = name
        self.description = description
        self.source = source
        self.directoryPath = directoryPath
        self.skillFilePath = skillFilePath
        self.bodyMarkdown = bodyMarkdown
        self.isEnabled = isEnabled
    }
}

/// Discovered or built-in agent persona definition (`AGENT.md` / persona prompt).
struct AgentPersonaDefinition: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var summary: String
    var source: SkillSourceKind
    var filePath: String
    var promptMarkdown: String
    var isDefault: Bool

    init(
        id: String,
        name: String,
        summary: String,
        source: SkillSourceKind,
        filePath: String,
        promptMarkdown: String,
        isDefault: Bool = false
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.source = source
        self.filePath = filePath
        self.promptMarkdown = promptMarkdown
        self.isDefault = isDefault
    }
}

/// Execution state of a node inside a `PlanWeaveGraph` DAG.
enum PlanWeaveNodeStatus: String, Codable, Hashable, Sendable {
    case pending
    case claimed
    case inProgress
    case inReview
    case needsChanges
    case passed
    case failed
    case blocked
}

/// Single implementation or review node in a file-backed PlanWeave DAG.
struct PlanWeaveNode: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var description: String
    var kind: String
    var dependsOn: [String]
    var status: PlanWeaveNodeStatus
    var assignedThreadID: UUID?
    var worktreePath: String?
    var reviewCycle: Int
    var maxReviewCycles: Int
    var resultSummary: String?

    init(
        id: String,
        title: String,
        description: String = "",
        kind: String = "implementation",
        dependsOn: [String] = [],
        status: PlanWeaveNodeStatus = .pending,
        assignedThreadID: UUID? = nil,
        worktreePath: String? = nil,
        reviewCycle: Int = 0,
        maxReviewCycles: Int = 3,
        resultSummary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.kind = kind
        self.dependsOn = dependsOn
        self.status = status
        self.assignedThreadID = assignedThreadID
        self.worktreePath = worktreePath
        self.reviewCycle = reviewCycle
        self.maxReviewCycles = maxReviewCycles
        self.resultSummary = resultSummary
    }
}

/// Persisted PlanWeave DAG stored under `.diffcode/plan/` for multi-step build/review loops.
struct PlanWeaveGraph: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var title: String
    var repoRootPath: String
    var nodes: [PlanWeaveNode]
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        repoRootPath: String,
        nodes: [PlanWeaveNode] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.repoRootPath = repoRootPath
        self.nodes = nodes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Reachable `t3-connect` HTTP/WS endpoint advertised by this host (LAN, Tailscale, or Relay).
struct ConnectEndpointInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var environmentID: String
    var label: String
    var kind: String
    var baseURL: URL
    var wsURL: URL
    var isReachable: Bool

    init(
        id: String? = nil,
        environmentID: String,
        label: String,
        kind: String,
        baseURL: URL,
        wsURL: URL,
        isReachable: Bool = true
    ) {
        self.id = id ?? "\(kind):\(baseURL.absoluteString)"
        self.environmentID = environmentID
        self.label = label
        self.kind = kind
        self.baseURL = baseURL
        self.wsURL = wsURL
        self.isReachable = isReachable
    }
}

/// Ephemeral pairing payload rendered as a QR code (`t3code://pair?pairingUrl=...`) and 12-char code.
struct ConnectPairingQRInfo: Codable, Equatable, Hashable, Sendable {
    var pairingURL: String
    var pairingCode: String
    var environmentID: String
    var expiresAt: Date
    var endpoints: [ConnectEndpointInfo]

    init(
        pairingURL: String,
        pairingCode: String,
        environmentID: String,
        expiresAt: Date,
        endpoints: [ConnectEndpointInfo] = []
    ) {
        self.pairingURL = pairingURL
        self.pairingCode = pairingCode
        self.environmentID = environmentID
        self.expiresAt = expiresAt
        self.endpoints = endpoints
    }
}

/// Paired T3 Mobile / Web client bound via DPoP key thumbprint.
struct ConnectedClientDevice: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var deviceName: String
    var platform: String
    var proofKeyThumbprint: String
    var verificationCode: String
    var isApproved: Bool
    var pairedAt: Date
    var lastSeenAt: Date?

    init(
        id: String,
        deviceName: String,
        platform: String,
        proofKeyThumbprint: String,
        verificationCode: String,
        isApproved: Bool = false,
        pairedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.id = id
        self.deviceName = deviceName
        self.platform = platform
        self.proofKeyThumbprint = proofKeyThumbprint
        self.verificationCode = verificationCode
        self.isApproved = isApproved
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Configuration for optional T3 Connect Relay + `cloudflared` tunnel connectivity.
struct RelayConfiguration: Codable, Equatable, Hashable, Sendable {
    var isEnabled: Bool
    var relayURL: String?
    var relayIssuer: String?
    var publishOnly: Bool
    var useCloudflared: Bool
    var environmentID: String?
    var environmentCredential: String?
    var cloudUserId: String?
    var cloudMintPublicKey: String?
    var publishAgentActivity: Bool
    var liveActivitiesEnabled: Bool
    var holdWebhooksWhileOffline: Bool
    var clerkAuthenticated: Bool

    init(
        isEnabled: Bool = false,
        relayURL: String? = nil,
        relayIssuer: String? = nil,
        publishOnly: Bool = true,
        useCloudflared: Bool = false,
        environmentID: String? = nil,
        environmentCredential: String? = nil,
        cloudUserId: String? = nil,
        cloudMintPublicKey: String? = nil,
        publishAgentActivity: Bool = true,
        liveActivitiesEnabled: Bool = true,
        holdWebhooksWhileOffline: Bool = false,
        clerkAuthenticated: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.relayURL = relayURL
        self.relayIssuer = relayIssuer
        self.publishOnly = publishOnly
        self.useCloudflared = useCloudflared
        self.environmentID = environmentID
        self.environmentCredential = environmentCredential
        self.cloudUserId = cloudUserId
        self.cloudMintPublicKey = cloudMintPublicKey
        self.publishAgentActivity = publishAgentActivity
        self.liveActivitiesEnabled = liveActivitiesEnabled
        self.holdWebhooksWhileOffline = holdWebhooksWhileOffline
        self.clerkAuthenticated = clerkAuthenticated
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, relayURL, relayIssuer, publishOnly, useCloudflared
        case environmentID, environmentCredential, cloudUserId, cloudMintPublicKey
        case publishAgentActivity, liveActivitiesEnabled, holdWebhooksWhileOffline, clerkAuthenticated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        self.relayURL = try c.decodeIfPresent(String.self, forKey: .relayURL)
        self.relayIssuer = try c.decodeIfPresent(String.self, forKey: .relayIssuer)
        self.publishOnly = try c.decodeIfPresent(Bool.self, forKey: .publishOnly) ?? true
        self.useCloudflared = try c.decodeIfPresent(Bool.self, forKey: .useCloudflared) ?? false
        self.environmentID = try c.decodeIfPresent(String.self, forKey: .environmentID)
        self.environmentCredential = try c.decodeIfPresent(String.self, forKey: .environmentCredential)
        self.cloudUserId = try c.decodeIfPresent(String.self, forKey: .cloudUserId)
        self.cloudMintPublicKey = try c.decodeIfPresent(String.self, forKey: .cloudMintPublicKey)
        self.publishAgentActivity = try c.decodeIfPresent(Bool.self, forKey: .publishAgentActivity) ?? true
        self.liveActivitiesEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveActivitiesEnabled) ?? true
        self.holdWebhooksWhileOffline = try c.decodeIfPresent(Bool.self, forKey: .holdWebhooksWhileOffline) ?? false
        self.clerkAuthenticated = try c.decodeIfPresent(Bool.self, forKey: .clerkAuthenticated) ?? false
    }
}

/// Git tree + untracked snapshot captured before a turn executes to support Alma-style file rollback.
struct CheckpointSnapshot: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var threadID: UUID
    var turnID: UUID
    var repoRootPath: String
    var headOID: String?
    var treeOID: String?
    var fullTreeOID: String?
    var untrackedPatchPath: String?
    var modifiedFileCount: Int
    var createdAt: Date

    init(
        id: UUID = UUID(),
        threadID: UUID,
        turnID: UUID,
        repoRootPath: String,
        headOID: String? = nil,
        treeOID: String? = nil,
        fullTreeOID: String? = nil,
        untrackedPatchPath: String? = nil,
        modifiedFileCount: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.turnID = turnID
        self.repoRootPath = repoRootPath
        self.headOID = headOID
        self.treeOID = treeOID
        self.fullTreeOID = fullTreeOID
        self.untrackedPatchPath = untrackedPatchPath
        self.modifiedFileCount = modifiedFileCount
        self.createdAt = createdAt
    }
}
