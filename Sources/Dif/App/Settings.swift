import AppKit
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor
@Observable
final class Settings {
    static let shared = Settings()

    static let uiFontRange: ClosedRange<Double> = 10...20
    static let markdownFontRange: ClosedRange<Double> = 10...24
    static let markdownLineSpacingRange: ClosedRange<Double> = 0...14
    static let markdownCodeLineSpacingRange: ClosedRange<Double> = 0...12
    nonisolated static let markdownSlotFontSizeRange: ClosedRange<Double> = 8...32
    nonisolated static let markdownFauxBoldStrengthRange: ClosedRange<Double> = 2...12
    nonisolated static let markdownTextBrightnessRange: ClosedRange<Double> = 40...100
    nonisolated static let defaultMarkdownBodyBrightness: Double = 76
    nonisolated static let defaultMarkdownHeadingBrightness: Double = 86
    nonisolated static let defaultMarkdownBoldBrightness: Double = 86
    nonisolated static let defaultMarkdownEmphasisBrightness: Double = 80
    static let terminalFontRange: ClosedRange<Double> = 9...24
    static let stickyLinesRange: ClosedRange<Int> = 1...10
    /// The sidebar holds the project list and the file tree, so it may grow wider than a plain source list.
    static let sidebarRange: ClosedRange<Double> = 200...480
    /// The commit message box, including its button row; dragged by the line above it.
    static let commitBoxRange: ClosedRange<Double> = 96...640
    /// Width bounds for the right-side Agent Workspace pane (Direct edition only).
    static let agentPaneRange: ClosedRange<Double> = 320...1400
    /// Default prompt template describing the commit message format for AI generation.
    nonisolated static let defaultCommitMessageFormat = """
    ## 提交格式
    提交的信息格式为：`[EMOJI] [TYPE](topic): [description in {locale}]`。
    - **Emoji**: 使用 GitMoji（例如 ✨ `feat`, 📖 `docs`, 🐛 `fix`）。
    - **Type**: 常见的类型包括 `feature`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`。
    - **Topic**: 
      - 某个功能名字。
      - 英文名，通常使用代码中的函数名字（如果只改了一个函数）。
      - 功能配置的交集名字。
      - 文件名。
    - **Description**: 说明文本使用 **中文**，描述具体的改动。
    """

