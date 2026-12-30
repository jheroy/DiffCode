import CryptoKit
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
    case codebuddy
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
        case .codebuddy: return "CodeBuddy"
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
    case openAIDecisions
    case anthropicMessages

    var id: String { rawValue }

    func resolved(for kind: T3ProviderKind) -> ProviderAPIWireProtocol {
        switch self {
        case .auto:
            return kind == .anthropicAPI ? .anthropicMessages : .openAIResponses
        case .openAIChat, .openAIResponses, .openAIDecisions, .anthropicMessages:
            return self
        }
    }

    /// Returns `true` when `modelID` identifies a decisions-only model such as Inception `mercury-decide`.
    static func isDecisionsOnlyModelID(_ modelID: String?) -> Bool {
        guard let trimmed = modelID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return false
        }
        let leaf = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        let base = leaf.split(separator: ":").first.map(String.init) ?? leaf
        return base == "mercury-decide" || base.hasPrefix("mercury-decide-")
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

    /// Resolves the effective wire protocol for `modelID`, auto-routing decisions-only models
    /// (such as `mercury-decide`) on OpenAI-compatible HTTP providers to `.openAIDecisions`.
    func resolvedAPIProtocol(forModelID modelID: String?) -> ProviderAPIWireProtocol {
        let base = resolvedAPIProtocol
        if kind == .openAIAPI,
           base != .openAIDecisions,
           ProviderAPIWireProtocol.isDecisionsOnlyModelID(modelID) {
            return .openAIDecisions
        }
        return base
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
        case .agy, .codex, .claude, .opencode, .pi, .grok, .kiro, .fx, .codebuddy:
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

    /// Monotonic privilege rank used to enforce permission ceilings (`disabled < readOnly < approvalRequired < autoAcceptEdits < fullAccess`).
    var privilegeRank: Int {
        switch self {
        case .disabled:
            return 0
        case .readOnly:
            return 1
        case .approvalRequired:
            return 2
        case .autoAcceptEdits:
            return 3
        case .fullAccess:
            return 4
        }
    }

    /// Returns `true` when `self` grants strictly higher privilege than `other`.
    func exceeds(_ other: RuntimeMode) -> Bool {
        privilegeRank > other.privilegeRank
    }

    /// Clamps `self` so it never exceeds `maxMode`.
    func clamped(toMax maxMode: RuntimeMode) -> RuntimeMode {
        privilegeRank <= maxMode.privilegeRank ? self : maxMode
    }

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

/// Per-thread switch controlling whether the agent in this session can see and invoke the local `dif` CLI.
enum CLIControlMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case off
    case readOnly
    case enabled

    var id: String { rawValue }

    var privilegeRank: Int {
        switch self {
        case .off: return 0
        case .readOnly: return 1
        case .enabled: return 2
        }
    }

    func exceeds(_ other: CLIControlMode) -> Bool {
        privilegeRank > other.privilegeRank
    }

    func clamped(toMax maxMode: CLIControlMode) -> CLIControlMode {
        privilegeRank <= maxMode.privilegeRank ? self : maxMode
    }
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
    var category: String? = nil
    var label: String
    var choices: [ProviderOptionChoice] = []
    var currentValue: String? = nil
}

/// Chosen value for a provider option (`optionID` -> `value`).
struct ProviderOptionSelection: Codable, Equatable, Hashable, Sendable {
    var optionID: String
    var value: String
}

/// Selectable model advertised by a provider driver, along with its reasoning/config metadata.
struct ProviderModelDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var provider: T3ProviderKind
    var isDefault: Bool = false
    var supportedReasoningEfforts: [String] = []
    var defaultReasoningEffort: String? = nil
    var options: [ProviderOptionDescriptor] = []
    var contextWindow: Int? = nil
    var creditMultiplier: Double? = nil
    var promotionLabel: String? = nil

    /// Formats `creditMultiplier` as a compact multiplier badge (e.g. `0.29x`, `0x`), or `nil` if absent.
    var formattedCreditMultiplier: String? {
        guard let creditMultiplier, creditMultiplier.isFinite, creditMultiplier >= 0 else { return nil }
        return Self.formatCreditMultiplier(creditMultiplier)
    }

    static func formatCreditMultiplier(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if rounded == 0 {
            return "0x"
        }
        var text = String(format: "%.2f", rounded)
        while text.contains(".") && (text.hasSuffix("0") || text.hasSuffix(".")) {
            text.removeLast()
        }
        return "\(text)x"
    }
}

/// Active model, reasoning effort, and provider-specific options selected for a thread or turn.
struct ModelSelection: Codable, Equatable, Hashable, Sendable {
    var provider: T3ProviderKind = .agy
    var instanceID: String? = nil
    var modelID: String? = nil
    var reasoningEffort: String? = nil
    var options: [ProviderOptionSelection] = []

    func sameProviderAndInstance(
        as other: ModelSelection,
        fallbackInstanceID: String? = nil,
        otherFallbackInstanceID: String? = nil
    ) -> Bool {
        guard provider == other.provider else { return false }
        let lhsInstance = ProviderRegistry.effectiveInstanceID(fallbackInstanceID ?? instanceID, for: provider)
        let rhsInstance = ProviderRegistry.effectiveInstanceID(otherFallbackInstanceID ?? other.instanceID, for: other.provider)
        return lhsInstance == rhsInstance
    }
}

/// Whether an installed provider CLI matches, lags behind, or could not verify its latest release.
enum ProviderVersionAdvisoryStatus: String, Codable, Equatable, Hashable, Sendable {
    case unknown
    case current
    case behindLatest = "behind_latest"
}

/// Version comparison and update capability summary attached to a probed `ProviderHealthStatus`.
struct ProviderVersionAdvisory: Codable, Equatable, Hashable, Sendable {
    var status: ProviderVersionAdvisoryStatus
    var currentVersion: String? = nil
    var latestVersion: String? = nil
    var updateCommand: String? = nil
    var canUpdate: Bool = false
    var canInstallVersion: Bool = false
    var checkedAt: Date? = nil
    var message: String? = nil
}

/// Execution lifecycle status for a one-click or automatic provider CLI update job.
enum ProviderCLIUpdateStatus: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case queued
    case running
    case succeeded
    case failed
    case unchanged

    var isActive: Bool {
        self == .queued || self == .running
    }
}

/// Progress, completion status, and captured output of a provider CLI update run.
struct ProviderCLIUpdateState: Codable, Equatable, Hashable, Sendable {
    var status: ProviderCLIUpdateStatus = .idle
    var startedAt: Date? = nil
    var finishedAt: Date? = nil
    var message: String? = nil
    var output: String? = nil
}

/// Availability, version, and authentication status of a local provider backend.
struct ProviderHealthStatus: Codable, Equatable, Hashable, Sendable {
    var provider: T3ProviderKind
    var instanceID: String? = nil
    var isInstalled: Bool
    var isAuthenticated: Bool = false
    var version: String? = nil
    var installedVersion: String? = nil
    var executablePath: String? = nil
    var transportKind: ProviderTransportKind
    var activeAuthMethod: ProviderAuthMethod? = nil
    var detail: String? = nil
    var checkedAt: Date = Date()
    var versionAdvisory: ProviderVersionAdvisory? = nil
    var updateState: ProviderCLIUpdateState? = nil

    var effectiveInstalledVersion: String? {
        ProviderInstanceConfig.nonEmpty(installedVersion) ?? ProviderInstanceConfig.nonEmpty(version)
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
    var parentToolCallID: String? = nil
    var childSessionID: String? = nil
    var agentType: String? = nil
    var role: String? = nil
    var modelID: String? = nil
    var status: AgentSubagentStatus = .running
    var prompt: String? = nil
    var resultText: String? = nil
    var errorMessage: String? = nil
    var startedAt: Date? = nil
    var finishedAt: Date? = nil
}

/// Lifecycle update payload emitted by providers when a native subagent is created, updated, or settled.
struct SubagentUpdatePayload: Codable, Equatable, Hashable, Sendable {
    var subagentID: String
    var parentToolCallID: String? = nil
    var childSessionID: String? = nil
    var title: String? = nil
    var role: String? = nil
    var agentType: String? = nil
    var modelID: String? = nil
    var status: AgentSubagentStatus = .running
    var prompt: String? = nil
    var resultText: String? = nil
    var errorMessage: String? = nil
    var usage: MessageTraceUsage? = nil
    var durationMs: Int? = nil
}

/// Idempotent timeline snapshot read from a subagent's native on-disk transcript (e.g. Antigravity `transcript.jsonl`).
struct SubagentChildSnapshot: Codable, Equatable, Hashable, Sendable {
    var items: [AgentTurnItem] = []
    var assistantMarkdown: String = ""
    var thinkingText: String = ""
    var prompt: String? = nil
    var modelID: String? = nil
    var usage: MessageTraceUsage? = nil
    var statusOverride: AgentSubagentStatus? = nil
    var resultText: String? = nil
    var errorMessage: String? = nil
    var startedAt: Date? = nil
    var finishedAt: Date? = nil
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
    var timestamp: Date? = nil
    var kind: String? = nil
    var channel: String? = nil
    var requestID: String? = nil
    var mentions: [String] = []
    var referencedSeqs: [Int] = []
    var inferredParentSeq: Int? = nil
    var statusTag: String? = nil

    var id: Int { seq }
}

/// One member entry from an Antigravity Swarm roster (`members.json`).
struct SwarmMemberSnapshot: Identifiable, Codable, Equatable, Hashable, Sendable {
    var name: String
    var conversationID: String? = nil
    var role: String = "worker"
    var phase: String = ""
    var desiredState: String = ""
    var model: String? = nil
    var wakeMode: String? = nil
    var lastReadSeq: Int? = nil
    var lastPostSeq: Int? = nil
    var killed: Bool = false

    var id: String { name }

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
    var goal: String? = nil
    var tasks: [String] = []
}

/// Overview plan parsed from an Antigravity Swarm `plan.json`.
struct SwarmPlanSnapshot: Codable, Equatable, Hashable, Sendable {
    var goalTitle: String? = nil
    var goalLine: String? = nil
    var tasks: [String: String] = [:]
    var threads: [SwarmPlanThread] = []
}

/// Complete snapshot of an Antigravity Swarm session's shared board, roster, and plan.
struct SwarmBoardState: Codable, Equatable, Hashable, Sendable {
    var swarmID: String
    var title: String? = nil
    var createdAt: Date? = nil
    var plan: SwarmPlanSnapshot? = nil
    var members: [SwarmMemberSnapshot] = []
    var messages: [SwarmBoardMessage] = []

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
    var description: String = ""
    var inputHint: String? = nil
    var source: Source = .providerCommand

    var id: String { "\(source.rawValue):\(name.lowercased())" }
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
    var isAlive: Bool { get async }
    var handlesReadOnlyDenialRecoveryInternally: Bool { get }
}

extension T3ProviderSession {
    var handlesReadOnlyDenialRecoveryInternally: Bool { false }

    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {
        try await steer(prompt)
    }

