import AppKit
import CryptoKit
import Darwin
import Observation

/// Per-project remembered Agent composer toolbar preferences (`dif` CLI control switch and auto-review on finish).
struct ProjectAgentComposerDefaults: Codable, Equatable, Sendable {
    var cliControlMode: CLIControlMode
    var autoReviewOnFinish: Bool
    var autoReviewPromptPresetID: UUID?

    static let `default` = ProjectAgentComposerDefaults(
        cliControlMode: .off,
        autoReviewOnFinish: false,
        autoReviewPromptPresetID: nil
    )

    /// Enforces the invariant that `autoReviewOnFinish` requires `cliControlMode == .enabled`
    /// and optionally drops a deleted prompt preset ID.
    func normalized(validPresetIDs: Set<UUID>? = nil) -> ProjectAgentComposerDefaults {
        let validPreset: UUID?
        if let id = autoReviewPromptPresetID, let validPresetIDs {
            validPreset = validPresetIDs.contains(id) ? id : nil
        } else {
            validPreset = autoReviewPromptPresetID
        }
        let effectiveAutoReview = autoReviewOnFinish && cliControlMode == .enabled
        return ProjectAgentComposerDefaults(
            cliControlMode: cliControlMode,
            autoReviewOnFinish: effectiveAutoReview,
            autoReviewPromptPresetID: validPreset
        )
    }
}

/// Abstraction over local private secret storage for sensitive Settings credentials,
/// keeping credentials out of plaintext UserDefaults without prompting macOS Keychain dialogs.
protocol SettingsSecretBackend: Sendable {
    func readSecret(account: String) -> String?
    func writeSecret(_ secret: String, account: String) -> Bool
    func deleteSecret(account: String) -> Bool
}

/// Private `0600` JSON file-backed secret store under `Application Support/DiffCode`.
final class LocalFileSecretBackend: @unchecked Sendable, SettingsSecretBackend {
    static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("settings-secrets.json", isDirectory: false)
    }

    let fileURL: URL
    private let lock = NSLock()
    private var cachedSecrets: [String: String]?

    init(fileURL: URL = LocalFileSecretBackend.defaultFileURL) {
        self.fileURL = fileURL
    }

    private func loadSecretsLocked() -> [String: String] {
        if let cachedSecrets {
            return cachedSecrets
        }
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            cachedSecrets = [:]
            return [:]
        }
        _ = Darwin.chmod(fileURL.path, S_IRUSR | S_IWUSR)
        cachedSecrets = decoded
        return decoded
    }

    private func persistSecretsLocked(_ secrets: [String: String]) -> Bool {
        if secrets.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            cachedSecrets = [:]
            return true
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(secrets) else { return false }
        do {
            try ProviderRegistry.writeSecureFile(data, to: fileURL)
            cachedSecrets = secrets
            return true
        } catch {
            return false
        }
    }

    func readSecret(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadSecretsLocked()[account]
    }

    func writeSecret(_ secret: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var secrets = loadSecretsLocked()
        if secrets[account] == secret {
            return true
        }
        secrets[account] = secret
        return persistSecretsLocked(secrets)
    }

    func deleteSecret(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var secrets = loadSecretsLocked()
        guard secrets.removeValue(forKey: account) != nil else {
            return true
        }
        return persistSecretsLocked(secrets)
    }
}

struct DisabledSecretBackend: SettingsSecretBackend {
    func readSecret(account: String) -> String? { nil }
    func writeSecret(_ secret: String, account: String) -> Bool { false }
    func deleteSecret(account: String) -> Bool { false }
}

/// User preferences, persisted in UserDefaults.
@MainActor
@Observable
final class Settings {
    static let shared = Settings()

    static let uiFontRange: ClosedRange<Double> = 10...20
    static let popupListLineSpacingRange: ClosedRange<Double> = PopupCandidateListLayout.lineSpacingRange
    static let defaultPopupListLineSpacing: Double = PopupCandidateListLayout.defaultLineSpacing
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
    static let fileCacheLimitRange: ClosedRange<Int> = 5...200
    nonisolated static let defaultFileCacheLimit: Int = ProjectFileCacheStorage.defaultMaxEntries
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
    /// Extra vertical breathing room (in base pt) per row in search/preview candidate lists.
    var popupListLineSpacing: Double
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
    var terminalFontWeight: CodeFontWeight
    var unified: Bool
    var ignoreWhitespace: Bool
    /// Semantic diff toggles (used by semantic diff engine & viewer toolbar).
    var ignoreComments: Bool
    var normalizeJSON: Bool
    var detectMoves: Bool
    var detectRenames: Bool
    var splitUnrelatedChanges: Bool
    var collapseUnchanged: Bool
    var flatList: Bool
    var logGraphView: Bool
    var sidebarWidth: Double
    var listWidth: Double
    var terminalHeight: Double
    var commitBoxHeight: Double
    /// How tall the projects may grow above the file tree, as the user dragged it; nil is automatic.
    var projectsHeight: Double?
    /// Keep the file tree's selection on whatever file the viewer is showing.
    var followFile: Bool
    /// Show hidden dot-files and dot-directories in the project file tree.
    var showHiddenFiles: Bool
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
    /// Render the main window, detached window, and workspace panes with translucent Liquid Glass (`false` restores classic solid pre-glass colors).
    var panelLiquidGlass: Bool
    /// Keep the window's translucent glass material active even when the window is unfocused.
    /// Defaults to `false` so background/unfocused windows let macOS deactivate live Liquid Glass sampling and save GPU.
    var keepGlassWhenInactive: Bool
    static let keepGlassWhenInactiveDefaultV2MigratedKey = "keepGlassWhenInactiveDefaultV2Migrated"
    /// Render panels inside Agent conversation content with Liquid Glass (`false` uses non-glass styling with identical colors/borders).
    var agentContentLiquidGlass: Bool
    /// Render panels inside Markdown previews with Liquid Glass (`false` uses non-glass styling with identical colors/borders).
    var markdownPreviewLiquidGlass: Bool
    /// Automatically open the 3-way merge window whenever Git stops at merge/rebase/cherry-pick/stash conflicts.
    var autoOpenThreeWayMerge: Bool
    /// Maximum number of recently opened files and scroll/caret positions cached per project on disk.
    var fileCacheLimit: Int

    /// How often background auto-fetch checks remotes while the window is visible.
    enum AutoFetchInterval: Int, CaseIterable, Sendable {
        case seconds30 = 30
        case minute1 = 60
        case minutes2 = 120
        case minutes5 = 300
        case minutes15 = 900

        var duration: TimeInterval { TimeInterval(rawValue) }

        var title: String {
            switch self {
            case .seconds30: return L("30 sec", "30 秒")
            case .minute1: return L("1 min", "1 分钟")
            case .minutes2: return L("2 min", "2 分钟")
            case .minutes5: return L("5 min", "5 分钟")
            case .minutes15: return L("15 min", "15 分钟")
            }
        }
    }

    /// Automatically fetches remote commits in the background (GitHub remotes apply cooldown/backoff; non-GitHub remotes do not).
    var autoFetchEnabled: Bool
    /// Interval between background auto-fetch checks when enabled.
    var autoFetchInterval: AutoFetchInterval
    /// Canonical repository keys (`gitCommonDir` when available, otherwise canonical root path) where auto-fetch is disabled.
    var autoFetchDisabledRepoKeys: Set<String>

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
    /// Default runtime permission policy (`RuntimeMode`) used when launching AI Code Review.
    var aiReviewRuntimeMode: RuntimeMode
    /// Legacy fallback map for custom icons whose external disk write failed (normal icons live in `projectCustomIconFiles`).
    var projectCustomIcons: [String: String]
    /// Lightweight index mapping canonical repository path -> external PNG filename under `project-icons/`.
    var projectCustomIconFiles: [String: String]
    /// Space/comma-separated glob patterns restricting which files enter AI grouping (empty means all files).
    var aiGroupingIncludePatterns: String
    /// When enabled, test files (`*_test.go`, `*Tests.swift`, `tests/...`, etc.) are excluded from AI grouping.
    var aiGroupingExcludeTestFiles: Bool
    /// Per-repository blacklisted relative file paths excluded from AI grouping, keyed by `AIGroupStorage.repoKey(for:)`.
    var aiGroupingBlacklists: [String: [String]]
    /// User-configurable reusable regex file filter lists (exclude / include) shared across Changes, AI Grouping, Find, and References.
    var fileFilterLists: [FileFilterList]
    /// User-configurable named shortcut groups bundling multiple `FileFilterList`s for one-click selection.
    var fileFilterGroups: [FileFilterGroup]
    /// Selected `FileFilterList.id` UUID strings keyed by `FileFilterScope.rawValue` (fallback when no project is active).
    var fileFilterSelections: [String: [String]]
    /// Per-project selected `FileFilterList.id` UUID strings keyed by canonical project path -> `FileFilterScope.rawValue`.
    var projectFileFilterSelections: [String: [String: [String]]]
    /// Monotonically incremented whenever `fileFilterLists` or any filter selection changes so observers/popups refilter immediately.
    var fileFilterRevision: Int = 0
    private struct CompiledFileFilterCacheKey: Hashable {
        let scope: FileFilterScope
        let projectKey: String?
    }
    @ObservationIgnored private var cachedCompiledFileFilters: [CompiledFileFilterCacheKey: CompiledFileFilter] = [:]
    @ObservationIgnored private var cachedCompiledFileFiltersRevision: Int = -1
    /// Customizable commit message format specification used for AI commit generation.
    var commitMessageFormat: String
    /// Configurable code review prompt presets (at least one preset is always kept).
    var reviewPromptPresets: [AIReviewPromptPreset]
    /// Preferred default code review prompt preset ID used when triggering review without explicit selection.
    var defaultReviewPromptPresetID: UUID
    /// Per-project remembered Agent composer controls (`dif` CLI control mode & auto-review on finish),
    /// keyed by canonical project path.
    var projectAgentComposerDefaults: [String: ProjectAgentComposerDefaults]

    /// Controls default disclosure behavior for agent tool cards and thinking blocks.
    enum AgentToolDisclosureMode: String, CaseIterable, Codable, Sendable {
        /// Hides tool inputs/outputs behind a single status row by default (manually expandable), while keeping thinking blocks expanded.
        case minimal
        /// Keeps file reads and writes collapsed as a status row even while running; expands command and other tool inputs while running, then collapses when finished.
        case collapsed
        /// Expands command outputs and file reads by default.
        case expanded
    }

    /// Visual presentation mode for web-rendered Agent conversation timelines.
    enum AgentTimelineDisplayStyle: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
        /// Formatted panel cards (grouped activity bars, bordered thinking cards, tool call panels, rich subagent cards).
        case panels
        /// Text-focused flat timeline with inline phase badges and vertical rail.
        case text