    enum Appearance: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: return L("System", "跟随系统")
            case .light: return L("Light", "浅色")
            case .dark: return L("Dark", "深色")
            }
        }
    }

    /// The app's own defaults domain: its bundle identifier, or the executable's name for a bare build.
    nonisolated static let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName

    /// The interface language. It is kept where macOS keeps an app's own language, `AppleLanguages` in the app's
    /// defaults (System Settings ▸ General ▸ Language & Region ▸ Applications writes the same key), so what macOS
    /// and Sparkle draw follows it too. The interface reads it once, at launch: a change shows after a restart.
    enum Language: String, CaseIterable {
        case system, english, chinese

        static let key = "AppleLanguages"

        /// Language names are written in their own language, so people find theirs whatever the interface shows.
        var title: String {
            switch self {
            case .system: return L("System", "跟随系统")
            case .english: return "English"
            case .chinese: return "简体中文"
            }
        }

        /// What the app's `AppleLanguages` holds for this choice; nothing means the system's languages apply.
        var appleLanguages: [String]? {
            switch self {
            case .system: return nil
            case .english: return ["en"]
            case .chinese: return ["zh-Hans"]
            }
        }

        /// The choice an app's own `AppleLanguages` stands for. DiffCode shows English for every language but
        /// Chinese, so that is what the others count as.
        init(appleLanguages: [String]?) {
            guard let first = appleLanguages?.first else {
                self = .system
                return
            }
            self = first.hasPrefix("zh") ? .chinese : .english
        }

        /// Whether the interface is in Chinese with this choice, given the system's own languages.
        func isChinese(system: [String]) -> Bool {
            switch self {
            case .system: return system.first?.hasPrefix("zh") ?? false
            case .english: return false
            case .chinese: return true
            }
        }

        /// The choice saved in the app's own domain. Not `defaults.object(forKey:)`, which falls back to the
        /// system's list and would make following the system look like a choice.
        static func stored(in defaults: UserDefaults = .standard, domain: String = Settings.domain) -> Language {
            Language(appleLanguages: defaults.persistentDomain(forName: domain)?[key] as? [String])
        }

        func store(in defaults: UserDefaults = .standard) {
            if let languages = appleLanguages {
                defaults.set(languages, forKey: Self.key)
            } else {
                defaults.removeObject(forKey: Self.key)
            }
        }

        /// The system's languages, leaving out the app's own choice.
        static var systemLanguages: [String] {
            CFPreferencesCopyAppValue(key as CFString, kCFPreferencesAnyApplication) as? [String] ?? []
        }
    }

    var appearance: Appearance
    /// The language chosen in Settings. What this launch shows is `Localization.isChinese`.
    var language: Language
    var fontSize: Double
    /// Size of interface text (lists, headers, popups). Everything in the chrome scales from this.
    var uiFontSize: Double
    /// Font family and base weight for interface text (`nil` family uses the system UI font).
    var uiFontFamily: String?
    var uiFontWeight: CodeFontWeight
    /// Typography settings shared by Agent answers and rendered Markdown previews.
    var markdownFontFamily: String?
    var markdownHeadingFontFamily: String?
    var markdownFontSize: Double
    var markdownFontWeight: CodeFontWeight
    var markdownBoldFontWeight: CodeFontWeight
    var markdownLineSpacing: Double
    var markdownCodeLineSpacing: Double
    var markdownFauxBoldStrength: Double
    /// Independent grayscale/brightness percentages (40...100) for Markdown and chat reading text roles.
    var markdownBodyBrightness: Double
    var markdownHeadingBrightness: Double
    var markdownBoldBrightness: Double
    var markdownEmphasisBrightness: Double
    /// Per-block font family overrides keyed by `MarkdownFontSlot.rawValue`.
    var markdownFontOverrides: [String: String]
    /// Per-block typography overrides (family, size, weight, bold/italic/bold-italic) keyed by `MarkdownFontSlot.rawValue`.
    var markdownSlotStyles: [String: MarkdownSlotStyle]
    var terminalFontSize: Double
    /// Font families picked for code and for terminals; nil is the default face (see `MonospaceFonts`).
    var codeFontFamily: String?
    /// GoLand-style typography settings for the code canvas.
    var codeFontMainWeight: CodeFontWeight
    var codeFontBoldWeight: CodeFontWeight
    var codeFontLigatures: Bool
    var terminalFontFamily: String?
    var unified: Bool
    var ignoreWhitespace: Bool
    /// Semantic diff toggles (used by semantic diff engine & viewer toolbar).
    var ignoreComments: Bool
    var normalizeJSON: Bool
    var detectMoves: Bool
    var detectRenames: Bool
    var collapseUnchanged: Bool
    var flatList: Bool
    var sidebarWidth: Double
    var listWidth: Double
    var terminalHeight: Double
    var commitBoxHeight: Double
    /// How tall the projects may grow above the file tree, as the user dragged it; nil is automatic.
    var projectsHeight: Double?
    /// Keep the file tree's selection on whatever file the viewer is showing.
    var followFile: Bool
    /// Enable Vim keybindings in the code viewer/editor (`~/.ideavimrc`-compatible).
    var vimMode: Bool
    /// Show relative line numbers in the code gutter when Vim mode is enabled.
    var vimRelativeLineNumbers: Bool
    /// Custom Vim cursor color as `#RRGGBB` hex, or `nil` to follow the active theme's text color.
    var vimCursorColorHex: String?
    /// Pin enclosing function/type headers at the top of the code viewer while scrolling (GoLand Sticky Lines).
    var stickyLines: Bool
    /// Maximum number of sticky header lines pinned simultaneously.
    var stickyLinesMaxCount: Int
    /// Automatically run `go fmt` (`gofmt`) after saving a Go file.
    var formatGoOnSave: Bool
    /// Show the Beyond Compare-style bottom inline line diff bar under the code viewer.
    var showLineDiffBar: Bool
    /// Render Markdown files as formatted preview instead of plain text when opened directly (non-diff).
    var renderMarkdownPreview: Bool
    /// Keep the window's translucent glass material active even when the window is unfocused.
    var keepGlassWhenInactive: Bool
    /// Automatically open the 3-way merge window whenever Git stops at merge/rebase/cherry-pick/stash conflicts.
    var autoOpenThreeWayMerge: Bool

    /// How cross-file LSP jumps open a target file that has Git changes.
    enum LSPJumpOpenMode: String, CaseIterable, Sendable {
        case file
        case diff

        var title: String {
            switch self {
            case .file: return L("Plain File", "纯文件")
            case .diff: return L("Diff", "Diff 对比")
            }
        }
    }

    /// Whether cross-file LSP jumps open changed target files as plain file content or as a diff.
    var lspJumpOpenMode: LSPJumpOpenMode

    /// How long an LSP server stays warm after switching away from its workspace before automatic shutdown.
    enum LSPIdleTimeout: Int, CaseIterable, Sendable {
        case minutes5 = 300
        case minutes15 = 900
        case minutes30 = 1800
        case hour1 = 3600
        case never = 0

        var duration: Duration? {
            rawValue > 0 ? .seconds(rawValue) : nil
        }

        var title: String {
            switch self {
            case .minutes5: return L("5 min", "5 分钟")
            case .minutes15: return L("15 min", "15 分钟")
            case .minutes30: return L("30 min", "30 分钟")
            case .hour1: return L("1 hour", "1 小时")
            case .never: return L("Never", "永不")
            }
        }
    }

    /// Idle release delay after leaving an LSP workspace (`never` keeps servers warm until quit).
    var lspIdleTimeout: LSPIdleTimeout
    /// Distinct local AI task roles that can independently select their provider and model.
    enum AITask: String, CaseIterable, Sendable {
        case commit
        case grouping
        case review
    }

    /// Selected local AI agent provider for Commit Message generation (Direct edition only).
    var aiCommitProvider: AgentProvider
    /// Preferred model ID per provider rawValue for Commit Message generation (`nil`/absent means provider default).
    var aiCommitModels: [String: String]
    /// Unified Agent-style model selection JSON for Commit Message generation.
    var aiCommitModelSelectionJSON: String
    /// Selected local AI agent provider for AI Hunk Grouping (Direct edition only).
    var aiGroupingProvider: AgentProvider
    /// Preferred model ID per provider rawValue for AI Hunk Grouping (`nil`/absent means provider default).
    var aiGroupingModels: [String: String]
    /// Unified Agent-style model selection JSON for AI Hunk Grouping.
    var aiGroupingModelSelectionJSON: String
    /// Selected local AI agent provider for AI Code Review (Direct edition only).
    var aiReviewProvider: AgentProvider
    /// Preferred model ID per provider rawValue for AI Code Review (`nil`/absent means provider default).
    var aiReviewModels: [String: String]
    /// Unified Agent-style model selection JSON for AI Code Review.
    var aiReviewModelSelectionJSON: String
    /// Per-project custom icon PNG bytes encoded as base64, keyed by canonical repository path.
    var projectCustomIcons: [String: String]
    /// Space/comma-separated glob patterns restricting which files enter AI grouping (empty means all files).
    var aiGroupingIncludePatterns: String
    /// When enabled, test files (`*_test.go`, `*Tests.swift`, `tests/...`, etc.) are excluded from AI grouping.
    var aiGroupingExcludeTestFiles: Bool
    /// Per-repository blacklisted relative file paths excluded from AI grouping, keyed by `AIGroupStorage.repoKey(for:)`.
    var aiGroupingBlacklists: [String: [String]]
    /// Customizable commit message format specification used for AI commit generation.
    var commitMessageFormat: String

    /// Controls default disclosure behavior for agent tool cards and thinking blocks.
    enum AgentToolDisclosureMode: String, CaseIterable, Codable, Sendable {
        /// Hides tool inputs/outputs behind a single status row by default (manually expandable), while keeping thinking blocks expanded.
        case minimal
        /// Shows active tool inputs while collapsing command outputs and file reads by default.
        case collapsed
        /// Expands command outputs and file reads by default.
        case expanded
    }

    // MARK: Agent Workspace, Connect & Skills (Direct edition only)
    var listVisible: Bool
    var agentPaneVisible: Bool
    var agentPaneWidth: Double
    var agentLayoutMode: AgentWorkspaceLayoutMode
    var agentChatWidthMode: AgentChatWidthMode
    var agentActiveTurnSendPreference: ActiveTurnSendPreference
    /// Default disclosure mode for agent tool cards and thinking blocks.
    var agentToolDisclosureMode: AgentToolDisclosureMode
    /// Legacy boolean view of `agentToolDisclosureMode` (`true` iff `.expanded`), kept for compatibility.
    var commandToolOutputDefaultExpanded: Bool {
        get { agentToolDisclosureMode == .expanded }
        set { agentToolDisclosureMode = newValue ? .expanded : .collapsed }
    }
    var connectAutoStart: Bool
    var connectPort: Int
    var relayConfigJSON: String
    var directNotifyConfigsJSON: String
    var notifyRouteBySystemIdle: Bool
    var notifyIdleThresholdSeconds: Int
    var disabledSkillIDs: [String]
    var defaultAgentProviderRaw: String
    var defaultAgentModelID: String?
    var defaultAgentThoughtLevel: String?
    var defaultAgentPersonaID: String?
    var agentRuntimeModesByProvider: [String: String]
    var autoGenerateThreadTitles: Bool
    var threadTitleInstructions: String
    var threadTitleModelSelectionJSON: String
    var openedAgentWorktreePaths: [String]

    var relayConfiguration: RelayConfiguration {
        get {
            guard !relayConfigJSON.isEmpty,
                  let data = relayConfigJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(RelayConfiguration.self, from: data) else {
                return RelayConfiguration()
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                relayConfigJSON = json
            }
        }
    }

    var directNotifyConfigs: [DirectNotifyConfig] {
        get {
            guard !directNotifyConfigsJSON.isEmpty,
                  let data = directNotifyConfigsJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([DirectNotifyConfig].self, from: data),
                  !decoded.isEmpty else {
                return DirectNotifyChannel.allCases.map { DirectNotifyConfig(channel: $0) }
            }
            return DirectNotifyChannel.allCases.map { ch in
                decoded.first(where: { $0.channel == ch }) ?? DirectNotifyConfig(channel: ch)
            }
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                directNotifyConfigsJSON = json
            }
        }
    }

    var notificationRoutingConfig: NotificationRoutingConfig {
        get {
            NotificationRoutingConfig(
                routeBySystemIdle: notifyRouteBySystemIdle,
                idleThresholdSeconds: TimeInterval(notifyIdleThresholdSeconds)
            )
        }
        set {
            notifyRouteBySystemIdle = newValue.routeBySystemIdle
            notifyIdleThresholdSeconds = Int(NotificationRoutingConfig.clampedThreshold(newValue.idleThresholdSeconds).rounded())
        }
    }

    var defaultAgentModelSelection: ModelSelection {
        get {
            ModelSelection(
                provider: T3ProviderKind(rawValue: defaultAgentProviderRaw) ?? .agy,
                modelID: defaultAgentModelID,
                reasoningEffort: defaultAgentThoughtLevel
            )
        }
        set {
            defaultAgentProviderRaw = newValue.provider.rawValue
            defaultAgentModelID = newValue.modelID
            defaultAgentThoughtLevel = newValue.reasoningEffort
        }
    }

    var threadTitleModelSelection: ModelSelection? {
        get {
            guard !threadTitleModelSelectionJSON.isEmpty,
                  let data = threadTitleModelSelectionJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ModelSelection.self, from: data) else {
                return nil
            }
            return decoded
        }
        set {
            if let newValue,
               let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                threadTitleModelSelectionJSON = json
            } else {
                threadTitleModelSelectionJSON = ""
            }
        }
    }

    /// Resolves the unified Agent-style `ModelSelection` for `task`, falling back to legacy `aiProvider`/`aiModel` settings when unset.
    func aiTaskModelSelection(for task: AITask) -> ModelSelection {
        let json: String
        switch task {
        case .commit: json = aiCommitModelSelectionJSON
        case .grouping: json = aiGroupingModelSelectionJSON
        case .review: json = aiReviewModelSelectionJSON
        }
        if !json.isEmpty,
           let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ModelSelection.self, from: data) {
            return decoded
        }
        let legacyProvider = aiProvider(for: task)
        return ModelSelection(
            provider: T3ProviderKind(legacy: legacyProvider),
            instanceID: nil,
            modelID: aiModel(for: legacyProvider, task: task),
            reasoningEffort: nil
        )
    }

    /// Persists the unified `ModelSelection` for `task` and keeps legacy 3-provider fields synced when applicable.
    func setAITaskModelSelection(_ selection: ModelSelection, for task: AITask) {
        let json: String
        if let data = try? JSONEncoder().encode(selection),
           let encoded = String(data: data, encoding: .utf8) {
            json = encoded
        } else {
            json = ""
        }
        switch task {
        case .commit:
            aiCommitModelSelectionJSON = json
        case .grouping:
            aiGroupingModelSelectionJSON = json
        case .review:
            aiReviewModelSelectionJSON = json
        }
        if let legacy = selection.provider.legacyAgentProvider {
            let trimmed = selection.modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedModel = (trimmed?.isEmpty == false) ? trimmed : nil
            switch task {
            case .commit:
                aiCommitProvider = legacy
                if let normalizedModel {
                    aiCommitModels[legacy.rawValue] = normalizedModel
                } else {
                    aiCommitModels.removeValue(forKey: legacy.rawValue)
                }
            case .grouping:
                aiGroupingProvider = legacy
                if let normalizedModel {
                    aiGroupingModels[legacy.rawValue] = normalizedModel
                } else {
                    aiGroupingModels.removeValue(forKey: legacy.rawValue)
                }
            case .review:
                aiReviewProvider = legacy
                if let normalizedModel {
                    aiReviewModels[legacy.rawValue] = normalizedModel
                } else {
                    aiReviewModels.removeValue(forKey: legacy.rawValue)
                }
            }
        }
        save()
    }

    /// Canonical storage key for a repository/project custom icon.
    static func canonicalProjectIconKey(forRepoPath path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    /// Returns custom PNG icon bytes configured for `path`, or `nil` when using the default monogram avatar.
    func projectCustomIconData(forRepoPath path: String) -> Data? {
        let key = Self.canonicalProjectIconKey(forRepoPath: path)
        let b64 = projectCustomIcons[key] ?? projectCustomIcons[path]
        guard let b64, !b64.isEmpty else { return nil }
        return Data(base64Encoded: b64)
    }

    /// Persists or clears custom PNG icon bytes for the repository at `path`.
    func setProjectCustomIconData(_ data: Data?, forRepoPath path: String) {
        let key = Self.canonicalProjectIconKey(forRepoPath: path)
        if let data, !data.isEmpty {
            projectCustomIcons[key] = data.base64EncodedString()
            if key != path {
                projectCustomIcons.removeValue(forKey: path)
            }
        } else {
            projectCustomIcons.removeValue(forKey: key)
            projectCustomIcons.removeValue(forKey: path)
        }
        save()
    }

    /// Legacy compatibility accessor pointing to the commit provider.
    var aiAgentProvider: AgentProvider {
        get { aiCommitProvider }
        set { aiCommitProvider = newValue }
    }

    /// The commit message format to send to AI, falling back to `defaultCommitMessageFormat` when empty.
    var effectiveCommitMessageFormat: String {
        commitMessageFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultCommitMessageFormat
            : commitMessageFormat
    }

    /// Returns the configured AI provider for `task`.
    func aiProvider(for task: AITask) -> AgentProvider {
        switch task {
        case .commit: return aiCommitProvider
        case .grouping: return aiGroupingProvider
        case .review: return aiReviewProvider
        }
    }

    /// Persists the chosen AI provider for `task`.
    func setAIProvider(_ provider: AgentProvider, for task: AITask) {
        switch task {
        case .commit:
            guard aiCommitProvider != provider || !aiCommitModelSelectionJSON.isEmpty else { return }
            aiCommitProvider = provider
            aiCommitModelSelectionJSON = ""
        case .grouping:
            guard aiGroupingProvider != provider || !aiGroupingModelSelectionJSON.isEmpty else { return }
            aiGroupingProvider = provider
            aiGroupingModelSelectionJSON = ""
        case .review:
            guard aiReviewProvider != provider || !aiReviewModelSelectionJSON.isEmpty else { return }
            aiReviewProvider = provider
            aiReviewModelSelectionJSON = ""
        }
        save()
    }

    /// Returns the persisted model identifier for `provider` and `task`, or `nil` to use the provider's default model.
    func aiModel(for provider: AgentProvider, task: AITask = .commit) -> String? {
        let map: [String: String]
        switch task {
        case .commit: map = aiCommitModels
        case .grouping: map = aiGroupingModels
        case .review: map = aiReviewModels
        }
        guard let raw = map[provider.rawValue] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Persists the preferred model identifier for `provider` and `task` (`nil` or empty restores provider default).
    func setAIModel(_ model: String?, for provider: AgentProvider, task: AITask = .commit) {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        let clearSelectionJSONIfMatching = aiTaskModelSelection(for: task).provider.legacyAgentProvider == provider
        switch task {
        case .commit:
            if aiCommitModels[provider.rawValue] == normalized && !clearSelectionJSONIfMatching { return }
            if let normalized {
                aiCommitModels[provider.rawValue] = normalized
            } else {
                aiCommitModels.removeValue(forKey: provider.rawValue)
            }
            if clearSelectionJSONIfMatching { aiCommitModelSelectionJSON = "" }
        case .grouping:
            if aiGroupingModels[provider.rawValue] == normalized && !clearSelectionJSONIfMatching { return }
            if let normalized {
                aiGroupingModels[provider.rawValue] = normalized
            } else {
                aiGroupingModels.removeValue(forKey: provider.rawValue)
            }
            if clearSelectionJSONIfMatching { aiGroupingModelSelectionJSON = "" }
        case .review:
            if aiReviewModels[provider.rawValue] == normalized && !clearSelectionJSONIfMatching { return }
            if let normalized {
                aiReviewModels[provider.rawValue] = normalized
            } else {
                aiReviewModels.removeValue(forKey: provider.rawValue)
            }
            if clearSelectionJSONIfMatching { aiReviewModelSelectionJSON = "" }
        }
        save()
    }

    // MARK: AI Grouping File Filter & Per-Repo Blacklist

    /// Returns the sorted blacklisted repository-relative paths configured for `repoURL`.
    func aiGroupingBlacklist(for repoURL: URL) -> [String] {
        aiGroupingBlacklists[AIGroupStorage.repoKey(for: repoURL)] ?? []
    }

    func isAIGroupingBlacklisted(_ path: String, for repoURL: URL) -> Bool {
        let normalized = AIHunkGroupingFilter.normalizePath(path)
        guard !normalized.isEmpty else { return false }
        return aiGroupingBlacklist(for: repoURL).contains(normalized)
    }

    @discardableResult
    func addAIGroupingBlacklist(_ path: String, for repoURL: URL) -> Bool {
        let normalized = AIHunkGroupingFilter.normalizePath(path)
        guard !normalized.isEmpty else { return false }
        let key = AIGroupStorage.repoKey(for: repoURL)
        var list = aiGroupingBlacklists[key] ?? []
        guard !list.contains(normalized) else { return false }
        list.append(normalized)
        list.sort()
        aiGroupingBlacklists[key] = list
        save()
        return true
    }

    @discardableResult
    func removeAIGroupingBlacklist(_ path: String, for repoURL: URL) -> Bool {
        let normalized = AIHunkGroupingFilter.normalizePath(path)
        guard !normalized.isEmpty else { return false }
        let key = AIGroupStorage.repoKey(for: repoURL)
        guard var list = aiGroupingBlacklists[key],
              let idx = list.firstIndex(of: normalized) else { return false }
        list.remove(at: idx)
        if list.isEmpty {
            aiGroupingBlacklists.removeValue(forKey: key)
        } else {
            aiGroupingBlacklists[key] = list
        }
        save()
        return true
    }

    func clearAIGroupingBlacklist(for repoURL: URL) {
        let key = AIGroupStorage.repoKey(for: repoURL)
        guard aiGroupingBlacklists.removeValue(forKey: key) != nil else { return }
        save()
    }

    func aiGroupingFilter(for repoURL: URL) -> AIHunkGroupingFilter {
        AIHunkGroupingFilter(
            includePatternsRaw: aiGroupingIncludePatterns,
            excludeTestFiles: aiGroupingExcludeTestFiles,
            excludedPaths: aiGroupingBlacklist(for: repoURL)
        )
    }

    private static let aiCachedModelsKey = "aiCachedAgentModels"
    @ObservationIgnored private var aiCachedModels: [String: [AgentModel]] = [:]

    /// Returns the persisted model list last fetched for `provider`, or `[]` when never cached.
    func cachedAIModels(for provider: AgentProvider) -> [AgentModel] {
        aiCachedModels[provider.rawValue] ?? []
    }

    /// Persists a non-empty model list for `provider` so pickers populate immediately across launches.
    func setCachedAIModels(_ models: [AgentModel], for provider: AgentProvider) {
        guard !models.isEmpty, aiCachedModels[provider.rawValue] != models else { return }
        aiCachedModels[provider.rawValue] = models
        if let data = try? JSONEncoder().encode(aiCachedModels) {
            defaults.set(data, forKey: Self.aiCachedModelsKey)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // First launch is dark, as Android Studio's default theme is; a choice made in Settings is kept.
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .dark
        language = Language.stored(in: defaults)
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 12
        uiFontSize = min(Self.uiFontRange.upperBound, max(Self.uiFontRange.lowerBound, defaults.object(forKey: "uiFontSize") as? Double ?? 13))
        uiFontFamily = defaults.string(forKey: "uiFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        uiFontWeight = defaults.string(forKey: "uiFontWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .regular
        markdownFontFamily = defaults.string(forKey: "markdownFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        markdownHeadingFontFamily = defaults.string(forKey: "markdownHeadingFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        markdownFontSize = min(Self.markdownFontRange.upperBound, max(Self.markdownFontRange.lowerBound, defaults.object(forKey: "markdownFontSize") as? Double ?? 13))
        markdownFontWeight = defaults.string(forKey: "markdownFontWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .regular
        markdownBoldFontWeight = defaults.string(forKey: "markdownBoldFontWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .bold
        markdownLineSpacing = min(Self.markdownLineSpacingRange.upperBound, max(Self.markdownLineSpacingRange.lowerBound, defaults.object(forKey: "markdownLineSpacing") as? Double ?? 3))
        markdownCodeLineSpacing = min(Self.markdownCodeLineSpacingRange.upperBound, max(Self.markdownCodeLineSpacingRange.lowerBound, defaults.object(forKey: "markdownCodeLineSpacing") as? Double ?? 2))
        markdownFauxBoldStrength = min(Self.markdownFauxBoldStrengthRange.upperBound, max(Self.markdownFauxBoldStrengthRange.lowerBound, defaults.object(forKey: "markdownFauxBoldStrength") as? Double ?? 5.5))
        markdownBodyBrightness = Self.clampedMarkdownBrightness(
            defaults.object(forKey: "markdownBodyBrightness") as? Double ?? Self.defaultMarkdownBodyBrightness
        )
        markdownHeadingBrightness = Self.clampedMarkdownBrightness(
            defaults.object(forKey: "markdownHeadingBrightness") as? Double ?? Self.defaultMarkdownHeadingBrightness
        )
        markdownBoldBrightness = Self.clampedMarkdownBrightness(
            defaults.object(forKey: "markdownBoldBrightness") as? Double ?? Self.defaultMarkdownBoldBrightness
        )
        markdownEmphasisBrightness = Self.clampedMarkdownBrightness(
            defaults.object(forKey: "markdownEmphasisBrightness") as? Double ?? Self.defaultMarkdownEmphasisBrightness
        )
        let rawFontOverrides = defaults.dictionary(forKey: "markdownFontOverrides") as? [String: String] ?? [:]
        var normalizedOverrides = rawFontOverrides.filter { MarkdownFontSlot(rawValue: $0.key) != nil && !$0.value.isEmpty }
        var decodedSlotStyles: [String: MarkdownSlotStyle] = [:]
        if let rawSlotData = defaults.data(forKey: "markdownSlotStyles"),
           let decoded = try? JSONDecoder().decode([String: MarkdownSlotStyle].self, from: rawSlotData) {
            for (key, value) in decoded where MarkdownFontSlot(rawValue: key) != nil {
                var style = value
                if let fam = style.fontFamily, fam.isEmpty { style.fontFamily = nil }
                if let size = style.fontSize {
                    style.fontSize = min(Self.markdownSlotFontSizeRange.upperBound, max(Self.markdownSlotFontSizeRange.lowerBound, size))
                }
                if !style.isEmpty {
                    decodedSlotStyles[key] = style
                    if let fam = style.fontFamily {
                        normalizedOverrides[key] = fam
                    }
                }
            }
        }
        for (key, family) in normalizedOverrides {
            var style = decodedSlotStyles[key] ?? MarkdownSlotStyle()
            if style.fontFamily == nil {
                style.fontFamily = family
            }
            if !style.isEmpty {
                decodedSlotStyles[key] = style
            }
        }
        markdownFontOverrides = normalizedOverrides
        markdownSlotStyles = decodedSlotStyles
        terminalFontSize = min(Self.terminalFontRange.upperBound,
                               max(Self.terminalFontRange.lowerBound, defaults.object(forKey: "terminalFontSize") as? Double ?? 12))
        codeFontFamily = defaults.string(forKey: "codeFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        codeFontMainWeight = defaults.string(forKey: "codeFontMainWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .regular
        codeFontBoldWeight = defaults.string(forKey: "codeFontBoldWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .bold
        codeFontLigatures = defaults.object(forKey: "codeFontLigatures") as? Bool ?? true
        terminalFontFamily = defaults.string(forKey: "terminalFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        unified = defaults.bool(forKey: "unified")
        ignoreWhitespace = defaults.bool(forKey: "ignoreWhitespace")
        ignoreComments = defaults.bool(forKey: "ignoreComments")
        normalizeJSON = defaults.bool(forKey: "normalizeJSON")
        detectMoves = defaults.object(forKey: "detectMoves") as? Bool ?? true
        detectRenames = defaults.object(forKey: "detectRenames") as? Bool ?? true
        collapseUnchanged = defaults.bool(forKey: "collapseUnchanged")
        flatList = defaults.bool(forKey: "flatList")
        let sidebar = defaults.object(forKey: "sidebarWidth") as? Double ?? 240
        sidebarWidth = min(Self.sidebarRange.upperBound, max(Self.sidebarRange.lowerBound, sidebar))
        listWidth = defaults.object(forKey: "listWidth") as? Double ?? 300
        terminalHeight = defaults.object(forKey: "terminalHeight") as? Double ?? 280
        commitBoxHeight = min(Self.commitBoxRange.upperBound,
                              max(Self.commitBoxRange.lowerBound, defaults.object(forKey: "commitBoxHeight") as? Double ?? 140))
        followFile = defaults.object(forKey: "followFile") as? Bool ?? false
        vimMode = defaults.object(forKey: "vimMode") as? Bool ?? true
        vimRelativeLineNumbers = defaults.object(forKey: "vimRelativeLineNumbers") as? Bool ?? false
        vimCursorColorHex = NSColor.normalizedHexColor(defaults.string(forKey: "vimCursorColor"))
        stickyLines = defaults.object(forKey: "stickyLines") as? Bool ?? true
        let maxSticky = defaults.object(forKey: "stickyLinesMaxCount") as? Int ?? StickyLinesEngine.defaultMaxLines
        stickyLinesMaxCount = min(Self.stickyLinesRange.upperBound, max(Self.stickyLinesRange.lowerBound, maxSticky))
        formatGoOnSave = defaults.object(forKey: "formatGoOnSave") as? Bool ?? true
        showLineDiffBar = defaults.object(forKey: "showLineDiffBar") as? Bool ?? true
        renderMarkdownPreview = defaults.bool(forKey: "renderMarkdownPreview")
        keepGlassWhenInactive = defaults.object(forKey: "keepGlassWhenInactive") as? Bool ?? true
        autoOpenThreeWayMerge = defaults.object(forKey: "autoOpenThreeWayMerge") as? Bool ?? true
        lspJumpOpenMode = LSPJumpOpenMode(rawValue: defaults.string(forKey: "lspJumpOpenMode") ?? "") ?? .file
        if let rawTimeout = defaults.object(forKey: "lspIdleTimeoutSeconds") as? Int,
           let parsedTimeout = LSPIdleTimeout(rawValue: rawTimeout) {
            lspIdleTimeout = parsedTimeout
        } else {
            lspIdleTimeout = .minutes15
        }
        let legacyProvider = AgentProvider(rawValue: defaults.string(forKey: "aiAgentProvider") ?? "") ?? .agy
        let legacyModels = defaults.dictionary(forKey: "aiAgentModels") as? [String: String] ?? [:]
        aiCommitProvider = AgentProvider(rawValue: defaults.string(forKey: "aiCommitProvider") ?? "") ?? legacyProvider
        aiCommitModels = defaults.dictionary(forKey: "aiCommitModels") as? [String: String] ?? legacyModels
        aiCommitModelSelectionJSON = defaults.string(forKey: "aiCommitModelSelectionJSON") ?? ""
        aiGroupingProvider = AgentProvider(rawValue: defaults.string(forKey: "aiGroupingProvider") ?? "") ?? legacyProvider
        aiGroupingModels = defaults.dictionary(forKey: "aiGroupingModels") as? [String: String] ?? legacyModels
        aiGroupingModelSelectionJSON = defaults.string(forKey: "aiGroupingModelSelectionJSON") ?? ""
        aiReviewProvider = AgentProvider(rawValue: defaults.string(forKey: "aiReviewProvider") ?? "") ?? legacyProvider
        aiReviewModels = defaults.dictionary(forKey: "aiReviewModels") as? [String: String] ?? legacyModels
        aiReviewModelSelectionJSON = defaults.string(forKey: "aiReviewModelSelectionJSON") ?? ""
        projectCustomIcons = defaults.dictionary(forKey: "projectCustomIcons") as? [String: String] ?? [:]
        aiGroupingIncludePatterns = defaults.string(forKey: "aiGroupingIncludePatterns") ?? ""
        aiGroupingExcludeTestFiles = defaults.bool(forKey: "aiGroupingExcludeTestFiles")
        let rawBlacklists = defaults.dictionary(forKey: "aiGroupingBlacklists") as? [String: [String]] ?? [:]
        var cleanedBlacklists: [String: [String]] = [:]
        for (repoKey, paths) in rawBlacklists {
            let normalized = Array(Set(paths.map(AIHunkGroupingFilter.normalizePath).filter { !$0.isEmpty })).sorted()
            if !normalized.isEmpty {
                cleanedBlacklists[repoKey] = normalized
            }
        }
        aiGroupingBlacklists = cleanedBlacklists
        if let cachedData = defaults.data(forKey: Self.aiCachedModelsKey),
           let decoded = try? JSONDecoder().decode([String: [AgentModel]].self, from: cachedData) {
            aiCachedModels = decoded.filter { AgentProvider(rawValue: $0.key) != nil && !$0.value.isEmpty }
        }
        if let savedFormat = defaults.string(forKey: "commitMessageFormat"),
           !savedFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            commitMessageFormat = savedFormat
        } else {
            commitMessageFormat = Self.defaultCommitMessageFormat
        }
        projectsHeight = (defaults.object(forKey: "projectsHeight") as? Double).map { max(0, $0) }
        listVisible = defaults.object(forKey: "listVisible") as? Bool ?? false
        agentPaneVisible = AppEnvironment.isAppStore ? false : defaults.bool(forKey: "agentPaneVisible")
        let paneWidth = defaults.object(forKey: "agentPaneWidth") as? Double ?? 420
        agentPaneWidth = min(Self.agentPaneRange.upperBound, max(Self.agentPaneRange.lowerBound, paneWidth))
        let rawLayoutMode = defaults.string(forKey: "agentLayoutMode") ?? ""
        agentLayoutMode = AppEnvironment.isAppStore
            ? .rightPane
            : (AgentWorkspaceLayoutMode(rawValue: rawLayoutMode) ?? .rightPane)
        let rawChatWidth = defaults.string(forKey: "agentChatWidthMode") ?? ""
        agentChatWidthMode = AgentChatWidthMode(rawValue: rawChatWidth) ?? .comfortable
        let rawSendPref = defaults.string(forKey: "agentActiveTurnSendPreference") ?? ""
        agentActiveTurnSendPreference = ActiveTurnSendPreference(rawValue: rawSendPref) ?? .steer
        let rawToolDisclosure = defaults.string(forKey: "agentToolDisclosureMode") ?? ""
        if let parsedDisclosure = AgentToolDisclosureMode(rawValue: rawToolDisclosure) {
            agentToolDisclosureMode = parsedDisclosure
        } else {
            let legacyExpanded = defaults.object(forKey: "commandToolOutputDefaultExpanded") as? Bool ?? false
            agentToolDisclosureMode = legacyExpanded ? .expanded : .collapsed
        }
        connectAutoStart = defaults.bool(forKey: "connectAutoStart")
        let savedPort = defaults.object(forKey: "connectPort") as? Int ?? 0
        connectPort = min(65535, max(0, savedPort))
        relayConfigJSON = defaults.string(forKey: "relayConfigJSON") ?? ""
        directNotifyConfigsJSON = defaults.string(forKey: "directNotifyConfigsJSON") ?? ""
        notifyRouteBySystemIdle = defaults.bool(forKey: "notifyRouteBySystemIdle")
        let savedIdleThreshold = defaults.object(forKey: "notifyIdleThresholdSeconds") as? Int
            ?? Int(NotificationRoutingConfig.defaultIdleThresholdSeconds)
        notifyIdleThresholdSeconds = Int(NotificationRoutingConfig.clampedThreshold(TimeInterval(savedIdleThreshold)).rounded())
        disabledSkillIDs = defaults.stringArray(forKey: "disabledSkillIDs") ?? []
        let rawProvider = defaults.string(forKey: "defaultAgentProviderRaw") ?? T3ProviderKind.agy.rawValue
        defaultAgentProviderRaw = T3ProviderKind(rawValue: rawProvider)?.rawValue ?? T3ProviderKind.agy.rawValue
        defaultAgentModelID = defaults.string(forKey: "defaultAgentModelID").flatMap { $0.isEmpty ? nil : $0 }
        defaultAgentThoughtLevel = defaults.string(forKey: "defaultAgentThoughtLevel").flatMap { $0.isEmpty ? nil : $0 }
        defaultAgentPersonaID = defaults.string(forKey: "defaultAgentPersonaID").flatMap { $0.isEmpty ? nil : $0 }
        agentRuntimeModesByProvider = defaults.dictionary(forKey: "agentRuntimeModesByProvider") as? [String: String] ?? [:]
        autoGenerateThreadTitles = defaults.object(forKey: "autoGenerateThreadTitles") as? Bool ?? true
        threadTitleInstructions = defaults.string(forKey: "threadTitleInstructions") ?? ""
        threadTitleModelSelectionJSON = defaults.string(forKey: "threadTitleModelSelectionJSON") ?? ""
        openedAgentWorktreePaths = defaults.stringArray(forKey: "openedAgentWorktreePaths") ?? []
    }

    func save() {
        defaults.set(appearance.rawValue, forKey: "appearance")
        defaults.set(fontSize, forKey: "fontSize")
        defaults.set(uiFontSize, forKey: "uiFontSize")
        defaults.set(uiFontFamily, forKey: "uiFontFamily")
        defaults.set(uiFontWeight.rawValue, forKey: "uiFontWeight")
        defaults.set(markdownFontFamily, forKey: "markdownFontFamily")
        defaults.set(markdownHeadingFontFamily, forKey: "markdownHeadingFontFamily")
        defaults.set(markdownFontSize, forKey: "markdownFontSize")
        defaults.set(markdownFontWeight.rawValue, forKey: "markdownFontWeight")
        defaults.set(markdownBoldFontWeight.rawValue, forKey: "markdownBoldFontWeight")
        defaults.set(markdownLineSpacing, forKey: "markdownLineSpacing")
        defaults.set(markdownCodeLineSpacing, forKey: "markdownCodeLineSpacing")
        defaults.set(markdownFauxBoldStrength, forKey: "markdownFauxBoldStrength")
        defaults.set(markdownBodyBrightness, forKey: "markdownBodyBrightness")
        defaults.set(markdownHeadingBrightness, forKey: "markdownHeadingBrightness")
        defaults.set(markdownBoldBrightness, forKey: "markdownBoldBrightness")
        defaults.set(markdownEmphasisBrightness, forKey: "markdownEmphasisBrightness")
        defaults.set(markdownFontOverrides, forKey: "markdownFontOverrides")
        if let encodedSlotStyles = try? JSONEncoder().encode(markdownSlotStyles) {
            defaults.set(encodedSlotStyles, forKey: "markdownSlotStyles")
        } else {
            defaults.removeObject(forKey: "markdownSlotStyles")
        }
        defaults.set(terminalFontSize, forKey: "terminalFontSize")
        defaults.set(codeFontFamily, forKey: "codeFontFamily")  // nil removes the key
        defaults.set(codeFontMainWeight.rawValue, forKey: "codeFontMainWeight")
        defaults.set(codeFontBoldWeight.rawValue, forKey: "codeFontBoldWeight")
        defaults.set(codeFontLigatures, forKey: "codeFontLigatures")
        defaults.set(terminalFontFamily, forKey: "terminalFontFamily")
        defaults.set(unified, forKey: "unified")
        defaults.set(ignoreWhitespace, forKey: "ignoreWhitespace")
        defaults.set(ignoreComments, forKey: "ignoreComments")
        defaults.set(normalizeJSON, forKey: "normalizeJSON")
        defaults.set(detectMoves, forKey: "detectMoves")
        defaults.set(detectRenames, forKey: "detectRenames")
        defaults.set(collapseUnchanged, forKey: "collapseUnchanged")
        defaults.set(flatList, forKey: "flatList")
        defaults.set(sidebarWidth, forKey: "sidebarWidth")
        defaults.set(listWidth, forKey: "listWidth")
        defaults.set(terminalHeight, forKey: "terminalHeight")
        defaults.set(commitBoxHeight, forKey: "commitBoxHeight")
        defaults.set(followFile, forKey: "followFile")
        defaults.set(vimMode, forKey: "vimMode")
        defaults.set(vimRelativeLineNumbers, forKey: "vimRelativeLineNumbers")
        defaults.set(NSColor.normalizedHexColor(vimCursorColorHex), forKey: "vimCursorColor")
        defaults.set(stickyLines, forKey: "stickyLines")
        defaults.set(stickyLinesMaxCount, forKey: "stickyLinesMaxCount")
        defaults.set(formatGoOnSave, forKey: "formatGoOnSave")
        defaults.set(showLineDiffBar, forKey: "showLineDiffBar")
        defaults.set(renderMarkdownPreview, forKey: "renderMarkdownPreview")
        defaults.set(keepGlassWhenInactive, forKey: "keepGlassWhenInactive")
        defaults.set(autoOpenThreeWayMerge, forKey: "autoOpenThreeWayMerge")
        defaults.set(lspJumpOpenMode.rawValue, forKey: "lspJumpOpenMode")
        defaults.set(lspIdleTimeout.rawValue, forKey: "lspIdleTimeoutSeconds")
        defaults.set(aiCommitProvider.rawValue, forKey: "aiCommitProvider")
        defaults.set(aiCommitModels, forKey: "aiCommitModels")
        defaults.set(aiCommitModelSelectionJSON, forKey: "aiCommitModelSelectionJSON")
        defaults.set(aiGroupingProvider.rawValue, forKey: "aiGroupingProvider")
        defaults.set(aiGroupingModels, forKey: "aiGroupingModels")
        defaults.set(aiGroupingModelSelectionJSON, forKey: "aiGroupingModelSelectionJSON")
        defaults.set(aiReviewProvider.rawValue, forKey: "aiReviewProvider")
        defaults.set(aiReviewModels, forKey: "aiReviewModels")
        defaults.set(aiReviewModelSelectionJSON, forKey: "aiReviewModelSelectionJSON")
        defaults.set(projectCustomIcons, forKey: "projectCustomIcons")
        defaults.set(aiGroupingIncludePatterns, forKey: "aiGroupingIncludePatterns")
        defaults.set(aiGroupingExcludeTestFiles, forKey: "aiGroupingExcludeTestFiles")
        defaults.set(aiGroupingBlacklists, forKey: "aiGroupingBlacklists")
        // Keep legacy key aligned with commit provider for downgrade compatibility.
        defaults.set(aiCommitProvider.rawValue, forKey: "aiAgentProvider")
        if commitMessageFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            defaults.removeObject(forKey: "commitMessageFormat")
        } else {
            defaults.set(commitMessageFormat, forKey: "commitMessageFormat")
        }
        defaults.set(projectsHeight, forKey: "projectsHeight")  // nil removes the key
        defaults.set(listVisible, forKey: "listVisible")
        defaults.set(agentPaneVisible, forKey: "agentPaneVisible")
        defaults.set(min(Self.agentPaneRange.upperBound, max(Self.agentPaneRange.lowerBound, agentPaneWidth)), forKey: "agentPaneWidth")
        defaults.set(agentLayoutMode.rawValue, forKey: "agentLayoutMode")
        defaults.set(agentChatWidthMode.rawValue, forKey: "agentChatWidthMode")
        defaults.set(agentActiveTurnSendPreference.rawValue, forKey: "agentActiveTurnSendPreference")
        defaults.set(agentToolDisclosureMode.rawValue, forKey: "agentToolDisclosureMode")
        defaults.set(commandToolOutputDefaultExpanded, forKey: "commandToolOutputDefaultExpanded")
        defaults.set(connectAutoStart, forKey: "connectAutoStart")
        defaults.set(min(65535, max(0, connectPort)), forKey: "connectPort")
        defaults.set(relayConfigJSON, forKey: "relayConfigJSON")
        defaults.set(directNotifyConfigsJSON, forKey: "directNotifyConfigsJSON")
        defaults.set(notifyRouteBySystemIdle, forKey: "notifyRouteBySystemIdle")
        defaults.set(
            Int(NotificationRoutingConfig.clampedThreshold(TimeInterval(notifyIdleThresholdSeconds)).rounded()),
            forKey: "notifyIdleThresholdSeconds"
        )
        defaults.set(disabledSkillIDs, forKey: "disabledSkillIDs")
        defaults.set(defaultAgentProviderRaw, forKey: "defaultAgentProviderRaw")
        defaults.set(defaultAgentModelID, forKey: "defaultAgentModelID")
        defaults.set(defaultAgentThoughtLevel, forKey: "defaultAgentThoughtLevel")
        defaults.set(defaultAgentPersonaID, forKey: "defaultAgentPersonaID")
        defaults.set(agentRuntimeModesByProvider, forKey: "agentRuntimeModesByProvider")
        defaults.set(autoGenerateThreadTitles, forKey: "autoGenerateThreadTitles")
        defaults.set(threadTitleInstructions, forKey: "threadTitleInstructions")
        defaults.set(threadTitleModelSelectionJSON, forKey: "threadTitleModelSelectionJSON")
        defaults.set(openedAgentWorktreePaths, forKey: "openedAgentWorktreePaths")
        // Not the language: it is written when chosen, so that quitting never puts back a stale one over a
        // choice made since in System Settings.
    }

    /// Returns the last-selected permission policy (`RuntimeMode`) remembered for `provider`, defaulting to `.approvalRequired`.
    func runtimeMode(for provider: T3ProviderKind) -> RuntimeMode {
        guard let raw = agentRuntimeModesByProvider[provider.rawValue],
              let mode = RuntimeMode(rawValue: raw),
              mode != .disabled else {
            return .approvalRequired
        }
        return mode
    }

    /// Persists the preferred execution permission policy (`RuntimeMode`) for `provider`.
    func setRuntimeMode(_ mode: RuntimeMode, for provider: T3ProviderKind) {
        guard mode != .disabled else { return }
        agentRuntimeModesByProvider[provider.rawValue] = mode.rawValue
        save()
    }

    /// Restores the AI commit message format template to its built-in default and persists it.
    func resetCommitMessageFormat() {
        commitMessageFormat = Self.defaultCommitMessageFormat
        save()
    }

    /// Saves a language picked in Settings; it shows from the next launch.
    func chooseLanguage(_ choice: Language) {
        language = choice
        choice.store(in: defaults)
    }

    /// Picks up a language set elsewhere since launch (System Settings ▸ Language & Region ▸ Applications).
    func reloadLanguage() {
        let stored = Language.stored(in: defaults)
        if stored != language { language = stored }
    }

    /// The chosen language is not the one this launch shows, so a restart is due.
    var languageNeedsRestart: Bool {
        language.isChinese(system: Language.systemLanguages) != Localization.isChinese
    }

    func applyAppearance() {
        switch appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Returns the explicit font family configured for a Markdown/Agent block slot, or `nil` when inheriting default.
    func markdownFontFamily(for slot: MarkdownFontSlot) -> String? {
        switch slot {
        case .body:
            return markdownFontFamily
        case .headingDefault:
            return markdownHeadingFontFamily
        default:
            if let family = markdownSlotStyles[slot.rawValue]?.fontFamily, !family.isEmpty {
                return family
            }
            guard let value = markdownFontOverrides[slot.rawValue], !value.isEmpty else { return nil }
            return value
        }
    }

    /// Persists or clears the font family override for `slot`.
    func setMarkdownFontFamily(_ family: String?, for slot: MarkdownFontSlot) {
        var style = markdownSlotStyle(for: slot)
        style.fontFamily = (family?.isEmpty == false) ? family : nil
        setMarkdownSlotStyle(style, for: slot)
    }

    /// Returns the complete per-slot typography style (family, size, weight, bold/italic/bold-italic).
    func markdownSlotStyle(for slot: MarkdownFontSlot) -> MarkdownSlotStyle {
        var style = markdownSlotStyles[slot.rawValue] ?? MarkdownSlotStyle()
        switch slot {
        case .body:
            style.fontFamily = markdownFontFamily
        case .headingDefault:
            style.fontFamily = markdownHeadingFontFamily
        default:
            if style.fontFamily == nil, let family = markdownFontOverrides[slot.rawValue], !family.isEmpty {
                style.fontFamily = family
            }
        }
        return style
    }

    /// Persists or clears all typography overrides for `slot`.
    func setMarkdownSlotStyle(_ style: MarkdownSlotStyle, for slot: MarkdownFontSlot) {
        var normalized = style
        if normalized.fontFamily?.isEmpty == true {
            normalized.fontFamily = nil
        }
        if let size = normalized.fontSize {
            let rounded = (size * 2).rounded() / 2
            normalized.fontSize = min(Self.markdownSlotFontSizeRange.upperBound, max(Self.markdownSlotFontSizeRange.lowerBound, rounded))
        }
        switch slot {
        case .body:
            markdownFontFamily = normalized.fontFamily
            var detailOnly = normalized
            detailOnly.fontFamily = nil
            if detailOnly.isEmpty {
                markdownSlotStyles.removeValue(forKey: slot.rawValue)
            } else {
                markdownSlotStyles[slot.rawValue] = detailOnly
            }
        case .headingDefault:
            markdownHeadingFontFamily = normalized.fontFamily
            var detailOnly = normalized
            detailOnly.fontFamily = nil
            if detailOnly.isEmpty {
                markdownSlotStyles.removeValue(forKey: slot.rawValue)
            } else {
                markdownSlotStyles[slot.rawValue] = detailOnly
            }
        default:
            if let family = normalized.fontFamily {
                markdownFontOverrides[slot.rawValue] = family
            } else {
                markdownFontOverrides.removeValue(forKey: slot.rawValue)
            }
            if normalized.isEmpty {
                markdownSlotStyles.removeValue(forKey: slot.rawValue)
            } else {
                markdownSlotStyles[slot.rawValue] = normalized
            }
        }
        save()
    }

    /// Clears all per-block Markdown/Agent typography overrides while preserving base reading size and line spacing.
    func resetAllMarkdownFontOverrides() {
        markdownFontFamily = nil
        markdownHeadingFontFamily = nil
        markdownFontOverrides.removeAll()
        markdownSlotStyles.removeAll()
        save()
    }

    nonisolated static func clampedMarkdownBrightness(_ value: Double) -> Double {
        let rounded = value.rounded()
        return min(markdownTextBrightnessRange.upperBound, max(markdownTextBrightnessRange.lowerBound, rounded))
    }

    nonisolated static func defaultMarkdownBrightness(for role: MarkdownTextToneRole) -> Double {
        switch role {
        case .body: return defaultMarkdownBodyBrightness
        case .heading: return defaultMarkdownHeadingBrightness
        case .bold: return defaultMarkdownBoldBrightness
        case .emphasis: return defaultMarkdownEmphasisBrightness
        }
    }

    func markdownBrightness(for role: MarkdownTextToneRole) -> Double {
        switch role {
        case .body: return markdownBodyBrightness
        case .heading: return markdownHeadingBrightness
        case .bold: return markdownBoldBrightness
        case .emphasis: return markdownEmphasisBrightness
        }
    }

    /// Persists only a single scalar typography setting key so continuous slider drags do not
    /// re-encode `markdownSlotStyles` JSON or rewrite all ~80 UserDefaults keys (including icon blobs).
    func saveSingleKey(_ value: Double, forKey key: String) {
        defaults.set(value, forKey: key)
    }

    func setMarkdownBrightness(_ value: Double, for role: MarkdownTextToneRole) {
        let clamped = Self.clampedMarkdownBrightness(value)
        guard clamped != markdownBrightness(for: role) else { return }
        switch role {
        case .body:
            markdownBodyBrightness = clamped
            defaults.set(clamped, forKey: "markdownBodyBrightness")
        case .heading:
            markdownHeadingBrightness = clamped
            defaults.set(clamped, forKey: "markdownHeadingBrightness")
        case .bold:
            markdownBoldBrightness = clamped
            defaults.set(clamped, forKey: "markdownBoldBrightness")
        case .emphasis:
            markdownEmphasisBrightness = clamped
            defaults.set(clamped, forKey: "markdownEmphasisBrightness")
        }
    }

    func applyMarkdownBrightnessPreset(_ preset: MarkdownTextBrightnessPreset) {
        markdownBodyBrightness = preset.brightness(for: .body)
        markdownHeadingBrightness = preset.brightness(for: .heading)
        markdownBoldBrightness = preset.brightness(for: .bold)
        markdownEmphasisBrightness = preset.brightness(for: .emphasis)
        save()
    }

    func resetMarkdownTextBrightness(for role: MarkdownTextToneRole? = nil) {
        if let role {
            setMarkdownBrightness(Self.defaultMarkdownBrightness(for: role), for: role)
        } else {
            applyMarkdownBrightnessPreset(.balanced)
        }
    }

    var hasCustomMarkdownTextBrightness: Bool {
        MarkdownTextToneRole.allCases.contains {
            abs(markdownBrightness(for: $0) - Self.defaultMarkdownBrightness(for: $0)) > 0.01
        }
    }

    var activeMarkdownBrightnessPreset: MarkdownTextBrightnessPreset? {
        MarkdownTextBrightnessPreset.allCases.first { preset in
            MarkdownTextToneRole.allCases.allSatisfy { role in
                abs(markdownBrightness(for: role) - preset.brightness(for: role)) < 0.01
            }
        }
    }
}

/// Semantic text categories that support independent grayscale/brightness tuning in Markdown & chat reading views.
enum MarkdownTextToneRole: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case body
    case heading
    case bold
    case emphasis

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .body: return L("Normal text", "普通内容")
        case .heading: return L("Headings", "标题")
        case .bold: return L("Bold", "加粗")
        case .emphasis: return L("Emphasis & quotes", "重点")
        }
    }

    @MainActor var helpText: String {
        switch self {
        case .body:
            return L("Paragraphs, lists, table cells, inline code, and user message body text", "段落、列表、表格正文、行内代码与用户气泡正文")
        case .heading:
            return L("Markdown headings (#–######) and table headers", "Markdown 各级标题 (#–######) 与表格标题")
        case .bold:
            return L("Bold and bold-italic spans (**bold**, <b>, <strong>)", "加粗与粗斜体内容（**粗体**、<b>、<strong>）")
        case .emphasis:
            return L("Italics (*em*), blockquotes (>), highlights (<mark>), underlines (<u>), and <kbd>", "斜体 (*强调*)、引用块 (>)、高亮 (<mark>)、下划线 (<u>) 与按键标记")
        }
    }
}

/// Quick reading contrast/grayscale presets for Markdown & conversation text.
enum MarkdownTextBrightnessPreset: String, CaseIterable, Hashable, Sendable, Identifiable {
    case soft
    case balanced
    case crisp

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .soft: return L("Soft Night", "护眼柔和")
        case .balanced: return L("Balanced", "均衡默认")
        case .crisp: return L("High Contrast", "高对比度")
        }
    }

    func brightness(for role: MarkdownTextToneRole) -> Double {
        switch (self, role) {
        case (.soft, .body): return 68
        case (.soft, .heading): return 80
        case (.soft, .bold): return 80
        case (.soft, .emphasis): return 72
        case (.balanced, .body): return Settings.defaultMarkdownBodyBrightness
        case (.balanced, .heading): return Settings.defaultMarkdownHeadingBrightness
        case (.balanced, .bold): return Settings.defaultMarkdownBoldBrightness
        case (.balanced, .emphasis): return Settings.defaultMarkdownEmphasisBrightness
        case (.crisp, .body): return 88
        case (.crisp, .heading): return 94
        case (.crisp, .bold): return 94
        case (.crisp, .emphasis): return 88
        }
    }
}

/// Emphasis style (normal, bold, italic, or bold italic) for per-slot Agent & Markdown typography.
enum MarkdownSlotEmphasis: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case regular
    case bold
    case italic
    case boldItalic

    var id: String { rawValue }

    var isBold: Bool {
        self == .bold || self == .boldItalic
    }

    var isItalic: Bool {
        self == .italic || self == .boldItalic
    }

    @MainActor var shortTitle: String {
        switch self {
        case .regular: return L("Normal", "常规")
        case .bold: return L("Bold", "粗体")
        case .italic: return L("Italic", "斜体")
        case .boldItalic: return L("Bold Italic", "粗斜体")
        }
    }
}

/// Per-slot typography overrides on top of base reading settings.
struct MarkdownSlotStyle: Codable, Equatable, Hashable, Sendable {
    var fontFamily: String? = nil
    var fontSize: Double? = nil
    var fontWeight: CodeFontWeight? = nil
    var emphasis: MarkdownSlotEmphasis = .regular

    var isEmpty: Bool {
        (fontFamily == nil || fontFamily?.isEmpty == true)
            && fontSize == nil
            && fontWeight == nil
            && emphasis == .regular
    }

    var hasDetailCustomization: Bool {
        fontSize != nil || fontWeight != nil || emphasis != .regular
    }
}

/// Per-block font override slots for Agent answers and Markdown previews.
enum MarkdownFontSlot: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case body
    case headingDefault
    case h1
    case h2
    case h3
    case h4To6
    case blockquote
    case listLevel1
    case listLevel2
    case orderedMarker
    case taskList
    case tableHeader
    case tableBody
    case code
    case link
    case mermaid
    case thinking
    case toolOutput
    case userBubble

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .body: return L("Body font", "正文字体")
        case .headingDefault: return L("Default heading font", "通用标题字体")
        case .h1: return L("Heading 1 (#)", "一级标题 (#)")
        case .h2: return L("Heading 2 (##)", "二级标题 (##)")
        case .h3: return L("Heading 3 (###)", "三级标题 (###)")
        case .h4To6: return L("Headings 4–6", "四至六级标题")
        case .blockquote: return L("Blockquote (>)", "引用文本 (>)")
        case .listLevel1: return L("Level 1 List", "一级列表")
        case .listLevel2: return L("Level 2+ Nested List", "二级及嵌套列表")
        case .orderedMarker: return L("Ordered List Numbers", "有序列表序号")
        case .taskList: return L("Task List (- [ ])", "任务列表 (- [ ])")
        case .tableHeader: return L("Table Header", "表格标题")
        case .tableBody: return L("Table Cells", "表格内容")
        case .code: return L("Code Blocks & Inline Code", "代码块与行内代码")
        case .link: return L("Links & File Paths", "超链接与文件路径")
        case .mermaid: return L("Mermaid Diagrams", "Mermaid 图表")
        case .thinking: return L("Thinking Process", "思考过程")
        case .toolOutput: return L("Tool Cards & Output", "工具卡片与输出")
        case .userBubble: return L("User Prompt Bubble", "用户提问气泡")
        }
    }

    @MainActor var defaultFallbackTitle: String {
        switch self {
        case .body:
            return L("Follow Interface Font", "跟随界面字体")
        case .headingDefault:
            return L("Follow Body Font", "跟随正文字体")
        case .h1, .h2, .h3, .h4To6:
            return L("Follow Default Heading", "跟随通用标题字体")
        case .listLevel2:
            return L("Follow Level 1 List", "跟随一级列表")
        case .taskList:
            return L("Follow List Font", "跟随列表字体")
        case .orderedMarker:
            return L("System Monospace", "系统等宽数字")
        case .code, .toolOutput:
            return L("Follow Code Font", "跟随编辑器代码字体")
        case .link:
            return L("Follow Context Text", "跟随所在文本")
        case .blockquote, .listLevel1, .tableHeader, .tableBody, .mermaid, .thinking, .userBubble:
            return L("Follow Body Font", "跟随正文字体")
        }
    }

    static let headingSlots: [MarkdownFontSlot] = [.h1, .h2, .h3, .h4To6]
    static let blockAndListSlots: [MarkdownFontSlot] = [
        .blockquote, .listLevel1, .listLevel2, .orderedMarker, .taskList,
        .tableHeader, .tableBody, .code, .link, .mermaid,
    ]
    static let agentSlots: [MarkdownFontSlot] = [.thinking, .toolOutput, .userBubble]

    /// Baseline point size for this slot when stepping from "Default".
    func suggestedDefaultFontSize(baseFontSize: Double) -> Double {
        let raw: Double = switch self {
        case .body: baseFontSize
        case .headingDefault: baseFontSize + 3
        case .h1: baseFontSize + 6
        case .h2: baseFontSize + 4
        case .h3: baseFontSize + 2.5
        case .h4To6: baseFontSize + 1
        case .blockquote: baseFontSize * 0.96
        case .tableHeader: baseFontSize * 0.92
        case .tableBody: baseFontSize * 0.9
        case .code: baseFontSize * 0.92
        case .mermaid: 12
        case .thinking: max(10.5, baseFontSize - 1.5)
        case .toolOutput: 11.5
        case .listLevel1, .listLevel2, .orderedMarker, .taskList, .link, .userBubble: baseFontSize
        }
        return min(Settings.markdownSlotFontSizeRange.upperBound, max(Settings.markdownSlotFontSizeRange.lowerBound, (raw * 2).rounded() / 2))
    }
}