    var isAlive: Bool {
        get async { true }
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

/// Outcome of a provider-native thread fork attempt.
enum ProviderNativeForkOutcome: Sendable {
    /// Driver does not support native fork (or cannot honor the requested boundary/busy state);
    /// engine falls back to `PortableContextHandoff` with `"fork"`.
    case unsupported
    /// Driver immediately forked into a new live session whose `sessionID` is distinct from the source.
    case session(any T3ProviderSession)
    /// Driver defers native fork until the first prompt on the forked thread (e.g. Claude `--resume <source> --fork-session`).
    case deferredResumeFork(sourceSessionID: String, resumeAtMessageID: String?)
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

    /// Forks a provider-native conversation session with explicit earlier-turn and rollback-count context.
    func forkThreadSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        isForkingFromEarlierTurn: Bool,
        turnsAfterBoundaryCount: Int,
        isSourceRunning: Bool,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeForkOutcome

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

    /// Deletes intermediate temporary files owned by the provider for a settled session while keeping conversation records intact.
    func cleanupIntermediateFiles(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async

    /// Permanently deletes the provider-side session (and any child sessions) when a thread is deleted.
    func deleteSession(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async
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

    func forkThreadSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        isForkingFromEarlierTurn: Bool,
        turnsAfterBoundaryCount: Int,
        isSourceRunning: Bool,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeForkOutcome {
        if isSourceRunning && !nativeCapabilities.supportsForkWhileRunning {
            return .unsupported
        }
        if isForkingFromEarlierTurn && !nativeCapabilities.supportsNativeForkFromTurn {
            return .unsupported
        }
        guard let session = try await forkSession(
            config: config,
            cwd: cwd,
            sourceSessionID: sourceSessionID,
            boundaryTurnID: boundaryTurnID,
            boundaryAssistantMessageID: boundaryAssistantMessageID,
            nextUserMessageID: nextUserMessageID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        ) else {
            return .unsupported
        }
        return .session(session)
    }

    func forkThreadSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        isForkingFromEarlierTurn: Bool,
        turnsAfterBoundaryCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeForkOutcome {
        try await forkThreadSession(
            config: config,
            cwd: cwd,
            sourceSessionID: sourceSessionID,
            boundaryTurnID: boundaryTurnID,
            boundaryAssistantMessageID: boundaryAssistantMessageID,
            nextUserMessageID: nextUserMessageID,
            isForkingFromEarlierTurn: isForkingFromEarlierTurn,
            turnsAfterBoundaryCount: turnsAfterBoundaryCount,
            isSourceRunning: false,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        )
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

    func cleanupIntermediateFiles(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {}

    func deleteSession(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {}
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

    var id: UUID = UUID()
    var kind: Kind
    var name: String
    var path: String? = nil
    var mimeType: String? = nil
    var byteSize: Int = 0
    var inlineText: String? = nil
    var startLine: Int? = nil
    var endLine: Int? = nil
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

    static func fromLegacyStreamStatus(_ raw: String) -> ToolCallStatus {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "input-streaming":
            return .inputStreaming
        case "completed", "output-available", "done", "success":
            return .outputAvailable
        case "failed", "error", "output-error":
            return .outputError
        case "rejected", "permission-denied":
            return .permissionDenied
        case "output-denied":
            return .outputDenied
        case "cancelled", "canceled":
            return .cancelled
        default:
            return .inputAvailable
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
    var header: String? = nil
    var question: String
    var isMultiSelect: Bool = false
    var isSecret: Bool = false
    var options: [Option] = []
    var allowCustomAnswer: Bool = true
    var isRequired: Bool = true
    var companionOtherFieldID: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, header, question, isMultiSelect, isSecret, options, allowCustomAnswer, isRequired, companionOtherFieldID
    }
}

extension UserInputQuestion {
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

    var id: UUID = UUID()
    var createdAt: Date = Date()
    var kind: Kind
    var composerContext: JSONValue? = nil

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, kind, composerContext
    }
}

extension AgentTurnItem {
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
    var inputTokens: Int? = nil
    var outputTokens: Int? = nil
    var cachedInputTokens: Int? = nil
    var cacheWriteInputTokens: Int? = nil
    var reasoningTokens: Int? = nil
    var totalTokens: Int? = nil
    var contextWindowTokens: Int? = nil
    var toolCallsCount: Int = 0
    var stepsCount: Int = 0
    var durationMs: Int? = nil
    var stopReason: String? = nil
    var firstTokenLatencyMs: Int? = nil
    var usedContextTokens: Int? = nil
    var inputIncludesCachedTokens: Bool? = nil
    var creditsUsed: Double? = nil
    var originalCredits: Double? = nil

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

    /// Best available total token count across explicit `totalTokens`, step components, and context usage.
    var effectiveTotalTokens: Int? {
        if let totalTokens, totalTokens > 0 { return totalTokens }
        if inputTokens != nil || cachedInputTokens != nil || cacheWriteInputTokens != nil || outputTokens != nil {
            let baseInput = resolvedInputIncludesCachedTokens
                ? max(inputTokens ?? 0, cachedInputTokens ?? 0)
                : ((inputTokens ?? 0) + (cachedInputTokens ?? 0))
            let computed = baseInput + (cacheWriteInputTokens ?? 0) + (outputTokens ?? 0)
            if computed > 0 { return computed }
        }
        if let usedContextTokens, usedContextTokens > 0 { return usedContextTokens }
        return nil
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
        if let v = incoming.creditsUsed { merged.creditsUsed = v }
        if let v = incoming.originalCredits { merged.originalCredits = v }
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
    var oldPath: String? = nil
    var statusCode: String // "A", "M", "D", "R"
    var additions: Int = 0
    var deletions: Int = 0
    var fromTreeOID: String? = nil
    var toTreeOID: String? = nil
    var isUntracked: Bool = false

    var id: String { "\(fromTreeOID ?? "head")->\(toTreeOID ?? "wt"):\(path)" }

    var fileChangeKind: FileChange.Kind {
        let code = statusCode.uppercased()
        if isUntracked && code == "A" { return .untracked }
        switch code {
        case "A": return .added
        case "D": return .deleted
        case "R": return .renamed
        default: return .modified
        }
    }

    var asFileChange: FileChange {
        FileChange(
            path: path,
            oldPath: oldPath,
            kind: fileChangeKind,
            additions: additions,
            deletions: deletions
        )
    }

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

    /// Combines an earlier and a later turn's diff entry for the same `path`, preserving the earliest `fromTreeOID`
    /// and latest `toTreeOID` while accumulating line counts across turns.
    static func mergingSessionChange(previous: TurnChangedFile, next: TurnChangedFile) -> TurnChangedFile {
        let prevCode = previous.statusCode.uppercased()
        let nextCode = next.statusCode.uppercased()
        let resolvedOldPath = previous.oldPath ?? next.oldPath
        let mergedStatus: String = {
            if prevCode == "A" && (nextCode == "M" || nextCode == "A") { return "A" }
            if prevCode != "A" && nextCode == "A" {
                return (prevCode == "R" && resolvedOldPath != nil) ? "R" : "M"
            }
            if resolvedOldPath != nil && nextCode == "M" { return "R" }
            return next.statusCode
        }()
        let mergedStatusUpper = mergedStatus.uppercased()
        let mergedUntracked = (next.isUntracked || (previous.isUntracked && mergedStatusUpper == "A"))
            && mergedStatusUpper == "A"
        return TurnChangedFile(
            path: next.path,
            oldPath: mergedStatusUpper == "A" ? nil : resolvedOldPath,
            statusCode: mergedStatus,
            additions: previous.additions + next.additions,
            deletions: previous.deletions + next.deletions,
            fromTreeOID: previous.fromTreeOID ?? next.fromTreeOID,
            toTreeOID: next.toTreeOID,
            isUntracked: mergedUntracked
        )
    }

    /// Aggregates ordered per-turn file records by `path`, preserving first-seen display order,
    /// propagating rename chains (`oldPath -> path`), and cancelling files that were newly added
    /// and later deleted within the aggregated span.
    static func mergeOrdered(_ files: [TurnChangedFile]) -> [TurnChangedFile] {
        var byPath: [String: TurnChangedFile] = [:]
        var orderedPaths: [String] = []

        func upsertDeletedPath(
            _ targetPath: String,
            additions: Int,
            deletions: Int,
            fromTreeOID: String?,
            toTreeOID: String?,
            replaceOrderOf replacedPath: String? = nil
        ) {
            let deletedEntry = TurnChangedFile(
                path: targetPath,
                oldPath: nil,
                statusCode: "D",
                additions: additions,
                deletions: deletions,
                fromTreeOID: fromTreeOID,
                toTreeOID: toTreeOID,
                isUntracked: false
            )
            if let existingAtTarget = byPath[targetPath] {
                if let replacedPath, replacedPath != targetPath {
                    orderedPaths.removeAll { $0 == replacedPath }
                }
                var merged = mergingSessionChange(previous: deletedEntry, next: existingAtTarget)
                merged.toTreeOID = toTreeOID
                byPath[targetPath] = merged
            } else {
                if let replacedPath, let idx = orderedPaths.firstIndex(of: replacedPath) {
                    orderedPaths[idx] = targetPath
                } else if !orderedPaths.contains(targetPath) {
                    orderedPaths.append(targetPath)
                }
                byPath[targetPath] = deletedEntry
            }
        }

        for file in files {
            let nextCode = file.statusCode.uppercased()
            if nextCode == "R",
               let oldPath = file.oldPath,
               !oldPath.isEmpty,
               oldPath != file.path {
                let prevAtOld = byPath.removeValue(forKey: oldPath)
                let renamedEntry: TurnChangedFile
                if let prevAtOld {
                    let prevCode = prevAtOld.statusCode.uppercased()
                    if prevCode == "A" {
                        renamedEntry = TurnChangedFile(
                            path: file.path,
                            oldPath: nil,
                            statusCode: "A",
                            additions: prevAtOld.additions + file.additions,
                            deletions: prevAtOld.deletions + file.deletions,
                            fromTreeOID: prevAtOld.fromTreeOID ?? file.fromTreeOID,
                            toTreeOID: file.toTreeOID,
                            isUntracked: file.isUntracked || prevAtOld.isUntracked
                        )
                    } else if prevCode == "R" {
                        let originPath = prevAtOld.oldPath
                        let returnedToOrigin = (originPath == file.path)
                        renamedEntry = TurnChangedFile(
                            path: file.path,
                            oldPath: returnedToOrigin ? nil : (originPath ?? oldPath),
                            statusCode: returnedToOrigin ? "M" : "R",
                            additions: prevAtOld.additions + file.additions,
                            deletions: prevAtOld.deletions + file.deletions,
                            fromTreeOID: prevAtOld.fromTreeOID ?? file.fromTreeOID,
                            toTreeOID: file.toTreeOID,
                            isUntracked: false
                        )
                    } else {
                        renamedEntry = TurnChangedFile(
                            path: file.path,
                            oldPath: prevAtOld.oldPath ?? oldPath,
                            statusCode: "R",
                            additions: prevAtOld.additions + file.additions,
                            deletions: prevAtOld.deletions + file.deletions,
                            fromTreeOID: prevAtOld.fromTreeOID ?? file.fromTreeOID,
                            toTreeOID: file.toTreeOID,
                            isUntracked: false
                        )
                    }
                } else {
                    renamedEntry = file
                }

                if let existingAtNew = byPath[file.path] {
                    let existingCode = existingAtNew.statusCode.uppercased()
                    let renamedCode = renamedEntry.statusCode.uppercased()
                    if renamedCode == "R",
                       let renamedOrigin = renamedEntry.oldPath,
                       !renamedOrigin.isEmpty,
                       renamedOrigin != file.path {
                        if existingCode == "R",
                           let existingOrigin = existingAtNew.oldPath,
                           !existingOrigin.isEmpty,
                           existingOrigin != file.path,
                           existingOrigin != renamedOrigin {
                            // `existingOrigin` was moved to `file.path` and then overwritten by `renamedOrigin -> file.path`:
                            // preserve `existingOrigin` as deleted and keep `renamedOrigin -> file.path`.
                            upsertDeletedPath(
                                existingOrigin,
                                additions: existingAtNew.additions,
                                deletions: existingAtNew.deletions,
                                fromTreeOID: existingAtNew.fromTreeOID,
                                toTreeOID: file.toTreeOID,
                                replaceOrderOf: prevAtOld != nil ? oldPath : nil
                            )
                            byPath[file.path] = renamedEntry
                        } else if existingCode == "M" || existingCode == "D" {
                            // Both `renamedOrigin` and `file.path` existed prior to the span:
                            // `renamedOrigin` is deleted and `file.path` is modified.
                            upsertDeletedPath(
                                renamedOrigin,
                                additions: prevAtOld?.additions ?? 0,
                                deletions: prevAtOld?.deletions ?? 0,
                                fromTreeOID: prevAtOld?.fromTreeOID ?? file.fromTreeOID,
                                toTreeOID: file.toTreeOID,
                                replaceOrderOf: prevAtOld != nil ? oldPath : nil
                            )
                            byPath[file.path] = TurnChangedFile(
                                path: file.path,
                                oldPath: nil,
                                statusCode: "M",
                                additions: existingAtNew.additions + file.additions,
                                deletions: existingAtNew.deletions + file.deletions,
                                fromTreeOID: existingAtNew.fromTreeOID ?? file.fromTreeOID,
                                toTreeOID: file.toTreeOID,
                                isUntracked: false
                            )
                        } else {
                            if prevAtOld != nil {
                                orderedPaths.removeAll { $0 == oldPath }
                            }
                            byPath[file.path] = mergingSessionChange(previous: existingAtNew, next: renamedEntry)
                        }
                    } else {
                        if prevAtOld != nil {
                            orderedPaths.removeAll { $0 == oldPath }
                        }
                        byPath[file.path] = mergingSessionChange(previous: existingAtNew, next: renamedEntry)
                    }
                } else {
                    if prevAtOld != nil, let oldIdx = orderedPaths.firstIndex(of: oldPath) {
                        orderedPaths[oldIdx] = file.path
                    } else {
                        orderedPaths.append(file.path)
                    }
                    byPath[file.path] = renamedEntry
                }
                continue
            }

            if let existing = byPath[file.path] {
                let existingCode = existing.statusCode.uppercased()
                if existingCode == "A" && nextCode == "D" {
                    byPath.removeValue(forKey: file.path)
                    orderedPaths.removeAll { $0 == file.path }
                } else if existingCode == "R",
                          nextCode == "D",
                          let originPath = existing.oldPath,
                          !originPath.isEmpty,
                          originPath != file.path {
                    // A pre-existing file renamed `originPath -> file.path` and later deleted
                    // reduces to deleting `originPath` (or modifying it if `originPath` was recreated).
                    byPath.removeValue(forKey: file.path)
                    upsertDeletedPath(
                        originPath,
                        additions: existing.additions + file.additions,
                        deletions: existing.deletions + file.deletions,
                        fromTreeOID: existing.fromTreeOID ?? file.fromTreeOID,
                        toTreeOID: file.toTreeOID,
                        replaceOrderOf: file.path
                    )
                } else {
                    byPath[file.path] = mergingSessionChange(previous: existing, next: file)
                }
            } else {
                orderedPaths.append(file.path)
                byPath[file.path] = file
            }
        }
        return orderedPaths.compactMap { byPath[$0] }
    }
}

extension TurnChangedFile {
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

    static let providerSwitchReason = "provider_switch"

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
            reason: effectiveRecreated ? (normalizedNonEmpty(rebuildReason) ?? (providerChanged ? Self.providerSwitchReason : "session_recreated")) : nil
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
    var id: UUID = UUID()
    var clientMessageID: String? = nil
    var userMessage: String
    var fullPrompt: String? = nil
    var attachments: [ChatAttachment] = []
    var composerContext: JSONValue? = nil
    var interactionMode: InteractionMode = .default
    var runtimeMode: RuntimeMode = .approvalRequired
    var cliControlMode: CLIControlMode? = nil
    var modelSelection: ModelSelection? = nil
    var providerSessionID: String? = nil
    var handover: TurnHandoverInfo? = nil
    var items: [AgentTurnItem] = []
    var assistantMarkdown: String = ""
    var thinkingText: String = ""
    var thinkingDurationSeconds: TimeInterval? = nil
    var trace: MessageTraceUsage? = nil
    var checkpointID: UUID? = nil
    var status: AgentTurnStatus = .running
    var startedAt: Date = Date()
    var finishedAt: Date? = nil
    var changedFiles: [TurnChangedFile] = []
    /// Unfiltered repository-relative paths observed by pre/post Git snapshots during this turn.
    /// `nil` for legacy turns recorded before snapshot-path tracking or when no snapshot existed;
    /// `[]` when Git snapshots confirmed zero file changes in the repository during this turn.
    var rawSnapshotChangedPaths: [String]? = nil
    var isAutoResumeContinuation: Bool = false
    var taskSteps: [AgentTaskStep] = []
    var providerTurnID: String? = nil
    var providerAssistantMessageID: String? = nil
    var guestSenderName: String? = nil
    var skillExtraction: TurnSkillExtractionState? = nil

    var isFromGuestShare: Bool {
        guard let guestSenderName else { return false }
        return !guestSenderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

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
        case rawSnapshotChangedPaths
        case isAutoResumeContinuation
        case taskSteps
        case providerTurnID
        case providerAssistantMessageID
        case guestSenderName
        case skillExtraction
    }
}

extension AgentTurnRecord {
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
        let rawItems = try container.decodeIfPresent([AgentTurnItem].self, forKey: .items) ?? []
        var sanitizedItems: [AgentTurnItem] = []
        sanitizedItems.reserveCapacity(rawItems.count)
        var rawMarkdownTexts: [String] = []
        var sanitizedMarkdownTexts: [String] = []
        var changedMarkdownPairs: [(raw: String, clean: String)] = []
        var anyItemSanitized = false

        for var item in rawItems {
            if case .markdown(let rawText) = item.kind {
                rawMarkdownTexts.append(rawText)
                let cleanText = AntigravityMessageSanitizer.sanitize(rawText)
                if cleanText != rawText {
                    anyItemSanitized = true
                    changedMarkdownPairs.append((raw: rawText, clean: cleanText))
                    if cleanText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continue
                    }
                    item.kind = .markdown(text: cleanText)
                }
                sanitizedMarkdownTexts.append(cleanText)
            }
            sanitizedItems.append(item)
        }
        items = sanitizedItems

        let rawAssistantMarkdown = try container.decodeIfPresent(String.self, forKey: .assistantMarkdown) ?? ""
        if anyItemSanitized {
            if rawMarkdownTexts.joined() == rawAssistantMarkdown {
                assistantMarkdown = sanitizedMarkdownTexts.joined()
            } else if rawMarkdownTexts.joined(separator: "\n\n") == rawAssistantMarkdown {
                assistantMarkdown = sanitizedMarkdownTexts
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: "\n\n")
            } else {
                var patched = rawAssistantMarkdown
                for pair in changedMarkdownPairs {
                    patched = patched.replacingOccurrences(of: pair.raw, with: pair.clean)
                }
                assistantMarkdown = patched
            }
        } else if rawItems.allSatisfy({
            if case .markdown = $0.kind { return false }
            return true
        }) {
            assistantMarkdown = AntigravityMessageSanitizer.sanitize(rawAssistantMarkdown)
        } else {
            assistantMarkdown = rawAssistantMarkdown
        }
        thinkingText = try container.decodeIfPresent(String.self, forKey: .thinkingText) ?? ""
        thinkingDurationSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .thinkingDurationSeconds)
        trace = try container.decodeIfPresent(MessageTraceUsage.self, forKey: .trace)
        checkpointID = try container.decodeIfPresent(UUID.self, forKey: .checkpointID)
        status = try container.decode(AgentTurnStatus.self, forKey: .status)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        changedFiles = try container.decodeIfPresent([TurnChangedFile].self, forKey: .changedFiles) ?? []
        rawSnapshotChangedPaths = try container.decodeIfPresent([String].self, forKey: .rawSnapshotChangedPaths)
        isAutoResumeContinuation = try container.decodeIfPresent(Bool.self, forKey: .isAutoResumeContinuation) ?? false
        taskSteps = try container.decodeIfPresent([AgentTaskStep].self, forKey: .taskSteps) ?? []
        providerTurnID = try container.decodeIfPresent(String.self, forKey: .providerTurnID)
        providerAssistantMessageID = try container.decodeIfPresent(String.self, forKey: .providerAssistantMessageID)
        guestSenderName = try container.decodeIfPresent(String.self, forKey: .guestSenderName)
        skillExtraction = try container.decodeIfPresent(TurnSkillExtractionState.self, forKey: .skillExtraction)
    }
}

/// Pending follow-up message queued while a thread turn is active.
struct QueuedThreadMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var clientMessageID: String? = nil
    var text: String
    var attachments: [ChatAttachment] = []
    var composerContext: JSONValue? = nil
    var interactionMode: InteractionMode = .default
    var modelSelection: ModelSelection? = nil
    var createdAt: Date = Date()
    var isPinned: Bool = false
    var guestSenderName: String? = nil
    /// Optional runtime permission ceiling recorded when an agent session enqueues a message,
    /// re-checked on dequeue so elevating the target thread's mode never escalates a queued agent prompt.
    var maxAllowedRuntimeMode: RuntimeMode? = nil

    private enum CodingKeys: String, CodingKey {
        case id, clientMessageID, text, attachments, composerContext, interactionMode, modelSelection, createdAt, isPinned, guestSenderName, maxAllowedRuntimeMode
    }
}

extension QueuedThreadMessage {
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
        guestSenderName = try container.decodeIfPresent(String.self, forKey: .guestSenderName)
        maxAllowedRuntimeMode = try container.decodeIfPresent(RuntimeMode.self, forKey: .maxAllowedRuntimeMode)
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

    /// True when the thread locks its runtime permission mode to `.readOnly` (AI grouping only).
    var locksReadOnlyRuntimeMode: Bool {
        self == .grouping
    }

    /// True when the thread represents an AI code review or AI grouping context artifact
    /// (eligible for commit/group cleanup and context header banners).
    var isContextArtifactOrigin: Bool {
        self == .review || self == .grouping
    }

    /// Legacy alias for `isContextArtifactOrigin`; prefer `locksReadOnlyRuntimeMode` or `isContextArtifactOrigin`.
    var isReadOnlyContext: Bool {
        isContextArtifactOrigin
    }
}

/// Persisted metadata attached to `.review` threads for report inspection, metadata copy, and commit/group cleanup.
struct AgentReviewThreadMetadata: Codable, Equatable, Hashable, Sendable {
    var targetKind: String
    var groupID: UUID? = nil
    var sessionID: UUID? = nil
    /// Non-nil when this review thread was spawned from a live DiffCode agent session's changed files.
    var sourceThreadID: UUID? = nil
    /// `true` when this review was started with a prompt preset that enables closed-loop auto-fix & re-review in the source session.
    var autoFixInSourceSession: Bool? = nil
    var reportFilePath: String? = nil
    var reviewScopeTitle: String? = nil
    var reviewRevisionSummary: String? = nil
    var reviewPromptName: String? = nil
    var reviewFileCount: Int? = nil
    var reviewHunkCount: Int? = nil
    var reviewChangedFiles: [String]? = nil
}

/// Persisted metadata attached to `.grouping` threads for session association and delete/commit cleanup.
struct AgentGroupingThreadMetadata: Codable, Equatable, Hashable, Sendable {
    var sourceKind: String
    var sessionID: UUID? = nil
}

/// Interactive input blocking state on an active thread turn (`questionmark.bubble.fill` / `hand.raised.fill`).
enum AgentThreadPendingInputKind: String, Codable, Equatable, Hashable, Sendable {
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

    /// Peels one or more consecutive leading `<!--DIFFCODE_CONTEXT-->...<!--/DIFFCODE_CONTEXT-->` blocks.
    static func stripLeadingEnvelopes(from rawText: String) -> (contexts: [String], userMessage: String) {
        var contexts: [String] = []
        var remaining = rawText
        while remaining.hasPrefix(startTag),
              let afterStart = remaining.index(remaining.startIndex, offsetBy: startTag.count, limitedBy: remaining.endIndex),
              let endRange = remaining.range(of: endTag, range: afterStart..<remaining.endIndex) {
            let block = String(remaining[afterStart..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !block.isEmpty {
                contexts.append(block)
            }
            var tail = String(remaining[endRange.upperBound...])
            if tail.hasPrefix("\r\n") {
                tail.removeFirst(2)
            } else if tail.hasPrefix("\n") || tail.hasPrefix("\r") {
                tail.removeFirst(1)
            }
            remaining = tail
        }
        return (contexts, remaining)
    }

    /// Wraps hidden `context` ahead of `userMessage` using marker tags stripped by `OrchestrationEngine`.
    /// If `userMessage` already begins with one or more envelopes, merges them into a single outer envelope.
    static func wrap(context: String, userMessage: String) -> String {
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContext.isEmpty else { return userMessage }
        let stripped = stripLeadingEnvelopes(from: userMessage)
        let merged = ([trimmedContext] + stripped.contexts)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n---\n\n")
        return "\(startTag)\n\(merged)\n\(endTag)\n\(stripped.userMessage)"
    }

    /// Splits an enveloped prompt into clean display `userMessage` and marker-free `fullPrompt` for provider execution.
    static func extract(from rawText: String, composerContext: JSONValue? = nil) -> (userMessage: String, fullPrompt: String?) {
        let stripped = stripLeadingEnvelopes(from: rawText)
        let context = stripped.contexts.joined(separator: "\n\n---\n\n")
        let userPart = stripped.userMessage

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

/// Metadata for an interactive permission or question request opened while applying a stream delta.
struct OpenedRuntimeRequestEffect: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case permission
        case userInput
    }

    var kind: Kind
    var requestID: String
    var title: String
    var detail: String?
    var questions: [UserInputQuestion]
}

/// Side-effect summary produced by `AgentTurnRecord.apply(delta:...)` so callers (`OrchestrationEngine` / App UI)
/// can track timers, stop reasons, failures, and newly opened runtime requests without duplicating delta logic.
struct TurnDeltaApplicationEffect: Equatable, Sendable {
    var thinkingStartedAt: Date?
    var firstTokenAt: Date?
    var startedToolID: String?
    var startedToolAt: Date?
    var reportedStopReason: String?
    var reportedFailure: String?
    var openedRequest: OpenedRuntimeRequestEffect?
}

extension AgentTurnRecord {
    /// Returns `true` when any item in this turn still holds an active/in-flight runtime state.
    var hasActiveItems: Bool {
        for item in items {
            switch item.kind {
            case .thinking(_, true, _):
                return true
            case .toolCall(_, _, _, _, _, let status, _, _) where !status.isTerminal:
                return true
            case .subagent(_, _, _, _, _, let status, _, _, _, _, _, _, _) where status.isActive:
                return true
            case .runtimeRequest(_, _, _, _, nil):
                return true
            default:
                continue
            }
        }
        return false
    }

    /// Counts distinct tool call IDs recorded in this turn's timeline items.
    func countUniqueToolCalls() -> Int {
        var seen = Set<String>()
        for item in items {
            if case .toolCall(let id, _, _, _, _, _, _, _) = item.kind {
                seen.insert(id)
            }
        }
        return seen.count
    }

    /// Finds the most recent timeline index matching a `.toolCall` with `id`.
    func lastToolCallIndex(id: String) -> Int? {
        items.lastIndex { item in
            if case .toolCall(let existingID, _, _, _, _, _, _, _) = item.kind {
                return existingID == id
            }
            return false
        }
    }

    /// Marks the most recent streaming `.thinking` item as finished and accumulates `thinkingDurationSeconds`.
    mutating func finalizeOpenThinking(durationSeconds: TimeInterval?) {
        for idx in items.indices.reversed() {
            if case .thinking(let text, true, let existingDuration) = items[idx].kind {
                let blockDuration = durationSeconds ?? existingDuration
                items[idx].kind = .thinking(
                    text: text,
                    isStreaming: false,
                    durationSeconds: blockDuration
                )
                if let blockDuration {
                    thinkingDurationSeconds = (thinkingDurationSeconds ?? 0) + blockDuration
                }
                break
            }
        }
    }

    /// Closes an active streaming `.thinking` block, computing elapsed duration when `thinkingStartedAt` is known.
    @discardableResult
    mutating func closeActiveThinking(thinkingStartedAt: inout Date?, now: Date = Date()) -> TimeInterval? {
        guard let startedAt = thinkingStartedAt else {
            finalizeOpenThinking(durationSeconds: nil)
            return nil
        }
        let duration = max(0, now.timeIntervalSince(startedAt))
        thinkingStartedAt = nil
        finalizeOpenThinking(durationSeconds: duration)
        return duration
    }

    /// Settles every in-flight thinking, toolCall, subagent, and unresolved runtimeRequest item inside this turn.
    mutating func cancelActiveItems(at now: Date = Date()) {
        finalizeOpenThinking(durationSeconds: nil)
        for itemIdx in items.indices {
            switch items[itemIdx].kind {
            case .toolCall(let id, let title, let kind, let input, let output, let status, let seg, let dur)
                where !status.isTerminal:
                items[itemIdx].kind = .toolCall(
                    id: id,
                    title: title,
                    kind: kind,
                    input: input,
                    output: output,
                    status: .cancelled,
                    segmentKey: seg,
                    durationMs: dur
                )
            case .subagent(
                let id, let title, let role, let agentType, let modelID,
                let status, let prompt, let resultText, let errorMessage,
                let childThreadID, let childSessionID, let usage, let durationMs
            ) where status.isActive:
                items[itemIdx].kind = .subagent(
                    id: id,
                    title: title,
                    role: role,
                    agentType: agentType,
                    modelID: modelID,
                    status: .cancelled,
                    prompt: prompt,
                    resultText: resultText,
                    errorMessage: errorMessage,
                    childThreadID: childThreadID,
                    childSessionID: childSessionID,
                    usage: usage,
                    durationMs: durationMs
                )
            case .runtimeRequest(let requestID, let title, let detail, let questions, nil):
                items[itemIdx].kind = .runtimeRequest(
                    requestID: requestID,
                    title: title,
                    detail: detail,
                    questions: questions,
                    resolution: RuntimeRequestResolution(decision: .cancel, resolvedAt: now)
                )
            default:
                break
            }
        }
    }

    /// Settles any non-question tool calls still in `.inputStreaming` or `.inputAvailable` when a turn completes,
    /// so a missed completion update in a parallel batch never leaves a finished tool blinking forever.
    mutating func finalizeRunningToolsOnTurnCompletion(
        stopReason: String?,
        toolStartTimes: [String: Date],
        now: Date
    ) {
        let isCancelled = stopReason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "cancelled"
        let resolvedStatus: ToolCallStatus = isCancelled ? .cancelled : .outputAvailable
        for itemIdx in items.indices {
            guard case .toolCall(let id, let title, let kind, let input, let output, let status, let seg, let dur) = items[itemIdx].kind,
                  status == .inputStreaming || status == .inputAvailable,
                  !Self.isQuestionToolCall(title: title, kind: kind) else {
                continue
            }
            let durationMs = dur ?? {
                let started = toolStartTimes[id] ?? items[itemIdx].createdAt
                return max(0, Int(now.timeIntervalSince(started) * 1000))
            }()
            items[itemIdx].kind = .toolCall(
                id: id,
                title: title,
                kind: kind,
                input: input,
                output: output,
                status: resolvedStatus,
                segmentKey: seg,
                durationMs: durationMs
            )
        }
    }

    static func composePermissionDetail(
        kind: String?,
        detail: String?,
        rawCommand: String?,
        targetPaths: [String]
    ) -> String? {
        var parts: [String] = []
        if let kind, !kind.isEmpty { parts.append("[\(kind)]") }
        if let detail, !detail.isEmpty { parts.append(detail) }
        if let rawCommand, !rawCommand.isEmpty { parts.append("Command: \(rawCommand)") }
        if !targetPaths.isEmpty { parts.append("Paths: \(targetPaths.joined(separator: ", "))") }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    static func isQuestionToolCall(title: String, kind: String?) -> Bool {
        let normKind = (kind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normKind == "ask_question" || normKind == "question" || normKind == "elicitation" {
            return true
        }
        let normTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normTitle == "ask_question"
            || normTitle == "run ask_question"
            || normTitle == "askuserquestion"
            || normTitle == "run askuserquestion"
            || normTitle == "request_user_input"
            || normTitle == "requestuserinput"
            || normTitle == "question"
    }

    /// Pure shared state transition applying a `ProviderStreamDelta` to this turn.
    /// Shared across `OrchestrationEngine` and App/UI streaming layers so duplicate `toolCallStarted` updates in place
    /// and orphan `toolCallUpdated` creates a matching tool item consistently everywhere.
    @discardableResult
    mutating func apply(
        delta: ProviderStreamDelta,
        now: Date = Date(),
        thinkingStartedAt: Date? = nil,
        firstTokenAt: Date? = nil,
        toolStartTimes: [String: Date] = [:],
        existingStopReason: String? = nil,
        fallbackToolTitle: String = "Tool"
    ) -> TurnDeltaApplicationEffect {
        var effect = TurnDeltaApplicationEffect(
            thinkingStartedAt: thinkingStartedAt,
            firstTokenAt: firstTokenAt,
            reportedStopReason: existingStopReason
        )

        switch delta {
        case .sessionStarted(let sessionID, _):
            let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                providerSessionID = trimmed
            }

        case .turnCursor(let nextProviderTurnID, let nextAssistantMessageID):
            if let tid = nextProviderTurnID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                providerTurnID = tid
            }
            if let mid = nextAssistantMessageID?.trimmingCharacters(in: .whitespacesAndNewlines), !mid.isEmpty {
                providerAssistantMessageID = mid
            }

        case .thinkingDelta(let chunk):
            if effect.firstTokenAt == nil {
                effect.firstTokenAt = now
                var nextTrace = trace ?? MessageTraceUsage()
                if nextTrace.firstTokenLatencyMs == nil {
                    nextTrace.firstTokenLatencyMs = max(0, Int(now.timeIntervalSince(startedAt) * 1000))
                    trace = nextTrace
                }
            }
            if effect.thinkingStartedAt == nil {
                effect.thinkingStartedAt = now
            }
            thinkingText.append(chunk)
            if let lastIdx = items.indices.last,
               case .thinking(let existing, true, _) = items[lastIdx].kind {
                items[lastIdx].kind = .thinking(
                    text: existing + chunk,
                    isStreaming: true,
                    durationSeconds: nil
                )
            } else {
                items.append(AgentTurnItem(createdAt: now, kind: .thinking(text: chunk, isStreaming: true, durationSeconds: nil)))
            }

        case .thinkingFinished(let reportedDuration):
            let duration: TimeInterval
            if reportedDuration > 0 {
                duration = reportedDuration
            } else if let started = effect.thinkingStartedAt {
                duration = max(0, now.timeIntervalSince(started))
            } else {
                duration = 0
            }
            effect.thinkingStartedAt = nil
            finalizeOpenThinking(durationSeconds: duration)

        case .messageDelta(let chunk):
            if effect.firstTokenAt == nil {
                effect.firstTokenAt = now
                var nextTrace = trace ?? MessageTraceUsage()
                if nextTrace.firstTokenLatencyMs == nil {
                    nextTrace.firstTokenLatencyMs = max(0, Int(now.timeIntervalSince(startedAt) * 1000))
                    trace = nextTrace
                }
            }
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            assistantMarkdown.append(chunk)
            if let lastIdx = items.indices.last,
               case .markdown(let existing) = items[lastIdx].kind {
                items[lastIdx].kind = .markdown(text: existing + chunk)
            } else {
                items.append(AgentTurnItem(createdAt: now, kind: .markdown(text: chunk)))
            }

        case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            effect.startedToolID = id
            effect.startedToolAt = now
            let resolvedTitle = title.isEmpty ? (kind ?? fallbackToolTitle) : title
            if let idx = lastToolCallIndex(id: id),
               case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, let prevStatus, let prevSegment, let prevDuration) = items[idx].kind {
                // Never regress an already-running or already-terminal tool call back to `.inputStreaming`
                // when a provider emits a duplicate `toolCallStarted` (e.g. Claude `assistant` summary frame
                // arriving after a fast parallel `Read` already completed).
                let resolvedStatus: ToolCallStatus = (prevStatus == .inputStreaming) ? .inputStreaming : prevStatus
                items[idx].kind = .toolCall(
                    id: id,
                    title: resolvedTitle.isEmpty ? prevTitle : resolvedTitle,
                    kind: kind ?? prevKind,
                    input: input ?? prevInput,
                    output: prevOutput,
                    status: resolvedStatus,
                    segmentKey: segmentKey ?? prevSegment,
                    durationMs: prevDuration
                )
            } else {
                let itemID = Self.stableDeltaItemID(turnID: self.id, namespace: "toolCall", key: id, existingItems: items)
                items.append(AgentTurnItem(
                    id: itemID,
                    createdAt: now,
                    kind: .toolCall(
                        id: id,
                        title: resolvedTitle,
                        kind: kind,
                        input: input,
                        output: nil,
                        status: .inputStreaming,
                        segmentKey: segmentKey,
                        durationMs: nil
                    )
                ))
            }

        case .toolCallUpdated(let id, let title, let status, let input, let output):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            if let idx = lastToolCallIndex(id: id),
               case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, let prevStatus, let prevSegment, let prevDuration) = items[idx].kind {
                // Terminal tool statuses are monotonic: a late metadata/progress update without a terminal
                // status must never flip a completed/failed/denied tool back into running/blinking state.
                let baseStatus: ToolCallStatus = (prevStatus.isTerminal && !status.isTerminal) ? prevStatus : status
                let merged = CommandToolFormatter.mergeToolCallUpdate(
                    previousTitle: prevTitle,
                    previousKind: prevKind,
                    previousInput: prevInput,
                    incomingTitle: title,
                    incomingInput: input
                )
                let mergedOutput = output ?? prevOutput
                let mergedFormatted = CommandToolFormatter.format(
                    rawTitle: merged.title,
                    rawKind: merged.kind,
                    inputText: merged.input
                )
                let resolvedStatus = CommandToolFormatter.resolvedToolStatus(
                    baseStatus,
                    output: mergedOutput,
                    isCommandTool: mergedFormatted.isCommandTool,
                    isReadFileTool: mergedFormatted.isReadFileTool
                )
                var durationMs = prevDuration
                if durationMs == nil, resolvedStatus.isTerminal {
                    let started = toolStartTimes[id] ?? items[idx].createdAt
                    durationMs = max(0, Int(now.timeIntervalSince(started) * 1000))
                }
                items[idx].kind = .toolCall(
                    id: id,
                    title: merged.title,
                    kind: merged.kind,
                    input: merged.input,
                    output: mergedOutput,
                    status: resolvedStatus,
                    segmentKey: prevSegment,
                    durationMs: durationMs
                )
            } else {
                let resolvedTitle = (title?.isEmpty == false) ? title! : fallbackToolTitle
                let orphanFormatted = CommandToolFormatter.format(
                    rawTitle: resolvedTitle,
                    rawKind: nil,
                    inputText: input
                )
                let resolvedStatus = CommandToolFormatter.resolvedToolStatus(
                    status,
                    output: output,
                    isCommandTool: orphanFormatted.isCommandTool,
                    isReadFileTool: orphanFormatted.isReadFileTool
                )
                if !resolvedStatus.isTerminal {
                    effect.startedToolID = id
                    effect.startedToolAt = now
                }
                let durationMs: Int? = resolvedStatus.isTerminal
                    ? toolStartTimes[id].map { max(0, Int(now.timeIntervalSince($0) * 1000)) }
                    : nil
                let itemID = Self.stableDeltaItemID(turnID: self.id, namespace: "toolCall", key: id, existingItems: items)
                items.append(AgentTurnItem(
                    id: itemID,
                    createdAt: now,
                    kind: .toolCall(
                        id: id,
                        title: resolvedTitle,
                        kind: nil,
                        input: input,
                        output: output,
                        status: resolvedStatus,
                        segmentKey: nil,
                        durationMs: durationMs
                    )
                ))
            }

        case .permissionRequested(let id, let title, let kind, let detail, let rawCommand, let targetPaths):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            let composedDetail = Self.composePermissionDetail(
                kind: kind,
                detail: detail,
                rawCommand: rawCommand,
                targetPaths: targetPaths
            )
            let reqItemID = Self.stableDeltaItemID(turnID: self.id, namespace: "runtimeRequest", key: id, existingItems: items)
            items.append(AgentTurnItem(
                id: reqItemID,
                createdAt: now,
                kind: .runtimeRequest(
                    requestID: id,
                    title: title,
                    detail: composedDetail,
                    questions: [],
                    resolution: nil
                )
            ))
            status = .waitingApproval
            effect.openedRequest = OpenedRuntimeRequestEffect(
                kind: .permission,
                requestID: id,
                title: title,
                detail: composedDetail,
                questions: []
            )

        case .userInputRequested(let id, let title, let questions):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            let resolvedTitle = (title?.isEmpty == false)
                ? title!
                : (questions.first?.header ?? questions.first?.question ?? "Input Required")
            let reqItemID = Self.stableDeltaItemID(turnID: self.id, namespace: "runtimeRequest", key: id, existingItems: items)
            items.append(AgentTurnItem(
                id: reqItemID,
                createdAt: now,
                kind: .runtimeRequest(
                    requestID: id,
                    title: resolvedTitle,
                    detail: nil,
                    questions: questions,
                    resolution: nil
                )
            ))
            status = .waitingApproval
            effect.openedRequest = OpenedRuntimeRequestEffect(
                kind: .userInput,
                requestID: id,
                title: resolvedTitle,
                detail: nil,
                questions: questions
            )

        case .usageUpdated(let incoming):
            trace = (trace ?? MessageTraceUsage()).merging(
                incoming,
                fallbackToolCallsCount: countUniqueToolCalls(),
                fallbackStopReason: existingStopReason
            )

        case .taskStepsUpdated(let steps):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            taskSteps = steps

        case .subagentUpdated(let payload):
            if let toolCallID = payload.parentToolCallID, !toolCallID.isEmpty {
                items.removeAll { item in
                    if case .toolCall(let existingID, _, _, _, _, _, _, _) = item.kind {
                        return existingID == toolCallID
                    }
                    return false
                }
            }
            if let idx = items.firstIndex(where: {
                if case .subagent(let existingID, _, _, _, _, _, _, _, _, _, _, _, _) = $0.kind {
                    return existingID == payload.subagentID
                }
                return false
            }), case .subagent(
                _, let prevTitle, let prevRole, let prevType, let prevModel,
                _, let prevPrompt, let prevResult, let prevError,
                let prevChildTID, let prevChildSID, let prevUsage, let prevDur
            ) = items[idx].kind {
                let resolvedTitle = (payload.title?.isEmpty == false) ? payload.title! : prevTitle
                items[idx].kind = .subagent(
                    id: payload.subagentID,
                    title: resolvedTitle,
                    role: payload.role ?? prevRole,
                    agentType: payload.agentType ?? prevType,
                    modelID: payload.modelID ?? prevModel,
                    status: payload.status,
                    prompt: payload.prompt ?? prevPrompt,
                    resultText: payload.resultText ?? prevResult,
                    errorMessage: payload.errorMessage ?? prevError,
                    childThreadID: prevChildTID,
                    childSessionID: payload.childSessionID ?? prevChildSID,
                    usage: payload.usage ?? prevUsage,
                    durationMs: payload.durationMs ?? prevDur
                )
            } else {
                closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
                let fallbackTitle = AgentThreadRecord.resolvedSubagentFallbackTitle(
                    title: payload.title,
                    role: payload.role,
                    prompt: payload.prompt,
                    agentType: payload.agentType
                ).title
                let subItemID = Self.stableDeltaItemID(turnID: self.id, namespace: "subagent", key: payload.subagentID, existingItems: items)
                items.append(AgentTurnItem(
                    id: subItemID,
                    createdAt: now,
                    kind: .subagent(
                        id: payload.subagentID,
                        title: fallbackTitle,
                        role: payload.role,
                        agentType: payload.agentType,
                        modelID: payload.modelID,
                        status: payload.status,
                        prompt: payload.prompt,
                        resultText: payload.resultText,
                        errorMessage: payload.errorMessage,
                        childThreadID: nil,
                        childSessionID: payload.childSessionID,
                        usage: payload.usage,
                        durationMs: payload.durationMs
                    )
                ))
            }

        case .slashCommandsUpdated, .subagentChildEvent, .swarmBoardUpdated:
            break

        case .statusNote(let note):
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                items.append(AgentTurnItem(createdAt: now, kind: .statusNote(text: trimmed, isError: false)))
            }

        case .turnCompleted(let stopReason):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            finalizeRunningToolsOnTurnCompletion(
                stopReason: stopReason,
                toolStartTimes: toolStartTimes,
                now: now
            )
            effect.reportedStopReason = stopReason

        case .turnFailed(let message):
            closeActiveThinking(thinkingStartedAt: &effect.thinkingStartedAt, now: now)
            effect.reportedFailure = message
            items.append(AgentTurnItem(createdAt: now, kind: .error(message)))
        }

        return effect
    }

    /// Replaces the turn's streamed assistant Markdown with a finalized/cleaned Markdown document while preserving
    /// preceding thinking, tool-call, and status-note items.
    mutating func setFinalAssistantMarkdown(_ markdown: String, at now: Date = Date()) {
        assistantMarkdown = markdown
        items.removeAll { item in
            if case .markdown = item.kind { return true }
            return false
        }
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items.append(AgentTurnItem(createdAt: now, kind: .markdown(text: markdown)))
        }
    }

