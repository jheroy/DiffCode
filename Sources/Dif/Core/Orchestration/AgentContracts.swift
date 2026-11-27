import Foundation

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
        customModelIDs: [String] = []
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

/// Incremental runtime events emitted by a `T3ProviderSession`.
enum ProviderStreamDelta: Codable, Equatable, Hashable, Sendable {
    case sessionStarted(sessionID: String, metadata: [String: String])
    case thinkingDelta(String)
    case thinkingFinished(durationSeconds: TimeInterval)
    case messageDelta(String)
    case toolCallStarted(id: String, title: String, kind: String?, input: String?, segmentKey: String?)
    case toolCallUpdated(id: String, title: String?, status: ToolCallStatus, input: String?, output: String?)
    case permissionRequested(id: String, title: String, kind: String?, detail: String?, rawCommand: String?, targetPaths: [String])
    case userInputRequested(id: String, title: String?, questions: [UserInputQuestion])
    case usageUpdated(MessageTraceUsage)
    case statusNote(String)
    case turnCompleted(stopReason: String?)
    case turnFailed(String)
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
    func interrupt() async throws
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws
    func updateModelSelection(_ selection: ModelSelection) async throws
    func close() async
}

/// Provider driver responsible for health probing, model discovery, and spawning `T3ProviderSession`s.
protocol T3ProviderDriver: Sendable {
    var kind: T3ProviderKind { get }
    var transportKind: ProviderTransportKind { get }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus
    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor]
    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession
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

    init(
        id: String,
        header: String? = nil,
        question: String,
        isMultiSelect: Bool = false,
        isSecret: Bool = false,
        options: [Option] = []
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.isMultiSelect = isMultiSelect
        self.isSecret = isSecret
        self.options = options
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
        case statusNote(text: String, isError: Bool)
        case runtimeRequest(
            requestID: String,
            title: String,
            detail: String?,
            questions: [UserInputQuestion],
            resolution: RuntimeRequestResolution?
        )
        case error(String)
    }

    var id: UUID
    var createdAt: Date
    var kind: Kind

    init(id: UUID = UUID(), createdAt: Date = Date(), kind: Kind) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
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

    var cacheHitRate: Double? {
        guard let input = inputTokens, input > 0, let cached = cachedInputTokens else { return nil }
        return min(1.0, max(0.0, Double(cached) / Double(input)))
    }

    /// Best available count of tokens occupying the context window.
    var effectiveUsedContextTokens: Int? {
        if let usedContextTokens { return usedContextTokens }
        if let totalTokens { return totalTokens }
        if inputTokens != nil || cachedInputTokens != nil || outputTokens != nil {
            return (inputTokens ?? 0) + (cachedInputTokens ?? 0) + (outputTokens ?? 0)
        }
        return nil
    }

    /// Fraction of `contextWindowTokens` currently consumed (`0...1`), or `nil` when context window is unknown.
    var contextUsageFraction: Double? {
        guard let limit = contextWindowTokens, limit > 0 else { return nil }
        let used = usedContextTokens
            ?? totalTokens
            ?? ((inputTokens ?? 0) + (cachedInputTokens ?? 0) + (outputTokens ?? 0))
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
        usedContextTokens: Int? = nil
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

/// Persisted record of one user -> agent turn with timeline items, metrics, and rollback checkpoint.
struct AgentTurnRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var userMessage: String
    var fullPrompt: String?
    var attachments: [ChatAttachment]
    var interactionMode: InteractionMode
    var runtimeMode: RuntimeMode
    var modelSelection: ModelSelection?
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

    private enum CodingKeys: String, CodingKey {
        case id
        case userMessage
        case fullPrompt
        case attachments
        case interactionMode
        case runtimeMode
        case modelSelection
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
    }

    init(
        id: UUID = UUID(),
        userMessage: String,
        fullPrompt: String? = nil,
        attachments: [ChatAttachment] = [],
        interactionMode: InteractionMode = .default,
        runtimeMode: RuntimeMode = .approvalRequired,
        modelSelection: ModelSelection? = nil,
        items: [AgentTurnItem] = [],
        assistantMarkdown: String = "",
        thinkingText: String = "",
        thinkingDurationSeconds: TimeInterval? = nil,
        trace: MessageTraceUsage? = nil,
        checkpointID: UUID? = nil,
        status: AgentTurnStatus = .running,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        changedFiles: [TurnChangedFile] = []
    ) {
        self.id = id
        self.userMessage = userMessage
        self.fullPrompt = fullPrompt
        self.attachments = attachments
        self.interactionMode = interactionMode
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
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
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        userMessage = try container.decode(String.self, forKey: .userMessage)
        fullPrompt = try container.decodeIfPresent(String.self, forKey: .fullPrompt)
        attachments = try container.decodeIfPresent([ChatAttachment].self, forKey: .attachments) ?? []
        interactionMode = try container.decodeIfPresent(InteractionMode.self, forKey: .interactionMode) ?? .default
        runtimeMode = try container.decodeIfPresent(RuntimeMode.self, forKey: .runtimeMode) ?? .approvalRequired
        modelSelection = try container.decodeIfPresent(ModelSelection.self, forKey: .modelSelection)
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
    }
}