        var id: String { rawValue }
    }

    /// Visual presentation style for outgoing message send feedback (composer + user bubble entry).
    enum AgentSendAnimationStyle: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
        /// Bubble floats into place with subtle overshoot and a diagonal sheen; composer gives a soft recoil.
        case floatSheen
        /// Composer text nudges upward and fades out; new bubble rises smoothly from below in a visual handoff.
        case handoffPush
        /// Top-edge luminous pulse wave on composer; new bubble condenses cleanly from soft blur into focus.
        case pulseCondense
        /// Ultra-fast understated fade-in with minimal composer tap so focus moves immediately to the reply.
        case minimalFade
        /// Disables outgoing send and user bubble entry animations.
        case off

        var id: String { rawValue }

        var displayTitle: String {
            switch self {
            case .floatSheen:
                L("Float & Sheen", "轻浮扫光")
            case .handoffPush:
                L("Handoff Push", "视线接力")
            case .pulseCondense:
                L("Pulse & Condense", "微光凝结")
            case .minimalFade:
                L("Minimal Fade", "极简柔现")
            case .off:
                L("Off", "关闭")
            }
        }

        var displayDetail: String {
            switch self {
            case .floatSheen:
                L(
                    "Bubble floats into place with a soft sheen; composer gives a subtle recoil.",
                    "新气泡原地轻浮落定并扫过柔光，输入框同步轻快微回弹。"
                )
            case .handoffPush:
                L(
                    "Composer text nudges upward as it clears; new bubble rises smoothly from below.",
                    "输入框文字轻向上推淡出，新气泡紧跟着从底部顺势顶入。"
                )
            case .pulseCondense:
                L(
                    "Top-edge pulse wave on send; new bubble condenses from soft blur into focus.",
                    "发送时输入框顶边泛起微光脉冲，新气泡从轻柔微糊弹性凝结清晰。"
                )
            case .minimalFade:
                L(
                    "Ultra-fast understated fade-in so attention moves straight to the reply.",
                    "不到零点二秒的极轻柔现，克制不晃眼，第一时间聚焦助手回复。"
                )
            case .off:
                L(
                    "Disables send and new-message entry motion.",
                    "关闭消息发送与新气泡入场动效。"
                )
            }
        }

        var symbolName: String {
            switch self {
            case .floatSheen: "sparkles"
            case .handoffPush: "arrow.up.forward.app"
            case .pulseCondense: "waveform.path.ecg"
            case .minimalFade: "circle.dotted"
            case .off: "nosign"
            }
        }
    }

    /// Ratchet style for macOS Force Touch trackpad haptic ticks while sweeping the timeline rail.
    enum TimelineHapticStyle: String, CaseIterable, Codable, Sendable {
        case edc
        case single
        case double
        case engage
        case triple
        case soft
    }

    /// Feedback intensity for timeline rail trackpad haptics.
    enum TimelineHapticStrength: String, CaseIterable, Codable, Sendable {
        case weak
        case medium
        case strong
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
    /// Visual layout style for web-rendered Agent conversations (`panels` vs `text`).
    var agentTimelineDisplayStyle: AgentTimelineDisplayStyle
    /// Visual feedback style when sending a message (`floatSheen`, `handoffPush`, `pulseCondense`, `minimalFade`, `off`).
    var agentSendAnimationStyle: AgentSendAnimationStyle
    /// Enables live rich-text Markdown formatting inside Agent composer inputs.
    var composerRichTextMarkdown: Bool
    /// Enables trackpad haptic clicks when sweeping across timeline rail markers.
    var timelineHapticsEnabled: Bool
    /// Ratchet waveform pattern used for timeline rail haptic ticks.
    var timelineHapticStyle: TimelineHapticStyle
    /// Strength level used for timeline rail haptic ticks.
    var timelineHapticStrength: TimelineHapticStrength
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
    var skillExtractionEnabled: Bool
    var skillExtractionMinToolCalls: Int
    var skillExtractionAutoSave: Bool
    var skillExtractionStorageTargetRaw: String
    var skillExtractionStage1ModelSelectionJSON: String
    var skillExtractionStage2ModelSelectionJSON: String
    var defaultAgentProviderRaw: String
    var defaultAgentModelID: String?
    var defaultAgentThoughtLevel: String?
    var defaultAgentPersonaID: String?
    var agentRuntimeModesByProvider: [String: String]
    var autoGenerateThreadTitles: Bool
    var threadTitleInstructions: String
    var threadTitleModelSelectionJSON: String
    var sessionShareDefaultExpiryRaw: String
    var sessionShareRiskCheckEnabled: Bool
    var sessionShareRiskModelSelectionJSON: String
    var sessionShareRiskPrompt: String
    var openedAgentWorktreePaths: [String]
    var enableProviderCLIUpdateChecks: Bool
    var autoInstallProviderCLIUpdates: Bool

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
            if let json = Self.encodeStableJSON(newValue) {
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
            if let json = Self.encodeStableJSON(newValue) {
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

    var sessionShareRiskModelSelection: ModelSelection? {
        get {
            guard !sessionShareRiskModelSelectionJSON.isEmpty,
                  let data = sessionShareRiskModelSelectionJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ModelSelection.self, from: data) else {
                return nil
            }
            return decoded
        }
        set {
            if let newValue,
               let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                sessionShareRiskModelSelectionJSON = json
            } else {
                sessionShareRiskModelSelectionJSON = ""
            }
        }
    }

    var skillExtractionStorageTarget: SkillExtractionStorageTarget {
        get {
            SkillExtractionStorageTarget(rawValue: skillExtractionStorageTargetRaw) ?? .projectAgents
        }
        set {
            skillExtractionStorageTargetRaw = newValue.rawValue
        }
    }

    var skillExtractionStage1ModelSelection: ModelSelection? {
        get {
            guard !skillExtractionStage1ModelSelectionJSON.isEmpty,
                  let data = skillExtractionStage1ModelSelectionJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ModelSelection.self, from: data) else {
                return nil
            }
            return decoded
        }
        set {
            if let newValue,
               let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                skillExtractionStage1ModelSelectionJSON = json
            } else {
                skillExtractionStage1ModelSelectionJSON = ""
            }
        }
    }

    var skillExtractionStage2ModelSelection: ModelSelection? {
        get {
            guard !skillExtractionStage2ModelSelectionJSON.isEmpty,
                  let data = skillExtractionStage2ModelSelectionJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ModelSelection.self, from: data) else {
                return nil
            }
            return decoded
        }
        set {
            if let newValue,
               let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                skillExtractionStage2ModelSelectionJSON = json
            } else {
                skillExtractionStage2ModelSelectionJSON = ""
            }
        }
    }

    var skillExtractionConfiguration: SkillExtractionConfiguration {
        SkillExtractionConfiguration(
            enabled: skillExtractionEnabled,
            minToolCalls: SkillExtractionConfiguration.clampedMinToolCalls(skillExtractionMinToolCalls),
            autoSave: skillExtractionAutoSave,
            storageTarget: skillExtractionStorageTarget,
            stage1ModelSelection: skillExtractionStage1ModelSelection,
            stage2ModelSelection: skillExtractionStage2ModelSelection
        )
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

    /// Default directory where externalized project custom icon PNG files are persisted.
    nonisolated static var defaultProjectIconsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("project-icons", isDirectory: true)
    }

    /// Returns whether auto-fetch is explicitly disabled for the repository containing `url`.
    /// Short-circuits with zero disk I/O when no exclusions exist, and caches resolved common-dir keys in memory.
    func isAutoFetchDisabled(for url: URL) -> Bool {
        guard !autoFetchDisabledRepoKeys.isEmpty else { return false }
        return autoFetchDisabledRepoKeys.contains(cachedAutoFetchRepoKey(for: url))
    }

    func isAutoFetchEffective(for url: URL) -> Bool {
        autoFetchEnabled && !isAutoFetchDisabled(for: url)
    }

    func setAutoFetchDisabled(_ disabled: Bool, for url: URL) {
        let key = Git.canonicalCommonDirKey(for: url)
        autoFetchRepoKeyCache[url.standardizedFileURL.path] = key
        let changed = disabled
            ? autoFetchDisabledRepoKeys.insert(key).inserted
            : (autoFetchDisabledRepoKeys.remove(key) != nil)
        if changed {
            save()
        }
    }

    private func cachedAutoFetchRepoKey(for url: URL) -> String {
        let normalizedPath = url.standardizedFileURL.path
        if let cached = autoFetchRepoKeyCache[normalizedPath] {
            return cached
        }
        let resolved = Git.canonicalCommonDirKey(for: url)
        autoFetchRepoKeyCache[normalizedPath] = resolved
        return resolved
    }

    /// Canonical storage key for a repository/project custom icon.
    static func canonicalProjectIconKey(forRepoPath path: String) -> String {
        let resolved = CanonicalPathCache.resolve(path)
        return resolved.isEmpty ? path : resolved
    }

    private nonisolated static func projectIconFilename(forCanonicalKey key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).png"
    }

    /// Returns custom PNG icon bytes configured for `path`, loading on demand from disk with in-memory caching.
    func projectCustomIconData(forRepoPath path: String) -> Data? {
        let key = Self.canonicalProjectIconKey(forRepoPath: path)
        // Touch observable dictionaries so SwiftUI rows automatically refresh when icons change.
        let filename = projectCustomIconFiles[key] ?? projectCustomIconFiles[path]
        let legacyBase64 = projectCustomIcons[key] ?? projectCustomIcons[path]

        if let cached = projectIconDataCache[key] {
            return cached
        }
        if let filename, !filename.isEmpty {
            let fileURL = projectIconsDirectory.appendingPathComponent(filename, isDirectory: false)
            if let diskData = try? Data(contentsOf: fileURL), !diskData.isEmpty {
                cacheProjectIconData(diskData, forKey: key)
                return diskData
            }
        }
        if let legacyBase64, !legacyBase64.isEmpty, let decoded = Data(base64Encoded: legacyBase64), !decoded.isEmpty {
            cacheProjectIconData(decoded, forKey: key)
            return decoded
        }
        return nil
    }

    /// Persists or clears custom PNG icon bytes for the repository at `path`.
    func setProjectCustomIconData(_ data: Data?, forRepoPath path: String) {
        let key = Self.canonicalProjectIconKey(forRepoPath: path)
        if let data, !data.isEmpty {
            let filename = Self.projectIconFilename(forCanonicalKey: key)
            if writeProjectIconToDisk(data, filename: filename) {
                projectCustomIconFiles[key] = filename
                if key != path {
                    projectCustomIconFiles.removeValue(forKey: path)
                }
                projectCustomIcons.removeValue(forKey: key)
                projectCustomIcons.removeValue(forKey: path)
            } else {
                // Safe fallback if disk storage is unavailable.
                projectCustomIcons[key] = data.base64EncodedString()
                if key != path {
                    projectCustomIcons.removeValue(forKey: path)
                }
            }
            cacheProjectIconData(data, forKey: key)
        } else {
            let existingFile = projectCustomIconFiles[key] ?? projectCustomIconFiles[path]
            projectCustomIconFiles.removeValue(forKey: key)
            projectCustomIconFiles.removeValue(forKey: path)
            projectCustomIcons.removeValue(forKey: key)
            projectCustomIcons.removeValue(forKey: path)
            projectIconDataCache.removeValue(forKey: key)
            projectIconDataCacheOrder.removeAll { $0 == key }
            if let existingFile, !existingFile.isEmpty,
               !projectCustomIconFiles.values.contains(existingFile) {
                let fileURL = projectIconsDirectory.appendingPathComponent(existingFile, isDirectory: false)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        save()
    }

    private func cacheProjectIconData(_ data: Data, forKey key: String) {
        projectIconDataCache[key] = data
        projectIconDataCacheOrder.removeAll { $0 == key }
        projectIconDataCacheOrder.append(key)
        if projectIconDataCacheOrder.count > 64 {
            let evicted = projectIconDataCacheOrder.removeFirst()
            projectIconDataCache.removeValue(forKey: evicted)
        }
    }

    /// Removes any `.png` files under `project-icons/` that are no longer referenced by `projectCustomIconFiles`.
    @discardableResult
    func pruneOrphanProjectIconFiles() -> Int {
        let referenced = Set(projectCustomIconFiles.values)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: projectIconsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var removed = 0
        for file in entries where file.pathExtension.lowercased() == "png" {
            if !referenced.contains(file.lastPathComponent),
               (try? fm.removeItem(at: file)) != nil {
                removed += 1
            }
        }
        return removed
    }

    private func writeProjectIconToDisk(_ data: Data, filename: String) -> Bool {
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: projectIconsDirectory.path) {
                try fm.createDirectory(at: projectIconsDirectory, withIntermediateDirectories: true)
            }
            let fileURL = projectIconsDirectory.appendingPathComponent(filename, isDirectory: false)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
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
        let lists = selectedFileFilterLists(for: .aiGrouping, projectURL: repoURL)
        return AIHunkGroupingFilter(
            includePatternsRaw: aiGroupingIncludePatterns,
            excludeTestFiles: aiGroupingExcludeTestFiles,
            excludedPaths: aiGroupingBlacklist(for: repoURL),
            filterLists: lists.isEmpty ? nil : lists
        )
    }

    // MARK: Unified File Filter Lists

    /// Canonical storage key for per-project file filter selections.
    static func canonicalFileFilterProjectKey(for projectURL: URL) -> String {
        canonicalProjectKey(forPath: projectURL.path)
    }

    private func invalidateFileFilterCache() {
        fileFilterRevision &+= 1
        cachedCompiledFileFilters.removeAll(keepingCapacity: true)
        cachedCompiledFileFiltersRevision = -1
    }

    /// Returns the ordered list of currently selected `FileFilterList` IDs for `scope` (scoped to `projectURL` when provided),
    /// dropping any deleted IDs.
    func selectedFileFilterListIDs(for scope: FileFilterScope, projectURL: URL? = nil) -> [UUID] {
        let rawIDs: [String]?
        if let projectURL {
            let projectKey = Self.canonicalFileFilterProjectKey(for: projectURL)
            rawIDs = projectFileFilterSelections[projectKey]?[scope.rawValue]
        } else {
            rawIDs = fileFilterSelections[scope.rawValue]
        }
        guard let rawIDs, !rawIDs.isEmpty else { return [] }
        let validIDs = Set(fileFilterLists.map(\.id))
        var seen: Set<UUID> = []
        var result: [UUID] = []
        for raw in rawIDs {
            if let id = UUID(uuidString: raw), validIDs.contains(id), seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    /// Returns the selected `FileFilterList` configurations for `scope` in configured list order.
    func selectedFileFilterLists(for scope: FileFilterScope, projectURL: URL? = nil) -> [FileFilterList] {
        let selectedSet = Set(selectedFileFilterListIDs(for: scope, projectURL: projectURL))
        guard !selectedSet.isEmpty else { return [] }
        return fileFilterLists.filter { selectedSet.contains($0.id) }
    }

    func isFileFilterListSelected(_ id: UUID, for scope: FileFilterScope, projectURL: URL? = nil) -> Bool {
        selectedFileFilterListIDs(for: scope, projectURL: projectURL).contains(id)
    }

    func toggleFileFilterList(_ id: UUID, for scope: FileFilterScope, projectURL: URL? = nil) {
        guard fileFilterLists.contains(where: { $0.id == id }) else { return }
        var current = selectedFileFilterListIDs(for: scope, projectURL: projectURL)
        if let idx = current.firstIndex(of: id) {
            current.remove(at: idx)
        } else {
            current.append(id)
        }
        setSelectedFileFilterLists(current, for: scope, projectURL: projectURL)
    }

    func setSelectedFileFilterLists(_ ids: [UUID], for scope: FileFilterScope, projectURL: URL? = nil) {
        let validIDs = Set(fileFilterLists.map(\.id))
        var seen: Set<UUID> = []
        let cleaned = ids.filter { validIDs.contains($0) && seen.insert($0).inserted }.map(\.uuidString)
        if let projectURL {
            let projectKey = Self.canonicalFileFilterProjectKey(for: projectURL)
            var projectMap = projectFileFilterSelections[projectKey] ?? [:]
            if cleaned.isEmpty {
                projectMap.removeValue(forKey: scope.rawValue)
            } else {
                projectMap[scope.rawValue] = cleaned
            }
            if projectMap.isEmpty {
                projectFileFilterSelections.removeValue(forKey: projectKey)
            } else {
                projectFileFilterSelections[projectKey] = projectMap
            }
        } else {
            if cleaned.isEmpty {
                fileFilterSelections.removeValue(forKey: scope.rawValue)
            } else {
                fileFilterSelections[scope.rawValue] = cleaned
            }
        }
        invalidateFileFilterCache()
        save()
    }

    func clearSelectedFileFilterLists(for scope: FileFilterScope, projectURL: URL? = nil) {
        let hasSelection: Bool
        if let projectURL {
            let projectKey = Self.canonicalFileFilterProjectKey(for: projectURL)
            hasSelection = projectFileFilterSelections[projectKey]?[scope.rawValue] != nil
        } else {
            hasSelection = fileFilterSelections[scope.rawValue] != nil
        }
        guard hasSelection else { return }
        setSelectedFileFilterLists([], for: scope, projectURL: projectURL)
    }

    /// Returns a cached, compiled regex filter combining all lists selected for `scope` (scoped to `projectURL` when provided).
    func compiledFileFilter(for scope: FileFilterScope, projectURL: URL? = nil) -> CompiledFileFilter {
        if cachedCompiledFileFiltersRevision != fileFilterRevision {
            cachedCompiledFileFilters.removeAll(keepingCapacity: true)
            cachedCompiledFileFiltersRevision = fileFilterRevision
        }
        let cacheKey = CompiledFileFilterCacheKey(
            scope: scope,
            projectKey: projectURL.map { Self.canonicalFileFilterProjectKey(for: $0) }
        )
        if let cached = cachedCompiledFileFilters[cacheKey] {
            return cached
        }
        let compiled = CompiledFileFilter(lists: selectedFileFilterLists(for: scope, projectURL: projectURL))
        cachedCompiledFileFilters[cacheKey] = compiled
        return compiled
    }

    @discardableResult
    func addFileFilterList(
        name: String? = nil,
        mode: FileFilterList.Mode = .exclude,
        patternsText: String = ""
    ) -> FileFilterList {
        let nextIndex = fileFilterLists.count + 1
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmed.isEmpty
            ? L("Filter List \(nextIndex)", "筛选名单 \(nextIndex)")
            : trimmed
        let created = FileFilterList(
            id: UUID(),
            name: resolvedName,
            mode: mode,
            patternsText: patternsText,
            isSample: false
        )
        fileFilterLists.append(created)
        invalidateFileFilterCache()
        save()
        return created
    }

    func updateFileFilterList(_ updated: FileFilterList) {
        guard let idx = fileFilterLists.firstIndex(where: { $0.id == updated.id }) else { return }
        guard fileFilterLists[idx] != updated else { return }
        fileFilterLists[idx] = updated
        invalidateFileFilterCache()
        save()
    }

    /// Mutates a single field of the latest stored `FileFilterList` with `id` in place,
    /// avoiding stale-snapshot overwrites when UI controls commit concurrently.
    func mutateFileFilterList(id: UUID, _ mutate: (inout FileFilterList) -> Void) {
        guard let idx = fileFilterLists.firstIndex(where: { $0.id == id }) else { return }
        var copy = fileFilterLists[idx]
        mutate(&copy)
        guard fileFilterLists[idx] != copy else { return }
        fileFilterLists[idx] = copy
        invalidateFileFilterCache()
        save()
    }

    /// Deletes the filter list with `id`, removes it from all scope selections, and handles any
    /// shortcut groups containing it according to `groupPolicy`.
    func deleteFileFilterList(id: UUID, groupPolicy: FileFilterGroupDeletePolicy = .removeFromGroups) {
        guard let idx = fileFilterLists.firstIndex(where: { $0.id == id }) else { return }
        fileFilterLists.remove(at: idx)
        let idString = id.uuidString
        func pruneListID(from selectionMap: inout [String: [String]]) {
            for scopeKey in Array(selectionMap.keys) {
                guard var list = selectionMap[scopeKey] else { continue }
                list.removeAll { $0 == idString }
                if list.isEmpty {
                    selectionMap.removeValue(forKey: scopeKey)
                } else {
                    selectionMap[scopeKey] = list
                }
            }
        }
        pruneListID(from: &fileFilterSelections)
        for projectKey in Array(projectFileFilterSelections.keys) {
            guard var scopeMap = projectFileFilterSelections[projectKey] else { continue }
            pruneListID(from: &scopeMap)
            if scopeMap.isEmpty {
                projectFileFilterSelections.removeValue(forKey: projectKey)
            } else {
                projectFileFilterSelections[projectKey] = scopeMap
            }
        }
        switch groupPolicy {
        case .removeFromGroups:
            for gIdx in fileFilterGroups.indices {
                fileFilterGroups[gIdx].listIDs.removeAll { $0 == id }
            }
        case .deleteAffectedGroups:
            fileFilterGroups.removeAll { $0.listIDs.contains(id) }
        }
        invalidateFileFilterCache()
        save()
    }

    // MARK: File Filter Shortcut Groups

    /// Returns all shortcut groups that currently include `listID`.
    func fileFilterGroups(containing listID: UUID) -> [FileFilterGroup] {
        fileFilterGroups.filter { $0.listIDs.contains(listID) }
    }

    /// Returns `true` when the shortcut group with `groupID` has at least one valid member list
    /// and its valid member set exactly matches the current selection for `scope`.
    func isFileFilterGroupActive(_ groupID: UUID, for scope: FileFilterScope, projectURL: URL? = nil) -> Bool {
        guard let group = fileFilterGroups.first(where: { $0.id == groupID }) else { return false }
        let validIDs = group.resolvedListIDs(from: fileFilterLists)
        guard !validIDs.isEmpty else { return false }
        return Set(selectedFileFilterListIDs(for: scope, projectURL: projectURL)) == Set(validIDs)
    }

    /// Returns the first non-empty shortcut group whose valid member list IDs exactly match
    /// the current selection for `scope`.
    func matchingFileFilterGroup(for scope: FileFilterScope, projectURL: URL? = nil) -> FileFilterGroup? {
        fileFilterGroups.first { isFileFilterGroupActive($0.id, for: scope, projectURL: projectURL) }
    }

    @discardableResult
    func addFileFilterGroup(name: String? = nil, listIDs: [UUID] = []) -> FileFilterGroup {
        let nextIndex = fileFilterGroups.count + 1
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmed.isEmpty
            ? L("Filter Group \(nextIndex)", "快捷组合 \(nextIndex)")
            : trimmed
        let validIDs = Set(fileFilterLists.map(\.id))
        var seen: Set<UUID> = []
        let cleaned = listIDs.filter { validIDs.contains($0) && seen.insert($0).inserted }
        let created = FileFilterGroup(id: UUID(), name: resolvedName, listIDs: cleaned)
        fileFilterGroups.append(created)
        save()
        return created
    }

    func mutateFileFilterGroup(id: UUID, _ mutate: (inout FileFilterGroup) -> Void) {
        guard let idx = fileFilterGroups.firstIndex(where: { $0.id == id }) else { return }
        var copy = fileFilterGroups[idx]
        mutate(&copy)
        copy.listIDs = copy.resolvedListIDs(from: fileFilterLists)
        guard fileFilterGroups[idx] != copy else { return }
        fileFilterGroups[idx] = copy
        save()
    }

    func toggleList(_ listID: UUID, inFileFilterGroupID groupID: UUID) {
        guard fileFilterLists.contains(where: { $0.id == listID }) else { return }
        mutateFileFilterGroup(id: groupID) { group in
            if let existing = group.listIDs.firstIndex(of: listID) {
                group.listIDs.remove(at: existing)
            } else {
                group.listIDs.append(listID)
            }
        }
    }

    func deleteFileFilterGroup(id: UUID) {
        guard let idx = fileFilterGroups.firstIndex(where: { $0.id == id }) else { return }
        fileFilterGroups.remove(at: idx)
        save()
    }

    /// Applies the shortcut group's lists to `scope`. Clicking an already active group toggles it off.
    func applyFileFilterGroup(_ groupID: UUID, for scope: FileFilterScope, projectURL: URL? = nil) {
        guard let group = fileFilterGroups.first(where: { $0.id == groupID }) else { return }
        let validIDs = group.resolvedListIDs(from: fileFilterLists)
        guard !validIDs.isEmpty else { return }
        if isFileFilterGroupActive(groupID, for: scope, projectURL: projectURL) {
            clearSelectedFileFilterLists(for: scope, projectURL: projectURL)
        } else {
            setSelectedFileFilterLists(validIDs, for: scope, projectURL: projectURL)
        }
    }

    private func currentProjectFileFilterSelectionsPersistedValue() -> PersistedValue {
        .string(Self.encodeStableJSON(projectFileFilterSelections) ?? "{}")
    }

    // MARK: Per-Project Agent Composer Controls (`dif` CLI Mode & Auto-Review)

    /// Canonical storage key for a project directory path.
    static func canonicalProjectKey(forPath rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let resolved = CanonicalPathCache.resolve(trimmed)
        return resolved.isEmpty ? trimmed : resolved
    }

    /// Returns the remembered `dif` CLI control mode and auto-review configuration for `projectPath`
    /// (falling back to `.default` when the project has no saved preference).
    func agentComposerDefaults(forProjectPath projectPath: String?) -> ProjectAgentComposerDefaults {
        guard let projectPath else { return .default }
        let key = Self.canonicalProjectKey(forPath: projectPath)
        guard !key.isEmpty, let stored = projectAgentComposerDefaults[key] else {
            return .default
        }
        let validPresetIDs = Set(effectiveReviewPromptPresets.map(\.id))
        return stored.normalized(validPresetIDs: validPresetIDs)
    }

    /// Remembers the user's selected `dif` CLI control mode for `projectPath`.
    /// Lowering below `.enabled` automatically disables remembered `autoReviewOnFinish` for that project.
    func updateAgentCLIControlMode(_ mode: CLIControlMode, forProjectPath projectPath: String?) {
        mutateAgentComposerDefaults(forProjectPath: projectPath) { entry in
            entry.cliControlMode = mode
        }
    }

    /// Remembers the user's selected auto-review toggle and prompt preset for `projectPath`.
    /// Enabling auto-review automatically upgrades remembered `cliControlMode` to `.enabled` for that project.
    func updateAgentAutoReviewConfig(
        enabled: Bool,
        promptPresetID: UUID?,
        forProjectPath projectPath: String?
    ) {
        mutateAgentComposerDefaults(forProjectPath: projectPath) { entry in
            entry.autoReviewOnFinish = enabled
            entry.autoReviewPromptPresetID = promptPresetID
            if enabled && entry.cliControlMode != .enabled {
                entry.cliControlMode = .enabled
            }
        }
    }

    private func mutateAgentComposerDefaults(
        forProjectPath projectPath: String?,
        _ mutate: (inout ProjectAgentComposerDefaults) -> Void
    ) {
        guard let projectPath else { return }
        let key = Self.canonicalProjectKey(forPath: projectPath)
        guard !key.isEmpty else { return }
        let validPresetIDs = Set(effectiveReviewPromptPresets.map(\.id))
        var updated = (projectAgentComposerDefaults[key] ?? .default).normalized(validPresetIDs: validPresetIDs)
        mutate(&updated)
        let normalized = updated.normalized(validPresetIDs: validPresetIDs)
        if normalized == .default {
            guard projectAgentComposerDefaults.removeValue(forKey: key) != nil else { return }
        } else {
            guard projectAgentComposerDefaults[key] != normalized else { return }
            projectAgentComposerDefaults[key] = normalized
        }
        save()
    }

    private func currentProjectAgentComposerDefaultsPersistedValue() -> PersistedValue {
        guard !projectAgentComposerDefaults.isEmpty,
              let encoded = Self.encodeStableJSON(projectAgentComposerDefaults) else {
            return .removed
        }
        return .string(encoded)
    }

    private func currentFileFilterGroupsPersistedValue() -> PersistedValue {
        guard !fileFilterGroups.isEmpty, let encoded = Self.encodeStableJSON(fileFilterGroups) else {
            return .removed
        }
        return .string(encoded)
    }

    /// Restores the built-in sample list (or resets it to its default rule if it already exists).
    @discardableResult
    func restoreSampleFileFilterList() -> FileFilterList {
        let sample = FileFilterList.sampleExcludeTests(isChinese: Localization.isChinese)
        if let idx = fileFilterLists.firstIndex(where: { $0.id == sample.id || $0.isSample }) {
            var restored = sample
            restored.id = fileFilterLists[idx].id
            fileFilterLists[idx] = restored
            invalidateFileFilterCache()
            save()
            return restored
        }
        fileFilterLists.insert(sample, at: 0)
        invalidateFileFilterCache()
        save()
        return sample
    }

    /// Toggles an exact-path regex rule for `path` inside the specified filter list.
    /// Returns `true` when the path was added, `false` when removed, or `nil` when unchanged/invalid.
    @discardableResult
    func toggleExactPath(_ path: String, inFileFilterListID id: UUID) -> Bool? {
        guard let idx = fileFilterLists.firstIndex(where: { $0.id == id }) else { return nil }
        let normalized = FileFilterList.normalizePath(path)
        guard !normalized.isEmpty else { return nil }
        let current = fileFilterLists[idx]
        if current.containsExactPath(normalized) {
            fileFilterLists[idx] = current.removingExactPath(normalized)
            invalidateFileFilterCache()
            save()
            return false
        } else {
            fileFilterLists[idx] = current.addingExactPath(normalized)
            invalidateFileFilterCache()
            save()
            return true
        }
    }

    private func currentFileFilterListsPersistedValue() -> PersistedValue {
        guard let encoded = Self.encodeStableJSON(fileFilterLists) else { return .string("[]") }
        return .string(encoded)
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

    private enum PersistedValue: Equatable {
        case string(String)
        case double(Double)
        case int(Int)
        case bool(Bool)
        case data(Data)
        case stringArray([String])
        case stringDict([String: String])
        case stringArrayDict([String: [String]])
        case removed
    }

    private static let relayCredentialAccount = "relay.environmentCredential"
    private static func notifyAuthTokenAccount(for channel: DirectNotifyChannel) -> String {
        "notify.\(channel.rawValue).authToken"
    }
    private static func notifyTopicOrKeyAccount(for channel: DirectNotifyChannel) -> String {
        "notify.\(channel.rawValue).topicOrKey"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let projectIconsDirectory: URL
    @ObservationIgnored private let secretBackend: any SettingsSecretBackend
    @ObservationIgnored private var projectIconDataCache: [String: Data] = [:]
    @ObservationIgnored private var projectIconDataCacheOrder: [String] = []
    @ObservationIgnored private var autoFetchRepoKeyCache: [String: String] = [:]
    @ObservationIgnored private var lastPersistedValues: [String: PersistedValue] = [:]
    @ObservationIgnored private var lastEncodedMarkdownSlotStyles: [String: MarkdownSlotStyle] = [:]
    @ObservationIgnored private var lastPersistedRelayRawJSON: String = ""
    @ObservationIgnored private var lastPersistedNotifyRawJSON: String = ""
    /// Keys written during the most recent `save()` call (for diagnostics and unit testing).
    @ObservationIgnored private(set) var lastSaveWrittenKeys: [String] = []

    init(
        defaults: UserDefaults = .standard,
        iconDirectory: URL? = nil,
        secretBackend: (any SettingsSecretBackend)? = nil
    ) {
        self.defaults = defaults
        self.projectIconsDirectory = iconDirectory ?? Self.defaultProjectIconsDirectory
        if let secretBackend {
            self.secretBackend = secretBackend
        } else if defaults === UserDefaults.standard {
            self.secretBackend = LocalFileSecretBackend()
        } else {
            self.secretBackend = DisabledSecretBackend()
        }
        // First launch is dark, as Android Studio's default theme is; a choice made in Settings is kept.
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .dark
        language = Language.stored(in: defaults)
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 12
        uiFontSize = min(Self.uiFontRange.upperBound, max(Self.uiFontRange.lowerBound, defaults.object(forKey: "uiFontSize") as? Double ?? 13))
        uiFontFamily = defaults.string(forKey: "uiFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        uiFontWeight = defaults.string(forKey: "uiFontWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .regular
        popupListLineSpacing = PopupCandidateListLayout.clampedLineSpacing(
            defaults.object(forKey: "popupListLineSpacing") as? Double ?? Self.defaultPopupListLineSpacing
        )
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
        terminalFontWeight = defaults.string(forKey: "terminalFontWeight").flatMap(CodeFontWeight.init(rawValue:)) ?? .regular
        unified = defaults.bool(forKey: "unified")
        ignoreWhitespace = defaults.bool(forKey: "ignoreWhitespace")
        ignoreComments = defaults.bool(forKey: "ignoreComments")
        normalizeJSON = defaults.bool(forKey: "normalizeJSON")
        detectMoves = defaults.object(forKey: "detectMoves") as? Bool ?? true
        detectRenames = defaults.object(forKey: "detectRenames") as? Bool ?? true
        splitUnrelatedChanges = defaults.object(forKey: "splitUnrelatedChanges") as? Bool ?? true
        collapseUnchanged = defaults.bool(forKey: "collapseUnchanged")
        flatList = defaults.bool(forKey: "flatList")
        logGraphView = defaults.bool(forKey: "logGraphView")
        let sidebar = defaults.object(forKey: "sidebarWidth") as? Double ?? 240
        sidebarWidth = min(Self.sidebarRange.upperBound, max(Self.sidebarRange.lowerBound, sidebar))
        listWidth = defaults.object(forKey: "listWidth") as? Double ?? 300
        terminalHeight = defaults.object(forKey: "terminalHeight") as? Double ?? 280
        commitBoxHeight = min(Self.commitBoxRange.upperBound,
                              max(Self.commitBoxRange.lowerBound, defaults.object(forKey: "commitBoxHeight") as? Double ?? 140))
        followFile = defaults.object(forKey: "followFile") as? Bool ?? false
        showHiddenFiles = defaults.object(forKey: "showHiddenFiles") as? Bool ?? true
        vimMode = defaults.object(forKey: "vimMode") as? Bool ?? true
        vimRelativeLineNumbers = defaults.object(forKey: "vimRelativeLineNumbers") as? Bool ?? false
        vimCursorColorHex = NSColor.normalizedHexColor(defaults.string(forKey: "vimCursorColor"))
        stickyLines = defaults.object(forKey: "stickyLines") as? Bool ?? true
        let maxSticky = defaults.object(forKey: "stickyLinesMaxCount") as? Int ?? StickyLinesEngine.defaultMaxLines
        stickyLinesMaxCount = min(Self.stickyLinesRange.upperBound, max(Self.stickyLinesRange.lowerBound, maxSticky))
        formatGoOnSave = defaults.object(forKey: "formatGoOnSave") as? Bool ?? true
        showLineDiffBar = defaults.object(forKey: "showLineDiffBar") as? Bool ?? true
        renderMarkdownPreview = defaults.bool(forKey: "renderMarkdownPreview")
        panelLiquidGlass = defaults.object(forKey: "panelLiquidGlass") as? Bool ?? true
        if !defaults.bool(forKey: Self.keepGlassWhenInactiveDefaultV2MigratedKey) {
            keepGlassWhenInactive = false
            defaults.set(false, forKey: "keepGlassWhenInactive")
            defaults.set(true, forKey: Self.keepGlassWhenInactiveDefaultV2MigratedKey)
        } else {
            keepGlassWhenInactive = defaults.object(forKey: "keepGlassWhenInactive") as? Bool ?? false
        }
        agentContentLiquidGlass = defaults.object(forKey: "agentContentLiquidGlass") as? Bool ?? false
        markdownPreviewLiquidGlass = defaults.object(forKey: "markdownPreviewLiquidGlass") as? Bool ?? false
        autoOpenThreeWayMerge = defaults.object(forKey: "autoOpenThreeWayMerge") as? Bool ?? true
        let rawFileCacheLimit = defaults.object(forKey: "fileCacheLimit") as? Int ?? Self.defaultFileCacheLimit
        fileCacheLimit = min(Self.fileCacheLimitRange.upperBound, max(Self.fileCacheLimitRange.lowerBound, rawFileCacheLimit))
        autoFetchEnabled = defaults.object(forKey: "autoFetchEnabled") as? Bool ?? true
        if let rawFetchInterval = defaults.object(forKey: "autoFetchIntervalSeconds") as? Int,
           let parsedFetchInterval = AutoFetchInterval(rawValue: rawFetchInterval) {
            autoFetchInterval = parsedFetchInterval
        } else {
            autoFetchInterval = .seconds30
        }
        autoFetchDisabledRepoKeys = Set(defaults.stringArray(forKey: "autoFetchDisabledRepoKeys") ?? [])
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
        aiReviewRuntimeMode = RuntimeMode(rawValue: defaults.string(forKey: "aiReviewRuntimeMode") ?? "") ?? .readOnly
        projectCustomIcons = defaults.dictionary(forKey: "projectCustomIcons") as? [String: String] ?? [:]
        projectCustomIconFiles = defaults.dictionary(forKey: "projectCustomIconFiles") as? [String: String] ?? [:]
        var loadedGroupingIncludePatterns = defaults.string(forKey: "aiGroupingIncludePatterns") ?? ""
        var loadedGroupingExcludeTestFiles = defaults.bool(forKey: "aiGroupingExcludeTestFiles")
        let rawBlacklists = defaults.dictionary(forKey: "aiGroupingBlacklists") as? [String: [String]] ?? [:]
        var cleanedBlacklists: [String: [String]] = [:]
        for (repoKey, paths) in rawBlacklists {
            let normalized = Array(Set(paths.map(AIHunkGroupingFilter.normalizePath).filter { !$0.isEmpty })).sorted()
            if !normalized.isEmpty {
                cleanedBlacklists[repoKey] = normalized
            }
        }

        func sanitizeSelections(_ raw: [String: [String]], validIDs: Set<UUID>) -> [String: [String]] {
            var cleaned: [String: [String]] = [:]
            for (scopeKey, idStrings) in raw where FileFilterScope(rawValue: scopeKey) != nil {
                var seen: Set<UUID> = []
                let kept = idStrings.compactMap { str -> String? in
                    guard let uuid = UUID(uuidString: str), validIDs.contains(uuid), seen.insert(uuid).inserted else {
                        return nil
                    }
                    return uuid.uuidString
                }
                if !kept.isEmpty {
                    cleaned[scopeKey] = kept
                }
            }
            return cleaned
        }

        // Load unified file filter lists & per-scope selections, then migrate/clear any residual legacy filter keys.
        let isZh = Localization.isChinese
        let legacyBlacklistRepoKeys = Array(cleanedBlacklists.keys)
        var seededLists: [FileFilterList]
        var seededSelections: [String: [String]]
        if let rawFilterListsJSON = defaults.string(forKey: "fileFilterListsJSON"),
           let data = rawFilterListsJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([FileFilterList].self, from: data) {
            seededLists = decoded
            let rawSelections = defaults.dictionary(forKey: "fileFilterSelections") as? [String: [String]] ?? [:]
            seededSelections = sanitizeSelections(rawSelections, validIDs: Set(decoded.map(\.id)))
        } else {
            seededLists = [FileFilterList.sampleExcludeTests(isChinese: isZh)]
            seededSelections = [:]
        }

        func appendSelection(_ id: UUID, for scope: FileFilterScope) {
            var arr = seededSelections[scope.rawValue] ?? []
            let str = id.uuidString
            if !arr.contains(str) {
                arr.append(str)
                seededSelections[scope.rawValue] = arr
            }
        }

        func ensureSampleListID() -> UUID {
            if let existing = seededLists.first(where: { $0.id == FileFilterList.sampleExcludeTestsID || $0.isSample }) {
                return existing.id
            }
            let sample = FileFilterList.sampleExcludeTests(isChinese: isZh)
            seededLists.insert(sample, at: 0)
            return sample.id
        }

        var migratedLegacyFilters = false

        // 1. Migrate/clear legacy AI grouping filter keys if any remain (even when `fileFilterListsJSON` already exists).
        if loadedGroupingExcludeTestFiles {
            appendSelection(ensureSampleListID(), for: .aiGrouping)
            loadedGroupingExcludeTestFiles = false
            migratedLegacyFilters = true
        }
        let legacyGroupTokens = AIHunkGroupingFilter(includePatternsRaw: loadedGroupingIncludePatterns).parsedTokens
        if !legacyGroupTokens.isEmpty {
            var positiveRegexes: [String] = []
            var negativeRegexes: [String] = []
            for token in legacyGroupTokens {
                if token.hasPrefix("!") {
                    let body = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rx = FileFilterList.regexPattern(fromGlob: body)
                    if !rx.isEmpty { negativeRegexes.append(rx) }
                } else {
                    let rx = FileFilterList.regexPattern(fromGlob: token)
                    if !rx.isEmpty { positiveRegexes.append(rx) }
                }
            }
            if !positiveRegexes.isEmpty {
                let includeList = FileFilterList(
                    name: isZh ? "原分组包含规则" : "Migrated Grouping Include",
                    mode: .include,
                    patternsText: positiveRegexes.joined(separator: "\n")
                )
                seededLists.append(includeList)
                appendSelection(includeList.id, for: .aiGrouping)
            }
            if !negativeRegexes.isEmpty {
                let excludeList = FileFilterList(
                    name: isZh ? "原分组排除规则" : "Migrated Grouping Exclude",
                    mode: .exclude,
                    patternsText: negativeRegexes.joined(separator: "\n")
                )
                seededLists.append(excludeList)
                appendSelection(excludeList.id, for: .aiGrouping)
            }
            loadedGroupingIncludePatterns = ""
            migratedLegacyFilters = true
        } else if !loadedGroupingIncludePatterns.isEmpty {
            loadedGroupingIncludePatterns = ""
            migratedLegacyFilters = true
        }
        if !cleanedBlacklists.isEmpty {
            let allPaths = Array(Set(cleanedBlacklists.values.flatMap { $0 })).sorted()
            let patterns = allPaths.map(FileFilterList.exactPathPattern(for:)).filter { !$0.isEmpty }
            if !patterns.isEmpty {
                let blacklistMigrated = FileFilterList(
                    name: isZh ? "原分组黑名单" : "Migrated Grouping Blacklist",
                    mode: .exclude,
                    patternsText: patterns.joined(separator: "\n")
                )
                seededLists.append(blacklistMigrated)
                appendSelection(blacklistMigrated.id, for: .aiGrouping)
            }
            cleanedBlacklists = [:]
            migratedLegacyFilters = true
        }

        // 2. Migrate/clear legacy Find-in-Files & References popup toggles (`!*test.go`, `*.go`) if any remain.
        var migratedGoListID: UUID? = seededLists.first(where: {
            $0.mode == .include && $0.parsedRuleLines.map(\.pattern) == [#"\.go$"#]
        })?.id
        let legacyPopupScopes: [(PopupFileFilter.Scope, FileFilterScope)] = [
            (.findInPath, .findInPath),
            (.references, .references),
        ]
        for (popupScope, targetScope) in legacyPopupScopes {
            let hasResidualKey = defaults.object(forKey: popupScope.excludeTestGoKey) != nil
                || defaults.object(forKey: popupScope.onlyGoFilesKey) != nil
            guard hasResidualKey else { continue }
            let legacy = PopupFileFilter.load(scope: popupScope, defaults: defaults)
            if legacy.excludeTestGo {
                appendSelection(ensureSampleListID(), for: targetScope)
            }
            if legacy.onlyGoFiles {
                if let existingGoID = migratedGoListID {
                    appendSelection(existingGoID, for: targetScope)
                } else {
                    let goList = FileFilterList(
                        name: isZh ? "仅 Go 文件" : "Go Files Only",
                        mode: .include,
                        patternsText: #"\.go$"#
                    )
                    seededLists.append(goList)
                    migratedGoListID = goList.id
                    appendSelection(goList.id, for: targetScope)
                }
            }
            migratedLegacyFilters = true
        }

        fileFilterLists = seededLists
        fileFilterSelections = seededSelections

        let validLoadedListIDs = Set(seededLists.map(\.id))
        var cleanedProjectSelections: [String: [String: [String]]] = [:]
        var migratedProjectFileFilterSelections = false
        if let rawProjectSelectionsJSON = defaults.string(forKey: "projectFileFilterSelectionsJSON") {
            if let data = rawProjectSelectionsJSON.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([String: [String: [String]]].self, from: data) {
                for (projectKey, rawScopeMap) in decoded where !projectKey.isEmpty {
                    let cleanedScopeMap = sanitizeSelections(rawScopeMap, validIDs: validLoadedListIDs)
                    if !cleanedScopeMap.isEmpty {
                        cleanedProjectSelections[projectKey] = cleanedScopeMap
                    }
                }
            }
        } else if !seededSelections.isEmpty || migratedLegacyFilters {
            // One-time upgrade migration: seed known projects from legacy global selections.
            for rawPath in defaults.stringArray(forKey: "projects") ?? [] where !rawPath.isEmpty {
                let projectKey = Self.canonicalFileFilterProjectKey(for: URL(fileURLWithPath: rawPath))
                if !seededSelections.isEmpty {
                    cleanedProjectSelections[projectKey] = seededSelections
                }
            }
            if let aiGroupingIDs = seededSelections[FileFilterScope.aiGrouping.rawValue], !aiGroupingIDs.isEmpty {
                for rawRepoKey in legacyBlacklistRepoKeys where !rawRepoKey.isEmpty {
                    let projectKey = Self.canonicalFileFilterProjectKey(for: URL(fileURLWithPath: rawRepoKey))
                    var scopeMap = cleanedProjectSelections[projectKey] ?? [:]
                    scopeMap[FileFilterScope.aiGrouping.rawValue] = aiGroupingIDs
                    cleanedProjectSelections[projectKey] = scopeMap
                }
            }
            migratedProjectFileFilterSelections = true
        }
        projectFileFilterSelections = cleanedProjectSelections
        if let rawGroupsJSON = defaults.string(forKey: "fileFilterGroupsJSON"),
           let data = rawGroupsJSON.data(using: .utf8),
           let decodedGroups = try? JSONDecoder().decode([FileFilterGroup].self, from: data) {
            fileFilterGroups = decodedGroups.map { group in
                FileFilterGroup(id: group.id, name: group.name, listIDs: group.resolvedListIDs(from: seededLists))
            }
        } else {
            fileFilterGroups = []
        }

        aiGroupingIncludePatterns = loadedGroupingIncludePatterns
        aiGroupingExcludeTestFiles = loadedGroupingExcludeTestFiles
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
        let decodedReviewPresets: [AIReviewPromptPreset] = {
            guard let rawJSON = defaults.string(forKey: "aiReviewPromptPresetsJSON"),
                  !rawJSON.isEmpty,
                  let data = rawJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([AIReviewPromptPreset].self, from: data),
                  !decoded.isEmpty else {
                return [AICodeReviewer.defaultPromptPreset(isChinese: Localization.isChinese)]
            }
            return decoded
        }()
        reviewPromptPresets = decodedReviewPresets
        if let savedDefaultID = defaults.string(forKey: "aiDefaultReviewPromptPresetID").flatMap(UUID.init(uuidString:)),
           decodedReviewPresets.contains(where: { $0.id == savedDefaultID }) {
            defaultReviewPromptPresetID = savedDefaultID
        } else {
            defaultReviewPromptPresetID = decodedReviewPresets[0].id
        }
        let validLoadedPresetIDs = Set(decodedReviewPresets.map(\.id))
        var cleanedProjectComposerDefaults: [String: ProjectAgentComposerDefaults] = [:]
        if let rawComposerDefaultsJSON = defaults.string(forKey: "projectAgentComposerDefaultsJSON"),
           let data = rawComposerDefaultsJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: ProjectAgentComposerDefaults].self, from: data) {
            for (rawKey, entry) in decoded {
                let key = Self.canonicalProjectKey(forPath: rawKey)
                guard !key.isEmpty else { continue }
                let normalized = entry.normalized(validPresetIDs: validLoadedPresetIDs)
                if normalized != .default {
                    cleanedProjectComposerDefaults[key] = normalized
                }
            }
        }
        projectAgentComposerDefaults = cleanedProjectComposerDefaults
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
        let rawDisplayStyle = defaults.string(forKey: "agentTimelineDisplayStyle") ?? ""
        agentTimelineDisplayStyle = AgentTimelineDisplayStyle(rawValue: rawDisplayStyle) ?? .panels
        let rawSendAnimStyle = defaults.string(forKey: "agentSendAnimationStyle") ?? ""
        agentSendAnimationStyle = AgentSendAnimationStyle(rawValue: rawSendAnimStyle) ?? .floatSheen
        composerRichTextMarkdown = defaults.object(forKey: "composerRichTextMarkdown") as? Bool ?? true
        timelineHapticsEnabled = defaults.object(forKey: "timelineHapticsEnabled") as? Bool ?? true
        let rawHapticStyle = defaults.string(forKey: "timelineHapticStyle") ?? ""
        timelineHapticStyle = TimelineHapticStyle(rawValue: rawHapticStyle) ?? .edc
        let rawHapticStrength = defaults.string(forKey: "timelineHapticStrength") ?? ""
        timelineHapticStrength = TimelineHapticStrength(rawValue: rawHapticStrength) ?? .strong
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
        skillExtractionEnabled = defaults.object(forKey: "skillExtractionEnabled") as? Bool ?? true
        let savedMinToolCalls = defaults.object(forKey: "skillExtractionMinToolCalls") as? Int
            ?? SkillExtractionConfiguration.defaultMinToolCalls
        skillExtractionMinToolCalls = SkillExtractionConfiguration.clampedMinToolCalls(savedMinToolCalls)
        skillExtractionAutoSave = defaults.object(forKey: "skillExtractionAutoSave") as? Bool ?? false
        let rawSkillStorageTarget = defaults.string(forKey: "skillExtractionStorageTargetRaw")
            ?? SkillExtractionStorageTarget.projectAgents.rawValue
        skillExtractionStorageTargetRaw = (SkillExtractionStorageTarget(rawValue: rawSkillStorageTarget) ?? .projectAgents).rawValue
        skillExtractionStage1ModelSelectionJSON = defaults.string(forKey: "skillExtractionStage1ModelSelectionJSON") ?? ""
        skillExtractionStage2ModelSelectionJSON = defaults.string(forKey: "skillExtractionStage2ModelSelectionJSON") ?? ""
        let rawProvider = defaults.string(forKey: "defaultAgentProviderRaw") ?? T3ProviderKind.agy.rawValue
        defaultAgentProviderRaw = T3ProviderKind(rawValue: rawProvider)?.rawValue ?? T3ProviderKind.agy.rawValue
        defaultAgentModelID = defaults.string(forKey: "defaultAgentModelID").flatMap { $0.isEmpty ? nil : $0 }
        defaultAgentThoughtLevel = defaults.string(forKey: "defaultAgentThoughtLevel").flatMap { $0.isEmpty ? nil : $0 }
        defaultAgentPersonaID = defaults.string(forKey: "defaultAgentPersonaID").flatMap { $0.isEmpty ? nil : $0 }
        agentRuntimeModesByProvider = defaults.dictionary(forKey: "agentRuntimeModesByProvider") as? [String: String] ?? [:]
        autoGenerateThreadTitles = defaults.object(forKey: "autoGenerateThreadTitles") as? Bool ?? true
        threadTitleInstructions = defaults.string(forKey: "threadTitleInstructions") ?? ""
        threadTitleModelSelectionJSON = defaults.string(forKey: "threadTitleModelSelectionJSON") ?? ""
        sessionShareDefaultExpiryRaw = defaults.string(forKey: "sessionShareDefaultExpiryRaw") ?? "24h"
        sessionShareRiskCheckEnabled = defaults.object(forKey: "sessionShareRiskCheckEnabled") as? Bool ?? false
        sessionShareRiskModelSelectionJSON = defaults.string(forKey: "sessionShareRiskModelSelectionJSON") ?? ""
        sessionShareRiskPrompt = defaults.string(forKey: "sessionShareRiskPrompt") ?? ""
        openedAgentWorktreePaths = defaults.stringArray(forKey: "openedAgentWorktreePaths") ?? []
        enableProviderCLIUpdateChecks = defaults.object(forKey: "enableProviderCLIUpdateChecks") as? Bool ?? true
        autoInstallProviderCLIUpdates = defaults.object(forKey: "autoInstallProviderCLIUpdates") as? Bool ?? false

        if migratedLegacyFilters || migratedProjectFileFilterSelections {
            // Persist migrated filter lists, per-project selections, and cleared legacy keys immediately so migration runs once.
            if migratedLegacyFilters {
                if let encoded = Self.encodeStableJSON(fileFilterLists) {
                    defaults.set(encoded, forKey: "fileFilterListsJSON")
                }
                defaults.set(fileFilterSelections, forKey: "fileFilterSelections")
                defaults.set(aiGroupingIncludePatterns, forKey: "aiGroupingIncludePatterns")
                defaults.set(aiGroupingExcludeTestFiles, forKey: "aiGroupingExcludeTestFiles")
                defaults.set(aiGroupingBlacklists, forKey: "aiGroupingBlacklists")
                for popupScope in [PopupFileFilter.Scope.findInPath, .references] {
                    defaults.removeObject(forKey: popupScope.excludeTestGoKey)
                    defaults.removeObject(forKey: popupScope.onlyGoFilesKey)
                }
            }
            if migratedProjectFileFilterSelections {
                defaults.set(Self.encodeStableJSON(projectFileFilterSelections) ?? "{}", forKey: "projectFileFilterSelectionsJSON")
            }
        }
        migrateLegacyProjectCustomIconsIfNeeded()
        hydrateAndMigrateSecretsIfNeeded()
        capturePersistedSnapshot()
    }

    private func migrateLegacyProjectCustomIconsIfNeeded() {
        guard !projectCustomIcons.isEmpty else { return }
        var remainingLegacy: [String: String] = [:]
        var migratedAny = false
        for (rawPath, base64) in projectCustomIcons {
            guard !base64.isEmpty, let bytes = Data(base64Encoded: base64), !bytes.isEmpty else {
                migratedAny = true
                continue
            }
            let key = Self.canonicalProjectIconKey(forRepoPath: rawPath)
            let filename = Self.projectIconFilename(forCanonicalKey: key)
            if writeProjectIconToDisk(bytes, filename: filename) {
                projectCustomIconFiles[key] = filename
                migratedAny = true
            } else {
                remainingLegacy[rawPath] = base64
            }
        }
        guard migratedAny else { return }
        projectCustomIcons = remainingLegacy
        defaults.set(projectCustomIconFiles, forKey: "projectCustomIconFiles")
        if remainingLegacy.isEmpty {
            defaults.removeObject(forKey: "projectCustomIcons")
        } else {
            defaults.set(remainingLegacy, forKey: "projectCustomIcons")
        }
    }

    private func hydrateAndMigrateSecretsIfNeeded() {
        // 1. Relay credential
        let storedRelayJSON = relayConfigJSON
        if !storedRelayJSON.isEmpty,
           let data = storedRelayJSON.data(using: .utf8),
           var decoded = try? JSONDecoder().decode(RelayConfiguration.self, from: data) {
            if let inlineCred = decoded.environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines),
               !inlineCred.isEmpty {
                if secretBackend.writeSecret(inlineCred, account: Self.relayCredentialAccount) {
                    var sanitized = decoded
                    sanitized.environmentCredential = nil
                    if let sanitizedJSON = Self.encodeStableJSON(sanitized) {
                        defaults.set(sanitizedJSON, forKey: "relayConfigJSON")
                    }
                }
            } else if let storedSecret = secretBackend.readSecret(account: Self.relayCredentialAccount),
                      !storedSecret.isEmpty {
                decoded.environmentCredential = storedSecret
                if let hydratedJSON = Self.encodeStableJSON(decoded) {
                    relayConfigJSON = hydratedJSON
                }
            }
        } else if let storedSecret = secretBackend.readSecret(account: Self.relayCredentialAccount),
                  !storedSecret.isEmpty {
            var config = RelayConfiguration()
            config.environmentCredential = storedSecret
            if let hydratedJSON = Self.encodeStableJSON(config) {
                relayConfigJSON = hydratedJSON
            }
        }

        // 2. Direct notify credentials (`authToken` and `topicOrKey`)
        let storedNotifyJSON = directNotifyConfigsJSON
        if !storedNotifyJSON.isEmpty,
           let data = storedNotifyJSON.data(using: .utf8),
           var decoded = try? JSONDecoder().decode([DirectNotifyConfig].self, from: data) {
            var sanitized = decoded
            var migratedAny = false
            var hydratedAny = false

            for idx in decoded.indices {
                let channel = decoded[idx].channel
                if let inlineAuth = decoded[idx].authToken?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !inlineAuth.isEmpty {
                    if secretBackend.writeSecret(inlineAuth, account: Self.notifyAuthTokenAccount(for: channel)) {
                        sanitized[idx].authToken = nil
                        migratedAny = true
                    }
                } else if let secret = secretBackend.readSecret(account: Self.notifyAuthTokenAccount(for: channel)),
                          !secret.isEmpty {
                    decoded[idx].authToken = secret
                    hydratedAny = true
                }

                if let inlineTopic = decoded[idx].topicOrKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !inlineTopic.isEmpty {
                    if secretBackend.writeSecret(inlineTopic, account: Self.notifyTopicOrKeyAccount(for: channel)) {
                        sanitized[idx].topicOrKey = nil
                        migratedAny = true
                    }
                } else if let secret = secretBackend.readSecret(account: Self.notifyTopicOrKeyAccount(for: channel)),
                          !secret.isEmpty {
                    decoded[idx].topicOrKey = secret
                    hydratedAny = true
                }
            }

            if migratedAny, let sanitizedJSON = Self.encodeStableJSON(sanitized) {
                defaults.set(sanitizedJSON, forKey: "directNotifyConfigsJSON")
            }
            if hydratedAny, let hydratedJSON = Self.encodeStableJSON(decoded) {
                directNotifyConfigsJSON = hydratedJSON
            }
        }
    }

    private static func encodeStableJSON<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func persistedRelayJSONWithSecretSync() -> String {
        guard !relayConfigJSON.isEmpty,
              let data = relayConfigJSON.data(using: .utf8),
              var decoded = try? JSONDecoder().decode(RelayConfiguration.self, from: data) else {
            _ = secretBackend.deleteSecret(account: Self.relayCredentialAccount)
            return relayConfigJSON
        }
        let cred = decoded.environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cred, !cred.isEmpty {
            if secretBackend.writeSecret(cred, account: Self.relayCredentialAccount) {
                decoded.environmentCredential = nil
                return Self.encodeStableJSON(decoded) ?? relayConfigJSON
            }
            // Secret backend unavailable: fall back safely to UserDefaults so credentials are never lost.
            return relayConfigJSON
        } else {
            _ = secretBackend.deleteSecret(account: Self.relayCredentialAccount)
            return relayConfigJSON
        }
    }

    private func persistedNotifyJSONWithSecretSync() -> String {
        guard !directNotifyConfigsJSON.isEmpty,
              let data = directNotifyConfigsJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([DirectNotifyConfig].self, from: data) else {
            for ch in DirectNotifyChannel.allCases {
                _ = secretBackend.deleteSecret(account: Self.notifyAuthTokenAccount(for: ch))
                _ = secretBackend.deleteSecret(account: Self.notifyTopicOrKeyAccount(for: ch))
            }
            return directNotifyConfigsJSON
        }

        var sanitized = decoded
        var anySanitized = false
        for idx in decoded.indices {
            let channel = decoded[idx].channel
            let auth = decoded[idx].authToken?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let auth, !auth.isEmpty {
                if secretBackend.writeSecret(auth, account: Self.notifyAuthTokenAccount(for: channel)) {
                    sanitized[idx].authToken = nil
                    anySanitized = true
                }
            } else {
                _ = secretBackend.deleteSecret(account: Self.notifyAuthTokenAccount(for: channel))
            }

            let topic = decoded[idx].topicOrKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let topic, !topic.isEmpty {
                if secretBackend.writeSecret(topic, account: Self.notifyTopicOrKeyAccount(for: channel)) {
                    sanitized[idx].topicOrKey = nil
                    anySanitized = true
                }
            } else {
                _ = secretBackend.deleteSecret(account: Self.notifyTopicOrKeyAccount(for: channel))
            }
        }
        guard anySanitized, let encoded = Self.encodeStableJSON(sanitized) else {
            return directNotifyConfigsJSON
        }
        return encoded
    }

    private func currentCommitMessageFormatPersistedValue() -> PersistedValue {
        if commitMessageFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .removed
        }
        return .string(commitMessageFormat)
    }

    private func optionalStringPersistedValue(_ value: String?) -> PersistedValue {
        if let value { return .string(value) }
        return .removed
    }

    private func optionalDoublePersistedValue(_ value: Double?) -> PersistedValue {
        if let value { return .double(value) }
        return .removed
    }

    private func capturePersistedSnapshot() {
        var snapshot: [String: PersistedValue] = [:]
        snapshot.reserveCapacity(96)
        snapshot["appearance"] = .string(appearance.rawValue)
        snapshot["fontSize"] = .double(fontSize)
        snapshot["uiFontSize"] = .double(uiFontSize)
        snapshot["uiFontFamily"] = optionalStringPersistedValue(uiFontFamily)
        snapshot["uiFontWeight"] = .string(uiFontWeight.rawValue)
        snapshot["popupListLineSpacing"] = .double(popupListLineSpacing)
        snapshot["markdownFontFamily"] = optionalStringPersistedValue(markdownFontFamily)
        snapshot["markdownHeadingFontFamily"] = optionalStringPersistedValue(markdownHeadingFontFamily)
        snapshot["markdownFontSize"] = .double(markdownFontSize)
        snapshot["markdownFontWeight"] = .string(markdownFontWeight.rawValue)
        snapshot["markdownBoldFontWeight"] = .string(markdownBoldFontWeight.rawValue)
        snapshot["markdownLineSpacing"] = .double(markdownLineSpacing)
        snapshot["markdownCodeLineSpacing"] = .double(markdownCodeLineSpacing)
        snapshot["markdownFauxBoldStrength"] = .double(markdownFauxBoldStrength)
        snapshot["markdownBodyBrightness"] = .double(markdownBodyBrightness)
        snapshot["markdownHeadingBrightness"] = .double(markdownHeadingBrightness)
        snapshot["markdownBoldBrightness"] = .double(markdownBoldBrightness)
        snapshot["markdownEmphasisBrightness"] = .double(markdownEmphasisBrightness)
        snapshot["markdownFontOverrides"] = .stringDict(markdownFontOverrides)
        if let existingSlotData = defaults.data(forKey: "markdownSlotStyles") {
            snapshot["markdownSlotStyles"] = .data(existingSlotData)
        } else {
            snapshot["markdownSlotStyles"] = .removed
        }
        lastEncodedMarkdownSlotStyles = markdownSlotStyles
        snapshot["terminalFontSize"] = .double(terminalFontSize)
        snapshot["codeFontFamily"] = optionalStringPersistedValue(codeFontFamily)
        snapshot["codeFontMainWeight"] = .string(codeFontMainWeight.rawValue)
        snapshot["codeFontBoldWeight"] = .string(codeFontBoldWeight.rawValue)
        snapshot["codeFontLigatures"] = .bool(codeFontLigatures)
        snapshot["terminalFontFamily"] = optionalStringPersistedValue(terminalFontFamily)
        snapshot["terminalFontWeight"] = .string(terminalFontWeight.rawValue)
        snapshot["unified"] = .bool(unified)
        snapshot["ignoreWhitespace"] = .bool(ignoreWhitespace)
        snapshot["ignoreComments"] = .bool(ignoreComments)
        snapshot["normalizeJSON"] = .bool(normalizeJSON)
        snapshot["detectMoves"] = .bool(detectMoves)
        snapshot["detectRenames"] = .bool(detectRenames)
        snapshot["splitUnrelatedChanges"] = .bool(splitUnrelatedChanges)
        snapshot["collapseUnchanged"] = .bool(collapseUnchanged)
        snapshot["flatList"] = .bool(flatList)
        snapshot["logGraphView"] = .bool(logGraphView)
        snapshot["sidebarWidth"] = .double(sidebarWidth)
        snapshot["listWidth"] = .double(listWidth)
        snapshot["terminalHeight"] = .double(terminalHeight)
        snapshot["commitBoxHeight"] = .double(commitBoxHeight)
        snapshot["followFile"] = .bool(followFile)
        snapshot["showHiddenFiles"] = .bool(showHiddenFiles)
        snapshot["vimMode"] = .bool(vimMode)
        snapshot["vimRelativeLineNumbers"] = .bool(vimRelativeLineNumbers)
        snapshot["vimCursorColor"] = optionalStringPersistedValue(NSColor.normalizedHexColor(vimCursorColorHex))
        snapshot["stickyLines"] = .bool(stickyLines)
        snapshot["stickyLinesMaxCount"] = .int(stickyLinesMaxCount)
        snapshot["formatGoOnSave"] = .bool(formatGoOnSave)
        snapshot["showLineDiffBar"] = .bool(showLineDiffBar)
        snapshot["renderMarkdownPreview"] = .bool(renderMarkdownPreview)
        snapshot["panelLiquidGlass"] = .bool(panelLiquidGlass)
        snapshot["keepGlassWhenInactive"] = .bool(keepGlassWhenInactive)
        snapshot["agentContentLiquidGlass"] = .bool(agentContentLiquidGlass)
        snapshot["markdownPreviewLiquidGlass"] = .bool(markdownPreviewLiquidGlass)
        snapshot["autoOpenThreeWayMerge"] = .bool(autoOpenThreeWayMerge)
        snapshot["fileCacheLimit"] = .int(min(Self.fileCacheLimitRange.upperBound, max(Self.fileCacheLimitRange.lowerBound, fileCacheLimit)))
        snapshot["autoFetchEnabled"] = .bool(autoFetchEnabled)
        snapshot["autoFetchIntervalSeconds"] = .int(autoFetchInterval.rawValue)
        snapshot["autoFetchDisabledRepoKeys"] = autoFetchDisabledRepoKeys.isEmpty
            ? .removed
            : .stringArray(autoFetchDisabledRepoKeys.sorted())
        snapshot["lspJumpOpenMode"] = .string(lspJumpOpenMode.rawValue)
        snapshot["lspIdleTimeoutSeconds"] = .int(lspIdleTimeout.rawValue)
        snapshot["aiCommitProvider"] = .string(aiCommitProvider.rawValue)
        snapshot["aiCommitModels"] = .stringDict(aiCommitModels)
        snapshot["aiCommitModelSelectionJSON"] = .string(aiCommitModelSelectionJSON)
        snapshot["aiGroupingProvider"] = .string(aiGroupingProvider.rawValue)
        snapshot["aiGroupingModels"] = .stringDict(aiGroupingModels)
        snapshot["aiGroupingModelSelectionJSON"] = .string(aiGroupingModelSelectionJSON)
        snapshot["aiReviewProvider"] = .string(aiReviewProvider.rawValue)
        snapshot["aiReviewModels"] = .stringDict(aiReviewModels)
        snapshot["aiReviewModelSelectionJSON"] = .string(aiReviewModelSelectionJSON)
        snapshot["aiReviewRuntimeMode"] = .string(aiReviewRuntimeMode.rawValue)
        snapshot["projectCustomIconFiles"] = projectCustomIconFiles.isEmpty ? .removed : .stringDict(projectCustomIconFiles)
        snapshot["projectCustomIcons"] = projectCustomIcons.isEmpty ? .removed : .stringDict(projectCustomIcons)
        snapshot["aiGroupingIncludePatterns"] = .string(aiGroupingIncludePatterns)
        snapshot["aiGroupingExcludeTestFiles"] = .bool(aiGroupingExcludeTestFiles)
        snapshot["aiGroupingBlacklists"] = .stringArrayDict(aiGroupingBlacklists)
        snapshot["fileFilterListsJSON"] = defaults.string(forKey: "fileFilterListsJSON") == nil
            ? .removed
            : currentFileFilterListsPersistedValue()
        snapshot["fileFilterGroupsJSON"] = defaults.string(forKey: "fileFilterGroupsJSON") == nil
            ? .removed
            : currentFileFilterGroupsPersistedValue()
        snapshot["fileFilterSelections"] = .stringArrayDict(fileFilterSelections)
        snapshot["projectFileFilterSelectionsJSON"] = defaults.string(forKey: "projectFileFilterSelectionsJSON") == nil
            ? .removed
            : currentProjectFileFilterSelectionsPersistedValue()
        snapshot["aiAgentProvider"] = .string(aiCommitProvider.rawValue)
        snapshot["commitMessageFormat"] = currentCommitMessageFormatPersistedValue()
        snapshot["aiReviewPromptPresetsJSON"] = currentReviewPromptPresetsPersistedValue()
        snapshot["aiDefaultReviewPromptPresetID"] = .string(defaultReviewPromptPresetID.uuidString)
        snapshot["projectAgentComposerDefaultsJSON"] = defaults.string(forKey: "projectAgentComposerDefaultsJSON") == nil
            ? .removed
            : currentProjectAgentComposerDefaultsPersistedValue()
        snapshot["projectsHeight"] = optionalDoublePersistedValue(projectsHeight)
        snapshot["listVisible"] = .bool(listVisible)
        snapshot["agentPaneVisible"] = .bool(agentPaneVisible)
        snapshot["agentPaneWidth"] = .double(min(Self.agentPaneRange.upperBound, max(Self.agentPaneRange.lowerBound, agentPaneWidth)))
        snapshot["agentLayoutMode"] = .string(agentLayoutMode.rawValue)
        snapshot["agentChatWidthMode"] = .string(agentChatWidthMode.rawValue)
        snapshot["agentActiveTurnSendPreference"] = .string(agentActiveTurnSendPreference.rawValue)
        snapshot["agentToolDisclosureMode"] = .string(agentToolDisclosureMode.rawValue)
        snapshot["agentTimelineDisplayStyle"] = .string(agentTimelineDisplayStyle.rawValue)
        snapshot["agentSendAnimationStyle"] = .string(agentSendAnimationStyle.rawValue)
        snapshot["composerRichTextMarkdown"] = .bool(composerRichTextMarkdown)
        snapshot["commandToolOutputDefaultExpanded"] = .bool(commandToolOutputDefaultExpanded)
        snapshot["timelineHapticsEnabled"] = .bool(timelineHapticsEnabled)
        snapshot["timelineHapticStyle"] = .string(timelineHapticStyle.rawValue)
        snapshot["timelineHapticStrength"] = .string(timelineHapticStrength.rawValue)
        snapshot["connectAutoStart"] = .bool(connectAutoStart)
        snapshot["connectPort"] = .int(min(65535, max(0, connectPort)))
        snapshot["relayConfigJSON"] = .string(defaults.string(forKey: "relayConfigJSON") ?? "")
        snapshot["directNotifyConfigsJSON"] = .string(defaults.string(forKey: "directNotifyConfigsJSON") ?? "")
        lastPersistedRelayRawJSON = relayConfigJSON
        lastPersistedNotifyRawJSON = directNotifyConfigsJSON
        snapshot["notifyRouteBySystemIdle"] = .bool(notifyRouteBySystemIdle)
        snapshot["notifyIdleThresholdSeconds"] = .int(
            Int(NotificationRoutingConfig.clampedThreshold(TimeInterval(notifyIdleThresholdSeconds)).rounded())
        )
        snapshot["disabledSkillIDs"] = .stringArray(disabledSkillIDs)
        snapshot["skillExtractionEnabled"] = .bool(skillExtractionEnabled)
        snapshot["skillExtractionMinToolCalls"] = .int(SkillExtractionConfiguration.clampedMinToolCalls(skillExtractionMinToolCalls))
        snapshot["skillExtractionAutoSave"] = .bool(skillExtractionAutoSave)
        snapshot["skillExtractionStorageTargetRaw"] = .string(skillExtractionStorageTargetRaw)
        snapshot["skillExtractionStage1ModelSelectionJSON"] = .string(skillExtractionStage1ModelSelectionJSON)
        snapshot["skillExtractionStage2ModelSelectionJSON"] = .string(skillExtractionStage2ModelSelectionJSON)
        snapshot["defaultAgentProviderRaw"] = .string(defaultAgentProviderRaw)
        snapshot["defaultAgentModelID"] = optionalStringPersistedValue(defaultAgentModelID)
        snapshot["defaultAgentThoughtLevel"] = optionalStringPersistedValue(defaultAgentThoughtLevel)
        snapshot["defaultAgentPersonaID"] = optionalStringPersistedValue(defaultAgentPersonaID)
        snapshot["agentRuntimeModesByProvider"] = .stringDict(agentRuntimeModesByProvider)
        snapshot["autoGenerateThreadTitles"] = .bool(autoGenerateThreadTitles)
        snapshot["threadTitleInstructions"] = .string(threadTitleInstructions)
        snapshot["threadTitleModelSelectionJSON"] = .string(threadTitleModelSelectionJSON)
        snapshot["sessionShareDefaultExpiryRaw"] = .string(sessionShareDefaultExpiryRaw)
        snapshot["sessionShareRiskCheckEnabled"] = .bool(sessionShareRiskCheckEnabled)
        snapshot["sessionShareRiskModelSelectionJSON"] = .string(sessionShareRiskModelSelectionJSON)
        snapshot["sessionShareRiskPrompt"] = .string(sessionShareRiskPrompt)
        snapshot["openedAgentWorktreePaths"] = .stringArray(openedAgentWorktreePaths)
        lastPersistedValues = snapshot
    }

    private func persistIfChanged(_ value: PersistedValue, forKey key: String) {
        guard lastPersistedValues[key] != value else { return }
        switch value {
        case .string(let v): defaults.set(v, forKey: key)
        case .double(let v): defaults.set(v, forKey: key)
        case .int(let v): defaults.set(v, forKey: key)
        case .bool(let v): defaults.set(v, forKey: key)
        case .data(let v): defaults.set(v, forKey: key)
        case .stringArray(let v): defaults.set(v, forKey: key)
        case .stringDict(let v): defaults.set(v, forKey: key)
        case .stringArrayDict(let v): defaults.set(v, forKey: key)
        case .removed: defaults.removeObject(forKey: key)
        }
        lastPersistedValues[key] = value
        lastSaveWrittenKeys.append(key)
    }

    /// Incrementally persists only keys whose value actually changed since load or the previous `save()`.
    func save() {
        lastSaveWrittenKeys.removeAll(keepingCapacity: true)

        persistIfChanged(.string(appearance.rawValue), forKey: "appearance")
        persistIfChanged(.double(fontSize), forKey: "fontSize")
        persistIfChanged(.double(uiFontSize), forKey: "uiFontSize")
        persistIfChanged(optionalStringPersistedValue(uiFontFamily), forKey: "uiFontFamily")
        persistIfChanged(.string(uiFontWeight.rawValue), forKey: "uiFontWeight")
        persistIfChanged(.double(popupListLineSpacing), forKey: "popupListLineSpacing")
        persistIfChanged(optionalStringPersistedValue(markdownFontFamily), forKey: "markdownFontFamily")
        persistIfChanged(optionalStringPersistedValue(markdownHeadingFontFamily), forKey: "markdownHeadingFontFamily")
        persistIfChanged(.double(markdownFontSize), forKey: "markdownFontSize")
        persistIfChanged(.string(markdownFontWeight.rawValue), forKey: "markdownFontWeight")
        persistIfChanged(.string(markdownBoldFontWeight.rawValue), forKey: "markdownBoldFontWeight")
        persistIfChanged(.double(markdownLineSpacing), forKey: "markdownLineSpacing")
        persistIfChanged(.double(markdownCodeLineSpacing), forKey: "markdownCodeLineSpacing")
        persistIfChanged(.double(markdownFauxBoldStrength), forKey: "markdownFauxBoldStrength")
        persistIfChanged(.double(markdownBodyBrightness), forKey: "markdownBodyBrightness")
        persistIfChanged(.double(markdownHeadingBrightness), forKey: "markdownHeadingBrightness")
        persistIfChanged(.double(markdownBoldBrightness), forKey: "markdownBoldBrightness")
        persistIfChanged(.double(markdownEmphasisBrightness), forKey: "markdownEmphasisBrightness")
        persistIfChanged(.stringDict(markdownFontOverrides), forKey: "markdownFontOverrides")
        if markdownSlotStyles != lastEncodedMarkdownSlotStyles {
            lastEncodedMarkdownSlotStyles = markdownSlotStyles
            if markdownSlotStyles.isEmpty {
                persistIfChanged(.removed, forKey: "markdownSlotStyles")
            } else if let encodedSlotStyles = try? JSONEncoder().encode(markdownSlotStyles) {
                persistIfChanged(.data(encodedSlotStyles), forKey: "markdownSlotStyles")
            } else {
                persistIfChanged(.removed, forKey: "markdownSlotStyles")
            }
        }
        persistIfChanged(.double(terminalFontSize), forKey: "terminalFontSize")
        persistIfChanged(optionalStringPersistedValue(codeFontFamily), forKey: "codeFontFamily")
        persistIfChanged(.string(codeFontMainWeight.rawValue), forKey: "codeFontMainWeight")
        persistIfChanged(.string(codeFontBoldWeight.rawValue), forKey: "codeFontBoldWeight")
        persistIfChanged(.bool(codeFontLigatures), forKey: "codeFontLigatures")
        persistIfChanged(optionalStringPersistedValue(terminalFontFamily), forKey: "terminalFontFamily")
        persistIfChanged(.string(terminalFontWeight.rawValue), forKey: "terminalFontWeight")
        persistIfChanged(.bool(unified), forKey: "unified")
        persistIfChanged(.bool(ignoreWhitespace), forKey: "ignoreWhitespace")
        persistIfChanged(.bool(ignoreComments), forKey: "ignoreComments")
        persistIfChanged(.bool(normalizeJSON), forKey: "normalizeJSON")
        persistIfChanged(.bool(detectMoves), forKey: "detectMoves")
        persistIfChanged(.bool(detectRenames), forKey: "detectRenames")
        persistIfChanged(.bool(splitUnrelatedChanges), forKey: "splitUnrelatedChanges")
        persistIfChanged(.bool(collapseUnchanged), forKey: "collapseUnchanged")
        persistIfChanged(.bool(flatList), forKey: "flatList")
        persistIfChanged(.bool(logGraphView), forKey: "logGraphView")
        persistIfChanged(.double(sidebarWidth), forKey: "sidebarWidth")
        persistIfChanged(.double(listWidth), forKey: "listWidth")
        persistIfChanged(.double(terminalHeight), forKey: "terminalHeight")
        persistIfChanged(.double(commitBoxHeight), forKey: "commitBoxHeight")
        persistIfChanged(.bool(followFile), forKey: "followFile")
        persistIfChanged(.bool(showHiddenFiles), forKey: "showHiddenFiles")
        persistIfChanged(.bool(vimMode), forKey: "vimMode")
        persistIfChanged(.bool(vimRelativeLineNumbers), forKey: "vimRelativeLineNumbers")
        persistIfChanged(optionalStringPersistedValue(NSColor.normalizedHexColor(vimCursorColorHex)), forKey: "vimCursorColor")
        persistIfChanged(.bool(stickyLines), forKey: "stickyLines")
        persistIfChanged(.int(stickyLinesMaxCount), forKey: "stickyLinesMaxCount")
        persistIfChanged(.bool(formatGoOnSave), forKey: "formatGoOnSave")
        persistIfChanged(.bool(showLineDiffBar), forKey: "showLineDiffBar")
        persistIfChanged(.bool(renderMarkdownPreview), forKey: "renderMarkdownPreview")
        persistIfChanged(.bool(panelLiquidGlass), forKey: "panelLiquidGlass")
        persistIfChanged(.bool(keepGlassWhenInactive), forKey: "keepGlassWhenInactive")
        persistIfChanged(.bool(agentContentLiquidGlass), forKey: "agentContentLiquidGlass")
        persistIfChanged(.bool(markdownPreviewLiquidGlass), forKey: "markdownPreviewLiquidGlass")
        persistIfChanged(.bool(autoOpenThreeWayMerge), forKey: "autoOpenThreeWayMerge")
        persistIfChanged(.int(min(Self.fileCacheLimitRange.upperBound, max(Self.fileCacheLimitRange.lowerBound, fileCacheLimit))), forKey: "fileCacheLimit")
        persistIfChanged(.bool(autoFetchEnabled), forKey: "autoFetchEnabled")
        persistIfChanged(.int(autoFetchInterval.rawValue), forKey: "autoFetchIntervalSeconds")
        persistIfChanged(
            autoFetchDisabledRepoKeys.isEmpty ? .removed : .stringArray(autoFetchDisabledRepoKeys.sorted()),
            forKey: "autoFetchDisabledRepoKeys"
        )
        persistIfChanged(.string(lspJumpOpenMode.rawValue), forKey: "lspJumpOpenMode")
        persistIfChanged(.int(lspIdleTimeout.rawValue), forKey: "lspIdleTimeoutSeconds")
        persistIfChanged(.string(aiCommitProvider.rawValue), forKey: "aiCommitProvider")
        persistIfChanged(.stringDict(aiCommitModels), forKey: "aiCommitModels")
        persistIfChanged(.string(aiCommitModelSelectionJSON), forKey: "aiCommitModelSelectionJSON")
        persistIfChanged(.string(aiGroupingProvider.rawValue), forKey: "aiGroupingProvider")
        persistIfChanged(.stringDict(aiGroupingModels), forKey: "aiGroupingModels")
        persistIfChanged(.string(aiGroupingModelSelectionJSON), forKey: "aiGroupingModelSelectionJSON")
        persistIfChanged(.string(aiReviewProvider.rawValue), forKey: "aiReviewProvider")
        persistIfChanged(.stringDict(aiReviewModels), forKey: "aiReviewModels")
        persistIfChanged(.string(aiReviewModelSelectionJSON), forKey: "aiReviewModelSelectionJSON")
        persistIfChanged(.string(aiReviewRuntimeMode.rawValue), forKey: "aiReviewRuntimeMode")
        persistIfChanged(projectCustomIconFiles.isEmpty ? .removed : .stringDict(projectCustomIconFiles), forKey: "projectCustomIconFiles")
        persistIfChanged(projectCustomIcons.isEmpty ? .removed : .stringDict(projectCustomIcons), forKey: "projectCustomIcons")
        persistIfChanged(.string(aiGroupingIncludePatterns), forKey: "aiGroupingIncludePatterns")
        persistIfChanged(.bool(aiGroupingExcludeTestFiles), forKey: "aiGroupingExcludeTestFiles")
        persistIfChanged(.stringArrayDict(aiGroupingBlacklists), forKey: "aiGroupingBlacklists")
        persistIfChanged(currentFileFilterListsPersistedValue(), forKey: "fileFilterListsJSON")
        persistIfChanged(currentFileFilterGroupsPersistedValue(), forKey: "fileFilterGroupsJSON")
        persistIfChanged(.stringArrayDict(fileFilterSelections), forKey: "fileFilterSelections")
        persistIfChanged(currentProjectFileFilterSelectionsPersistedValue(), forKey: "projectFileFilterSelectionsJSON")
        // Keep legacy key aligned with commit provider for downgrade compatibility.
        persistIfChanged(.string(aiCommitProvider.rawValue), forKey: "aiAgentProvider")
        persistIfChanged(currentCommitMessageFormatPersistedValue(), forKey: "commitMessageFormat")
        persistIfChanged(currentReviewPromptPresetsPersistedValue(), forKey: "aiReviewPromptPresetsJSON")
        persistIfChanged(.string(defaultReviewPromptPresetID.uuidString), forKey: "aiDefaultReviewPromptPresetID")
        persistIfChanged(currentProjectAgentComposerDefaultsPersistedValue(), forKey: "projectAgentComposerDefaultsJSON")
        persistIfChanged(optionalDoublePersistedValue(projectsHeight), forKey: "projectsHeight")
        persistIfChanged(.bool(listVisible), forKey: "listVisible")
        persistIfChanged(.bool(agentPaneVisible), forKey: "agentPaneVisible")
        persistIfChanged(.double(min(Self.agentPaneRange.upperBound, max(Self.agentPaneRange.lowerBound, agentPaneWidth))), forKey: "agentPaneWidth")
        persistIfChanged(.string(agentLayoutMode.rawValue), forKey: "agentLayoutMode")
        persistIfChanged(.string(agentChatWidthMode.rawValue), forKey: "agentChatWidthMode")
        persistIfChanged(.string(agentActiveTurnSendPreference.rawValue), forKey: "agentActiveTurnSendPreference")
        persistIfChanged(.string(agentToolDisclosureMode.rawValue), forKey: "agentToolDisclosureMode")
        persistIfChanged(.string(agentTimelineDisplayStyle.rawValue), forKey: "agentTimelineDisplayStyle")
        persistIfChanged(.string(agentSendAnimationStyle.rawValue), forKey: "agentSendAnimationStyle")
        persistIfChanged(.bool(composerRichTextMarkdown), forKey: "composerRichTextMarkdown")
        persistIfChanged(.bool(commandToolOutputDefaultExpanded), forKey: "commandToolOutputDefaultExpanded")
        persistIfChanged(.bool(timelineHapticsEnabled), forKey: "timelineHapticsEnabled")
        persistIfChanged(.string(timelineHapticStyle.rawValue), forKey: "timelineHapticStyle")
        persistIfChanged(.string(timelineHapticStrength.rawValue), forKey: "timelineHapticStrength")
        persistIfChanged(.bool(connectAutoStart), forKey: "connectAutoStart")
        persistIfChanged(.int(min(65535, max(0, connectPort))), forKey: "connectPort")
        if relayConfigJSON != lastPersistedRelayRawJSON {
            lastPersistedRelayRawJSON = relayConfigJSON
            let persistedRelay = persistedRelayJSONWithSecretSync()
            persistIfChanged(.string(persistedRelay), forKey: "relayConfigJSON")
        }
        if directNotifyConfigsJSON != lastPersistedNotifyRawJSON {
            lastPersistedNotifyRawJSON = directNotifyConfigsJSON
            let persistedNotify = persistedNotifyJSONWithSecretSync()
            persistIfChanged(.string(persistedNotify), forKey: "directNotifyConfigsJSON")
        }
        persistIfChanged(.bool(notifyRouteBySystemIdle), forKey: "notifyRouteBySystemIdle")
        persistIfChanged(
            .int(Int(NotificationRoutingConfig.clampedThreshold(TimeInterval(notifyIdleThresholdSeconds)).rounded())),
            forKey: "notifyIdleThresholdSeconds"
        )
        persistIfChanged(.stringArray(disabledSkillIDs), forKey: "disabledSkillIDs")
        persistIfChanged(.bool(skillExtractionEnabled), forKey: "skillExtractionEnabled")
        persistIfChanged(
            .int(SkillExtractionConfiguration.clampedMinToolCalls(skillExtractionMinToolCalls)),
            forKey: "skillExtractionMinToolCalls"
        )
        persistIfChanged(.bool(skillExtractionAutoSave), forKey: "skillExtractionAutoSave")
        persistIfChanged(.string(skillExtractionStorageTargetRaw), forKey: "skillExtractionStorageTargetRaw")
        persistIfChanged(.string(skillExtractionStage1ModelSelectionJSON), forKey: "skillExtractionStage1ModelSelectionJSON")
        persistIfChanged(.string(skillExtractionStage2ModelSelectionJSON), forKey: "skillExtractionStage2ModelSelectionJSON")
        persistIfChanged(.string(defaultAgentProviderRaw), forKey: "defaultAgentProviderRaw")
        persistIfChanged(optionalStringPersistedValue(defaultAgentModelID), forKey: "defaultAgentModelID")
        persistIfChanged(optionalStringPersistedValue(defaultAgentThoughtLevel), forKey: "defaultAgentThoughtLevel")
        persistIfChanged(optionalStringPersistedValue(defaultAgentPersonaID), forKey: "defaultAgentPersonaID")
        persistIfChanged(.stringDict(agentRuntimeModesByProvider), forKey: "agentRuntimeModesByProvider")
        persistIfChanged(.bool(autoGenerateThreadTitles), forKey: "autoGenerateThreadTitles")
        persistIfChanged(.string(threadTitleInstructions), forKey: "threadTitleInstructions")
        persistIfChanged(.string(threadTitleModelSelectionJSON), forKey: "threadTitleModelSelectionJSON")
        persistIfChanged(.string(sessionShareDefaultExpiryRaw), forKey: "sessionShareDefaultExpiryRaw")
        persistIfChanged(.bool(sessionShareRiskCheckEnabled), forKey: "sessionShareRiskCheckEnabled")
        persistIfChanged(.string(sessionShareRiskModelSelectionJSON), forKey: "sessionShareRiskModelSelectionJSON")
        persistIfChanged(.string(sessionShareRiskPrompt), forKey: "sessionShareRiskPrompt")
        persistIfChanged(.stringArray(openedAgentWorktreePaths), forKey: "openedAgentWorktreePaths")
        persistIfChanged(.bool(enableProviderCLIUpdateChecks), forKey: "enableProviderCLIUpdateChecks")
        persistIfChanged(.bool(autoInstallProviderCLIUpdates), forKey: "autoInstallProviderCLIUpdates")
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

    // MARK: - Code Review Prompt Presets

    private func currentReviewPromptPresetsPersistedValue() -> PersistedValue {
        let presets = effectiveReviewPromptPresets
        guard let encoded = Self.encodeStableJSON(presets) else { return .removed }
        return .string(encoded)
    }

    /// Always returns at least one review prompt preset.
    var effectiveReviewPromptPresets: [AIReviewPromptPreset] {
        if reviewPromptPresets.isEmpty {
            return [AICodeReviewer.defaultPromptPreset(isChinese: Localization.isChinese)]
        }
        return reviewPromptPresets
    }

    /// The default review prompt preset used when invoking review without choosing a specific preset.
    var defaultReviewPromptPreset: AIReviewPromptPreset {
        let presets = effectiveReviewPromptPresets
        return presets.first(where: { $0.id == defaultReviewPromptPresetID }) ?? presets[0]
    }

    /// Resolves a review prompt preset by `id`, falling back to `defaultReviewPromptPreset`.
    func reviewPromptPreset(id: UUID?) -> AIReviewPromptPreset {
        guard let id else { return defaultReviewPromptPreset }
        return effectiveReviewPromptPresets.first(where: { $0.id == id }) ?? defaultReviewPromptPreset
    }

    /// Appends a new review prompt preset and persists settings.
    @discardableResult
    func addReviewPromptPreset(
        name: String? = nil,
        prompt: String? = nil,
        autoFixInSourceSession: Bool = false
    ) -> AIReviewPromptPreset {
        if reviewPromptPresets.isEmpty {
            reviewPromptPresets = [AICodeReviewer.defaultPromptPreset(isChinese: Localization.isChinese)]
        }
        let nextIndex = reviewPromptPresets.count + 1
        let resolvedName = name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? name!.trimmingCharacters(in: .whitespacesAndNewlines)
            : L("Review Prompt \(nextIndex)", "审查提示词 \(nextIndex)")
        let resolvedPrompt = prompt ?? AICodeReviewer.defaultPromptTemplate(isChinese: Localization.isChinese)
        let created = AIReviewPromptPreset(
            id: UUID(),
            name: resolvedName,
            prompt: resolvedPrompt,
            isBuiltInDefault: false,
            autoFixInSourceSession: autoFixInSourceSession
        )
        reviewPromptPresets.append(created)
        save()
        return created
    }

    /// Updates an existing review prompt preset in place and persists settings.
    func updateReviewPromptPreset(_ updated: AIReviewPromptPreset) {
        if let idx = reviewPromptPresets.firstIndex(where: { $0.id == updated.id }) {
            var sanitized = updated
            if sanitized.isBuiltInDefault {
                sanitized.autoFixInSourceSession = false
            }
            reviewPromptPresets[idx] = sanitized
            save()
        }
    }

    /// Deletes the review prompt preset with `id` (keeping at least one preset) and persists settings.
    func deleteReviewPromptPreset(id: UUID) {
        guard reviewPromptPresets.count > 1,
              let idx = reviewPromptPresets.firstIndex(where: { $0.id == id }) else {
            return
        }
        reviewPromptPresets.remove(at: idx)
        if defaultReviewPromptPresetID == id || !reviewPromptPresets.contains(where: { $0.id == defaultReviewPromptPresetID }) {
            defaultReviewPromptPresetID = reviewPromptPresets[0].id
        }
        for key in Array(projectAgentComposerDefaults.keys) {
            guard var entry = projectAgentComposerDefaults[key],
                  entry.autoReviewPromptPresetID == id else { continue }
            entry.autoReviewPromptPresetID = nil
            if entry == .default {
                projectAgentComposerDefaults.removeValue(forKey: key)
            } else {
                projectAgentComposerDefaults[key] = entry
            }
        }
        save()
    }

    /// Marks `id` as the default review prompt preset and persists settings.
    func setDefaultReviewPromptPreset(id: UUID) {
        guard reviewPromptPresets.contains(where: { $0.id == id }) else { return }
        defaultReviewPromptPresetID = id
        save()
    }

    /// Restores the specified preset's prompt body (and built-in name if applicable) to the built-in default template.
    func resetReviewPromptPresetToDefault(id: UUID) {
        guard let idx = reviewPromptPresets.firstIndex(where: { $0.id == id }) else { return }
        let isChinese = Localization.isChinese
        reviewPromptPresets[idx].prompt = AICodeReviewer.defaultPromptTemplate(isChinese: isChinese)
        if reviewPromptPresets[idx].isBuiltInDefault {
            reviewPromptPresets[idx].name = isChinese ? "默认代码审查" : "Standard Review"
        }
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
    /// re-encode `markdownSlotStyles` JSON or rewrite unrelated UserDefaults keys.
    func saveSingleKey(_ value: Double, forKey key: String) {
        lastSaveWrittenKeys.removeAll(keepingCapacity: true)
        persistIfChanged(.double(value), forKey: key)
    }

    func setMarkdownBrightness(_ value: Double, for role: MarkdownTextToneRole) {
        let clamped = Self.clampedMarkdownBrightness(value)
        guard clamped != markdownBrightness(for: role) else { return }
        lastSaveWrittenKeys.removeAll(keepingCapacity: true)
        switch role {
        case .body:
            markdownBodyBrightness = clamped
            persistIfChanged(.double(clamped), forKey: "markdownBodyBrightness")
        case .heading:
            markdownHeadingBrightness = clamped
            persistIfChanged(.double(clamped), forKey: "markdownHeadingBrightness")
        case .bold:
            markdownBoldBrightness = clamped
            persistIfChanged(.double(clamped), forKey: "markdownBoldBrightness")
        case .emphasis:
            markdownEmphasisBrightness = clamped
            persistIfChanged(.double(clamped), forKey: "markdownEmphasisBrightness")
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