    /// Generates a deterministic UUID scoped to `(turnID, namespace, key)` so engine and UI delta
    /// applications assign identical item IDs and never trigger DOM/SwiftUI row churn on snapshots.
    static func stableDeltaItemID(
        turnID: UUID,
        namespace: String,
        key: String,
        existingItems: [AgentTurnItem]
    ) -> UUID {
        let seed = "dif.turnItem.v1|\(turnID.uuidString)|\(namespace)|\(key)"
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        var bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], (digest[6] & 0x0F) | 0x50, digest[7],
            (digest[8] & 0x3F) | 0x80, digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        let candidate = withUnsafeBytes(of: &bytes) { raw in
            raw.load(as: UUID.self)
        }
        if !existingItems.contains(where: { $0.id == candidate }) {
            return candidate
        }
        return UUID()
    }

    private enum ReconciliationSlot: Hashable {
        case toolCall(String)
        case subagent(String)
        case runtimeRequest(String)
        case userSteer(Int64, String)
        case thinking
        case markdown
        case statusNote(String)
        case error(String)

        init(_ kind: AgentTurnItem.Kind) {
            switch kind {
            case .toolCall(let id, _, _, _, _, _, _, _):
                self = .toolCall(id)
            case .subagent(let id, _, _, _, _, _, _, _, _, _, _, _, _):
                self = .subagent(id)
            case .runtimeRequest(let reqID, _, _, _, _):
                self = .runtimeRequest(reqID)
            case .userSteerMessage(let text, _, _, let ts):
                self = .userSteer(Int64((ts.timeIntervalSince1970 * 1000).rounded()), text)
            case .thinking:
                self = .thinking
            case .markdown:
                self = .markdown
            case .statusNote(let text, _):
                self = .statusNote(text)
            case .error(let msg):
                self = .error(msg)
            }
        }
    }