/// Pending follow-up message queued while a thread turn is active.
struct QueuedThreadMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var text: String
    var attachments: [ChatAttachment]
    var interactionMode: InteractionMode
    var modelSelection: ModelSelection?
    var createdAt: Date
    var isPinned: Bool

    init(
        id: UUID = UUID(),
        text: String,
        attachments: [ChatAttachment] = [],
        interactionMode: InteractionMode = .default,
        modelSelection: ModelSelection? = nil,
        createdAt: Date = Date(),
        isPinned: Bool = false
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.interactionMode = interactionMode
        self.modelSelection = modelSelection
        self.createdAt = createdAt
        self.isPinned = isPinned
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
    static func extract(from rawText: String) -> (userMessage: String, fullPrompt: String?) {
        guard rawText.hasPrefix(startTag) else {
            return (rawText, nil)
        }
        let afterStart = rawText.index(rawText.startIndex, offsetBy: startTag.count)
        guard let endRange = rawText.range(of: endTag, range: afterStart..<rawText.endIndex) else {
            return (rawText, nil)
        }
        let context = String(rawText[afterStart..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var userPart = String(rawText[endRange.upperBound...])
        if userPart.hasPrefix("\r\n") {
            userPart.removeFirst(2)
        } else if userPart.hasPrefix("\n") || userPart.hasPrefix("\r") {
            userPart.removeFirst(1)
        }
        guard !context.isEmpty else {
            return (userPart, nil)
        }
        let fullPrompt = userPart.isEmpty ? context : "\(context)\n\n---\n\n\(userPart)"
        return (userPart, fullPrompt)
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
    var personaID: String?
    var hasCustomTitle: Bool
    var titleNeedsRefinement: Bool

    var isSettled: Bool {
        if isRunning || hasUnread || latestTurnStatus == .waitingApproval || latestTurnStatus?.isFailed == true || !queuedMessages.isEmpty {
            return false
        }
        return settledOverride == .settled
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
        case "new thread", "new agent thread", "新建会话", "新建 agent 会话", "side chat":
            return true
        default:
            return false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case origin
        case projectID
        case repoRootPath
        case worktreePath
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
        case personaID
        case hasCustomTitle
        case titleNeedsRefinement
    }

    init(
        id: UUID = UUID(),
        title: String,
        origin: AgentThreadOrigin = .chat,
        projectID: UUID? = nil,
        repoRootPath: String? = nil,
        worktreePath: String? = nil,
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
        personaID: String? = nil,
        hasCustomTitle: Bool = false,
        titleNeedsRefinement: Bool = false
    ) {
        self.id = id
        self.title = title
        self.origin = origin
        self.projectID = projectID
        self.repoRootPath = repoRootPath
        self.worktreePath = worktreePath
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
        self.personaID = personaID
        self.hasCustomTitle = hasCustomTitle
        self.titleNeedsRefinement = titleNeedsRefinement
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        origin = try container.decodeIfPresent(AgentThreadOrigin.self, forKey: .origin) ?? .chat
        projectID = try container.decodeIfPresent(UUID.self, forKey: .projectID)
        repoRootPath = try container.decodeIfPresent(String.self, forKey: .repoRootPath)
        worktreePath = try container.decodeIfPresent(String.self, forKey: .worktreePath)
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
        personaID = try container.decodeIfPresent(String.self, forKey: .personaID)
        hasCustomTitle = try container.decodeIfPresent(Bool.self, forKey: .hasCustomTitle) ?? false
        titleNeedsRefinement = try container.decodeIfPresent(Bool.self, forKey: .titleNeedsRefinement) ?? false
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
    case switchProvider(threadID: UUID, modelSelection: ModelSelection)
    case dispatchMessage(threadID: UUID, text: String, attachments: [ChatAttachment], mode: MessageDispatchMode)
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
    var publishOnly: Bool
    var useCloudflared: Bool
    var environmentID: String?
    var environmentCredential: String?
    var clerkAuthenticated: Bool

    init(
        isEnabled: Bool = false,
        relayURL: String? = nil,
        publishOnly: Bool = true,
        useCloudflared: Bool = false,
        environmentID: String? = nil,
        environmentCredential: String? = nil,
        clerkAuthenticated: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.relayURL = relayURL
        self.publishOnly = publishOnly
        self.useCloudflared = useCloudflared
        self.environmentID = environmentID
        self.environmentCredential = environmentCredential
        self.clerkAuthenticated = clerkAuthenticated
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