    /// Reconciles item IDs against a previously rendered turn so incoming `.threadUpdated` snapshots
    /// (e.g. mid-turn subagent updates) keep existing tool/thinking/markdown row identities stable.
    func preservingItemIDs(from previous: AgentTurnRecord) -> AgentTurnRecord {
        guard !items.isEmpty, !previous.items.isEmpty else { return self }

        var previousByID: [UUID: AgentTurnItem] = Dictionary(minimumCapacity: previous.items.count)
        for item in previous.items {
            previousByID[item.id] = item
        }

        var updated = self
        var usedIDs = Set<UUID>()
        usedIDs.reserveCapacity(items.count)
        var matchedIndices = Set<Int>()
        matchedIndices.reserveCapacity(items.count)

        for idx in updated.items.indices {
            let item = updated.items[idx]
            if let prevItem = previousByID[item.id],
               ReconciliationSlot(prevItem.kind) == ReconciliationSlot(item.kind),
               !usedIDs.contains(item.id) {
                usedIDs.insert(item.id)
                matchedIndices.insert(idx)
            }
        }

        var availableBySlot: [ReconciliationSlot: [UUID]] = [:]
        for prevItem in previous.items where !usedIDs.contains(prevItem.id) {
            availableBySlot[ReconciliationSlot(prevItem.kind), default: []].append(prevItem.id)
        }
        var cursors: [ReconciliationSlot: Int] = [:]

        for idx in updated.items.indices where !matchedIndices.contains(idx) {
            let slot = ReconciliationSlot(updated.items[idx].kind)
            if let list = availableBySlot[slot] {
                var cursor = cursors[slot] ?? 0
                while cursor < list.count && usedIDs.contains(list[cursor]) {
                    cursor += 1
                }
                if cursor < list.count {
                    let preservedID = list[cursor]
                    cursors[slot] = cursor + 1
                    updated.items[idx].id = preservedID
                    usedIDs.insert(preservedID)
                    continue
                }
                cursors[slot] = cursor
            }
            if usedIDs.contains(updated.items[idx].id) {
                updated.items[idx].id = UUID()
            }
            usedIDs.insert(updated.items[idx].id)
        }

        return updated
    }
}

extension AgentThreadRecord {
    /// Preserves existing UI `AgentTurnItem.id` values across matching turns when applying snapshots.
    func preservingExistingItemIDs(from previous: AgentThreadRecord) -> AgentThreadRecord {
        guard !turns.isEmpty, !previous.turns.isEmpty else { return self }
        let previousTurnsByID = Dictionary(uniqueKeysWithValues: previous.turns.map { ($0.id, $0) })
        var updated = self
        for idx in updated.turns.indices {
            if let prevTurn = previousTurnsByID[updated.turns[idx].id] {
                updated.turns[idx] = updated.turns[idx].preservingItemIDs(from: prevTurn)
            }
        }
        return updated
    }
}

/// Fast `AgentTurnRecord` equality check verifying every stored property with O(1) COW storage short-circuiting
/// on `items`, `changedFiles`, `attachments`, and `taskSteps`.
func turnsEqualFast(_ lhs: AgentTurnRecord, _ rhs: AgentTurnRecord) -> Bool {
    guard lhs.id == rhs.id,
          lhs.clientMessageID == rhs.clientMessageID,
          lhs.status == rhs.status,
          lhs.items.count == rhs.items.count,
          lhs.changedFiles.count == rhs.changedFiles.count,
          lhs.attachments.count == rhs.attachments.count,
          lhs.taskSteps.count == rhs.taskSteps.count,
          lhs.userMessage.utf8.count == rhs.userMessage.utf8.count,
          lhs.assistantMarkdown.utf8.count == rhs.assistantMarkdown.utf8.count,
          lhs.thinkingText.utf8.count == rhs.thinkingText.utf8.count,
          lhs.finishedAt == rhs.finishedAt,
          lhs.startedAt == rhs.startedAt,
          lhs.checkpointID == rhs.checkpointID,
          (lhs.rawSnapshotChangedPaths == nil) == (rhs.rawSnapshotChangedPaths == nil),
          lhs.rawSnapshotChangedPaths?.count == rhs.rawSnapshotChangedPaths?.count,
          lhs.isAutoResumeContinuation == rhs.isAutoResumeContinuation,
          lhs.providerTurnID == rhs.providerTurnID,
          lhs.providerAssistantMessageID == rhs.providerAssistantMessageID,
          lhs.thinkingDurationSeconds == rhs.thinkingDurationSeconds,
          lhs.interactionMode == rhs.interactionMode,
          lhs.runtimeMode == rhs.runtimeMode,
          lhs.providerSessionID == rhs.providerSessionID,
          lhs.modelSelection == rhs.modelSelection,
          lhs.handover == rhs.handover,
          lhs.trace == rhs.trace,
          lhs.composerContext == rhs.composerContext,
          lhs.skillExtraction == rhs.skillExtraction,
          lhs.userMessage == rhs.userMessage,
          lhs.fullPrompt == rhs.fullPrompt,
          lhs.assistantMarkdown == rhs.assistantMarkdown,
          lhs.thinkingText == rhs.thinkingText else {
        return false
    }
    if !arraysShareIdenticalStorage(lhs.items, rhs.items), lhs.items != rhs.items {
        return false
    }
    if !arraysShareIdenticalStorage(lhs.changedFiles, rhs.changedFiles), lhs.changedFiles != rhs.changedFiles {
        return false
    }
    if !arraysShareIdenticalStorage(lhs.attachments, rhs.attachments), lhs.attachments != rhs.attachments {
        return false
    }
    if !arraysShareIdenticalStorage(lhs.taskSteps, rhs.taskSteps), lhs.taskSteps != rhs.taskSteps {
        return false
    }
    if let lhsRaw = lhs.rawSnapshotChangedPaths, let rhsRaw = rhs.rawSnapshotChangedPaths,
       !arraysShareIdenticalStorage(lhsRaw, rhsRaw), lhsRaw != rhsRaw {
        return false
    }
    return true
}

/// Fast `AgentThreadRecord` equality check verifying every stored property with O(1) COW storage short-circuiting
/// on `turns` and element-wise `turnsEqualFast` fallback.
func threadsEqualFast(_ lhs: AgentThreadRecord?, _ rhs: AgentThreadRecord?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil):
        return true
    case let (l?, r?):
        guard l.id == r.id,
              l.isBodyHydrated == r.isBodyHydrated,
              l.indexedTurnCount == r.indexedTurnCount,
              l.indexedQueuedMessageCount == r.indexedQueuedMessageCount,
              l.indexedPendingInputKind == r.indexedPendingInputKind,
              l.indexedSubagentCount == r.indexedSubagentCount,
              l.indexedActiveSubagentCount == r.indexedActiveSubagentCount,
              l.updatedAt == r.updatedAt,
              l.createdAt == r.createdAt,
              l.isRunning == r.isRunning,
              l.hasUnread == r.hasUnread,
              l.isPinned == r.isPinned,
              l.pinnedAt == r.pinnedAt,
              l.isArchived == r.isArchived,
              l.isStowed == r.isStowed,
              l.isMuted == r.isMuted,
              l.dailyResetKeepFirstTurnEnabled == r.dailyResetKeepFirstTurnEnabled,
              l.lastDailyResetDateKey == r.lastDailyResetDateKey,
              l.hasCustomTitle == r.hasCustomTitle,
              l.titleNeedsRefinement == r.titleNeedsRefinement,
              l.origin == r.origin,
              l.settledOverride == r.settledOverride,
              l.settledAt == r.settledAt,
              l.unsettledAt == r.unsettledAt,
              l.latestTurnStatus == r.latestTurnStatus,
              l.turns.count == r.turns.count,
              l.queuedMessages.count == r.queuedMessages.count,
              l.title == r.title,
              l.branch == r.branch,
              l.projectID == r.projectID,
              l.repoRootPath == r.repoRootPath,
              l.worktreePath == r.worktreePath,
              l.providerSessionID == r.providerSessionID,
              l.providerInstanceID == r.providerInstanceID,
              l.scheduledTaskID == r.scheduledTaskID,
              l.parentThreadID == r.parentThreadID,
              l.spawnedByThreadID == r.spawnedByThreadID,
              l.personaID == r.personaID,
              l.interactionMode == r.interactionMode,
              l.runtimeMode == r.runtimeMode,
              l.cliControlMode == r.cliControlMode,
              l.autoReviewOnFinish == r.autoReviewOnFinish,
              l.autoReviewPromptPresetID == r.autoReviewPromptPresetID,
              l.lastReviewedTurnID == r.lastReviewedTurnID,
              l.sideChatForkBoundaryTurnCount == r.sideChatForkBoundaryTurnCount,
              l.sideChatUsedNativeFork == r.sideChatUsedNativeFork,
              l.pendingSessionRebuildReason == r.pendingSessionRebuildReason,
              l.pendingNativeRollbackAssistantMessageID == r.pendingNativeRollbackAssistantMessageID,
              l.pendingForkSourceSessionID == r.pendingForkSourceSessionID,
              l.pendingForkResumeAtMessageID == r.pendingForkResumeAtMessageID,
              l.forkedFromThreadID == r.forkedFromThreadID,
              l.forkedFromTurnID == r.forkedFromTurnID,
              l.usedNativeFork == r.usedNativeFork,
              l.stashedProviderSession == r.stashedProviderSession,
              l.sideChatSourceQuote == r.sideChatSourceQuote,
              l.modelSelection == r.modelSelection,
              l.subagentMetadata == r.subagentMetadata,
              l.questionDraftsByRequestID == r.questionDraftsByRequestID,
              l.swarmBoardState == r.swarmBoardState,
              l.reviewMetadata == r.reviewMetadata,
              l.groupingMetadata == r.groupingMetadata else {
            return false
        }
        if !arraysShareIdenticalStorage(l.queuedMessages, r.queuedMessages),
           l.queuedMessages != r.queuedMessages {
            return false
        }
        if arraysShareIdenticalStorage(l.turns, r.turns) {
            return true
        }
        for idx in l.turns.indices {
            if !turnsEqualFast(l.turns[idx], r.turns[idx]) {
                return false
            }
        }
        return true
    default:
        return false
    }
}

/// Conformance for thread projections that participate in pinned-first ordering.
protocol ThreadPinSortable {
    var id: UUID { get }
    var isPinned: Bool { get }
    var pinnedAt: Date? { get }
    var updatedAt: Date { get }
}

extension ThreadPinSortable {
    var pinSortKey: ThreadSortOrder.PinKey? {
        isPinned ? ThreadSortOrder.PinKey(date: pinnedAt ?? updatedAt, id: id.uuidString) : nil
    }
}

/// Shared ordering helper ensuring pinned threads always appear before unpinned threads
/// and are strictly ordered by pin order (earliest pinned first), while unpinned threads
/// keep their existing ordering comparator.
enum ThreadSortOrder {
    struct PinKey: Comparable, Sendable {
        let date: Date
        let id: String

        static func < (lhs: PinKey, rhs: PinKey) -> Bool {
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.id < rhs.id
        }
    }

    static func areInOrder(
        lhsPin: PinKey?,
        rhsPin: PinKey?,
        unpinnedComparator: () -> Bool
    ) -> Bool {
        switch (lhsPin, rhsPin) {
        case let (l?, r?):
            return l < r
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return unpinnedComparator()
        }
    }

    static func standard<T: ThreadPinSortable>(_ lhs: T, _ rhs: T) -> Bool {
        areInOrder(lhsPin: lhs.pinSortKey, rhsPin: rhs.pinSortKey) {
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

/// Persistent thread aggregate combining provider session state, turns, queue, and DiffCode project/worktree links.
struct AgentThreadRecord: Identifiable, Codable, Equatable, Hashable, Sendable, ThreadPinSortable {
    var id: UUID = UUID()
    var title: String
    var origin: AgentThreadOrigin = .chat
    var projectID: UUID? = nil
    var repoRootPath: String? = nil
    var worktreePath: String? = nil
    var branch: String? = nil
    var providerSessionID: String? = nil
    var providerInstanceID: String? = nil
    var modelSelection: ModelSelection = ModelSelection()
    var runtimeMode: RuntimeMode = .approvalRequired
    var interactionMode: InteractionMode = .default
    /// Per-thread switch controlling whether the agent can see and use the local `dif` CLI.
    var cliControlMode: CLIControlMode = .off
    /// When `true`, automatically starts an AI code review after this thread finishes with modified files.
    /// Enabling this switch also switches `cliControlMode` to `.enabled`; lowering `cliControlMode` disables it.
    var autoReviewOnFinish: Bool = false
    /// Optional review prompt preset ID to use when `autoReviewOnFinish` triggers (`nil` uses the current default preset).
    var autoReviewPromptPresetID: UUID? = nil
    /// Persisted watermark of the latest turn already covered by a code review (or skipped as clean/review-dispatched),
    /// surviving app restarts so follow-up read-only questions never re-trigger auto-review for already-reviewed edits.
    var lastReviewedTurnID: UUID? = nil
    var turns: [AgentTurnRecord] = []
    var queuedMessages: [QueuedThreadMessage] = []
    var isPinned: Bool = false
    /// Timestamp when this thread was pinned; pinned threads are ordered strictly ascending by `pinnedAt`
    /// (earliest pinned first), unaffected by subsequent message/activity updates.
    var pinnedAt: Date? = nil
    var isArchived: Bool = false
    /// Whether this active thread is manually stowed into the collapsed sidebar group row.
    var isStowed: Bool = false
    /// Whether normal completion alerts/unread indicators are muted while errors and user-input prompts still alert.
    var isMuted: Bool = false
    /// Whether this thread automatically resets daily (00:00 local time) to keep only its first turn.
    var dailyResetKeepFirstTurnEnabled: Bool = false
    /// Local calendar date key (`yyyy-MM-dd`) recording the most recent automatic reset or opt-in baseline day.
    var lastDailyResetDateKey: String? = nil
    var hasUnread: Bool = false
    var isRunning: Bool = false
    var latestTurnStatus: AgentTurnStatus? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var scheduledTaskID: UUID? = nil
    var settledOverride: AgentThreadSettledOverride? = nil
    var settledAt: Date? = nil
    var unsettledAt: Date? = nil
    var parentThreadID: UUID? = nil
    /// Non-nil when this thread was spawned as a child DiffCode session by another agent session via `dif` CLI.
    var spawnedByThreadID: UUID? = nil
    var sideChatSourceQuote: String? = nil
    var subagentMetadata: AgentSubagentMetadata? = nil
    var personaID: String? = nil
    var hasCustomTitle: Bool = false
    var titleNeedsRefinement: Bool = false
    var questionDraftsByRequestID: [String: RuntimeRequestDraft] = [:]
    /// Non-nil when the underlying provider session was explicitly cleared and the next turn will create a fresh session.
    var pendingSessionRebuildReason: String? = nil
    /// Snapshot of the pre-switch provider session preserved while the user browses another provider before sending.
    var stashedProviderSession: StashedProviderSession? = nil
    /// Number of parent turns already inherited when a `.sideChat` thread forked (used to slice post-fork parent delta).
    var sideChatForkBoundaryTurnCount: Int? = nil
    /// Whether this `.sideChat` thread already succeeded in native session forking (`true`) or needs portable history (`false`/`nil`).
    var sideChatUsedNativeFork: Bool? = nil
    /// Provider-native assistant message UUID to pass to `--resume-session-at` on the next turn after a Claude rollback.
    var pendingNativeRollbackAssistantMessageID: String? = nil
    /// Latest Antigravity Swarm board state captured for this parent thread.
    var swarmBoardState: SwarmBoardState? = nil
    /// Persisted code-review metadata when `origin == .review`.
    var reviewMetadata: AgentReviewThreadMetadata? = nil
    /// Persisted grouping-session metadata when `origin == .grouping`.
    var groupingMetadata: AgentGroupingThreadMetadata? = nil
    /// Source thread ID when this thread was created via `forkThread`.
    var forkedFromThreadID: UUID? = nil
    /// Boundary turn ID in the source thread when created via `forkThread` (or `nil` when forked from an empty thread).
    var forkedFromTurnID: UUID? = nil
    /// Whether this forked thread resolved native session forking (`true`) or fell back to portable handoff (`false`).
    var usedNativeFork: Bool? = nil
    /// Deferred native fork source session ID (e.g. Claude `--resume <id> --fork-session`) awaiting the fork's first turn.
    var pendingForkSourceSessionID: String? = nil
    /// Optional assistant message UUID passed as `--resume-session-at` together with `pendingForkSourceSessionID`.
    var pendingForkResumeAtMessageID: String? = nil
    /// Non-persisted runtime flag indicating whether `turns` and full payload have been hydrated from `<id>.json`.
    /// Stubs constructed from `ThreadIndexEntry` set this to `false` and must never overwrite disk storage.
    var isBodyHydrated: Bool = true
    /// Non-persisted turn count carried by lightweight index stubs before on-demand body hydration.
    var indexedTurnCount: Int? = nil
    /// Non-persisted queued message count carried by lightweight index stubs before on-demand body hydration.
    var indexedQueuedMessageCount: Int? = nil
    /// Non-persisted pending input status carried by lightweight index stubs before on-demand body hydration.
    var indexedPendingInputKind: AgentThreadPendingInputKind? = nil
    /// Non-persisted total subagent count carried by lightweight index stubs before on-demand body hydration.
    var indexedSubagentCount: Int? = nil
    /// Non-persisted active subagent count carried by lightweight index stubs before on-demand body hydration.
    var indexedActiveSubagentCount: Int? = nil

    var isChildThread: Bool { origin.isChildThread }

    /// Whether this thread should show an unread indicator dot in UI lists and collapsed badges.
    /// Muted threads suppress normal completion unread dots while preserving unread error indicators.
    var showsUnreadIndicator: Bool {
        hasUnread && (!isMuted || (latestTurnStatus ?? turns.last?.status)?.isFailed == true)
    }

    /// Non-nil when this `.review` thread is linked to a specific source agent session
    /// (triggered manually from the session page or automatically via auto-review on finish).
    var reviewSourceThreadID: UUID? {
        guard origin == .review else { return nil }
        return reviewMetadata?.sourceThreadID
    }

    /// Parent thread ID when this thread should appear nested under a parent in the sidebar tree.
    var nestedParentThreadID: UUID? {
        if origin == .sideChat {
            return parentThreadID
        }
        if origin == .subagent {
            return parentThreadID ?? spawnedByThreadID
        }
        if let spawnedByThreadID {
            return spawnedByThreadID
        }
        return reviewSourceThreadID
    }

    /// True when this thread should be nested under its parent (side-chat, provider subagent,
    /// `dif`-spawned child, or session-scoped review) rather than appearing in top-level sidebar lists.
    var isNestedChildThread: Bool {
        origin.isChildThread || spawnedByThreadID != nil || reviewSourceThreadID != nil
    }

    /// True when this session was spawned as a child session (via CLI, side-chat, or provider subagent),
    /// used to prevent recursive child-session creation.
    var isAgentChildSession: Bool {
        spawnedByThreadID != nil || parentThreadID != nil || origin.isChildThread
    }

    /// True when this thread is eligible for the per-session "auto-review on finish" toggle and trigger
    /// (excludes read-only grouping/review threads and all child/subagent/side-chat sessions so child
    /// sessions can never bypass parent `cliControlMode` ceilings).
    var supportsAutoReviewOnFinish: Bool {
        origin != .review && origin != .grouping && !isAgentChildSession
    }

    /// Persisted turn count usable even for lightweight unhydrated stubs without decoding `<id>.json`.
    var persistedTurnCount: Int {
        isBodyHydrated ? turns.count : (indexedTurnCount ?? turns.count)
    }

    /// True when the thread has at least one persisted turn (safe for both hydrated records and stubs).
    var hasPersistedTurns: Bool {
        persistedTurnCount > 0
    }

    /// Queued message count usable for both hydrated records and lightweight index stubs.
    var effectiveQueuedMessageCount: Int {
        isBodyHydrated ? queuedMessages.count : (indexedQueuedMessageCount ?? queuedMessages.count)
    }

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
        var createdAt: Date? = nil
        var updatedAt: Date? = nil
    }

    /// Lightweight value fingerprint for `.subagent` entries that holds zero references to `[AgentTurnRecord]`,
    /// preserving Swift Copy-on-Write unique references during high-frequency streaming mutations.
    private struct SubagentFingerprint: Equatable {
        var turnsCount: Int
        var subagentItemCount: Int
        var primaryHash: Int
        var secondaryHash: UInt64

        static func compute(from turns: [AgentTurnRecord]) -> SubagentFingerprint? {
            var subagentCount = 0
            var hasher = Hasher()
            var fnv: UInt64 = 14_695_981_039_346_656_037
            @inline(__always)
            func mix(_ value: UInt64) {
                fnv ^= value
                fnv &*= 1_099_511_628_211
            }

            hasher.combine(turns.count)
            for turn in turns {
                for item in turn.items {
                    if case let .subagent(
                        id, title, role, agentType, modelID, status, prompt, resultText, errorMessage,
                        childThreadID, childSessionID, usage, durationMs
                    ) = item.kind {
                        subagentCount += 1
                        hasher.combine(turn.id)
                        hasher.combine(turn.finishedAt?.timeIntervalSinceReferenceDate)
                        hasher.combine(item.id)
                        hasher.combine(item.createdAt.timeIntervalSinceReferenceDate)
                        hasher.combine(id)
                        hasher.combine(title)
                        hasher.combine(role)
                        hasher.combine(agentType)
                        hasher.combine(modelID)
                        hasher.combine(status)
                        hasher.combine(prompt)
                        hasher.combine(resultText)
                        hasher.combine(errorMessage)
                        hasher.combine(childThreadID)
                        hasher.combine(childSessionID)
                        hasher.combine(usage)
                        hasher.combine(durationMs)

                        mix(UInt64(bitPattern: Int64(id.utf8.count)))
                        mix(UInt64(bitPattern: Int64(title.utf8.count)))
                        mix(UInt64(bitPattern: Int64(status.rawValue.utf8.count)))
                        for b in status.rawValue.utf8 { mix(UInt64(b)) }
                        mix(UInt64(bitPattern: Int64(resultText?.utf8.count ?? -1)))
                        mix(UInt64(bitPattern: Int64(errorMessage?.utf8.count ?? -1)))
                        mix(UInt64(bitPattern: Int64(durationMs ?? -1)))
                        mix(UInt64(bitPattern: Int64(usage?.totalTokens ?? -1)))
                    }
                }
            }
            guard subagentCount > 0 else { return nil }
            return SubagentFingerprint(
                turnsCount: turns.count,
                subagentItemCount: subagentCount,
                primaryHash: hasher.finalize(),
                secondaryHash: fnv
            )
        }
    }

    private final class SubagentEntriesCache: @unchecked Sendable {
        static let shared = SubagentEntriesCache()
        private let lock = NSLock()
        private var entriesByThreadID: [UUID: (fingerprint: SubagentFingerprint, entries: [SubagentEntry])] = [:]
        private var order: [UUID] = []
        private var head = 0
        private let maxEntries = 128

        func get(threadID: UUID, fingerprint: SubagentFingerprint) -> [SubagentEntry]? {
            lock.lock()
            defer { lock.unlock() }
            guard let cached = entriesByThreadID[threadID],
                  cached.fingerprint == fingerprint else {
                return nil
            }
            return cached.entries
        }

        func set(_ result: [SubagentEntry], threadID: UUID, fingerprint: SubagentFingerprint) {
            lock.lock()
            defer { lock.unlock() }
            if entriesByThreadID[threadID] == nil {
                while entriesByThreadID.count >= maxEntries, head < order.count {
                    let oldest = order[head]
                    head += 1
                    entriesByThreadID.removeValue(forKey: oldest)
                }
                if head >= maxEntries / 2 {
                    order.removeFirst(head)
                    head = 0
                }
                order.append(threadID)
            }
            entriesByThreadID[threadID] = (fingerprint, result)
        }
    }

    var subagentEntries: [SubagentEntry] {
        guard !turns.isEmpty,
              let fingerprint = SubagentFingerprint.compute(from: turns) else {
            return []
        }
        if let cached = SubagentEntriesCache.shared.get(threadID: id, fingerprint: fingerprint) {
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
                    let entryCreatedAt = byID[id]?.createdAt ?? item.createdAt
                    let entryUpdatedAt: Date = {
                        if let durationMs, durationMs >= 0 {
                            return max(item.createdAt, entryCreatedAt.addingTimeInterval(Double(durationMs) / 1000.0))
                        }
                        if status.isTerminal, let turnFinishedAt = turn.finishedAt {
                            return max(item.createdAt, turnFinishedAt)
                        }
                        return item.createdAt
                    }()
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
                        turnID: turn.id,
                        createdAt: entryCreatedAt,
                        updatedAt: entryUpdatedAt
                    )
                }
            }
        }
        let result = orderedIDs.compactMap { byID[$0] }
        SubagentEntriesCache.shared.set(result, threadID: id, fingerprint: fingerprint)
        return result
    }

    /// True when this thread retains any active running/streaming/waiting/unfinalized state needing recovery or settling.
    var hasUnsettledRuntimeState: Bool {
        if isRunning
            || latestTurnStatus?.isActive == true
            || subagentMetadata?.status.isActive == true
            || swarmBoardState?.needsFinalization == true {
            return true
        }
        return turns.contains { $0.status.isActive || $0.hasActiveItems }
    }

    /// Settles active turns, in-flight timeline items (thinking/toolCall/subagent/runtimeRequest), question drafts,
    /// subagent metadata, and Swarm board state in one shared routine used by `ThreadStore` and `OrchestrationEngine`.
    @discardableResult
    mutating func settleActiveState(
        markSettled: Bool,
        interruptionNote: String? = nil,
        at now: Date = Date()
    ) -> Bool {
        var mutated = false
        if markSettled && hasUnread {
            hasUnread = false
            mutated = true
        }
        if isRunning {
            isRunning = false
            mutated = true
        }
        if !questionDraftsByRequestID.isEmpty {
            questionDraftsByRequestID.removeAll()
            mutated = true
        }
        for idx in turns.indices {
            let wasActive = turns[idx].status.isActive
            guard wasActive || turns[idx].hasActiveItems else { continue }
            turns[idx].cancelActiveItems(at: now)
            if wasActive {
                turns[idx].status = .cancelled
                turns[idx].finishedAt = turns[idx].finishedAt ?? now
                if let interruptionNote, !interruptionNote.isEmpty {
                    let alreadyNoted = turns[idx].items.last.map {
                        if case .statusNote(let text, _) = $0.kind {
                            return text == interruptionNote
                        }
                        return false
                    } ?? false
                    if !alreadyNoted {
                        turns[idx].items.append(AgentTurnItem(
                            createdAt: now,
                            kind: .statusNote(text: interruptionNote, isError: false)
                        ))
                    }
                }
            }
            mutated = true
        }
        if let lastStatus = latestTurnStatus, lastStatus.isActive {
            latestTurnStatus = .cancelled
            mutated = true
        }
        if var meta = subagentMetadata, meta.status.isActive {
            meta.status = .cancelled
            meta.finishedAt = meta.finishedAt ?? now
            subagentMetadata = meta
            mutated = true
        }
        if let boardState = swarmBoardState, boardState.needsFinalization {
            swarmBoardState = boardState.finalizedForEndedSession()
            mutated = true
        }
        if markSettled {
            if settledOverride != .settled {
                settledOverride = .settled
                settledAt = now
                mutated = true
            } else if settledAt == nil {
                settledAt = now
                mutated = true
            }
        }
        if mutated {
            updatedAt = now
        }
        return mutated
    }

    var isSettled: Bool {
        if isRunning || hasUnread || latestTurnStatus == .waitingApproval || effectiveQueuedMessageCount > 0 {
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
        if !isBodyHydrated {
            if let indexedPendingInputKind {
                return indexedPendingInputKind
            }
            return latestTurnStatus == .waitingApproval ? .approval : nil
        }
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

    /// Computes total and active deduplicated subagent counts from a turn list without allocating full `SubagentEntry` values.
    static func subagentCounts(for turns: [AgentTurnRecord]) -> (total: Int, active: Int) {
        guard !turns.isEmpty else { return (0, 0) }
        var latestStatusByID: [String: AgentSubagentStatus]? = nil
        for turn in turns {
            for item in turn.items {
                if case let .subagent(id, _, _, _, _, status, _, _, _, _, _, _, _) = item.kind {
                    if latestStatusByID == nil { latestStatusByID = [:] }
                    latestStatusByID?[id] = status
                }
            }
        }
        guard let map = latestStatusByID else { return (0, 0) }
        var active = 0
        for status in map.values where status.isActive {
            active += 1
        }
        return (map.count, active)
    }

    /// Subagent total/active counts usable for both hydrated records and lightweight index stubs.
    var subagentCounts: (total: Int, active: Int) {
        if !isBodyHydrated {
            return (indexedSubagentCount ?? 0, indexedActiveSubagentCount ?? 0)
        }
        return Self.subagentCounts(for: turns)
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
        case cliControlMode
        case autoReviewOnFinish
        case autoReviewPromptPresetID
        case lastReviewedTurnID
        case turns
        case queuedMessages
        case isPinned
        case pinnedAt
        case isArchived
        case isStowed
        case isMuted
        case dailyResetKeepFirstTurnEnabled
        case lastDailyResetDateKey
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
        case spawnedByThreadID
        case sideChatSourceQuote
        case subagentMetadata
        case personaID
        case hasCustomTitle
        case titleNeedsRefinement
        case questionDraftsByRequestID
        case pendingSessionRebuildReason
        case stashedProviderSession
        case sideChatForkBoundaryTurnCount
        case sideChatUsedNativeFork
        case pendingNativeRollbackAssistantMessageID
        case swarmBoardState
        case reviewMetadata
        case groupingMetadata
        case forkedFromThreadID
        case forkedFromTurnID
        case usedNativeFork
        case pendingForkSourceSessionID
        case pendingForkResumeAtMessageID
    }
}

/// Aggregated rollback scope from a selected turn through the latest turn of a thread.
struct TurnRollbackScope: Equatable, Sendable {
    let turnIndex: Int
    let turnNumber: Int
    let turn: AgentTurnRecord
    let affectedFiles: [TurnChangedFile]
    let includesSubsequentTurnChanges: Bool
    let checkpointCandidateTurnIDs: [UUID]
    let hasAvailableCheckpointMetadata: Bool

    var canRollbackFiles: Bool {
        !affectedFiles.isEmpty && hasAvailableCheckpointMetadata
    }
}

extension AgentThreadRecord {
    struct StashedProviderSession: Codable, Equatable, Hashable, Sendable {
        var provider: T3ProviderKind
        var instanceID: String? = nil
        var providerSessionID: String? = nil
        var pendingNativeRollbackAssistantMessageID: String? = nil
        var pendingForkSourceSessionID: String? = nil
        var pendingForkResumeAtMessageID: String? = nil
    }

    struct RestorableProviderSessionResolution: Equatable, Sendable {
        var providerSessionID: String?
        var pendingNativeRollbackAssistantMessageID: String?
        var pendingForkSourceSessionID: String? = nil
        var pendingForkResumeAtMessageID: String? = nil
        var canRestore: Bool
    }

    func lastTurnMatchesProviderAndInstance(_ target: ModelSelection) -> Bool {
        guard let lastModel = turns.last?.modelSelection else { return false }
        return lastModel.sameProviderAndInstance(as: target)
    }

    /// Resolves whether switching to `target` can restore an unreplaced session (either stashed during
    /// an unexecuted provider switch or matching the latest executed turn), without clearing structural
    /// rebuild reasons such as `worktree_changed`, `fork`, `rollback`, or `rewind`.
    func resolveRestorableProviderSession(
        for target: ModelSelection,
        suspendedSessionID: String? = nil,
        hasRestoredLiveSession: Bool = false
    ) -> RestorableProviderSessionResolution {
        guard !turns.isEmpty else {
            return RestorableProviderSessionResolution(
                providerSessionID: nil,
                pendingNativeRollbackAssistantMessageID: nil,
                canRestore: false
            )
        }
        guard pendingSessionRebuildReason == nil || pendingSessionRebuildReason == TurnHandoverInfo.providerSwitchReason else {
            return RestorableProviderSessionResolution(
                providerSessionID: nil,
                pendingNativeRollbackAssistantMessageID: nil,
                canRestore: false
            )
        }

        let targetInstance = ProviderRegistry.effectiveInstanceID(target.instanceID, for: target.provider)

        if let stashed = stashedProviderSession {
            let stashedInstance = ProviderRegistry.effectiveInstanceID(stashed.instanceID, for: stashed.provider)
            guard stashed.provider == target.provider && stashedInstance == targetInstance else {
                return RestorableProviderSessionResolution(
                    providerSessionID: nil,
                    pendingNativeRollbackAssistantMessageID: nil,
                    canRestore: false
                )
            }
            let sid = TurnHandoverInfo.normalizedNonEmpty(stashed.providerSessionID)
                ?? TurnHandoverInfo.normalizedNonEmpty(suspendedSessionID)
            let rollbackMessageID = TurnHandoverInfo.normalizedNonEmpty(stashed.pendingNativeRollbackAssistantMessageID)
            let forkSourceID = TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkSourceSessionID)
            let forkResumeAtID = TurnHandoverInfo.normalizedNonEmpty(stashed.pendingForkResumeAtMessageID)
            return RestorableProviderSessionResolution(
                providerSessionID: sid,
                pendingNativeRollbackAssistantMessageID: rollbackMessageID,
                pendingForkSourceSessionID: forkSourceID,
                pendingForkResumeAtMessageID: forkResumeAtID,
                canRestore: sid != nil || forkSourceID != nil || hasRestoredLiveSession
            )
        }

        guard lastTurnMatchesProviderAndInstance(target) else {
            return RestorableProviderSessionResolution(
                providerSessionID: nil,
                pendingNativeRollbackAssistantMessageID: nil,
                canRestore: false
            )
        }

        var resolvedSID = TurnHandoverInfo.normalizedNonEmpty(suspendedSessionID)
        if resolvedSID == nil {
            for turn in turns.reversed() {
                if let forkBoundaryTurnID = forkedFromTurnID, turn.id == forkBoundaryTurnID {
                    break
                }
                guard let turnModel = turn.modelSelection,
                      turnModel.sameProviderAndInstance(as: target) else {
                    break
                }
                if let sid = TurnHandoverInfo.normalizedNonEmpty(turn.providerSessionID) {
                    resolvedSID = sid
                    break
                }
            }
        }
        let forkSourceID = TurnHandoverInfo.normalizedNonEmpty(pendingForkSourceSessionID)
        let forkResumeAtID = TurnHandoverInfo.normalizedNonEmpty(pendingForkResumeAtMessageID)
        let canRestore = resolvedSID != nil
            || forkSourceID != nil
            || (hasRestoredLiveSession && pendingSessionRebuildReason == TurnHandoverInfo.providerSwitchReason)
        return RestorableProviderSessionResolution(
            providerSessionID: resolvedSID,
            pendingNativeRollbackAssistantMessageID: TurnHandoverInfo.normalizedNonEmpty(pendingNativeRollbackAssistantMessageID),
            pendingForkSourceSessionID: forkSourceID,
            pendingForkResumeAtMessageID: forkResumeAtID,
            canRestore: canRestore
        )
    }

    func resolveOptimisticTurnSessionState(
        for target: ModelSelection
    ) -> (willRecreateSession: Bool, providerSessionID: String?, rebuildReason: String?, handover: TurnHandoverInfo?) {
        guard let prevTurn = turns.last else {
            return (false, providerSessionID, pendingSessionRebuildReason, nil)
        }
        let switchesFromCurrent = !modelSelection.sameProviderAndInstance(
            as: target,
            fallbackInstanceID: providerInstanceID
        )
        let resolvedProviderSessionID: String?
        let resolvedPendingForkSourceSessionID: String?
        let resolvedRebuildReason: String?
        if switchesFromCurrent {
            let restored = resolveRestorableProviderSession(for: target)
            if restored.canRestore {
                resolvedProviderSessionID = restored.providerSessionID
                resolvedPendingForkSourceSessionID = restored.pendingForkSourceSessionID
                resolvedRebuildReason = nil
            } else {
                resolvedProviderSessionID = nil
                resolvedPendingForkSourceSessionID = nil
                resolvedRebuildReason = pendingSessionRebuildReason ?? TurnHandoverInfo.providerSwitchReason
            }
        } else {
            resolvedProviderSessionID = providerSessionID
            resolvedPendingForkSourceSessionID = pendingForkSourceSessionID
            resolvedRebuildReason = pendingSessionRebuildReason
        }
        let hasSessionOrPendingFork = TurnHandoverInfo.normalizedNonEmpty(resolvedProviderSessionID) != nil
            || TurnHandoverInfo.normalizedNonEmpty(resolvedPendingForkSourceSessionID) != nil
        let willRecreate = !hasSessionOrPendingFork || resolvedRebuildReason != nil
        let handover = TurnHandoverInfo.resolve(
            previousModel: prevTurn.modelSelection,
            currentModel: target,
            sessionWasRecreated: willRecreate,
            rebuildReason: resolvedRebuildReason
        )
        return (willRecreate, willRecreate ? nil : resolvedProviderSessionID, resolvedRebuildReason, handover)
    }

    /// Computes the full rollback scope starting at `turnID`, aggregating all file changes from that turn
    /// through the latest turn and collecting valid pre-change checkpoint candidate turn IDs across any
    /// leading no-edit turns.
    func rollbackScope(forTurnID turnID: UUID) -> TurnRollbackScope? {
        guard let idx = turns.firstIndex(where: { $0.id == turnID }) else { return nil }
        return rollbackScope(atTurnIndex: idx)
    }

    /// Computes the full rollback scope starting at `idx`.
    func rollbackScope(atTurnIndex idx: Int) -> TurnRollbackScope? {
        guard turns.indices.contains(idx) else { return nil }
        let targetTurn = turns[idx]
        let affectedSlice = turns[idx...]
        let affectedFiles = TurnChangedFile.mergeOrdered(affectedSlice.flatMap(\.changedFiles))
        let nextIdx = turns.index(after: idx)
        let includesSubsequentTurnChanges: Bool = {
            guard nextIdx < turns.endIndex else { return false }
            let subsequentSlice = turns[nextIdx...]
            guard subsequentSlice.contains(where: { !$0.changedFiles.isEmpty }) else { return false }
            let subsequentNetFiles = TurnChangedFile.mergeOrdered(subsequentSlice.flatMap(\.changedFiles))
            return !subsequentNetFiles.isEmpty || affectedFiles != targetTurn.changedFiles
        }()

        // A pre-turn checkpoint on a later turn is an exact pre-change snapshot for `idx`
        // as long as every intervening turn before it made zero file edits.
        var candidateTurnIDs: [UUID] = []
        var hasCheckpointMetadata = false
        for candidateIdx in idx..<turns.endIndex {
            let candidate = turns[candidateIdx]
            candidateTurnIDs.append(candidate.id)
            if candidate.checkpointID != nil {
                hasCheckpointMetadata = true
            }
            if !candidate.changedFiles.isEmpty {
                break
            }
        }

        return TurnRollbackScope(
            turnIndex: idx,
            turnNumber: idx + 1,
            turn: targetTurn,
            affectedFiles: affectedFiles,
            includesSubsequentTurnChanges: includesSubsequentTurnChanges,
            checkpointCandidateTurnIDs: candidateTurnIDs,
            hasAvailableCheckpointMetadata: hasCheckpointMetadata
        )
    }

    /// Returns the highest turn index >= `startIdx` where a deletion ("D") cancels a file path
    /// that was previously added ("A") (including across rename chains) in a turn at or after `startIdx`.
    /// Returns `nil` when no such add-then-delete pair exists, allowing an allocation-free O(N) pass.
    private func lastCancelableDeletionIndex(startingAt startIdx: Int = 0) -> Int? {
        guard startIdx < turns.endIndex else { return nil }
        let hasAnyDeletion = turns[startIdx...].contains { turn in
            turn.changedFiles.contains { $0.statusCode.uppercased() == "D" }
        }
        guard hasAnyDeletion else { return nil }
        var addedPaths = Set<String>()
        var lastCancelableIdx: Int?
        for idx in startIdx..<turns.endIndex {
            for file in turns[idx].changedFiles {
                let code = file.statusCode.uppercased()
                if code == "A" {
                    addedPaths.insert(file.path)
                } else if code == "R",
                          let oldPath = file.oldPath,
                          !oldPath.isEmpty,
                          oldPath != file.path,
                          addedPaths.remove(oldPath) != nil {
                    addedPaths.insert(file.path)
                } else if code == "D" && addedPaths.contains(file.path) {
                    lastCancelableIdx = idx
                }
            }
        }
        return lastCancelableIdx
    }

    /// Computes `canRollbackFiles` for every turn index, matching
    /// `turns.indices.map { rollbackScope(forTurnID: turns[$0].id)?.canRollbackFiles ?? false }`.
    /// Uses a single O(N) reverse pass without allocations on the fast path; only invokes
    /// `TurnChangedFile.mergeOrdered` for trailing turns after the last guaranteed-surviving edit
    /// when an add-then-delete cancellation may empty the net file set.
    func canRollbackFilesByTurnIndex() -> [Bool] {
        guard !turns.isEmpty else { return [] }
        let lastCancelIdx = lastCancelableDeletionIndex()
        var flags = Array(repeating: false, count: turns.count)
        var hasEditsAtOrAfter = false
        var hasCheckpointInLeadingWindow = false
        var hasGuaranteedSurvivingEdit = false
        var pathsRemovedLater = Set<String>()

        for idx in turns.indices.reversed() {
            let turn = turns[idx]
            if !turn.changedFiles.isEmpty {
                hasEditsAtOrAfter = true
                if let lastCancelIdx {
                    if idx > lastCancelIdx {
                        hasGuaranteedSurvivingEdit = true
                    } else if !hasGuaranteedSurvivingEdit {
                        for file in turn.changedFiles.reversed() {
                            let code = file.statusCode.uppercased()
                            if code == "D" {
                                pathsRemovedLater.insert(file.path)
                            } else if code == "R" {
                                if pathsRemovedLater.contains(file.path) {
                                    if let oldPath = file.oldPath, !oldPath.isEmpty {
                                        pathsRemovedLater.insert(oldPath)
                                    }
                                } else {
                                    hasGuaranteedSurvivingEdit = true
                                }
                            } else if !pathsRemovedLater.contains(file.path) {
                                hasGuaranteedSurvivingEdit = true
                            }
                        }
                    }
                }
                hasCheckpointInLeadingWindow = (turn.checkpointID != nil)
            } else if turn.checkpointID != nil {
                hasCheckpointInLeadingWindow = true
            }

            guard hasEditsAtOrAfter && hasCheckpointInLeadingWindow else {
                flags[idx] = false
                continue
            }

            if lastCancelIdx == nil || hasGuaranteedSurvivingEdit {
                flags[idx] = true
            } else {
                flags[idx] = !TurnChangedFile.mergeOrdered(turns[idx...].flatMap(\.changedFiles)).isEmpty
            }
        }
        return flags
    }

    /// Lightweight check matching `rollbackScope(forTurnID: turns[idx].id)?.canRollbackFiles ?? false`.
    func canRollbackFiles(atTurnIndex idx: Int) -> Bool {
        guard turns.indices.contains(idx) else { return false }
        var hasCheckpointMetadata = false
        var firstEditIdx: Int?
        for candidateIdx in idx..<turns.endIndex {
            let candidate = turns[candidateIdx]
            if candidate.checkpointID != nil {
                hasCheckpointMetadata = true
            }
            if !candidate.changedFiles.isEmpty {
                firstEditIdx = candidateIdx
                break
            }
        }
        guard firstEditIdx != nil, hasCheckpointMetadata else {
            return false
        }
        guard let lastCancelIdx = lastCancelableDeletionIndex(startingAt: idx) else {
            return true
        }
        if (lastCancelIdx + 1) < turns.endIndex,
           turns[(lastCancelIdx + 1)...].contains(where: { !$0.changedFiles.isEmpty }) {
            return true
        }
        return !TurnChangedFile.mergeOrdered(turns[idx...].flatMap(\.changedFiles)).isEmpty
    }

    func canRollbackFiles(fromTurnID turnID: UUID) -> Bool {
        guard let idx = turns.firstIndex(where: { $0.id == turnID }) else { return false }
        return canRollbackFiles(atTurnIndex: idx)
    }

    func rollbackCheckpointCandidateTurnIDs(forTurnID turnID: UUID) -> [UUID] {
        guard let idx = turns.firstIndex(where: { $0.id == turnID }) else { return [] }
        var candidateTurnIDs: [UUID] = []
        for candidateIdx in idx..<turns.endIndex {
            let candidate = turns[candidateIdx]
            candidateTurnIDs.append(candidate.id)
            if !candidate.changedFiles.isEmpty {
                break
            }
        }
        return candidateTurnIDs
    }
}

extension AgentThreadRecord {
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
        cliControlMode = try container.decodeIfPresent(CLIControlMode.self, forKey: .cliControlMode) ?? .off
        autoReviewOnFinish = try container.decodeIfPresent(Bool.self, forKey: .autoReviewOnFinish) ?? false
        autoReviewPromptPresetID = try container.decodeIfPresent(UUID.self, forKey: .autoReviewPromptPresetID)
        lastReviewedTurnID = try container.decodeIfPresent(UUID.self, forKey: .lastReviewedTurnID)
        turns = try container.decodeIfPresent([AgentTurnRecord].self, forKey: .turns) ?? []
        queuedMessages = try container.decodeIfPresent([QueuedThreadMessage].self, forKey: .queuedMessages) ?? []
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        pinnedAt = try container.decodeIfPresent(Date.self, forKey: .pinnedAt)
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        isStowed = try container.decodeIfPresent(Bool.self, forKey: .isStowed) ?? false
        isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        dailyResetKeepFirstTurnEnabled = try container.decodeIfPresent(Bool.self, forKey: .dailyResetKeepFirstTurnEnabled) ?? false
        lastDailyResetDateKey = try container.decodeIfPresent(String.self, forKey: .lastDailyResetDateKey)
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
        spawnedByThreadID = try container.decodeIfPresent(UUID.self, forKey: .spawnedByThreadID)
        sideChatSourceQuote = try container.decodeIfPresent(String.self, forKey: .sideChatSourceQuote)
        subagentMetadata = try container.decodeIfPresent(AgentSubagentMetadata.self, forKey: .subagentMetadata)
        personaID = try container.decodeIfPresent(String.self, forKey: .personaID)
        hasCustomTitle = try container.decodeIfPresent(Bool.self, forKey: .hasCustomTitle) ?? false
        titleNeedsRefinement = try container.decodeIfPresent(Bool.self, forKey: .titleNeedsRefinement) ?? false
        questionDraftsByRequestID = try container.decodeIfPresent([String: RuntimeRequestDraft].self, forKey: .questionDraftsByRequestID) ?? [:]
        pendingSessionRebuildReason = try container.decodeIfPresent(String.self, forKey: .pendingSessionRebuildReason)
        stashedProviderSession = try container.decodeIfPresent(StashedProviderSession.self, forKey: .stashedProviderSession)
        sideChatForkBoundaryTurnCount = try container.decodeIfPresent(Int.self, forKey: .sideChatForkBoundaryTurnCount)
        sideChatUsedNativeFork = try container.decodeIfPresent(Bool.self, forKey: .sideChatUsedNativeFork)
        pendingNativeRollbackAssistantMessageID = try container.decodeIfPresent(String.self, forKey: .pendingNativeRollbackAssistantMessageID)
        swarmBoardState = try container.decodeIfPresent(SwarmBoardState.self, forKey: .swarmBoardState)
        reviewMetadata = try container.decodeIfPresent(AgentReviewThreadMetadata.self, forKey: .reviewMetadata)
        groupingMetadata = try container.decodeIfPresent(AgentGroupingThreadMetadata.self, forKey: .groupingMetadata)
        forkedFromThreadID = try container.decodeIfPresent(UUID.self, forKey: .forkedFromThreadID)
        forkedFromTurnID = try container.decodeIfPresent(UUID.self, forKey: .forkedFromTurnID)
        usedNativeFork = try container.decodeIfPresent(Bool.self, forKey: .usedNativeFork)
        pendingForkSourceSessionID = try container.decodeIfPresent(String.self, forKey: .pendingForkSourceSessionID)
        pendingForkResumeAtMessageID = try container.decodeIfPresent(String.self, forKey: .pendingForkResumeAtMessageID)
        isBodyHydrated = true
        indexedTurnCount = nil
        indexedQueuedMessageCount = nil
        indexedPendingInputKind = nil
        indexedSubagentCount = nil
        indexedActiveSubagentCount = nil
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
    var answers: [String: [String]] = [:]
    var resolvedByClientID: String? = nil
    var resolvedAt: Date = Date()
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
    case codebuddy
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
    var fetchedAt: Date = Date()
    var sourceDescription: String? = nil
    var errorMessage: String? = nil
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
    case stowThread(threadID: UUID, stowed: Bool)
    case muteThread(threadID: UUID, muted: Bool)
    case setThreadDailyResetKeepFirstTurn(threadID: UUID, enabled: Bool)
    case resetThreadToFirstTurn(threadID: UUID, recordDailyResetDateKey: String?)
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
    case forceReconnectThread(threadID: UUID)
    case editQueuedMessage(threadID: UUID, messageID: UUID, text: String)
    case reorderQueuedMessage(threadID: UUID, messageID: UUID, toIndex: Int)
    case removeQueuedMessage(threadID: UUID, messageID: UUID)
    case setRuntimeMode(threadID: UUID, runtimeMode: RuntimeMode)
    case setInteractionMode(threadID: UUID, interactionMode: InteractionMode)
    case setCLIControlMode(threadID: UUID, mode: CLIControlMode)
    case setAutoReviewConfig(threadID: UUID, enabled: Bool, promptPresetID: UUID?)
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
    var id: UUID = UUID()
    var name: String
    var isEnabled: Bool = true
    var kind: ScheduleKind
    var intervalSeconds: Int? = nil
    var fixedTimeHHMM: String? = nil
    var weekdayMask: Int? = nil
    var onceAt: Date? = nil
    var cronExpression: String? = nil
    var timeZoneIdentifier: String? = nil
    var threadMode: ScheduleThreadMode = .newThread
    var targetThreadID: UUID? = nil
    var repoRootPath: String? = nil
    var prompt: String
    var modelSelection: ModelSelection? = nil
    var runtimeMode: RuntimeMode = .readOnly
    var isHeartbeat: Bool = false
    var timeoutSeconds: Int = 300
    var lastRunAt: Date? = nil
    var nextRunAt: Date? = nil
    var lastStatus: String? = nil
    var lastError: String? = nil
}

/// Snapshot of macOS TCC and notification permission states surfaced in Settings.
struct MacTCCPermissionStatus: Codable, Equatable, Hashable, Sendable {
    enum State: String, Codable, Hashable, Sendable {
        case granted
        case denied
        case notDetermined
        case unavailable
    }

    var screenRecording: State = .notDetermined
    var accessibility: State = .notDetermined
    var notifications: State = .notDetermined
    var localNetwork: State = .notDetermined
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
    var id: UUID = UUID()
    var channel: DirectNotifyChannel
    var isEnabled: Bool = false
    var endpointURL: String = ""
    var authToken: String? = nil
    var topicOrKey: String? = nil
    var notifyOnCompletion: Bool = true
    var notifyOnFailure: Bool = true
    var notifyOnApproval: Bool = true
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
    var resolvedIdleSeconds: TimeInterval? = nil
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

/// Alert payload presented in the desktop UI top banner when a background session
/// needs the user's attention (interactive question/approval or unrecovered abnormal exit).
struct SessionAttentionAlertInfo: Identifiable, Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case question(requestID: String)
        case approval(requestID: String)
        case abnormalExit
    }

    var id: String {
        switch reason {
        case .question(let requestID):
            return "\(threadID.uuidString):question:\(requestID)"
        case .approval(let requestID):
            return "\(threadID.uuidString):approval:\(requestID)"
        case .abnormalExit:
            return "\(threadID.uuidString):abnormalExit"
        }
    }

    var threadID: UUID
    var threadTitle: String
    var reason: Reason
    var detail: String

    var isFailure: Bool {
        if case .abnormalExit = reason { return true }
        return false
    }
}

/// Pure FIFO queue of pending cross-thread attention alerts deduplicated by thread ID.
struct SessionAttentionAlertQueue: Equatable, Sendable {
    private(set) var alerts: [SessionAttentionAlertInfo] = []

    var activeAlert: SessionAttentionAlertInfo? {
        alerts.first
    }

    var count: Int {
        alerts.count
    }

    var isEmpty: Bool {
        alerts.isEmpty
    }

    /// Inserts or updates the alert for `alert.threadID`.
    /// Existing alerts for the same thread are updated in place to preserve queue order.
    mutating func enqueue(_ alert: SessionAttentionAlertInfo) {
        if let idx = alerts.firstIndex(where: { $0.threadID == alert.threadID }) {
            alerts[idx] = alert
        } else {
            alerts.append(alert)
        }
    }

    mutating func dismiss(alertID: String) {
        alerts.removeAll { $0.id == alertID }
    }

    mutating func clear(threadID: UUID) {
        alerts.removeAll { $0.threadID == threadID }
    }

    mutating func clearRequest(threadID: UUID, requestID: String) {
        alerts.removeAll { alert in
            guard alert.threadID == threadID else { return false }
            switch alert.reason {
            case .question(let id), .approval(let id):
                return id == requestID
            case .abnormalExit:
                return false
            }
        }
    }

    mutating func clearNonFailureAlerts(threadID: UUID) {
        alerts.removeAll { alert in
            alert.threadID == threadID && !alert.isFailure
        }
    }

    mutating func clearMatching(_ predicate: (SessionAttentionAlertInfo) -> Bool) {
        alerts.removeAll(where: predicate)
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

/// Destination root directory for automatically extracted skills (defaults to project `.agents/skills`).
enum SkillExtractionStorageTarget: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case projectAgents = "project_agents"
    case projectDiffCode = "project_diffcode"
    case userAgents = "user_agents"

    var id: String { rawValue }

    var isProjectScoped: Bool {
        switch self {
        case .projectAgents, .projectDiffCode:
            return true
        case .userAgents:
            return false
        }
    }

    var relativeProjectSubpath: String? {
        switch self {
        case .projectAgents:
            return ".agents/skills"
        case .projectDiffCode:
            return ".diffcode/skills"
        case .userAgents:
            return nil
        }
    }
}

/// Configuration for two-stage automatic skill extraction (modeled after Alma's skill extraction pipeline).
struct SkillExtractionConfiguration: Codable, Equatable, Hashable, Sendable {
    static let defaultMinToolCalls = 5
    static let minToolCallsRange = 1...100

    var enabled: Bool = true
    var minToolCalls: Int = defaultMinToolCalls
    var autoSave: Bool = false
    var storageTarget: SkillExtractionStorageTarget = .projectAgents
    var stage1ModelSelection: ModelSelection? = nil
    var stage2ModelSelection: ModelSelection? = nil

    static func clampedMinToolCalls(_ value: Int) -> Int {
        min(minToolCallsRange.upperBound, max(minToolCallsRange.lowerBound, value))
    }
}

/// Whether an extracted skill creates a new skill directory or updates an existing one.
enum ExtractedSkillActionKind: String, Codable, Equatable, Hashable, Sendable {
    case created
    case updated
}

/// Lifecycle state of an extracted skill suggestion attached to a conversation turn.
enum ExtractedSkillStatus: String, Codable, Equatable, Hashable, Sendable {
    case suggested
    case saved
    case dismissed
}

/// Metadata & preview payload for a skill extracted from a conversation turn.
struct ExtractedSkillRecord: Codable, Equatable, Hashable, Sendable {
    var name: String
    var description: String
    var content: String
    var action: ExtractedSkillActionKind
    var status: ExtractedSkillStatus
    var targetDirectoryPath: String
    var skillFilePath: String
    var existingPath: String? = nil
    var projectRootPath: String? = nil
    var reasoning: String? = nil
    var stage1UsedDecisionsProtocol: Bool = false
    var stage1Confidence: Double? = nil
    var extractedAt: Date = Date()
    var savedAt: Date? = nil
}

/// Per-turn skill extraction analysis state (tracks backoff count, diagnostics, and any suggested/saved skill).
struct TurnSkillExtractionState: Codable, Equatable, Hashable, Sendable {
    var analyzed: Bool = true
    var analyzedAt: Date = Date()
    var analyzedToolCallCount: Int
    var noModelAvailable: Bool = false
    var failed: Bool = false
    var extractedSkill: ExtractedSkillRecord? = nil
    var lastStageRaw: String? = nil
    var lastDetailMessage: String? = nil
    var stage1Confidence: Double? = nil
    var stage1UsedDecisionsProtocol: Bool? = nil

    /// Only completed evaluations (excluding transient errors and missing-model runs) advance exponential backoff.
    var countsTowardBackoff: Bool {
        analyzed && !noModelAvailable && !failed
    }

    /// Prevents endlessly re-running extraction on the exact same turn after any attempt.
    var hasAttemptedExtraction: Bool {
        analyzed || noModelAvailable || failed
    }

    init(
        analyzed: Bool = true,
        analyzedAt: Date = Date(),
        analyzedToolCallCount: Int,
        noModelAvailable: Bool = false,
        failed: Bool = false,
        extractedSkill: ExtractedSkillRecord? = nil,
        lastStageRaw: String? = nil,
        lastDetailMessage: String? = nil,
        stage1Confidence: Double? = nil,
        stage1UsedDecisionsProtocol: Bool? = nil
    ) {
        self.analyzed = analyzed
        self.analyzedAt = analyzedAt
        self.analyzedToolCallCount = analyzedToolCallCount
        self.noModelAvailable = noModelAvailable
        self.failed = failed
        self.extractedSkill = extractedSkill
        self.lastStageRaw = lastStageRaw
        self.lastDetailMessage = lastDetailMessage
        self.stage1Confidence = stage1Confidence
        self.stage1UsedDecisionsProtocol = stage1UsedDecisionsProtocol
    }

    private enum CodingKeys: String, CodingKey {
        case analyzed
        case analyzedAt
        case analyzedToolCallCount
        case noModelAvailable
        case failed
        case extractedSkill
        case lastStageRaw
        case lastDetailMessage
        case stage1Confidence
        case stage1UsedDecisionsProtocol
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        analyzed = try container.decodeIfPresent(Bool.self, forKey: .analyzed) ?? true
        analyzedAt = try container.decodeIfPresent(Date.self, forKey: .analyzedAt) ?? Date()
        analyzedToolCallCount = try container.decodeIfPresent(Int.self, forKey: .analyzedToolCallCount) ?? 0
        noModelAvailable = try container.decodeIfPresent(Bool.self, forKey: .noModelAvailable) ?? false
        failed = try container.decodeIfPresent(Bool.self, forKey: .failed) ?? false
        extractedSkill = try container.decodeIfPresent(ExtractedSkillRecord.self, forKey: .extractedSkill)
        lastStageRaw = try container.decodeIfPresent(String.self, forKey: .lastStageRaw)
        lastDetailMessage = try container.decodeIfPresent(String.self, forKey: .lastDetailMessage)
        stage1Confidence = try container.decodeIfPresent(Double.self, forKey: .stage1Confidence)
        stage1UsedDecisionsProtocol = try container.decodeIfPresent(Bool.self, forKey: .stage1UsedDecisionsProtocol)
    }
}

/// Discovered or built-in agent persona definition (`AGENT.md` / persona prompt).
struct AgentPersonaDefinition: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Sentinel `personaID` indicating the user explicitly opted out of injecting any persona prompt.
    static let noneID = "__none__"

    static func isNoneID(_ rawID: String?) -> Bool {
        rawID?.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(noneID) == .orderedSame
    }

    var id: String
    var name: String
    var summary: String
    var source: SkillSourceKind
    var filePath: String
    var promptMarkdown: String
    var isDefault: Bool = false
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
    var description: String = ""
    var kind: String = "implementation"
    var dependsOn: [String] = []
    var status: PlanWeaveNodeStatus = .pending
    var assignedThreadID: UUID? = nil
    var worktreePath: String? = nil
    var reviewCycle: Int = 0
    var maxReviewCycles: Int = 3
    var resultSummary: String? = nil
}

/// Persisted PlanWeave DAG stored under `.diffcode/plan/` for multi-step build/review loops.
struct PlanWeaveGraph: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var repoRootPath: String
    var nodes: [PlanWeaveNode] = []
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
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
    var endpoints: [ConnectEndpointInfo] = []
}

/// Paired T3 Mobile / Web client bound via DPoP key thumbprint.
struct ConnectedClientDevice: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var deviceName: String
    var platform: String
    var proofKeyThumbprint: String
    var verificationCode: String
    var isApproved: Bool = false
    var pairedAt: Date = Date()
    var lastSeenAt: Date? = nil
}

/// Configuration for optional T3 Connect Relay + `cloudflared` tunnel connectivity.
struct RelayConfiguration: Codable, Equatable, Hashable, Sendable {
    var isEnabled: Bool = false
    var relayURL: String? = nil
    var relayIssuer: String? = nil
    var publishOnly: Bool = true
    var useCloudflared: Bool = false
    var environmentID: String? = nil
    var environmentCredential: String? = nil
    var cloudUserId: String? = nil
    var cloudMintPublicKey: String? = nil
    var publishAgentActivity: Bool = true
    var liveActivitiesEnabled: Bool = true
    var holdWebhooksWhileOffline: Bool = false
    var clerkAuthenticated: Bool = false

    private enum CodingKeys: String, CodingKey {
        case isEnabled, relayURL, relayIssuer, publishOnly, useCloudflared
        case environmentID, environmentCredential, cloudUserId, cloudMintPublicKey
        case publishAgentActivity, liveActivitiesEnabled, holdWebhooksWhileOffline, clerkAuthenticated
    }
}

extension RelayConfiguration {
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
    var id: UUID = UUID()
    var threadID: UUID
    var turnID: UUID
    var repoRootPath: String
    var headOID: String? = nil
    var treeOID: String? = nil
    var fullTreeOID: String? = nil
    var untrackedPatchPath: String? = nil
    var modifiedFileCount: Int = 0
    var createdAt: Date = Date()
}

/// Evaluates whether a thread configured for daily midnight reset (keeping only its first turn)
/// should reset now, defer while busy, mark today already clean, or remain idle.
enum ThreadDailyResetPolicy {
    enum Decision: Equatable, Sendable {
        case notDue
        case deferredWhileBusy
        case markAlreadyClean(todayKey: String)
        case resetToFirstTurn(todayKey: String)
    }

    /// Formats `date` into a sortable local calendar key (`"yyyy-MM-dd"`).
    static func localDateKey(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Determines the daily-reset action for a thread at `now` in `timeZone`.
    ///
    /// Rules:
    /// - Triggers once per local calendar day after midnight (`00:00`), including catch-up after sleep/restart.
    /// - When the thread is currently running or has queued messages, returns `.deferredWhileBusy` so it resets
    ///   right after becoming idle without interrupting active work.
    /// - When the thread has 0 or 1 turn, marks today's date key clean without rewriting conversation turns.
    static func evaluate(
        enabled: Bool,
        lastResetDateKey: String?,
        isArchived: Bool,
        isSettled: Bool = false,
        isBusy: Bool,
        turnCount: Int,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> Decision {
        guard enabled, !isArchived, !isSettled else { return .notDue }
        let todayKey = localDateKey(for: now, timeZone: timeZone)
        if let lastKey = lastResetDateKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lastKey.isEmpty,
           lastKey >= todayKey {
            return .notDue
        }
        if isBusy {
            return .deferredWhileBusy
        }
        if turnCount <= 1 {
            return .markAlreadyClean(todayKey: todayKey)
        }
        return .resetToFirstTurn(todayKey: todayKey)
    }
}
