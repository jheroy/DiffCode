import AppKit
import Observation
import SwiftUI

enum Popup: Equatable {
    case quickOpen
    case findInPath
    case goToLine
    case keymap
    case settings
    /// Branches and the commit graph, dropped down from the branch button.
    case gitGraph
    /// LSP references / multiple definitions picker with code preview.
    case references
    /// Current file structure / symbols outline with fuzzy filtering and code preview.
    case fileSymbols
    /// Selected lines' commit history with restricted excerpt diff preview (`⌘B`).
    case selectionHistory
    /// Searchable Project / Worktree picker for creating a new Agent thread (`⌘⇧N`).
    case newThreadProjectPicker
    /// Searchable Project / Worktree picker for rebinding a restored thread whose worktree/branch no longer exists.
    case rebindThreadProjectPicker
    /// Searchable Project / Worktree picker for switching active project focus (`⌘⇧P`).
    case projectPicker
    /// A question or notice (`AppStore.dialog`).
    case dialog
}

struct RecentFile: Hashable {
    var projectID: UUID
    var path: String
}

/// Application state: the project list, the viewer, and the transient popups.
@MainActor
@Observable
final class AppStore {
    static let shared = AppStore()

    let settings = Settings.shared
    let viewer = ViewerModel()
    let quickOpen = QuickOpenModel()
    let finder = FindInPathModel()
    let terminals = TerminalManager()
    let gitGraph = GitGraphModel()
    let references = ReferencesPickerModel()
    let fileSymbols = FileSymbolsModel()
    let selectionHistory = SelectionHistoryModel()
    /// Where each project's branch sits in the sidebar, in window coordinates: ⌥⌘B opens the graph under it.
    @ObservationIgnored var branchLabelFrames: [UUID: CGRect] = [:]
    /// On-demand window-coordinate provider registered by `BranchLabel` without per-scroll-frame `GeometryReader` updates.
    @ObservationIgnored var branchLabelFrameProviders: [UUID: () -> CGRect?] = [:]

    func branchLabelFrame(for projectID: UUID) -> CGRect? {
        branchLabelFrameProviders[projectID]?() ?? branchLabelFrames[projectID]
    }

    var projects: [Project] = []
    /// The projects whose repositories inside are folded away in the sidebar, by path.
    var collapsedProjects: Set<String> = []
    /// The work tree that was selected when DiffCode last quit, until git lists it again.
    @ObservationIgnored private var awaitedSelection: String?
    /// True while startup is still waiting for `syncWorktrees` to discover `awaitedSelection`.
    var hasAwaitedLaunchSelection: Bool { awaitedSelection != nil }
    var selectedProjectID: UUID? {
        didSet {
            if selectedProjectID != oldValue {
                terminals.syncVisibilityForCurrentProject()
                terminals.updatePolling()
                syncAgentWorkspaceContext()
                if !suppressAgentSwitchReconcile {
                    reconcileAgentVisibilityOnProjectSwitch(from: oldValue, to: selectedProjectID)
                }
            }
        }
    }
    var popup: Popup?
    var projectPickerFocusToken: Int = 0

    /// Persistent right-side Alma-style Agent Workspace state (Direct edition only).
    let agentWorkspace = AgentWorkspaceViewModel()
    var agentPaneVisible = false
    @ObservationIgnored var integratedAgentVisibleByWorktree: [String: Bool] = [:]
    @ObservationIgnored var worktreeStates: [UUID: WorktreeWorkspaceState] = [:]
    @ObservationIgnored var transientTerminalHostsByPath: [String: Project] = [:]
    @ObservationIgnored var transientTerminalHostOrder: [String] = []
    @ObservationIgnored private var worktreeSyncGenerationByProjectID: [UUID: UInt64] = [:]
    @ObservationIgnored var agentServices: AgentServicesCoordinator?
    @ObservationIgnored var suppressAgentSwitchReconcile = false
    @ObservationIgnored var suppressAgentReconcileOnProjectRemoval = false
    @ObservationIgnored var lastWorkspaceFilesRootKey: String?
    @ObservationIgnored var autoAttemptedCLIUpdateKeys: Set<String> = []
    @ObservationIgnored var lastWorkspaceFilesRefreshAt: Date = .distantPast
    @ObservationIgnored private var externalOpenRequestGeneration = 0
    @ObservationIgnored private var metadataProbeTask: Task<Void, Never>?
    @ObservationIgnored private var dormantMetadataProbeTask: Task<Void, Never>?
    private var currentFileDiskCheckRevision = 0
    @ObservationIgnored private var currentFileDiskCache: (path: String, stamp: Int, exists: Bool)?
    @ObservationIgnored private var currentFileDiskCheckTask: Task<Void, Never>?
    @ObservationIgnored private var currentFileDiskCheckKey: String?

    var sidebarVisible = true
    var listVisible = false {
        didSet {
            guard listVisible != oldValue else { return }
            if !suppressListVisiblePersistence {
                settings.listVisible = listVisible
                settings.save()
            }
            if listVisible, !suppressListOpenDefaultTab {
                applyEmptyChangesLogDefaultIfNeeded(syncLogOnSwitch: true)
            }
        }
    }
    @ObservationIgnored var suppressListVisiblePersistence = false
    @ObservationIgnored var suppressListOpenDefaultTab = false
    /// Prevents background refreshes or passive tab switches from overwriting content already displayed in the main window.
    @ObservationIgnored var suppressPassiveViewerSync = false
    /// Whether the detached Agent standalone window is currently visible and not miniaturized.
    var isDetachedAgentWindowVisible = false
    /// Whether the detached Agent standalone window is currently occluded (e.g., covered or on another Space).
    var isDetachedAgentWindowOccluded = false
    /// Whether the main Diff window currently holds key-window focus.
    var isMainWindowKey = false
    var toast: String?
    /// A button shown with the toast ("Undo"); the toast stays up longer while it has one.
    var toastAction: ToastAction?
    /// Unique token incremented per toast so the countdown progress bar always restarts cleanly.
    var toastID: UUID = UUID()
    /// Active auto-dismiss duration (in seconds) for the current toast countdown bar.
    var toastDuration: TimeInterval = 2.6
    var memoryMB: Double = 0
    var titlebarHeight: CGFloat = 38
    var listFocusToken = 0
    var logFilesFocusToken = 0
    /// Counts in a range of its own: the tree and the list are on screen together and must not answer each other's requests.
    var treeFocusToken = 1_000_000
    var isFullScreen = false
    @ObservationIgnored var isTransitioningFullScreen = false
    /// The App Store edition found no git it may run (the developer tools are not installed).
    var gitMissing = false
    /// The question on screen, while `popup == .dialog`.
    var dialog: DialogRequest?
    var dialogFocusToken = 4_000_000
    /// Active GoLand-style 3-way merge session when resolving repository conflicts.
    var mergeSession: ThreeWayMergeSession?
    /// Where the Git graph drops down from (window coordinates, top left); nil puts it under the title bar.
    var gitGraphAnchor: CGPoint?
    /// Bumped to put the keyboard in the commit message.
    var commitFocusToken = 0
    @ObservationIgnored var commitFocusRequestedAt: CFTimeInterval = 0

    // LSP & Vim jump-list navigation (see LSPNavigation.swift).
    /// Per-project Vim/IDE Back (`<C-o>` / `⌘[`) / Forward (`<C-i>` / `⌘]`) jump history stacks,
    /// keyed by `Project.id` so navigation never crosses between projects.
    var jumpHistoriesByProjectID: [UUID: JumpHistory] = [:]
    /// Fallback jump history used when no project is selected (`selectedProjectID == nil`).
    var noProjectJumpHistory = JumpHistory()
    /// Active jump history stack for `selectedProjectID` (or `noProjectJumpHistory` when none is selected).
    var jumpHistory: JumpHistory {
        get {
            if let id = selectedProjectID {
                return jumpHistoriesByProjectID[id] ?? JumpHistory()
            }
            return noProjectJumpHistory
        }
        set {
            if let id = selectedProjectID {
                jumpHistoriesByProjectID[id] = newValue
            } else {
                noProjectJumpHistory = newValue
            }
        }
    }
    /// True while replaying a jump via `navigateBack` / `navigateForward` (or `navigateToLSPLocation`)
    /// so intermediate file switches never push duplicate origins or wipe the forward stack.
    @ObservationIgnored var isNavigatingJumpHistory = false
    /// Outgoing viewer request captured when switching `selectedProjectID` so switching projects never
    /// pushes the previous project's open file onto the new project's jump history.
    @ObservationIgnored var suppressedOutgoingViewerRequestOnProjectSwitch: (request: DiffRequest, fromProjectID: UUID?)?
    /// Active `.replaceViewer` Agent session to return to when closing the opened file (`⌘W`).
    @ObservationIgnored var replaceViewerReturnAgentSession: AgentSessionJumpTarget?
    /// Background viewer request suppressed once when leaving `.replaceViewer` Agent mode so it is not pushed on top of the Agent session.
    @ObservationIgnored var suppressedOutgoingViewerRequestForReplaceAgent: DiffRequest?
    /// Active external read-only file request (sibling `go.work` repo, `$GOROOT`, `pkg/mod`…), cleared on normal navigation.
    var externalRequest: DiffRequest?
    @ObservationIgnored var definitionTask: Task<Void, Never>?

    // Local AI agents & hunk grouping (Direct edition only; see AIGroupActions.swift).
    var agentAvailabilities: [AgentAvailability] = []
    var agentAvailabilityChecked = false
    var agentModelsByProvider: [AgentProvider: [AgentModel]] = [:]
    var loadingModelsProviders: Set<AgentProvider> = []
    var agentModelErrors: [AgentProvider: String] = [:]
    @ObservationIgnored var agentAvailabilityTask: Task<Void, Never>?
    @ObservationIgnored var agentModelAttemptedProviders: Set<AgentProvider> = []
    @ObservationIgnored var agentModelLoadTokens: [AgentProvider: UInt64] = [:]
    @ObservationIgnored var agentModelLoadTasks: [AgentProvider: Task<Void, Never>] = [:]
    /// Pending hunk focus requested from the Groups tab while the target file finishes loading.
    @ObservationIgnored var pendingGroupHunkFocus: (root: URL, path: String, hunkIndex: Int)?
    @ObservationIgnored let aiGroupStorage = AIGroupStorage.shared
    @ObservationIgnored var aiGroupPersistTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var logStateStorage = LogStateStorage.shared
    @ObservationIgnored var logPersistTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var fileCacheStorage = ProjectFileCacheStorage.shared
    @ObservationIgnored var fileCachePersistTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var projectViewportLRUByRepoKey: [String: [PersistedFileViewportEntry]] = [:]
    @ObservationIgnored var recentPathsByRepoKey: [String: [String]] = [:]
    /// Hook used when opening a generated Markdown review report with the system's default viewer (overridden in tests).
    @ObservationIgnored var openReviewFile: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Hook used when opening a file with the system's default application (overridden in tests).
    @ObservationIgnored var openWithDefaultApplication: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    @ObservationIgnored var recent: [RecentFile] = []
    /// Rollbacks and deletes that can still be undone, oldest first.
    @ObservationIgnored var undoStack: [UndoItem] = []
    /// One edit at a time: a second click while git is still working is ignored.
    @ObservationIgnored var isApplyingEdit = false
    /// Prevents concurrent manual storage cache cleanup runs and reflects active progress in Settings UI.
    var isCleaningStorageCaches = false
    /// Guards against double-clicking Remove Project while associated data is being inspected asynchronously.
    @ObservationIgnored private var pendingRemoveProjectIDs: Set<UUID> = []
    @ObservationIgnored weak var window: NSWindow?

    enum WorkspaceContentSurface: Equatable {
        case viewer
        case agent
    }

    enum CommandWTargetKind: Equatable {
        case terminal
        case secondaryWindowOrSheet
        case popup
        case imagePreview
        case subagentPreview
        case projectPicker
        case mergeSession
        case agentSession
        case agentPane
        case viewerDocument
        case none
    }

    struct WorktreeWorkspaceState {
        var listVisible: Bool
        var lastFocusedContentSurface: WorkspaceContentSurface
        var agentPaneVisible: Bool
        var selectedAgentThreadID: UUID?
        var selectedAgentThreadWasSettled: Bool
        var activeAgentDraftID: UUID?
        var activeSideChatThreadID: UUID?
        var hasClosedAgentSession: Bool
        var externalRequest: DiffRequest?
        var isMarkdownRendered: Bool
        var viewerRestore: ViewerModel.PendingWorktreeRestore?
    }

    @ObservationIgnored var lastFocusedContentSurface: WorkspaceContentSurface = .viewer
    @ObservationIgnored weak var mainWindowEffectView: NSVisualEffectView?

    /// Updates the main window's glass backdrop & active appearance so it either renders Liquid Glass
    /// (staying glassy when unfocused or dimming with focus) or switches to classic opaque solid panels.
    func applyWindowGlassState() {
        let useGlass = settings.panelLiquidGlass
        let keepActive = useGlass && settings.keepGlassWhenInactive
        if let window {
            window.isOpaque = !useGlass
            window.backgroundColor = useGlass ? .clear : Palette.islandFrame
            if let titlebarWindow = window as? TitlebarWindow {
                titlebarWindow.keepActiveGlassAppearance = keepActive
            }
            if let effect = mainWindowEffectView ?? (window.contentView as? NSVisualEffectView) {
                effect.isHidden = !useGlass
                effect.state = useGlass ? (keepActive ? .active : .followsWindowActiveState) : .inactive
            }
            window.viewsNeedDisplay = true
            window.contentView?.needsDisplay = true
        }
        agentServices?.detachedWindowController?.applyGlassAppearance(
            panelLiquidGlass: useGlass,
            keepActive: settings.keepGlassWhenInactive
        )
        terminals.applyGlassAppearance(liquidGlass: useGlass)
        NotificationCenter.default.post(name: .difWindowGlassAppearanceDidChange, object: nil)
    }
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var memoryTimer: Timer?
    @ObservationIgnored private var autoFetchTimer: Timer?
    @ObservationIgnored private var autoFetchTimerInterval: TimeInterval = 0
    @ObservationIgnored private var autoFetchSweepTask: Task<Void, Never>?
    @ObservationIgnored private var autoFetchTargetTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private weak var responderBeforePopup: NSResponder?
    enum AgentLayoutCoverDirection: Sendable, Equatable {
        case toReplaceViewer
        case toRightPane
    }

    @ObservationIgnored private var panelsBeforeMaximize: (sidebar: Bool, list: Bool)?
    @ObservationIgnored var lastSyncedLeftColumnsState: LeftColumnsState?
    var leftColumnsAnimation: LeftColumnsResizeAnimation?
    var agentLayoutCoverDirection: AgentLayoutCoverDirection?
    @ObservationIgnored private var agentLayoutCoverToken: Int = 0

    func beginAgentLayoutCoverTransition(_ direction: AgentLayoutCoverDirection) {
        agentLayoutCoverToken &+= 1
        let token = agentLayoutCoverToken
        agentLayoutCoverDirection = direction
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard let self, self.agentLayoutCoverToken == token else { return }
            self.agentLayoutCoverDirection = nil
        }
    }

    func cancelAgentLayoutCoverTransition() {
        agentLayoutCoverToken &+= 1
        if agentLayoutCoverDirection != nil {
            agentLayoutCoverDirection = nil
        }
    }

    private init() {
        viewer.settings = settings
        viewer.onExit = { [weak self] in
            guard let self else { return }
            // Escape returns to wherever the file was picked: the tree, the commit's file list in Log, else the changes list.
            if self.currentProject?.tab == .files, self.listVisible {
                self.focusTree()
            } else if self.currentProject?.tab == .log, self.listVisible {
                self.logFilesFocusToken += 1
            } else if self.currentProject?.browsedPath != nil {
                self.focusTree()
            } else {
                self.focusList()
            }
        }
        viewer.onStepFile = { [weak self] delta in self?.stepFile(delta) ?? false }
        viewer.onToast = { [weak self] text in self?.showToast(text) }
        viewer.contextMenuProvider = { [weak self] in self?.viewerContextMenu() }
        viewer.onRevertHunk = { [weak self] index in self?.rollbackHunk(index) }
        viewer.onToggleCommitHunk = { [weak self] index in self?.toggleCommitHunk(index) }
        viewer.onDocumentChanged = { [weak self] in
            guard let self else { return }
            if let suppressed = self.suppressedOutgoingViewerRequestOnProjectSwitch,
               self.viewer.request != suppressed.request {
                self.suppressedOutgoingViewerRequestOnProjectSwitch = nil
            }
            self.viewerDocumentChanged()
            self.applyPendingGroupHunkFocus()
        }
        // A save shows in the Changes list straight away, without waiting for the file watcher.
        viewer.onFileWritten = { [weak self] root in self?.projects.first { $0.url == root }?.refresh() }
        viewer.onCodeFontChanged = { [weak self] in self?.mergeSession?.applyCodeFont() }
        viewer.onOpenAnnotation = { [weak self] entry in self?.openAnnotation(entry) }
        viewer.onGoToDefinition = { [weak self] line, col in self?.smartLSPNavigate(line: line, character: col) }
        viewer.onGoToImplementation = { [weak self] line, col in self?.goToImplementation(atLine: line, utf16Column: col) }
        viewer.onDocumentContextChanged = { [weak self] in self?.cancelPendingLSPNavigation() }
        viewer.onVimAction = { [weak self] action, line, col in self?.handleVimAction(action, line: line, column: col) }
        viewer.onRecordJump = { [weak self] line, col in self?.recordJumpOrigin(line0Based: line, column: col) }
        viewer.onWillSwitchFile = { [weak self] previousRequest, line, col in
            guard let self else { return }
            if let suppressed = self.suppressedOutgoingViewerRequestOnProjectSwitch {
                self.suppressedOutgoingViewerRequestOnProjectSwitch = nil
                if suppressed.request == previousRequest,
                   suppressed.fromProjectID != self.selectedProjectID {
                    return
                }
            }
            if let suppressed = self.suppressedOutgoingViewerRequestForReplaceAgent {
                self.suppressedOutgoingViewerRequestForReplaceAgent = nil
                if suppressed == previousRequest,
                   self.jumpHistory.backStack.last?.agentSession != nil {
                    return
                }
            }
            self.recordJumpOrigin(from: previousRequest, line0Based: line, column: col)
        }
        viewer.onViewportCacheUpdated = { [weak self] event in
            self?.handleViewerViewportCacheEvent(event)
        }
        quickOpen.store = self
        quickOpen.onOpenExcelSheet = { [weak self] project, path, sheetName in
            guard let self else { return }
            self.openFile(in: project, path: path, line: nil)
            self.viewer.selectExcelSheet(sheetName)
            self.viewer.focusCanvas()
        }
        finder.store = self
        terminals.store = self
        gitGraph.store = self
        references.store = self
        fileSymbols.store = self
        selectionHistory.store = self
        restoreCachedAgentModels()
        applyLSPIdleTimeout()
        suppressListVisiblePersistence = true
        suppressListOpenDefaultTab = true
        listVisible = settings.listVisible
        suppressListOpenDefaultTab = false
        suppressListVisiblePersistence = false
        agentPaneVisible = AppEnvironment.isAppStore ? false : settings.agentPaneVisible
        agentWorkspace.selectedModelSelection = settings.defaultAgentModelSelection
        agentWorkspace.layoutMode = AppEnvironment.isAppStore ? .rightPane : settings.agentLayoutMode
        agentWorkspace.selectedPersonaID = settings.defaultAgentPersonaID ?? "soul-engineer"
        syncLeftColumnsBaseline()
    }

    func applyLSPIdleTimeout() {
        let timeout = settings.lspIdleTimeout.duration
        let manager = viewer.lspManager
        Task {
            await manager.setIdleTimeout(timeout)
        }
    }

    var currentProject: Project? {
        guard let id = selectedProjectID else { return nil }
        return projects.first { $0.id == id }
    }

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }

    // MARK: Lifecycle

    func bootstrap() {
        restoreCachedAgentModels()
        let defaults = UserDefaults.standard
        let access = FolderAccess.shared
        access.restore()
        gitMissing = !Git.isAvailable
        for path in defaults.stringArray(forKey: "projects") ?? [] {
            if !access.covers(path) {
                // Kept, so the project is not lost; it asks for its folder when selected.
                let project = Project(url: URL(fileURLWithPath: path))
                project.needsAccess = true
                install(project)
                continue
            }
            guard FileManager.default.fileExists(atPath: path) else { continue }
            install(Project(url: URL(fileURLWithPath: path)))
        }
        collapsedProjects = Set(defaults.stringArray(forKey: "collapsedProjects") ?? [])
        let last = defaults.string(forKey: "selectedProject")
        // A work tree was selected: it is listed once its repository has been asked for its work trees.
        if let last, !projects.contains(where: { $0.url.path == last }) { awaitedSelection = last }
        selectedProjectID = (projects.first { $0.url.path == last } ?? projects.first)?.id
        promoteSelectedProjectRecentFilesToFront()
        if let preferredMD = currentProject?.preferredMarkdownRendered {
            viewer.applyPreferredMarkdownRendered(preferredMD)
        }
        if awaitedSelection == nil,
           !AppEnvironment.isAppStore,
           settings.agentLayoutMode != .detachedWindow,
           let preferredAgentVisible = currentProject?.preferredAgentPaneVisible,
           preferredAgentVisible,
           !agentPaneVisible {
            agentPaneVisible = true
            settings.agentPaneVisible = true
        }
        pruneMissingFileCacheDirectories()
        projects.forEach { $0.refresh() }
        syncViewer()

        memoryMB = Self.footprintMB()
        visibilityChanged()
        syncLeftColumnsBaseline()
    }

    /// The app came to the front or went to the back, or the window was covered or uncovered. Periodic work runs
    /// only while it can be seen, so an idle DiffCode in the background never wakes up.
    func visibilityChanged() {
        let visible = isWindowVisible
        // The memory readout: live while DiffCode is in front, one last reading when it goes to the back.
        if visible, NSApp.isActive {
            if memoryTimer == nil {
                updateMemoryReadout()
                let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateMemoryReadout() }
                }
                timer.tolerance = 1
                RunLoop.main.add(timer, forMode: .common)
                memoryTimer = timer
            }
        } else if let timer = memoryTimer {
            timer.invalidate()
            memoryTimer = nil
            updateMemoryReadout()
        }
        terminals.updatePolling()
        updateAutoFetchTimer()
        if visible { windowBecameVisible() }
    }

    func applyAutoFetchSettings() {
        updateAutoFetchTimer()
        if settings.autoFetchEnabled, isWindowVisible {
            scheduleAutoFetchVisibleProjects()
        } else if !settings.autoFetchEnabled {
            stopAutoFetch()
        }
    }

    func stopAutoFetch() {
        autoFetchTimer?.invalidate()
        autoFetchTimer = nil
        autoFetchTimerInterval = 0
        autoFetchSweepTask?.cancel()
        autoFetchSweepTask = nil
        for task in autoFetchTargetTasks.values { task.cancel() }
        autoFetchTargetTasks.removeAll()
    }

    private func updateAutoFetchTimer() {
        let needed = isWindowVisible && settings.autoFetchEnabled && !gitMissing
        let interval = settings.autoFetchInterval.duration
        if needed {
            if autoFetchTimer != nil && autoFetchTimerInterval == interval {
                return
            }
            autoFetchTimer?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleAutoFetchVisibleProjects() }
            }
            timer.tolerance = min(5, max(1, interval * 0.15))
            RunLoop.main.add(timer, forMode: .common)
            autoFetchTimer = timer
            autoFetchTimerInterval = interval
        } else if let timer = autoFetchTimer {
            timer.invalidate()
            autoFetchTimer = nil
            autoFetchTimerInterval = 0
        }
    }

    func isAutoFetchDisabled(for project: Project) -> Bool {
        settings.isAutoFetchDisabled(for: project.url)
    }

    func setAutoFetchDisabled(_ disabled: Bool, for project: Project) {
        settings.setAutoFetchDisabled(disabled, for: project.url)
        let commonDirKey = Git.canonicalCommonDirKey(for: project.url)
        if disabled {
            autoFetchTargetTasks.removeValue(forKey: commonDirKey)?.cancel()
        } else if settings.autoFetchEnabled, isWindowVisible {
            scheduleAutoFetch(for: project)
        }
    }

    private func eligibleAutoFetchTargets(prioritizing preferred: Project?) -> [(commonDirKey: String, rootURL: URL)] {
        var ordered: [Project] = []
        ordered.reserveCapacity(projects.count)
        if let preferred {
            ordered.append(preferred)
        }
        for p in projects where p.id != preferred?.id {
            ordered.append(p)
        }

        var seenKeys = Set<String>()
        var targets: [(commonDirKey: String, rootURL: URL)] = []
        for project in ordered {
            guard !project.needsAccess,
                  !project.isDormant,
                  project.activity == nil,
                  !settings.isAutoFetchDisabled(for: project.url),
                  FileManager.default.fileExists(atPath: project.url.path) else { continue }
            let key = Git.canonicalCommonDirKey(for: project.url)
            guard seenKeys.insert(key).inserted else { continue }
            targets.append((key, project.url))
        }
        return targets
    }

    /// Triggers background auto-fetch for all visible non-dormant repositories (prioritizing the selected one).
    func scheduleAutoFetchVisibleProjects() {
        guard settings.autoFetchEnabled,
              !gitMissing,
              isWindowVisible,
              autoFetchSweepTask == nil else { return }
        let targets = eligibleAutoFetchTargets(prioritizing: currentProject)
        guard !targets.isEmpty else { return }

        autoFetchSweepTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.autoFetchSweepTask = nil }

            let maxConcurrent = 2
            var index = 0
            await withTaskGroup(of: (String, GitAutoFetchCoordinator.RepoAutoFetchResult).self) { group in
                let initialCount = min(maxConcurrent, targets.count)
                for _ in 0..<initialCount {
                    let target = targets[index]
                    index += 1
                    group.addTask {
                        let result = await GitAutoFetchCoordinator.shared.fetch(
                            in: target.rootURL,
                            targetRemote: nil,
                            prune: true,
                            bypassRateLimit: false
                        )
                        return (target.commonDirKey, result)
                    }
                }
                while let (commonDirKey, result) = await group.next() {
                    if Task.isCancelled { break }
                    self.handleAutoFetchCompletion(commonDirKey: commonDirKey, result: result)
                    while index < targets.count {
                        let nextTarget = targets[index]
                        index += 1
                        guard self.settings.isAutoFetchEffective(for: nextTarget.rootURL) else { continue }
                        group.addTask {
                            let nextResult = await GitAutoFetchCoordinator.shared.fetch(
                                in: nextTarget.rootURL,
                                targetRemote: nil,
                                prune: true,
                                bypassRateLimit: false
                            )
                            return (nextTarget.commonDirKey, nextResult)
                        }
                        break
                    }
                }
            }
        }
    }

    /// Triggers background auto-fetch for a single project (e.g., on project/worktree switch).
    func scheduleAutoFetch(for project: Project) {
        guard settings.autoFetchEnabled,
              !settings.isAutoFetchDisabled(for: project.url),
              !gitMissing,
              !project.needsAccess,
              !project.isDormant,
              project.activity == nil,
              FileManager.default.fileExists(atPath: project.url.path) else { return }
        let commonDirKey = Git.canonicalCommonDirKey(for: project.url)
        guard autoFetchTargetTasks[commonDirKey] == nil else { return }
        let rootURL = project.url
        autoFetchTargetTasks[commonDirKey] = Task { @MainActor [weak self] in
            defer { self?.autoFetchTargetTasks.removeValue(forKey: commonDirKey) }
            let result = await GitAutoFetchCoordinator.shared.fetch(
                in: rootURL,
                targetRemote: nil,
                prune: true,
                bypassRateLimit: false
            )
            guard let self, !Task.isCancelled else { return }
            self.handleAutoFetchCompletion(commonDirKey: commonDirKey, result: result)
        }
    }

    private func handleAutoFetchCompletion(commonDirKey: String, result: GitAutoFetchCoordinator.RepoAutoFetchResult) {
        guard result.didUpdateRefs else { return }
        for project in projects where !project.needsAccess {
            guard project.commonDirKey == commonDirKey else { continue }
            project.markLogStale(includeActiveTab: !project.commits.isEmpty || project.isLoadingLog)
            if !project.isDormant {
                project.refresh()
            }
            if popup == .gitGraph, gitGraph.projectID == project.id {
                gitGraph.reload()
            }
            if !AppEnvironment.isAppStore, !project.isDormant {
                refreshBranchesForAgent(at: project.url.path)
            }
        }
    }

    private func updateMemoryReadout() {
        let value = Self.footprintMB()
        if abs(value - memoryMB) >= 0.5 { memoryMB = value }
    }

    func install(_ project: Project) {
        project.onRefreshed = { [weak self] p in self?.projectDidRefresh(p) }
        project.onLogStateChanged = { [weak self] p in self?.schedulePersistLogState(for: p) }
        project.onInclusionChanged = { [weak self, weak project] in
            if let self, let project, project === self.currentProject { self.updateCommitTicks() }
        }
        project.isVisibleProvider = { [weak self] in self?.isWindowVisible ?? true }
        project.startWatching()
        projects.append(project)
        restoreAIGroups(for: project)
        restoreLogState(for: project)
        restoreFileCacheState(for: project)
    }

    func persistProjects() {
        let defaults = UserDefaults.standard
        // Work trees listed by git are not the user's list: they come back from git.
        defaults.set(projects.filter { !$0.isDerived }.map(\.url.path), forKey: "projects")
        defaults.set(currentProject?.url.path, forKey: "selectedProject")
        // Only what is still listed, so the setting does not grow with every folder ever collapsed.
        defaults.set(projects.map(\.url.path).filter(collapsedProjects.contains), forKey: "collapsedProjects")
    }

    var isWindowVisible: Bool {
        guard let window else { return true }
        return window.occlusionState.contains(.visible) && !NSApp.isHidden
    }

    /// Refreshes deferred while the window was hidden run now, plus any visible project whose git metadata
    /// updated while occluded or coalesced (probed off the main thread to avoid foreground hitching).
    func windowBecameVisible() {
        scheduleAutoFetchVisibleProjects()
        var probes: [Project.GitMetadataRefreshProbe] = []
        probes.reserveCapacity(projects.count)
        for project in projects {
            if project.needsRefreshWhenVisible {
                project.refresh()
            } else if let probe = project.gitMetadataRefreshProbe() {
                probes.append(probe)
            }
        }
        metadataProbeTask?.cancel()
        guard !probes.isEmpty else {
            metadataProbeTask = nil
            return
        }
        let probeSnapshot = probes
        metadataProbeTask = Task { @MainActor [weak self] in
            let staleIDs = await Task.detached(priority: .utility) { () -> [UUID] in
                var ids: [UUID] = []
                for probe in probeSnapshot {
                    if Task.isCancelled { return [] }
                    if Project.hasNewerGitMetadata(at: probe.rootURL, gitDirectory: probe.gitDirectory, since: probe.lastRefresh) {
                        ids.append(probe.projectID)
                    }
                }
                return ids
            }.value
            guard let self, !Task.isCancelled else { return }
            for id in staleIDs {
                self.project(id)?.refresh()
            }
        }
    }

    /// Immediately refreshes projects/worktrees matching `rawPath` after an external or Connect RPC git mutation.
    func refreshProjectsMatchingWorkspacePath(_ rawPath: String) {
        let target = CanonicalPathCache.resolve(rawPath)
        var touchedParentIDs: Set<UUID> = []
        for project in projects where !project.needsAccess {
            let projectPath = CanonicalPathCache.resolve(project.url.path)
            if projectPath == target {
                project.refresh(allowDormant: true)
                if project.worktreeOf == nil {
                    syncWorktrees(of: project, force: true)
                } else if let parentID = project.worktreeOf {
                    touchedParentIDs.insert(parentID)
                }
            }
        }
        for parentID in touchedParentIDs {
            if let parent = project(parentID) {
                syncWorktrees(of: parent, force: true)
            }
        }
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    // MARK: Projects

    func presentAddProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("Add", "添加")
        panel.message = L("Choose Git repositories, or a folder containing several.", "选择 Git 仓库，或包含多个仓库的文件夹。")
        guard let window else {
            if panel.runModal() == .OK { addProjects(panel.urls) }
            return
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK { self?.addProjects(panel.urls) }
        }
    }

    func addProjects(_ urls: [URL]) {
        // In the sandbox the folders just chosen are open only now: keep them open for the next launches too.
        let access = FolderAccess.shared
        urls.forEach { access.remember($0) }
        Task { @MainActor in
            var landed: Project?
            var rejected = 0
            var refusal: Git.Refusal?
            for url in urls {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                let directory = isDirectory.boolValue ? url : url.deletingLastPathComponent()
                // The repository chosen, or those in a plain folder, and the repositories inside them.
                let roots = await Git.repositories(for: directory)
                if roots.isEmpty {
                    rejected += 1
                    if refusal == nil { refusal = await Git.refusal(at: directory) }
                    // A folder with no repository in it needs no access kept. (A file keeps its own: ~/.gitconfig.)
                    if isDirectory.boolValue { access.release(url.path, keepingFor: self.projects.map(\.url.path)) }
                }
                for root in roots {
                    let path = root.standardizedFileURL.path
                    if !access.covers(path) {
                        // A folder inside the repository was chosen, but the sandbox needs the repository's own.
                        guard await self.requestAccess(to: root) else { continue }
                    }
                    if let existing = self.projects.first(where: { $0.url.path == path }) {
                        // A work tree git listed, now added by hand: it stays whatever happens to the list.
                        existing.isDerived = false
                        self.unlockGrantedProjects()
                        landed = landed ?? existing
                        continue
                    }
                    let project = Project(url: root)
                    self.install(project)
                    project.refresh()
                    landed = landed ?? project
                }
            }
            // A work tree just added goes under its repository now, not at that one's next look.
            for project in self.projects where project.worktreeOf == nil { self.syncWorktrees(of: project, force: true) }
            if let landed {
                self.select(landed)
            } else if rejected > 0 {
                if let refusal {
                    self.showRefusal(refusal)
                } else if access.isNeeded {
                    // The sandbox hides the folders above the one chosen, so a folder inside a repository looks like none.
                    self.showToast(L("No Git repository found there · choose the repository's own folder",
                                     "这里没有找到 Git 仓库 · 请选择仓库本身所在的文件夹"))
                } else {
                    self.showToast(L("No Git repository found there", "这里没有找到 Git 仓库"))
                }
            }
            self.persistProjects()
        }
    }

    func openExternalTargets(_ targets: [ExternalOpenTarget], fromURLScheme: Bool = false) {
        Task { @MainActor in
            await self.openExternalTargetsAsync(targets, fromURLScheme: fromURLScheme)
        }
    }

    /// Opens file/diff targets clicked inside Agent Chat markdown without dismissing the workspace pane or installing unrelated repos.
    func openTargetsFromAgentChat(_ targets: [ExternalOpenTarget], repoRootHint: String? = nil) {
        Task { @MainActor in
            await self.openExternalTargetsAsync(targets, fromAgentChat: true, repoRootHint: repoRootHint)
        }
    }

    /// Resolves `url` against open projects, prioritizing an optional project/root hint and then deepest root path.
    /// Precomputes each project's canonical path once to avoid `O(N log N)` filesystem calls during sorting.
    private func findOpenProjectContaining(
        url: URL,
        preferredProjectID: UUID? = nil,
        hintedRoot: URL? = nil,
        repoRootHint: String? = nil
    ) -> (Project, String)? {
        let canonicalProjects = projects.map { (project: $0, canonicalPath: LSPURI.canonicalFileURL($0.url).path) }
        var ordered = canonicalProjects.sorted { $0.canonicalPath.count > $1.canonicalPath.count }.map(\.project)

        var preferred: Project?
        if let preferredProjectID {
            preferred = project(preferredProjectID)
        }
        if preferred == nil, let hintedRoot {
            let hintedPath = LSPURI.canonicalFileURL(hintedRoot).path
            preferred = canonicalProjects.first(where: { $0.canonicalPath == hintedPath })?.project
        }
        if preferred == nil, let repoRootHint, !repoRootHint.isEmpty {
            let hintedPath = LSPURI.canonicalFileURL(URL(fileURLWithPath: repoRootHint, isDirectory: true)).path
            preferred = canonicalProjects.first(where: { $0.canonicalPath == hintedPath })?.project
        }
        if let preferred {
            ordered.removeAll { $0.id == preferred.id }
            ordered.insert(preferred, at: 0)
        }

        for candidate in ordered {
            if let rel = LSPTargetResolver.relativePath(of: url, inside: candidate.url) {
                return (candidate, rel)
            }
        }
        return nil
    }

    /// Opens a verified local file target clicked inside an integrated terminal directly at its line and column.
    func openFileFromTerminal(_ target: ExternalOpenTarget, projectID: UUID) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.fileURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return
        }

        externalOpenRequestGeneration &+= 1

        if popup != nil, popup != .dialog {
            dismissPopup(restoreFocus: false)
        }

        if let (candidate, relativePath) = findOpenProjectContaining(
            url: target.fileURL,
            preferredProjectID: projectID
        ) {
            if candidate.isDormant {
                candidate.isDormant = false
                candidate.startWatching()
            }
            openFile(
                in: candidate,
                path: relativePath,
                line: target.line,
                endLine: target.endLine,
                column: target.column,
                preserveChangesSelectionIfUnchanged: true
            )
            viewer.focusCanvas()
            return
        }

        // Outside open repositories (e.g. Go stdlib or system scripts): open read-only without adding a project.
        showViewerFromReplaceAgentIfNeeded()
        openExternalFile(
            fileURL: target.fileURL,
            repoRoot: nil,
            workspaceRoot: project(projectID)?.url,
            displayPath: LSPTargetResolver.displayPath(for: target.fileURL, containingRepo: nil),
            line: target.line,
            endLine: target.endLine,
            column: target.column
        )
    }

    func openExternalTargetsAsync(
        _ targets: [ExternalOpenTarget],
        fromAgentChat: Bool = false,
        fromURLScheme: Bool = false,
        repoRootHint: String? = nil
    ) async {
        externalOpenRequestGeneration &+= 1
        let requestGeneration = externalOpenRequestGeneration

        let access = FolderAccess.shared
        let fileManager = FileManager.default
        if !fromAgentChat && !fromURLScheme {
            for target in targets where fileManager.fileExists(atPath: target.fileURL.path) {
                access.remember(target.fileURL)
            }
        }

        var landedDirectoryProject: Project?
        var pendingSchemeDirectory: ExternalOpenTarget?
        var landedFile: (project: Project, relativePath: String, line: Int?, endLine: Int?, column: Int?, mode: OpenTargetMode)?
        var landedExternalFile: (fileURL: URL, repoRoot: URL?, workspaceRoot: URL?, line: Int?, endLine: Int?, column: Int?)?
        var touchedProjects = false
        var rejected = 0
        var refusal: Git.Refusal?
        var missingFileName: String?

        func findProject(matching root: URL) -> Project? {
            let targetPath = LSPURI.canonicalFileURL(root).path
            return self.projects.first { LSPURI.canonicalFileURL($0.url).path == targetPath }
        }

        func findOpenProjectContaining(url: URL, hintedRoot: URL?) -> (Project, String)? {
            self.findOpenProjectContaining(url: url, hintedRoot: hintedRoot, repoRootHint: repoRootHint)
        }

        func installProjectOrWorktree(at root: URL) async -> Project {
            if let existing = findProject(matching: root) {
                if existing.worktreeOf == nil {
                    existing.isDerived = false
                }
                self.unlockGrantedProjects()
                return existing
            }
            let created = Project(url: root)
            if let mainRoot = await Git.mainWorktreeRoot(for: root),
               let mainProject = findProject(matching: mainRoot),
               mainProject.id != created.id {
                created.worktreeOf = mainProject.id
                created.isDerived = true
            }
            self.install(created)
            return created
        }

        for target in targets {
            guard requestGeneration == externalOpenRequestGeneration else { return }
            let effectiveHintRoot = target.rootURL ?? repoRootHint.map { URL(fileURLWithPath: $0, isDirectory: true) }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: target.fileURL.path, isDirectory: &isDirectory) else {
                // Support `diffcode://` magic links pointing to files deleted inside an open repository.
                if let (candidate, relPath) = findOpenProjectContaining(url: target.fileURL, hintedRoot: effectiveHintRoot) {
                    landedFile = (candidate, relPath, target.line, target.endLine, target.column, target.mode)
                } else {
                    missingFileName = missingFileName ?? target.fileURL.lastPathComponent
                }
                continue
            }

            if isDirectory.boolValue {
                if fromAgentChat {
                    if let existing = findProject(matching: target.fileURL) {
                        landedDirectoryProject = landedDirectoryProject ?? existing
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting([target.fileURL])
                    }
                    continue
                }
                if fromURLScheme {
                    if let existing = findProject(matching: target.fileURL) {
                        landedDirectoryProject = landedDirectoryProject ?? existing
                    } else {
                        // Never silently register an unknown directory or run `git` against it from an external URL scheme.
                        pendingSchemeDirectory = pendingSchemeDirectory ?? target
                    }
                    continue
                }
                let roots = await Git.repositories(for: target.fileURL)
                guard requestGeneration == externalOpenRequestGeneration else { return }
                if roots.isEmpty {
                    rejected += 1
                    if refusal == nil {
                        refusal = await Git.refusal(at: target.fileURL)
                        guard requestGeneration == externalOpenRequestGeneration else { return }
                    }
                    access.release(target.fileURL.path, keepingFor: self.projects.map(\.url.path))
                }
                for root in roots {
                    let path = root.standardizedFileURL.path
                    if !access.covers(path) {
                        guard await self.requestAccess(to: root) else { continue }
                        guard requestGeneration == externalOpenRequestGeneration else { return }
                    }
                    if let existing = findProject(matching: root) {
                        if existing.worktreeOf == nil {
                            existing.isDerived = false
                        }
                        self.unlockGrantedProjects()
                        touchedProjects = true
                        landedDirectoryProject = landedDirectoryProject ?? existing
                        continue
                    }
                    let project = await installProjectOrWorktree(at: root)
                    guard requestGeneration == externalOpenRequestGeneration else { return }
                    project.refresh()
                    touchedProjects = true
                    landedDirectoryProject = landedDirectoryProject ?? project
                }
                continue
            }

            if fromAgentChat {
                if let (project, relPath) = findOpenProjectContaining(url: target.fileURL, hintedRoot: effectiveHintRoot) {
                    landedFile = (project, relPath, target.line, target.endLine, target.column, target.mode)
                } else {
                    let repoRoot = await Git.repositoryRoot(for: target.fileURL.deletingLastPathComponent())
                    guard requestGeneration == externalOpenRequestGeneration else { return }
                    landedExternalFile = (target.fileURL, repoRoot, effectiveHintRoot, target.line, target.endLine, target.column)
                }
                continue
            }

            if fromURLScheme {
                if let (project, relPath) = findOpenProjectContaining(url: target.fileURL, hintedRoot: effectiveHintRoot) {
                    landedFile = (project, relPath, target.line, target.endLine, target.column, target.mode)
                } else {
                    // For unregistered repositories opened via `diffcode://`, open read-only without installing the repo or invoking git.
                    let workspaceRoot = effectiveHintRoot.flatMap { findProject(matching: $0)?.url }
                    landedExternalFile = (target.fileURL, nil, workspaceRoot, target.line, target.endLine, target.column)
                }
                continue
            }

            let parentDirectory = target.fileURL.deletingLastPathComponent()
            if let root = await Git.repositoryRoot(for: parentDirectory) {
                guard requestGeneration == externalOpenRequestGeneration else { return }
                if let hintedRoot = target.rootURL,
                   LSPTargetResolver.relativePath(of: target.fileURL, inside: hintedRoot) == nil {
                    // External dependency opened from another workspace (e.g. go.work sibling): keep that workspace active
                    // unless the target's own repository is already explicitly open.
                    let workspaceProject = findProject(matching: hintedRoot)
                    if let workspaceProject {
                        switchSelectedProjectForNavigation(to: workspaceProject, showViewer: true)
                        landedExternalFile = (target.fileURL, root, workspaceProject.url, target.line, target.endLine, target.column)
                        continue
                    }
                }
                let rootPath = root.standardizedFileURL.path
                if !access.covers(rootPath) {
                    guard await self.requestAccess(to: root) else { continue }
                    guard requestGeneration == externalOpenRequestGeneration else { return }
                }
                let project = await installProjectOrWorktree(at: root)
                guard requestGeneration == externalOpenRequestGeneration else { return }
                touchedProjects = true

                if let relPath = LSPTargetResolver.relativePath(of: target.fileURL, inside: project.url) {
                    landedFile = (project, relPath, target.line, target.endLine, target.column, target.mode)
                } else {
                    landedExternalFile = (target.fileURL, root, nil, target.line, target.endLine, target.column)
                }
            } else {
                guard requestGeneration == externalOpenRequestGeneration else { return }
                landedExternalFile = (target.fileURL, nil, target.rootURL, target.line, target.endLine, target.column)
            }
        }

        guard requestGeneration == externalOpenRequestGeneration else { return }

        if touchedProjects {
            for project in self.projects where project.worktreeOf == nil {
                self.syncWorktrees(of: project, force: true)
            }
        }

        if !fromAgentChat,
           (landedFile != nil || landedExternalFile != nil || landedDirectoryProject != nil),
           popup != nil, popup != .dialog {
            dismissPopup(restoreFocus: false)
        }

        if let file = landedFile {
            if let index = projects.firstIndex(where: { $0.id == file.project.id }) {
                let folded = ProjectTree.ancestors(of: index, parents: projectParents).map { projects[$0].url.path }
                if !collapsedProjects.isDisjoint(with: folded) { collapsedProjects.subtract(folded) }
            }
            if file.project.isDormant {
                file.project.isDormant = false
                file.project.startWatching()
            }
            await file.project.refreshAndWait()
            guard requestGeneration == externalOpenRequestGeneration else { return }
            let fileExistsOnDisk = fileManager.fileExists(atPath: file.project.url.appendingPathComponent(file.relativePath).path)

            switch file.mode {
            case .file:
                if fileExistsOnDisk {
                    openFile(in: file.project, path: file.relativePath, line: file.line, endLine: file.endLine, column: file.column)
                    viewer.focusCanvas()
                } else {
                    showToast(L("Path not found: \(file.relativePath)", "路径不存在：\(file.relativePath)"))
                }

            case .diff:
                if let turnChanges = file.project.turnChanges,
                   let turnFile = turnChanges.turnFile(forPath: file.relativePath) {
                    switchSelectedProjectForNavigation(to: file.project, showViewer: true)
                    exitExternalFileMode()
                    pendingGroupHunkFocus = nil
                    file.project.browsedPath = nil
                    if file.project.tab != .changes { file.project.tab = .changes }
                    for id in ChangeTree.ancestors(of: file.relativePath, in: file.project.turnChangesCollapsed) {
                        file.project.turnChangesCollapsed.remove(id)
                    }
                    file.project.turnChangesSelectedID = ChangeRow.fileID(file.relativePath)
                    showTurnChangedFile(turnFile, in: file.project, line: file.line, endLine: file.endLine, column: file.column)
                    noteRecent(file.project, file.relativePath)
                    follow(file.relativePath, in: file.project)
                    viewer.focusCanvas()
                } else if let comparison = file.project.comparison,
                   let compared = file.project.comparedChange(file.relativePath) {
                    switchSelectedProjectForNavigation(to: file.project, showViewer: true)
                    exitExternalFileMode()
                    pendingGroupHunkFocus = nil
                    file.project.browsedPath = nil
                    for id in ChangeTree.ancestors(of: file.relativePath, in: file.project.compareCollapsed) {
                        file.project.compareCollapsed.remove(id)
                    }
                    file.project.compareSelectedID = ChangeRow.fileID(file.relativePath)
                    showCompared(compared, with: comparison, in: file.project, line: file.line, endLine: file.endLine, column: file.column)
                    noteRecent(file.project, file.relativePath)
                    follow(file.relativePath, in: file.project)
                    viewer.focusCanvas()
                } else if let change = file.project.change(forPath: file.relativePath) {
                    showChangeDiff(change, in: file.project, line: file.line, endLine: file.endLine, column: file.column)
                } else if fileExistsOnDisk {
                    openFile(in: file.project, path: file.relativePath, line: file.line, endLine: file.endLine, column: file.column)
                    viewer.focusCanvas()
                    showToast(L("No uncommitted diff; opened plain file", "暂无未提交差异，已打开原文件"))
                } else {
                    showToast(L("Path not found: \(file.relativePath)", "路径不存在：\(file.relativePath)"))
                }

            case .auto:
                if file.project.tab == .groups,
                   let session = file.project.activeAIGroupSession,
                   let targetGroup = (session.activeGroup.flatMap { grp in
                       grp.files.contains(where: { $0.path == file.relativePath }) ? grp : nil
                   }) ?? session.result.groups.first(where: { grp in
                       grp.files.contains(where: { $0.path == file.relativePath })
                   }),
                   let rawRequest = file.project.diffRequest(
                       for: file.relativePath,
                       in: session,
                       ignoreWhitespace: settings.ignoreWhitespace
                   ) {
                    switchSelectedProjectForNavigation(to: file.project, showViewer: true)
                    exitExternalFileMode()
                    pendingGroupHunkFocus = nil
                    file.project.browsedPath = nil
                    let groupFile = targetGroup.files.first(where: { $0.path == file.relativePath })
                    let targetHunk = (session.selectedGroupID == targetGroup.id && session.selectedGroupFilePath == file.relativePath)
                        ? (session.selectedGroupHunkIndex ?? groupFile?.hunkIndices.first ?? 0)
                        : (groupFile?.hunkIndices.first ?? 0)
                    if session.selectedGroupID != targetGroup.id
                        || session.selectedGroupFilePath != file.relativePath
                        || session.selectedGroupHunkIndex != targetHunk {
                        file.project.mutateAIGroupSession(id: session.id) { s in
                            s.selectedGroupID = targetGroup.id
                            s.selectedGroupFilePath = file.relativePath
                            s.selectedGroupHunkIndex = targetHunk
                        }
                        schedulePersistAIGroups(for: file.project)
                    }
                    for id in ChangeTree.ancestors(of: file.relativePath, in: file.project.groupCollapsed) {
                        file.project.groupCollapsed.remove(id)
                    }
                    file.project.selectedGroupRowID = ChangeRow.fileID(file.relativePath)
                    let request = resolvedRequest(rawRequest)
                    viewer.setBaseStamp(session.baseStamp(projectHeadOID: file.project.status.headOID))
                    syncGroupHunkFilter(file.project.highlightedGroupHunks(for: file.relativePath), for: request)
                    viewer.open(request, line: file.line, endLine: file.endLine, column: file.column, preserveScroll: false)
                    noteRecent(file.project, file.relativePath)
                    follow(file.relativePath, in: file.project)
                    viewer.focusCanvas()
                } else if file.project.tab == .changes,
                          let turnChanges = file.project.turnChanges,
                          let turnFile = turnChanges.turnFile(forPath: file.relativePath) {
                    switchSelectedProjectForNavigation(to: file.project, showViewer: true)
                    exitExternalFileMode()
                    pendingGroupHunkFocus = nil
                    file.project.browsedPath = nil
                    for id in ChangeTree.ancestors(of: file.relativePath, in: file.project.turnChangesCollapsed) {
                        file.project.turnChangesCollapsed.remove(id)
                    }
                    file.project.turnChangesSelectedID = ChangeRow.fileID(file.relativePath)
                    showTurnChangedFile(turnFile, in: file.project, line: file.line, endLine: file.endLine, column: file.column)
                    noteRecent(file.project, file.relativePath)
                    follow(file.relativePath, in: file.project)
                    viewer.focusCanvas()
                } else if file.project.tab == .changes,
                          let comparison = file.project.comparison,
                          let compared = file.project.comparedChange(file.relativePath) {
                    switchSelectedProjectForNavigation(to: file.project, showViewer: true)
                    exitExternalFileMode()
                    pendingGroupHunkFocus = nil
                    file.project.browsedPath = nil
                    for id in ChangeTree.ancestors(of: file.relativePath, in: file.project.compareCollapsed) {
                        file.project.compareCollapsed.remove(id)
                    }
                    file.project.compareSelectedID = ChangeRow.fileID(file.relativePath)
                    showCompared(compared, with: comparison, in: file.project, line: file.line, endLine: file.endLine, column: file.column)
                    noteRecent(file.project, file.relativePath)
                    follow(file.relativePath, in: file.project)
                    viewer.focusCanvas()
                } else if let change = file.project.change(forPath: file.relativePath) {
                    showChangeDiff(change, in: file.project, line: file.line, endLine: file.endLine, column: file.column)
                } else if fileExistsOnDisk {
                    openFile(in: file.project, path: file.relativePath, line: file.line, endLine: file.endLine, column: file.column)
                    viewer.focusCanvas()
                } else {
                    showToast(L("Path not found: \(file.relativePath)", "路径不存在：\(file.relativePath)"))
                }
            }
            updateDormancy()
        } else if let ext = landedExternalFile {
            showViewerFromReplaceAgentIfNeeded()
            openExternalFile(
                fileURL: ext.fileURL,
                repoRoot: ext.repoRoot,
                workspaceRoot: ext.workspaceRoot,
                displayPath: LSPTargetResolver.displayPath(for: ext.fileURL, containingRepo: ext.repoRoot),
                line: ext.line,
                endLine: ext.endLine,
                column: ext.column
            )
        } else if let project = landedDirectoryProject {
            select(project)
        } else if let untrustedDir = pendingSchemeDirectory {
            let folderPath = untrustedDir.fileURL.standardizedFileURL.path
            ask(DialogRequest(
                style: .caution,
                symbol: "folder.badge.questionmark",
                title: L("Open folder from external link?", "是否从外部链接打开该文件夹？"),
                message: L(
                    "An external link requested adding this unregistered directory as a project and inspecting its Git repository.",
                    "外部链接请求将这个未注册目录添加为项目并检查其 Git 仓库。"
                ),
                items: [DialogRequest.Item(title: untrustedDir.fileURL.lastPathComponent, detail: folderPath, symbol: "folder")],
                confirmTitle: L("Open Folder", "打开文件夹"),
                onConfirm: { [weak self] in
                    self?.openExternalTargets([untrustedDir], fromURLScheme: false)
                }
            ))
        } else if rejected > 0 {
            if let refusal {
                self.showRefusal(refusal)
            } else if access.isNeeded {
                self.showToast(L("No Git repository found there · choose the repository's own folder",
                                 "这里没有找到 Git 仓库 · 请选择仓库本身所在的文件夹"))
            } else {
                self.showToast(L("No Git repository found there", "这里没有找到 Git 仓库"))
            }
        } else if let missing = missingFileName {
            showToast(L("Path not found: \(missing)", "路径不存在：\(missing)"))
        }

        if touchedProjects {
            self.persistProjects()
        }
    }

    /// Git's reason for not opening a folder, in place of "No Git repository found there".
    private func showRefusal(_ refusal: Git.Refusal) {
        let copy = { [weak self] (text: String) in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self?.showToast(L("Copied", "已复制"))
        }
        if let command = refusal.trustCommand {
            showToast(L("Git won't open this repository: it belongs to another user", "Git 拒绝打开这个仓库：它属于另一个用户"),
                      action: ToastAction(title: L("Copy the command that trusts it", "复制信任它的命令")) { copy(command) })
        } else {
            showToast(L("Git can't open this folder: \(refusal.message)", "Git 无法打开这个文件夹：\(refusal.message)"),
                      action: ToastAction(title: L("Copy", "复制")) { copy(refusal.message) })
        }
    }

    /// The sidebar's Refresh: the project's changes, and the repositories that appeared inside it since it was
    /// added, put right below it. Only this one looks for repositories; the other refreshes stay as light as they were.
    func refreshAndDiscover(_ project: Project) {
        project.refresh()
        if project.gitDirectory != nil { syncWorktrees(of: project, force: true) }
        Task { @MainActor in
            let found = await Git.repositories(for: project.url)
            guard self.projects.contains(where: { $0.id == project.id }) else { return }
            var added = 0
            for root in found {
                let path = root.standardizedFileURL.path
                guard !self.projects.contains(where: { $0.url.path == path }) else { continue }
                let inner = Project(url: root)
                self.install(inner)
                // Below the project and the repositories of its already listed.
                let below = project.url.path + "/"
                if let last = self.projects.dropLast().lastIndex(where: { $0.id == project.id || $0.url.path.hasPrefix(below) }) {
                    self.projects.move(fromOffsets: IndexSet(integer: self.projects.count - 1), toOffset: last + 1)
                }
                inner.refresh()
                added += 1
            }
            guard added > 0 else { return }
            self.persistProjects()
            self.showToast(added == 1 ? L("Added 1 repository found inside", "已添加新发现的 1 个子仓库")
                                      : L("Added \(added) repositories found inside", "已添加新发现的 \(added) 个子仓库"))
        }
    }

    /// Presents a safe confirmation dialog before removing `project` when it has associated AI threads,
    /// drafts, scheduled tasks, or review reports; otherwise removes the project immediately.
    func requestRemoveProject(_ project: Project) {
        let projectID = project.id
        guard projects.contains(where: { $0.id == projectID }),
              pendingRemoveProjectIDs.insert(projectID).inserted else { return }

        let targets = collectProjectsToRemove(startingFrom: project)
        let targetIDs = Set(targets.map(\.id))
        let survivingCanonicalPaths = Set(
            projects
                .filter { !targetIDs.contains($0.id) }
                .map { Self.canonicalWorktreeKey(for: $0.url.path) }
        )
        let targetCanonicalPaths = Set(targets.map { Self.canonicalWorktreeKey(for: $0.url.path) })
        let effectiveTargetCanonicalPaths = targetCanonicalPaths.subtracting(survivingCanonicalPaths)

        guard !effectiveTargetCanonicalPaths.isEmpty else {
            pendingRemoveProjectIDs.remove(projectID)
            remove(project)
            return
        }

        var seenEffectivePaths = Set<String>()
        var effectiveTargetURLs: [URL] = []
        for item in targets {
            let key = Self.canonicalWorktreeKey(for: item.url.path)
            if effectiveTargetCanonicalPaths.contains(key), seenEffectivePaths.insert(key).inserted {
                effectiveTargetURLs.append(item.url)
            }
        }

        func matchesEffectiveTarget(worktreePath: String?, repoRootPath: String?) -> Bool {
            if let wt = worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines), !wt.isEmpty {
                let wtKey = Self.canonicalWorktreeKey(for: wt)
                if effectiveTargetCanonicalPaths.contains(wtKey) {
                    return true
                }
                if survivingCanonicalPaths.contains(wtKey) {
                    return false
                }
                if let repo = repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !repo.isEmpty,
                   effectiveTargetCanonicalPaths.contains(Self.canonicalWorktreeKey(for: repo)) {
                    return !FileManager.default.fileExists(atPath: wtKey)
                }
                return false
            }
            if let repo = repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !repo.isEmpty {
                return effectiveTargetCanonicalPaths.contains(Self.canonicalWorktreeKey(for: repo))
            }
            return false
        }

        let urlsForReports = effectiveTargetURLs
        Task { @MainActor [weak self] in
            defer { self?.pendingRemoveProjectIDs.remove(projectID) }
            guard let self else { return }

            async let reviewCountTask = Task.detached(priority: .utility) {
                urlsForReports.reduce(0) { $0 + AICodeReviewer.reportCount(for: $1) }
            }.value
            async let schedulesTask = SchedulerService.shared.listTasks()

            var matchingRootThreadIDs: [UUID] = []
            if let coordinator = self.agentServices {
                let entries = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
                for entry in entries where entry.origin != .subagent && entry.origin != .sideChat {
                    if matchesEffectiveTarget(worktreePath: entry.worktreePath, repoRootPath: entry.repoRootPath) {
                        matchingRootThreadIDs.append(entry.id)
                    }
                }
            }

            let reviewCount = await reviewCountTask
            let allSchedules = await schedulesTask

            guard self.projects.contains(where: { $0.id == projectID }) else { return }

            let matchingSchedules = allSchedules.filter { task in
                guard let repoPath = task.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !repoPath.isEmpty else {
                    return false
                }
                return effectiveTargetCanonicalPaths.contains(Self.canonicalWorktreeKey(for: repoPath))
            }

            var matchingDraftIDs: [UUID] = []
            var seenDraftIDs = Set<UUID>()
            for draft in self.agentWorkspace.draftThreads {
                if matchesEffectiveTarget(worktreePath: draft.worktreePath, repoRootPath: draft.repoRootPath),
                   seenDraftIDs.insert(draft.id).inserted {
                    matchingDraftIDs.append(draft.id)
                }
            }
            if let pending = self.agentWorkspace.pendingDraft,
               matchesEffectiveTarget(worktreePath: pending.worktreePath, repoRootPath: pending.repoRootPath),
               seenDraftIDs.insert(pending.id).inserted {
                matchingDraftIDs.append(pending.id)
            }

            let totalAssociated = matchingRootThreadIDs.count + matchingDraftIDs.count + matchingSchedules.count + reviewCount
            guard totalAssociated > 0 else {
                self.remove(project)
                return
            }

            var summaryParts: [String] = []
            if !matchingRootThreadIDs.isEmpty {
                summaryParts.append(L(
                    "\(matchingRootThreadIDs.count) AI thread(s)",
                    "\(matchingRootThreadIDs.count) 条 AI 会话"
                ))
            }
            if !matchingDraftIDs.isEmpty {
                summaryParts.append(L(
                    "\(matchingDraftIDs.count) draft(s)",
                    "\(matchingDraftIDs.count) 个草稿"
                ))
            }
            if !matchingSchedules.isEmpty {
                summaryParts.append(L(
                    "\(matchingSchedules.count) scheduled task(s)",
                    "\(matchingSchedules.count) 个定时任务"
                ))
            }
            if reviewCount > 0 {
                summaryParts.append(L(
                    "\(reviewCount) review report(s)",
                    "\(reviewCount) 份审查报告"
                ))
            }
            let summary = summaryParts.joined(separator: L(", ", "、"))

            var request = DialogRequest(
                style: .caution,
                symbol: "folder.badge.minus",
                title: L("Remove “\(project.name)” from DiffCode?", "从 DiffCode 中移除“\(project.name)”？"),
                message: L(
                    "Removing this project only removes it from the sidebar. Your repository files on disk will not be touched.",
                    "移除项目只会将它从侧边栏移出，不会删除你磁盘上的代码仓库文件。"
                ),
                confirmTitle: L("Remove Project", "移除项目")
            )
            request.option = DialogRequest.Option(
                title: L(
                    "Also delete associated DiffCode data (\(summary))",
                    "同时清理关联的 DiffCode 数据（\(summary)）"
                ),
                isOn: false
            )
            request.onAnswer = { [weak self] answer in
                guard let self else { return }
                self.remove(project)
                if answer.option {
                    self.cleanupAssociatedAgentData(
                        threadIDs: matchingRootThreadIDs,
                        draftIDs: matchingDraftIDs,
                        scheduleIDs: matchingSchedules.map(\.id),
                        repoURLs: urlsForReports
                    )
                }
            }
            self.ask(request)
        }
    }

    private func collectProjectsToRemove(startingFrom project: Project) -> [Project] {
        var toRemove: [Project] = []
        var targetIDs: Set<UUID> = []
        var queue: [Project] = [project]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard targetIDs.insert(current.id).inserted else { continue }
            toRemove.append(current)
            for worktree in projects where worktree.worktreeOf == current.id {
                if worktree.isDerived {
                    queue.append(worktree)
                }
            }
        }
        return toRemove
    }

    /// Manually cleans safe, non-essential caches and orphaned temporary files without touching any active
    /// projects, folder permissions, active threads, drafts, or user configurations.
    func cleanStorageCaches() {
        guard !isCleaningStorageCaches else { return }
        isCleaningStorageCaches = true

        Task { @MainActor [weak self] in
            defer { self?.isCleaningStorageCaches = false }
            guard let self else { return }

            let orphanIcons = self.settings.pruneOrphanProjectIconFiles()

            var activeCustomProviderHosts = Set<String>()
            let providerConfigs: [ProviderInstanceConfig]
            if AppEnvironment.isAppStore {
                providerConfigs = self.agentWorkspace.providerInstances
            } else {
                let loaded = await ProviderRegistry.shared.loadConfigs()
                providerConfigs = loaded.isEmpty ? self.agentWorkspace.providerInstances : loaded
            }
            for instance in providerConfigs where instance.isCustomEndpointInstance {
                if let host = ProviderIconService.canonicalHost(for: instance.resolvedFaviconSourceURL) {
                    activeCustomProviderHosts.insert(host)
                }
            }

            let favicons = await ProviderIconService.shared.clearDiskFaviconCache(keepingHosts: activeCustomProviderHosts)
            let clearedLog = await ConnectDiagLog.clearLogAndReportRemoved()

            var totalCleaned = orphanIcons + favicons + (clearedLog ? 1 : 0)
            if let coordinator = self.agentServices {
                let stats = await self.runSafeMaintenanceCleanupPass(coordinator: coordinator)
                totalCleaned += stats.orphanAttachments
                    + stats.settledThreads
                    + stats.expiredCheckpoints
                    + stats.orphanScratchDirs
                    + stats.orphanTempItems
            } else {
                let tempRemoved = await Task.detached(priority: .utility) {
                    DiffLoader.cleanupOrphanedTempItems()
                }.value
                totalCleaned += tempRemoved
            }
            if totalCleaned > 0 {
                self.showToast(L(
                    "Cleaned \(totalCleaned) cached/temporary item(s)",
                    "已清理 \(totalCleaned) 项缓存与临时文件"
                ))
            } else {
                self.showToast(L(
                    "Storage caches are already clean",
                    "缓存和临时文件已经很干净，无需清理"
                ))
            }
        }
    }

    /// Prompts for confirmation before clearing all saved AI code review Markdown reports.
    func confirmClearAIReviewReports(reopenSettingsOnDismiss: Bool = false) {
        var request = DialogRequest(
            style: .destructive,
            symbol: "trash",
            title: L("Clear all saved AI code review reports?", "清空所有已保存的 AI 代码审查报告？"),
            message: L(
                "This deletes saved Markdown review reports stored in DiffCode's application data folder. Your repository files and AI conversation threads are not affected.",
                "这会删除应用数据目录中保存的所有 Markdown 代码审查报告，不会影响你的代码仓库和 AI 会话记录。"
            ),
            confirmTitle: L("Clear Reports", "清空报告")
        )
        if reopenSettingsOnDismiss {
            request.onCancel = { [weak self] in
                guard let self, self.popup == nil else { return }
                self.popup = .settings
            }
        }
        request.onConfirm = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                let removed = await Task.detached(priority: .utility) {
                    AICodeReviewer.clearAllReports()
                }.value
                guard let self else { return }
                if reopenSettingsOnDismiss, self.popup == nil {
                    self.popup = .settings
                }
                if removed > 0 {
                    self.showToast(L("Cleared saved AI review reports", "已清空保存的 AI 审查报告"))
                } else {
                    self.showToast(L("No saved AI review reports to clear", "当前没有已保存的 AI 审查报告"))
                }
            }
        }
        ask(request)
    }

    func cleanupAssociatedAgentData(
        threadIDs: [UUID],
        draftIDs: [UUID],
        scheduleIDs: [UUID],
        repoURLs: [URL]
    ) {
        for draftID in draftIDs {
            agentWorkspace.discardDraft(draftID)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !repoURLs.isEmpty {
                await Task.detached(priority: .utility) {
                    for url in repoURLs {
                        AICodeReviewer.deleteReportsDirectory(for: url)
                    }
                }.value
            }
            if let coordinator = self.agentServices {
                for threadID in threadIDs {
                    _ = try? await coordinator.orchestration.execute(.deleteThread(threadID: threadID))
                }
            }
            for scheduleID in scheduleIDs {
                _ = await SchedulerService.shared.delete(id: scheduleID)
            }
            if !scheduleIDs.isEmpty {
                self.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
            }
            self.syncAgentWorkspaceContext()
        }
    }

    /// Builds a canonical + raw-standardized path key set for matching a worktree before or after disk deletion.
    static func worktreeMatchKeys(for url: URL, preResolvedURL: URL? = nil) -> Set<String> {
        var keys: Set<String> = [
            url.standardizedFileURL.path,
            canonicalWorktreeKey(for: url.path)
        ]
        if let preResolvedURL {
            keys.insert(preResolvedURL.standardizedFileURL.path)
            keys.insert(preResolvedURL.path)
        }
        return keys
    }

    /// Matches a worktree path against `matchKeys` using both standardized and canonicalized spellings
    /// so symlinked worktrees still match after their directory has been removed from disk.
    nonisolated static func worktreePath(_ rawPath: String?, matches matchKeys: Set<String>) -> Bool {
        guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        if matchKeys.contains(standardized) || matchKeys.contains(trimmed) {
            return true
        }
        return matchKeys.contains(canonicalWorktreeKey(for: trimmed))
    }

    /// Stops any running agent turns targeting a worktree matched by `matchKeys` without deleting thread history.
    func stopRunningAgentThreadsForWorktree(matchKeys: Set<String>) async {
        guard !matchKeys.isEmpty, let coordinator = agentServices else { return }
        let entries = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
        for entry in entries where entry.isRunning {
            if Self.worktreePath(entry.worktreePath, matches: matchKeys) {
                _ = try? await coordinator.orchestration.execute(.stopThread(threadID: entry.id))
            }
        }
    }

    /// Discards dead drafts (`draftThreads` and `pendingDraft`) targeting a removed worktree,
    /// cleans up ephemeral read-only context threads (`.review` / `.grouping`) and review reports
    /// belonging strictly to that worktree, and optionally stops any running agent turns pointing to it.
    func cleanupAgentStateForDeletedWorktree(
        matchKeys: Set<String>,
        stopRunningThreads: Bool = true,
        reportURLs: [URL] = []
    ) {
        guard !matchKeys.isEmpty else { return }
        var deadDraftIDs: [UUID] = []
        var seen = Set<UUID>()
        for draft in agentWorkspace.draftThreads {
            if Self.worktreePath(draft.worktreePath, matches: matchKeys), seen.insert(draft.id).inserted {
                deadDraftIDs.append(draft.id)
            }
        }
        if let pending = agentWorkspace.pendingDraft,
           Self.worktreePath(pending.worktreePath, matches: matchKeys),
           seen.insert(pending.id).inserted {
            deadDraftIDs.append(pending.id)
        }
        for draftID in deadDraftIDs {
            agentWorkspace.discardDraft(draftID)
        }

        let uniqueReportURLs: [URL] = {
            var seenPaths = Set<String>()
            var result: [URL] = []
            for url in reportURLs {
                let key = Self.canonicalWorktreeKey(for: url.path)
                if seenPaths.insert(key).inserted {
                    result.append(url)
                }
            }
            return result
        }()
        if !uniqueReportURLs.isEmpty {
            Task.detached(priority: .utility) {
                for url in uniqueReportURLs {
                    AICodeReviewer.deleteReportsDirectory(for: url)
                }
            }
        }

        if stopRunningThreads || agentServices != nil {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if stopRunningThreads {
                    await self.stopRunningAgentThreadsForWorktree(matchKeys: matchKeys)
                }
                guard let coordinator = self.agentServices else { return }
                _ = await coordinator.orchestration.deleteReadOnlyContextThreads { record in
                    record.origin.isContextArtifactOrigin
                        && Self.worktreePath(record.worktreePath, matches: matchKeys)
                }
            }
        }
    }

    func remove(_ project: Project, preResolvedPaths: [UUID: URL] = [:]) {
        // Collect the project and all derived worktrees under it in one pass so removing a parent repository
        // performs a single persistence write and preserves accurate fallback selection.
        var toRemove: [Project] = []
        var targetIDs: Set<UUID> = []
        var queue: [Project] = [project]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            guard targetIDs.insert(current.id).inserted else { continue }
            toRemove.append(current)
            for worktree in projects where worktree.worktreeOf == current.id {
                if worktree.isDerived {
                    queue.append(worktree)
                } else {
                    worktree.worktreeOf = nil
                }
            }
        }

        let removingSelection = selectedProjectID.map(targetIDs.contains) ?? false
        let fallbackOwnerID: UUID? = {
            guard let ownerID = project.worktreeOf, !targetIDs.contains(ownerID) else { return nil }
            return ownerID
        }()

        let survivingCanonicalPaths = Set(
            projects
                .filter { !targetIDs.contains($0.id) }
                .map { Self.canonicalWorktreeKey(for: $0.url.path) }
        )

        var removedOpenedWorktreeKeys: Set<String> = []
        var slashCachePathsToClear: [String] = []

        for item in toRemove {
            let resolvedURL = preResolvedPaths[item.id]
            let canonicalPath = resolvedURL?.path ?? Self.canonicalWorktreeKey(for: item.url.path)

            if mergeSession?.project.id == item.id {
                closeMergeSession(rememberDismissal: false)
            }
            terminals.removeAll(for: item)
            let pendingReviewThreadID = item.activeReviewThreadID
            let pendingReviewTurnID = item.activeReviewTurnID
            let pendingGroupingThreadID = item.activeGroupingThreadID
            let pendingGroupingTurnID = item.activeGroupingTurnID
            item.cancelPendingOperations()
            item.stopWatching()
            if let coordinator = agentServices {
                let turnsToCancel = [
                    (pendingReviewThreadID, pendingReviewTurnID),
                    (pendingGroupingThreadID, pendingGroupingTurnID)
                ].compactMap { threadID, turnID -> (UUID, UUID)? in
                    guard let threadID, let turnID else { return nil }
                    return (threadID, turnID)
                }
                if !turnsToCancel.isEmpty {
                    Task { @MainActor [weak coordinator] in
                        guard let coordinator else { return }
                        for (threadID, turnID) in turnsToCancel {
                            await coordinator.orchestration.finishExternalManagedTurn(
                                threadID: threadID,
                                turnID: turnID,
                                status: .cancelled
                            )
                        }
                    }
                }
            }
            aiGroupPersistTasks.removeValue(forKey: item.id)?.cancel()
            logPersistTasks.removeValue(forKey: item.id)?.cancel()
            // Discard in-memory undo backup directories under `$TMPDIR/dif-<pid>/undo/` owned by this project.
            var remainingUndo: [UndoItem] = []
            remainingUndo.reserveCapacity(undoStack.count)
            for undoItem in undoStack {
                if undoItem.projectID == item.id {
                    undoItem.record.discard()
                } else {
                    remainingUndo.append(undoItem)
                }
            }
            undoStack = remainingUndo

            if !survivingCanonicalPaths.contains(canonicalPath) {
                deletePersistedAIGroups(for: item, resolvedURL: resolvedURL)
                deletePersistedLogState(for: item, resolvedURL: resolvedURL)
                deletePersistedFileCache(for: item, resolvedURL: resolvedURL)
                collapsedProjects.remove(item.url.path)
                if let resolvedURL {
                    collapsedProjects.remove(resolvedURL.path)
                }
                settings.setProjectCustomIconData(nil, forRepoPath: canonicalPath)
                if item.url.path != canonicalPath {
                    settings.setProjectCustomIconData(nil, forRepoPath: item.url.path)
                }
                settings.clearAIGroupingBlacklist(for: item.url)
                if let resolvedURL, resolvedURL.path != item.url.path {
                    settings.clearAIGroupingBlacklist(for: resolvedURL)
                }
                removedOpenedWorktreeKeys.insert(canonicalPath)
                removedOpenedWorktreeKeys.insert(item.url.path)
                slashCachePathsToClear.append(canonicalPath)
                if item.url.path != canonicalPath {
                    slashCachePathsToClear.append(item.url.path)
                }
                integratedAgentVisibleByWorktree.removeValue(forKey: canonicalPath)
                integratedAgentVisibleByWorktree.removeValue(forKey: Self.canonicalWorktreeKey(for: item.url.path))
            }

            worktreeStates.removeValue(forKey: item.id)
            worktreeSyncGenerationByProjectID.removeValue(forKey: item.id)
            jumpHistoriesByProjectID.removeValue(forKey: item.id)
        }

        if !removedOpenedWorktreeKeys.isEmpty {
            let beforeCount = settings.openedAgentWorktreePaths.count
            settings.openedAgentWorktreePaths.removeAll { raw in
                removedOpenedWorktreeKeys.contains(raw)
                    || removedOpenedWorktreeKeys.contains(Self.canonicalWorktreeKey(for: raw))
            }
            if settings.openedAgentWorktreePaths.count != beforeCount {
                settings.save()
            }
        }
        if !slashCachePathsToClear.isEmpty {
            let paths = slashCachePathsToClear
            Task.detached(priority: .utility) {
                for path in paths {
                    await ProviderRegistry.shared.clearSlashCommandCache(forProjectPath: path)
                }
            }
        }

        projects.removeAll { targetIDs.contains($0.id) }
        let remainingPaths = projects.map(\.url.path)
        for item in toRemove {
            FolderAccess.shared.release(item.url.path, keepingFor: remainingPaths)
            if let resolvedURL = preResolvedPaths[item.id], resolvedURL.path != item.url.path {
                FolderAccess.shared.release(resolvedURL.path, keepingFor: remainingPaths)
            }
        }

        if removingSelection {
            reconcileLeftColumnsWindowSize {
                exitExternalFileMode()
                // A removed worktree falls back to its surviving owner repository; removing a parent repo falls back to the first surviving project.
                let owner = fallbackOwnerID.flatMap { id in projects.first { $0.id == id } }
                let nextProject = owner ?? projects.first
                noteOutgoingViewerRequestBeforeProjectSwitch(from: selectedProjectID, to: nextProject?.id)
                suppressAgentSwitchReconcile = true
                selectedProjectID = nextProject?.id
                suppressAgentSwitchReconcile = false
                if let nextProject {
                    restoreWorktreeState(for: nextProject, reconcileAgentPane: !suppressAgentReconcileOnProjectRemoval)
                    promoteSelectedProjectRecentFilesToFront()
                    updateDormancy()
                }
            }
            syncViewer()
        }
        persistProjects()
        syncAgentWorkspaceContext()
    }

    // MARK: The projects as a tree

    /// For each project, the one it sits under: the repository of a work tree, or the listed folder it is inside.
    private var projectParents: [Int?] {
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        return ProjectTree.parents(projects.map(\.url.path), owners: owners)
    }

    /// The sidebar's rows: a repository inside another one listed sits under it, a work tree under its repository.
    var projectRows: [ProjectTree.Row] {
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        return ProjectTree.rows(
            paths: projects.map(\.url.path),
            owners: owners,
            collapsed: collapsedProjects,
            collapseHidesWorktrees: false
        )
    }

    /// The projects next to this one under the same parent, in order (itself included).
    private func siblings(of project: Project) -> [Project] {
        let parents = projectParents
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return [] }
        return projects.indices.filter { parents[$0] == parents[index] }.map { projects[$0] }
    }

    func canMove(_ project: Project, by delta: Int) -> Bool {
        let siblings = siblings(of: project)
        guard let position = siblings.firstIndex(where: { $0.id == project.id }) else { return false }
        return siblings.indices.contains(position + delta)
    }

    /// Up or down among the projects at its level; those inside it follow, being shown under it wherever it is.
    func move(_ project: Project, by delta: Int) {
        let siblings = siblings(of: project)
        guard let position = siblings.firstIndex(where: { $0.id == project.id }), siblings.indices.contains(position + delta),
              let from = projects.firstIndex(where: { $0.id == project.id }) else { return }
        let other = siblings[position + delta]
        projects.remove(at: from)
        guard let to = projects.firstIndex(where: { $0.id == other.id }) else { return }
        projects.insert(project, at: delta < 0 ? to : to + 1)
        persistProjects()
        syncAgentWorkspaceContext()
    }

    /// The changes in the repositories and work trees folded away under a collapsed project, to count with its own
    /// (a work tree's as they were when it was folded: it is not watched meanwhile).
    func hiddenChanges(under project: Project) -> Int {
        guard collapsedProjects.contains(project.url.path), let index = projects.firstIndex(where: { $0.id == project.id }) else { return 0 }
        let visibleIDs = Set(projectRows.map { projects[$0.index].id })
        return ProjectTree.descendants(of: index, parents: projectParents).reduce(0) { sum, childIndex in
            let child = projects[childIndex]
            return visibleIDs.contains(child.id) ? sum : (sum + child.changes.count)
        }
    }

    func toggleCollapsed(_ project: Project) {
        let path = project.url.path
        if collapsedProjects.remove(path) == nil {
            collapsedProjects.insert(path)
            let visibleIDs = Set(projectRows.map { projects[$0.index].id })
            // Only move selection back if the selected child row was actually hidden by folding.
            if let index = projects.firstIndex(where: { $0.id == project.id }), let current = currentProject,
               !visibleIDs.contains(current.id),
               ProjectTree.descendants(of: index, parents: projectParents).contains(where: { projects[$0].id == current.id }) {
                select(project)
            }
        }
        updateDormancy()
        persistProjects()
        syncAgentWorkspaceContext()
    }

    // MARK: Linked work trees

    /// A work tree git lists is watched and asked for its status only while its row is in sight or it is selected:
    /// an agent can leave dozens behind, and each would cost a watcher and a `git status` at every change.
    func updateDormancy() {
        let visible = Set(projectRows.map { projects[$0.index].id })
        for project in projects where project.isDerived {
            let dormant = !visible.contains(project.id) && project.id != selectedProjectID
            guard dormant != project.isDormant else { continue }
            project.isDormant = dormant
            if dormant {
                project.stopWatching()
            } else {
                project.startWatching()
                project.refresh()
            }
        }
    }

    /// Looks at the repository's work trees again when the folder git keeps them in has changed (or `force`), and
    /// lists them under it: new ones appear, removed ones go. Nothing is created, removed or switched in git.
    func syncWorktrees(of main: Project, force: Bool = false) {
        guard !main.needsAccess, main.worktreeOf == nil, let gitDirectory = main.gitDirectory else { return }
        // Work trees whose folder was deleted without telling git: the folder is the truth.
        for worktree in projects where worktree.isDerived && worktree.worktreeOf == main.id
            && !FileManager.default.fileExists(atPath: worktree.url.path) {
            let preResolvedURL = URL(fileURLWithPath: Self.canonicalWorktreeKey(for: worktree.url.path))
            let matchKeys = Self.worktreeMatchKeys(for: worktree.url, preResolvedURL: preResolvedURL)
            cleanupAgentStateForDeletedWorktree(matchKeys: matchKeys, reportURLs: [worktree.url, preResolvedURL])
            remove(worktree, preResolvedPaths: [worktree.id: preResolvedURL])
        }
        let folder = gitDirectory.appendingPathComponent("worktrees")
        let stamp = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date
        if !force, let seen = main.worktreesStamp, seen == stamp { return }
        // Never had any, and has none: nothing to ask git.
        if stamp == nil, !projects.contains(where: { $0.worktreeOf == main.id }) {
            main.worktreesStamp = .some(nil)
            return
        }
        main.worktreesStamp = .some(stamp)
        let syncGen = (worktreeSyncGenerationByProjectID[main.id] ?? 0) &+ 1
        worktreeSyncGenerationByProjectID[main.id] = syncGen
        Task { @MainActor [weak self, weak main] in
            guard let self, let main else { return }
            let list = await Git.worktrees(in: main.url)
            guard self.worktreeSyncGenerationByProjectID[main.id] == syncGen else { return }
            func real(_ path: String) -> String { CanonicalPathCache.resolve(path) }
            // Only the main work tree lists the others: opened alone, a linked one stays alone.
            guard self.projects.contains(where: { $0.id == main.id }), let first = list.first,
                  real(first.path) == real(main.url.path) else { return }
            let wanted = list.dropFirst().filter { !$0.isBare && !$0.isPrunable && FileManager.default.fileExists(atPath: $0.path) }
            let wantedPaths = Set(wanted.map { real($0.path) })
            for worktree in self.projects where worktree.worktreeOf == main.id && !wantedPaths.contains(real(worktree.url.path)) {
                worktree.worktreeOf = nil
                if worktree.isDerived {
                    let preResolvedURL = URL(fileURLWithPath: real(worktree.url.path))
                    let matchKeys = Self.worktreeMatchKeys(for: worktree.url, preResolvedURL: preResolvedURL)
                    self.cleanupAgentStateForDeletedWorktree(matchKeys: matchKeys, reportURLs: [worktree.url, preResolvedURL])
                    self.remove(worktree, preResolvedPaths: [worktree.id: preResolvedURL])
                }
            }
            for entry in wanted {
                if let existing = self.projects.first(where: { real($0.url.path) == real(entry.path) }) {
                    // One the user added: shown under its repository, and still theirs.
                    if existing.id != main.id { existing.worktreeOf = main.id }
                    continue
                }
                guard FolderAccess.shared.covers(entry.path) else { continue }
                let worktree = Project(url: URL(fileURLWithPath: entry.path))
                worktree.worktreeOf = main.id
                worktree.isDerived = true
                self.install(worktree)
                // Its status once, so that a folded repository counts its changes; then asleep unless in sight.
                worktree.refresh()
                if let awaited = self.awaitedSelection, real(awaited) == real(entry.path) {
                    self.awaitedSelection = nil
                    self.selectAwaitedWorktreeOnLaunch(worktree)
                }
            }
            self.updateDormancy()
        }
    }

    /// Completes deferred startup selection of a derived worktree once `syncWorktrees` discovers it,
    /// without treating the fallback root repo -> worktree resolution as a user worktree switch.
    private func selectAwaitedWorktreeOnLaunch(_ worktree: Project) {
        if let index = projects.firstIndex(where: { $0.id == worktree.id }) {
            let folded = ProjectTree.ancestors(of: index, parents: projectParents).map { projects[$0].url.path }
            if !collapsedProjects.isDisjoint(with: folded) { collapsedProjects.subtract(folded) }
        }
        let hadSavedStateForTarget = worktreeStates[worktree.id] != nil
        let shouldPreferAgentOnLaunch = !AppEnvironment.isAppStore
            && settings.agentLayoutMode != .detachedWindow
            && (worktree.preferredAgentPaneVisible ?? (agentPaneVisible || settings.agentPaneVisible))
        if selectedProjectID != worktree.id {
            reconcileLeftColumnsWindowSize(suppressWindowResize: true) {
                exitExternalFileMode()
                if let outgoing = currentProject {
                    cancelAIGroupGeneration(for: outgoing, includeGroupCommitMessage: true)
                }
                pendingGroupHunkFocus = nil
                noteOutgoingViewerRequestBeforeProjectSwitch(from: selectedProjectID, to: worktree.id)
                suppressAgentSwitchReconcile = true
                selectedProjectID = worktree.id
                suppressAgentSwitchReconcile = false
                persistProjects()
                if !agentWorkspace.isAwaitingInitialDraftHydration && !agentWorkspace.restoredPersistedActiveSelectionOnLaunch {
                    restoreWorktreeState(for: worktree, reconcileAgentPane: true)
                    if shouldPreferAgentOnLaunch,
                       (agentWorkspace.selectedThreadID != nil || agentWorkspace.activeDraftID != nil) {
                        if !agentPaneVisible {
                            agentPaneVisible = true
                        }
                        if !settings.agentPaneVisible {
                            settings.agentPaneVisible = true
                            settings.save()
                        }
                        lastFocusedContentSurface = .agent
                        integratedAgentVisibleByWorktree[Self.canonicalWorktreeKey(for: worktree.url.path)] = true
                    }
                } else if settings.agentLayoutMode != .detachedWindow {
                    if shouldPreferAgentOnLaunch && !agentPaneVisible {
                        agentPaneVisible = true
                        settings.agentPaneVisible = true
                        settings.save()
                    }
                    if agentPaneVisible {
                        lastFocusedContentSurface = .agent
                        integratedAgentVisibleByWorktree[Self.canonicalWorktreeKey(for: worktree.url.path)] = true
                    }
                }
                if let selectedID = agentWorkspace.selectedThreadID,
                   agentPaneVisible,
                   let coordinator = agentServices {
                    ensureThreadHydrated(selectedID, includeParent: true, coordinator: coordinator)
                }
            }
        }
        promoteSelectedProjectRecentFilesToFront()
        if worktreeStates[worktree.id] == nil, let preferredMD = worktree.preferredMarkdownRendered {
            viewer.applyPreferredMarkdownRendered(preferredMD)
        }
        updateDormancy()
        worktree.refresh()
        scheduleAutoFetch(for: worktree)
        if !hadSavedStateForTarget {
            applyEmptyChangesLogDefaultIfNeeded(in: worktree)
        }
        if listVisible && worktree.tab == .files { worktree.loadTree() }
        syncViewer()
    }

    func select(_ project: Project, reconcileAgentPane: Bool = true, syncViewerImmediately: Bool = true) {
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        agentWorkspace.restoredPersistedActiveSelectionOnLaunch = false
        // Chosen from elsewhere (Quick Open, a new repository found): it must be in sight.
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            let folded = ProjectTree.ancestors(of: index, parents: projectParents).map { projects[$0].url.path }
            if !collapsedProjects.isDisjoint(with: folded) { collapsedProjects.subtract(folded) }
        }
        let hadSavedStateForTarget = worktreeStates[project.id] != nil
        if selectedProjectID != project.id {
            if reconcileAgentPane {
                replaceViewerReturnAgentSession = nil
            }
            reconcileLeftColumnsWindowSize {
                if let oldProject = currentProject {
                    captureWorktreeState(for: oldProject)
                }
                exitExternalFileMode()
                if let outgoing = currentProject {
                    cancelAIGroupGeneration(for: outgoing, includeGroupCommitMessage: true)
                }
                pendingGroupHunkFocus = nil
                noteOutgoingViewerRequestBeforeProjectSwitch(from: selectedProjectID, to: project.id)
                suppressAgentSwitchReconcile = true
                selectedProjectID = project.id
                suppressAgentSwitchReconcile = false
                persistProjects()
                restoreWorktreeState(for: project, reconcileAgentPane: reconcileAgentPane)
            }
        } else {
            exitExternalFileMode()
            if reconcileAgentPane {
                captureWorktreeState(for: project)
                restoreAgentStateOnWorktreeSwitch(for: project, savedState: worktreeStates[project.id])
            }
        }
        terminals.clearCompletionStatus(for: project.id)
        promoteSelectedProjectRecentFilesToFront()
        updateDormancy()
        project.refresh()
        scheduleAutoFetch(for: project)
        if !hadSavedStateForTarget {
            applyEmptyChangesLogDefaultIfNeeded(in: project)
        }
        if listVisible && project.tab == .files { project.loadTree() }
        if syncViewerImmediately {
            syncViewer()
        }
    }

    /// Switches `selectedProjectID` for file/diff/LSP/history/external navigation while always capturing the
    /// outgoing project's worktree state first and cleanly revealing the viewer when `.replaceViewer` is active.
    func switchSelectedProjectForNavigation(to project: Project, showViewer: Bool = true) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            let folded = ProjectTree.ancestors(of: index, parents: projectParents).map { projects[$0].url.path }
            if !collapsedProjects.isDisjoint(with: folded) { collapsedProjects.subtract(folded) }
        }
        let didSwitchProject = selectedProjectID != project.id
        if didSwitchProject {
            reconcileLeftColumnsWindowSize {
                if let oldProject = currentProject {
                    captureWorktreeState(for: oldProject)
                }
                if let outgoing = currentProject {
                    cancelAIGroupGeneration(for: outgoing, includeGroupCommitMessage: true)
                }
                pendingGroupHunkFocus = nil
                let shouldSuppressReconcile = showViewer && settings.agentLayoutMode == .replaceViewer
                if shouldSuppressReconcile {
                    suppressAgentSwitchReconcile = true
                }
                noteOutgoingViewerRequestBeforeProjectSwitch(from: selectedProjectID, to: project.id)
                selectedProjectID = project.id
                if shouldSuppressReconcile {
                    suppressAgentSwitchReconcile = false
                }
                persistProjects()
            }
        }
        if showViewer {
            showViewerFromReplaceAgentIfNeeded()
        }
        terminals.clearCompletionStatus(for: project.id)
        if didSwitchProject, worktreeStates[project.id] == nil, let preferredMD = project.preferredMarkdownRendered {
            viewer.applyPreferredMarkdownRendered(preferredMD)
        }
        promoteSelectedProjectRecentFilesToFront()
        updateDormancy()
    }

    func selectProject(offset: Int) {
        guard !projects.isEmpty else { return }
        let index = projects.firstIndex { $0.id == selectedProjectID } ?? 0
        select(projects[(index + offset + projects.count) % projects.count])
    }

    func refreshCurrent() {
        guard let project = currentProject else { return }
        project.invalidateFiles()
        project.refresh()
        if project.tab == .log {
            loadActiveLogTab(for: project, preserveExistingSelection: true, forceCommitReload: true)
        }
        viewer.reload()
    }

    private func projectDidRefresh(_ project: Project) {
        syncWorktrees(of: project)
        if project.worktreeOf == nil {
            let dormantProbes: [Project.GitMetadataRefreshProbe] = projects.compactMap { worktree in
                guard worktree.worktreeOf == project.id, worktree.isDormant else { return nil }
                return worktree.gitMetadataRefreshProbe(allowDormant: true)
            }
            if !dormantProbes.isEmpty {
                dormantMetadataProbeTask?.cancel()
                dormantMetadataProbeTask = Task { @MainActor [weak self] in
                    let staleIDs = await Task.detached(priority: .utility) { () -> [UUID] in
                        var ids: [UUID] = []
                        for probe in dormantProbes {
                            if Task.isCancelled { return [] }
                            if Project.hasNewerGitMetadata(at: probe.rootURL, gitDirectory: probe.gitDirectory, since: probe.lastRefresh) {
                                ids.append(probe.projectID)
                            }
                        }
                        return ids
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    for id in staleIDs {
                        if let wt = self.project(id), wt.isDormant, !wt.needsAccess {
                            wt.refresh(allowDormant: true)
                        }
                    }
                }
            }
        }
        if mergeSession?.project.id == project.id {
            mergeSession?.refreshFromProjectStatus()
        }
        if let pending = project.pendingPushAfterPull,
           project.activity == nil,
           mergeSession?.project.id != project.id {
            let stillWaiting = project.status.branch == pending.branch
                && (project.status.operation == .merge || project.status.operation == .rebase || project.status.conflictCount > 0)
            if !stillWaiting {
                project.pendingPushAfterPull = nil
            }
        }
        if project.hasLoaded,
           project.errorMessage == nil,
           project.changes.isEmpty,
           !project.isCommitting,
           !project.isCommittingGroup {
            let editingInProject = viewer.request?.root == project.url
                && viewer.isEditing(root: project.url, path: viewer.request?.path ?? "")
            if !editingInProject {
                if project.aiGroupSessions.contains(where: \.isCommittable),
                   !(project.isGeneratingGroups && project.generatingGroupSource?.isCommittable == true) {
                    clearWorkingTreeAIGroups(for: project)
                }
                if project.activeReviewTarget != .workingTree,
                   !(project.isGeneratingGroups && project.generatingGroupSource?.isCommittable == true) {
                    cleanupWorkingTreeScopeThreads(in: project)
                }
            }
        }
        let currentSig = project.status.conflictSignature
        if project.id == selectedProjectID,
           settings.autoOpenThreeWayMerge,
           project.hadLoadedBeforeLastRefresh,
           mergeSession == nil,
           let currentSig,
           currentSig != project.lastConflictSignature,
           currentSig != project.dismissedConflictSignature {
            openThreeWayMerge(in: project, automatic: true)
        }
        project.lastConflictSignature = currentSig
        syncAgentWorkspaceContext()
        guard project.id == selectedProjectID else { return }
        applyEmptyChangesLogDefaultIfNeeded(in: project)
        if listVisible && project.tab == .files { project.loadTree() }
        if isAgentReplacingMainViewer {
            if viewer.request?.root == project.url {
                viewer.reload()
            }
        } else if suppressPassiveViewerSync {
            if viewer.request != nil {
                viewer.reload()
            }
        } else {
            syncViewer()
        }
        // A merge starting or ending, or a file's tick changing with its status, changes what can be picked.
        updateCommitTicks()
    }

    // MARK: Viewer synchronisation

    /// Applies the active `Settings.semanticDiffOptions` so equality checks stay consistent with `viewer.request`.
    func resolvedRequest(_ raw: DiffRequest) -> DiffRequest {
        var request = raw
        request.semantic = settings.semanticDiffOptions
        return request
    }

    /// Synchronizes `viewer`'s group hunk filter for `upcomingRequest` without wasting work on an outgoing file:
    /// - Same file (`viewer.request == upcomingRequest`): delegates to `setHighlightedGroupHunks` so the loaded
    ///   document re-filters in place immediately.
    /// - Different file (`viewer.request != upcomingRequest`): assigns `viewer.highlightedGroupHunks` directly so
    ///   the immediately following `viewer.open(upcomingRequest)` loads with the target filter in a single pass.
    func syncGroupHunkFilter(_ hunks: GroupHunkFilter?, for upcomingRequest: DiffRequest) {
        if viewer.request == upcomingRequest {
            viewer.setHighlightedGroupHunks(hunks)
        } else {
            viewer.highlightedGroupHunks = hunks
        }
    }

    /// True when the main workspace pane is already showing content (a file/diff viewer document, external file,
    /// 3-way merge session, or an Agent conversation replacing the main viewer).
    var hasDisplayedMainWindowContent: Bool {
        isAgentReplacingMainViewer
            || viewer.request != nil
            || externalRequest != nil
            || currentProject?.browsedPath != nil
            || mergeSession != nil
    }

    /// Defaults the middle Changes/Groups/History pane to History (`.log`) when opened on a clean working tree.
    private func applyEmptyChangesLogDefaultIfNeeded(in targetProject: Project? = nil, syncLogOnSwitch: Bool = false) {
        guard let project = targetProject ?? currentProject,
              project.id == selectedProjectID,
              listVisible,
              !project.hasUserChosenTab,
              project.tab == .changes,
              project.hasLoaded,
              project.changes.isEmpty,
              project.turnChanges == nil,
              project.comparison == nil else { return }
        let preserveMainContent = hasDisplayedMainWindowContent
        if preserveMainContent {
            suppressPassiveViewerSync = true
            project.suppressPassiveLogViewerSync = true
        }
        project.tab = .log
        if syncLogOnSwitch, project.needsLogLoad {
            loadActiveLogTab(for: project, syncViewerOnLoad: !preserveMainContent)
        }
    }

    /// Points the viewer at whatever the current project's selection implies: the file being browsed
    /// by path if there is one, otherwise the selection of the list column.
    func syncViewer() {
        if let external = externalRequest {
            let request = resolvedRequest(external)
            syncGroupHunkFilter(nil, for: request)
            if viewer.request == request {
                viewer.reloadIfStale(base: nil)
            } else {
                viewer.open(request)
            }
            return
        }
        guard let project = currentProject else {
            viewer.highlightedGroupHunks = nil
            viewer.clear()
            return
        }
        let isShowingTurnChanges = project.browsedPath == nil && project.tab == .changes && project.turnChanges != nil
        if !isShowingTurnChanges {
            viewer.setBaseStamp(project.status.headOID)
        }
        if let path = project.browsedPath {
            let request = resolvedRequest(plainFileRequest(for: path, in: project))
            let exists = WorkingTree.stamp(project.url.appendingPathComponent(path)) != nil
            let keepingUnsaved = viewer.isDirty && viewer.request?.root == project.url && viewer.request?.path == path
            if !exists && !keepingUnsaved {
                // Deleted and committed, or gone with a checkout: nothing left to follow.
                project.browsedPath = nil
            } else {
                // Keep showing the plain file view even while it has local changes.
                markInChanges(path, in: project, preserveIfUnchanged: project.browsedPreservesChangesSelection)
                syncGroupHunkFilter(nil, for: request)
                if request == viewer.request {
                    viewer.reloadIfStale(base: project.status.headOID)
                } else {
                    let samePlainFile = viewer.request?.path == path && viewer.request?.root == project.url && viewer.request?.source == .file
                    viewer.open(request, preserveScroll: samePlainFile)
                }
                return
            }
        }
        switch project.tab {
        case .changes:
            if let turnChanges = project.turnChanges {
                viewer.highlightedGroupHunks = nil
                syncTurnChanges(project, turnChanges)
                return
            }
            if let comparison = project.comparison {
                viewer.highlightedGroupHunks = nil
                syncComparison(project, comparison)
                return
            }
            if let id = project.selectedChangeID {
                if !id.hasPrefix("f:") { return } // a folder or group row; leave the viewer alone
                if let change = project.change(forPath: String(id.dropFirst(2))) {
                    if change.symlink?.isDirectory == true { return }
                    show(change, in: project, groupHunks: nil)
                    return
                }
                // The file being edited left the list (typed back to what HEAD has): it stays on screen, and
                // comes back into the list with the next keystroke that changes it.
                if viewer.isEditing(root: project.url, path: String(id.dropFirst(2))) {
                    viewer.setHighlightedGroupHunks(nil)
                    viewer.reloadIfStale(base: project.status.headOID)
                    return
                }
                if !project.hasLoaded {
                    return
                }
            }
            project.selectedChangeID = nil
            project.selectedChangeIDs.removeAll()
            if viewer.request?.root != project.url
                || (viewer.request?.source != .file && project.changes.isEmpty && project.hasLoaded) {
                viewer.highlightedGroupHunks = nil
                viewer.clear()
            }
        case .groups:
            if let session = project.activeAIGroupSession,
               let group = session.activeGroup,
               let selectedPath = session.selectedGroupFilePath,
               let file = group.files.first(where: { $0.path == selectedPath }) {
                if session.selectedGroupID != group.id {
                    project.mutateAIGroupSession(id: session.id) { $0.selectedGroupID = group.id }
                }
                let targetHunk = session.selectedGroupHunkIndex ?? file.hunkIndices.first ?? 0
                if session.selectedGroupHunkIndex != targetHunk {
                    project.mutateAIGroupSession(id: session.id) {
                        $0.selectedGroupHunkIndex = targetHunk
                    }
                }
                if project.selectedGroupRowID != ChangeRow.fileID(file.path) {
                    project.selectedGroupRowID = ChangeRow.fileID(file.path)
                }
                let targetHunks = project.highlightedGroupHunks(for: file.path)
                if let rawRequest = project.diffRequest(for: file.path, in: session, ignoreWhitespace: settings.ignoreWhitespace) {
                    let request = resolvedRequest(rawRequest)
                    let baseStamp = session.baseStamp(projectHeadOID: project.status.headOID)
                    viewer.setBaseStamp(baseStamp)
                    if request == viewer.request {
                        viewer.setHighlightedGroupHunks(targetHunks)
                        viewer.reloadIfStale(base: baseStamp)
                    } else {
                        // Prime group filter before viewer.open so ViewerModel loads filtered in a single pass
                        // without re-filtering the outgoing file.
                        pendingGroupHunkFocus = (root: project.url, path: file.path, hunkIndex: targetHunk)
                        syncGroupHunkFilter(targetHunks, for: request)
                        let sameFile = viewer.request?.path == request.path && viewer.request?.root == request.root && viewer.request?.source != .file
                        viewer.open(request, preserveScroll: sameFile)
                    }
                    return
                }
            }
            if viewer.request?.root != project.url {
                viewer.highlightedGroupHunks = nil
                viewer.clear()
            }
        case .log:
            if project.needsLogLoad {
                loadActiveLogTab(for: project)
            }
            let commits = project.selectedCommits
            guard !commits.isEmpty, let id = project.selectedCommitFileID,
                  let change = project.commitFiles.first(where: { ChangeRow.fileID($0.path) == id }),
                  let request = project.request(for: change, in: commits, ignoreWhitespace: settings.ignoreWhitespace) else {
                // Keep showing the previous commit's diff while the next one loads.
                var showingCommit = false
                if let current = viewer.request, current.root == project.url, current.isCommitDiff { showingCommit = true }
                if !showingCommit || commits.isEmpty || (!project.isLoadingCommit && project.commitFiles.isEmpty) {
                    viewer.highlightedGroupHunks = nil
                    viewer.clear()
                }
                return
            }
            let resolved = resolvedRequest(request)
            syncGroupHunkFilter(nil, for: resolved)
            viewer.open(resolved)
        case .files:
            if let id = project.treeSelectedID, id.hasPrefix("f:") {
                let path = String(id.dropFirst(2))
                if WorkingTree.stamp(project.url.appendingPathComponent(path)) != nil {
                    project.browsedPath = path
                    let request = resolvedRequest(plainFileRequest(for: path, in: project))
                    syncGroupHunkFilter(nil, for: request)
                    if request == viewer.request {
                        viewer.reloadIfStale(base: project.status.headOID)
                    } else {
                        let samePlainFile = viewer.request?.path == path && viewer.request?.root == project.url && viewer.request?.source == .file
                        viewer.open(request, preserveScroll: samePlainFile)
                    }
                    return
                }
            }
            if viewer.request?.root != project.url {
                viewer.highlightedGroupHunks = nil
                viewer.clear()
            }
        }
    }

    private func show(_ change: FileChange, in project: Project, groupHunks: GroupHunkFilter? = nil) {
        let request = resolvedRequest(project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace))
        syncGroupHunkFilter(groupHunks, for: request)
        if request == viewer.request {
            viewer.reloadIfStale(base: project.status.headOID)
        } else {
            // Same file, different status (e.g. untracked → added): keep the reader's place.
            let sameDiff = viewer.request?.path == request.path && viewer.request?.root == request.root && viewer.request?.source != .file
            viewer.open(request, preserveScroll: sameDiff)
        }
    }

    func changeSelectionChanged(_ project: Project, revealViewer: Bool = true) {
        guard project.id == selectedProjectID, project.tab == .changes,
              let id = project.selectedChangeID,
              let change = project.changes.first(where: { ChangeRow.fileID($0.path) == id }) else { return }
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        lastFocusedContentSurface = .viewer
        if revealViewer {
            showViewerFromReplaceAgentIfNeeded()
        }
        exitExternalFileMode()
        project.browsedPath = nil
        show(change, in: project)
        noteRecent(project, change.path)
        follow(change.path, in: project)
    }

    func commitSelectionChanged(_ project: Project, force: Bool = false, revealViewer: Bool = true, syncViewer shouldSyncViewer: Bool = true) {
        if shouldSyncViewer {
            suppressPassiveViewerSync = false
            project.suppressPassiveLogViewerSync = false
            lastFocusedContentSurface = .viewer
            if revealViewer {
                showViewerFromReplaceAgentIfNeeded()
            }
            exitExternalFileMode()
        }
        project.loadSelectedCommit(force: force) { [weak self, weak project] in
            guard let self, let project, project.id == self.selectedProjectID, project.tab == .log else { return }
            if shouldSyncViewer && !project.suppressPassiveLogViewerSync && !self.suppressPassiveViewerSync {
                self.syncViewer()
            }
            self.schedulePersistLogState(for: project)
        }
    }

    func commitFileSelectionChanged(_ project: Project, revealViewer: Bool = true) {
        guard project.id == selectedProjectID, project.tab == .log else { return }
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        lastFocusedContentSurface = .viewer
        if revealViewer {
            showViewerFromReplaceAgentIfNeeded()
        }
        exitExternalFileMode()
        syncViewer()
        project.syncActiveLogTabFromLive()
        schedulePersistLogState(for: project)
        if project.browsedPath == nil, let path = viewer.request?.path { follow(path, in: project) }
    }

    /// The user picked a commit or one of its files: the viewer goes back to following the Log.
    func pickedInLog(_ project: Project, commitChanged: Bool) {
        let wasPassive = project.suppressPassiveLogViewerSync || suppressPassiveViewerSync
        let wasAgentReplacing = isAgentReplacingMainViewer
        let wasExternal = externalRequest != nil
        project.suppressPassiveLogViewerSync = false
        suppressPassiveViewerSync = false
        lastFocusedContentSurface = .viewer
        showViewerFromReplaceAgentIfNeeded()
        exitExternalFileMode()
        guard project.browsedPath != nil || wasExternal || wasPassive || wasAgentReplacing else { return }
        project.browsedPath = nil
        // A click on the row that is already selected changes nothing, so nothing else would bring its diff back.
        if commitChanged { commitSelectionChanged(project) } else { commitFileSelectionChanged(project) }
    }

    /// Keeps the Changes (or Comparison) list's highlight in sync with `path`:
    /// - When `path` is present in the active list, expands its folders and selects it.
    /// - When `path` has no changes: keeps the existing selection if `preserveIfUnchanged` is true
    ///   (e.g. an LSP jump into an unchanged file) as long as that entry still exists; otherwise clears it.
    func markInChanges(_ path: String, in project: Project, preserveIfUnchanged: Bool = false) {
        if let turnChanges = project.turnChanges {
            if turnChanges.turnFile(forPath: path) != nil {
                for id in ChangeTree.ancestors(of: path, in: project.turnChangesCollapsed) {
                    project.turnChangesCollapsed.remove(id)
                }
                let id = ChangeRow.fileID(path)
                if project.turnChangesSelectedID != id { project.turnChangesSelectedID = id }
            } else if !preserveIfUnchanged {
                if project.turnChangesSelectedID != nil { project.turnChangesSelectedID = nil }
            } else if let current = project.turnChangesSelectedID,
                      current.hasPrefix("f:"),
                      turnChanges.turnFile(forPath: String(current.dropFirst(2))) == nil {
                project.turnChangesSelectedID = nil
            }
            return
        }
        if project.comparison != nil {
            if project.compareChanges.contains(where: { $0.path == path }) {
                for id in ChangeTree.ancestors(of: path, in: project.compareCollapsed) { project.compareCollapsed.remove(id) }
                let id = ChangeRow.fileID(path)
                if project.compareSelectedID != id { project.compareSelectedID = id }
            } else if !preserveIfUnchanged {
                if project.compareSelectedID != nil { project.compareSelectedID = nil }
            } else if let current = project.compareSelectedID,
                      current.hasPrefix("f:"),
                      !project.isLoadingCompare,
                      !project.compareChanges.contains(where: { ChangeRow.fileID($0.path) == current }) {
                project.compareSelectedID = nil
            }
            return
        }
        if project.change(forPath: path) != nil {
            for id in ChangeTree.ancestors(of: path, in: project.collapsed) { project.collapsed.remove(id) }
            let id = ChangeRow.fileID(path)
            if project.selectedChangeID != id { project.selectedChangeID = id }
            if project.selectedChangeIDs != [id] { project.selectedChangeIDs = [id] }
        } else if !preserveIfUnchanged {
            if project.selectedChangeID != nil { project.selectedChangeID = nil }
            if !project.selectedChangeIDs.isEmpty { project.selectedChangeIDs.removeAll() }
        } else if let current = project.selectedChangeID,
                  current.hasPrefix("f:"),
                  project.hasLoaded,
                  project.change(forPath: String(current.dropFirst(2))) == nil {
            project.selectedChangeID = nil
            project.selectedChangeIDs.removeAll()
        }
    }

    /// Synchronizes the Changes (or Comparison) list selection with the document represented by `request`.
    func syncChangesSelection(for request: DiffRequest, in project: Project, preserveIfUnchanged: Bool = false) {
        switch request.source {
        case .externalFile:
            return
        case .file:
            markInChanges(request.path, in: project, preserveIfUnchanged: preserveIfUnchanged)
        case .worktree(let base):
            if let turnChanges = project.turnChanges {
                if let file = turnChanges.turnFile(forPath: request.path),
                   Self.turnChangedFileDiffRequest(for: file, repoRoot: project.url, ignoreWhitespace: settings.ignoreWhitespace).source == .worktree(base: base) {
                    markInChanges(request.path, in: project, preserveIfUnchanged: false)
                }
                return
            }
            if let comparison = project.comparison {
                if comparison.head == nil, comparison.base == base {
                    markInChanges(request.path, in: project, preserveIfUnchanged: false)
                }
                return
            }
            markInChanges(request.path, in: project, preserveIfUnchanged: false)
        case .commit(let hash, let parent):
            if let turnChanges = project.turnChanges {
                if let file = turnChanges.turnFile(forPath: request.path),
                   Self.turnChangedFileDiffRequest(for: file, repoRoot: project.url, ignoreWhitespace: settings.ignoreWhitespace).source == .commit(hash: hash, parent: parent) {
                    markInChanges(request.path, in: project, preserveIfUnchanged: false)
                }
                return
            }
            guard let comparison = project.comparison else { return }
            let matchesCommitComparison = comparison.head == hash && comparison.base == parent
            let matchesStashUntracked = comparison.stash?.untracked == hash && comparison.base == parent
            if matchesCommitComparison || matchesStashUntracked {
                markInChanges(request.path, in: project, preserveIfUnchanged: false)
            }
        case .commitSteps:
            return
        }
    }

    /// "Always Select Opened File": the tree follows whatever the viewer shows.
    func follow(_ path: String, in project: Project, force: Bool = false) {
        guard settings.followFile, listVisible, project.tab == .files else { return }
        if !settings.showHiddenFiles, FileTree.isHiddenPath(path) { return }
        if !force {
            let filterEmpty = project.treeFilter.trimmingCharacters(in: .whitespaces).isEmpty
            let alreadyVisible = filterEmpty
                && project.treeSelectedID == TreeRow.fileID(path)
                && FileTree.ancestors(of: path).allSatisfy { project.treeExpanded.contains($0) }
            guard !alreadyVisible else { return }
        }
        project.revealInTree(path, flash: false)
    }

    // MARK: File tree

    /// A plain working-tree file request (`source == .file`), regardless of whether the file has local changes.
    func plainFileRequest(for path: String, in project: Project) -> DiffRequest {
        DiffRequest(root: project.url, path: path, oldPath: nil, kind: nil, source: .file)
    }

    /// How `path` is shown from the working tree: a diff while it has local changes, otherwise the file itself.
    /// While the Changes tab compares with another commit, the diff is against that commit.
    func worktreeRequest(for path: String, in project: Project) -> DiffRequest {
        if project.tab == .changes, let turnChanges = project.turnChanges {
            if let file = turnChanges.turnFile(forPath: path) {
                return Self.turnChangedFileDiffRequest(for: file, repoRoot: project.url, ignoreWhitespace: settings.ignoreWhitespace)
            }
            return DiffRequest(root: project.url, path: path, oldPath: nil, kind: nil, source: .file)
        }
        if project.tab == .changes, let comparison = project.comparison {
            if let change = project.comparedChange(path) {
                return project.request(compared: change, with: comparison, ignoreWhitespace: settings.ignoreWhitespace)
            }
            return DiffRequest(root: project.url, path: path, oldPath: nil, kind: nil, source: .file)
        }
        if let change = project.changes.first(where: { $0.path == path }) {
            return project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace)
        }
        return DiffRequest(root: project.url, path: path, oldPath: nil, kind: nil, source: .file)
    }

    /// The user picked a row in the tree. Selecting a row from code (locating a file) does not come through here.
    func treeSelectionChanged(_ project: Project) {
        guard project.id == selectedProjectID, let id = project.treeSelectedID, id.hasPrefix("f:") else { return }
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        showViewerFromReplaceAgentIfNeeded()
        browse(String(id.dropFirst(2)), in: project, line: nil)
    }

    /// ⌥F1: select the file on screen in the tree, with its folders opened and scrolled into view.
    func locateInTree() {
        guard let project = currentProject else { return }
        guard let path = viewer.request.flatMap({ $0.root == project.url ? $0.path : nil }) else {
            focusTree()
            return
        }
        project.hasUserChosenTab = true
        if !listVisible { applyLeftColumnsChange(list: true) }
        if project.tab != .files {
            pendingGroupHunkFocus = nil
            project.tab = .files
            schedulePersistLogState(for: project)
        }
        project.loadTree()
        if project.revealInTree(path, flash: true) {
            if !settings.showHiddenFiles, FileTree.isHiddenPath(path) {
                settings.showHiddenFiles = true
                settings.save()
            }
            treeFocusToken += 1
            KeyCatcher.pending = (treeFocusToken, CACurrentMediaTime())
        } else {
            showToast(L("This file is not in the working tree", "这个文件不在当前工作区里"))
        }
    }

    func setTab(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        let targetTab: ProjectTab = (AppEnvironment.isAppStore && tab == .groups) ? .changes : tab
        project.hasUserChosenTab = true
        let hadMainContent = hasDisplayedMainWindowContent
        let wasExternal = externalRequest != nil
        if !hadMainContent {
            suppressPassiveViewerSync = false
            project.suppressPassiveLogViewerSync = false
            exitExternalFileMode()
        } else {
            suppressPassiveViewerSync = true
        }
        if !listVisible {
            suppressListOpenDefaultTab = true
            applyLeftColumnsChange(list: true)
            suppressListOpenDefaultTab = false
        }
        if project.tab != targetTab || (!hadMainContent && wasExternal) {
            if targetTab != .groups { pendingGroupHunkFocus = nil }
            project.tab = targetTab
            if !hadMainContent {
                project.browsedPath = nil
                syncViewer()
            } else if targetTab == .log {
                project.suppressPassiveLogViewerSync = true
                if project.needsLogLoad {
                    loadActiveLogTab(for: project, syncViewerOnLoad: false)
                }
            }
            schedulePersistLogState(for: project)
        }
        if targetTab == .files {
            focusTree(preserveMainContent: hadMainContent)
        } else {
            focusList(preserveContentFocus: hadMainContent)
        }
    }

    /// Opens and navigates directly to the Changes page (`ProjectTab.changes` + visible list column) for `project`.
    func openChanges(for project: Project) {
        let hadMainContent = hasDisplayedMainWindowContent
        let preservedExternalRequest = externalRequest
        var target = project
        if project.changes.isEmpty,
           hiddenChanges(under: project) > 0,
           let index = projects.firstIndex(where: { $0.id == project.id }) {
            collapsedProjects.remove(project.url.path)
            if let childIndex = ProjectTree.descendants(of: index, parents: projectParents)
                .first(where: { !projects[$0].changes.isEmpty }) {
                target = projects[childIndex]
                let ancestors = ProjectTree.ancestors(of: childIndex, parents: projectParents).map { projects[$0].url.path }
                collapsedProjects.subtract(ancestors)
            }
        }
        if selectedProjectID != target.id {
            select(target, reconcileAgentPane: false, syncViewerImmediately: false)
            if hadMainContent {
                externalRequest = preservedExternalRequest
                viewer.pendingWorktreeRestore = nil
            }
        } else {
            target.refresh()
        }
        pendingGroupHunkFocus = nil
        target.hasUserChosenTab = true
        if target.turnChanges != nil {
            endTurnChanges(in: target, sync: false)
        }
        if target.comparison != nil {
            endComparison(in: target, sync: false)
        }
        if target.tab != .changes {
            target.tab = .changes
        }
        if !hadMainContent {
            suppressPassiveViewerSync = false
            target.suppressPassiveLogViewerSync = false
            lastFocusedContentSurface = .viewer
            showViewerFromReplaceAgentIfNeeded()
            exitExternalFileMode()
            target.browsedPath = nil
            if target.selectedChangeID == nil,
               let firstFile = ChangeTree.orderedFiles(
                   changes: target.changes,
                   flat: settings.flatList,
                   filter: target.filter,
                   splitUnversioned: true,
                   fileFilter: settings.compiledFileFilter(for: .changes, projectURL: target.url)
               ).first {
                for ancestor in ChangeTree.ancestors(of: firstFile.path, in: target.collapsed) {
                    target.collapsed.remove(ancestor)
                }
                let id = ChangeRow.fileID(firstFile.path)
                target.selectedChangeID = id
                target.selectedChangeIDs = [id]
            }
        } else {
            suppressPassiveViewerSync = true
        }
        if !listVisible {
            suppressListOpenDefaultTab = true
            applyLeftColumnsChange(list: true)
            suppressListOpenDefaultTab = false
        }
        if !hadMainContent {
            syncViewer()
        }
        schedulePersistLogState(for: target)
        focusList(preserveContentFocus: hadMainContent)
    }

    /// Moves to the next/previous file in the active list. Returns false at either end.
    @discardableResult
    func stepFile(_ delta: Int) -> Bool {
        guard let project = currentProject else { return false }
        exitExternalFileMode()
        if let path = project.browsedPath {
            // Browsing plain files from the tree or search: walk the files the tree shows.
            if stepTreeFile(in: project, currentPath: path, delta: delta) {
                return true
            }
        }
        switch project.tab {
        case .changes where project.turnChanges != nil:
            let files = ChangeTree.orderedFiles(
                changes: project.turnChanges?.changes ?? [],
                flat: settings.flatList,
                filter: project.turnChangesFilter,
                splitUnversioned: false
            )
            guard let target = neighbour(in: files, of: project.turnChangesSelectedID, delta: delta) else { return false }
            for id in ChangeTree.ancestors(of: target.path, in: project.turnChangesCollapsed) {
                project.turnChangesCollapsed.remove(id)
            }
            project.turnChangesSelectedID = ChangeRow.fileID(target.path)
            turnChangesSelectionChanged(project)
        case .changes where project.comparison != nil:
            let files = ChangeTree.orderedFiles(changes: project.compareChanges, flat: settings.flatList,
                                                filter: project.filter, splitUnversioned: true,
                                                fileFilter: settings.compiledFileFilter(for: .changes, projectURL: project.url))
            guard let target = neighbour(in: files, of: project.compareSelectedID, delta: delta) else { return false }
            for id in ChangeTree.ancestors(of: target.path, in: project.compareCollapsed) { project.compareCollapsed.remove(id) }
            project.compareSelectedID = ChangeRow.fileID(target.path)
            compareSelectionChanged(project)
        case .changes:
            let files = ChangeTree.orderedFiles(changes: project.changes, flat: settings.flatList,
                                                filter: project.filter, splitUnversioned: true,
                                                fileFilter: settings.compiledFileFilter(for: .changes, projectURL: project.url))
            guard let target = neighbour(in: files, of: project.selectedChangeID, delta: delta) else { return false }
            for id in ChangeTree.ancestors(of: target.path, in: project.collapsed) { project.collapsed.remove(id) }
            let id = ChangeRow.fileID(target.path)
            project.selectedChangeID = id
            project.selectedChangeIDs = [id]
            changeSelectionChanged(project)
        case .groups:
            guard let session = project.activeAIGroupSession, !session.result.groups.isEmpty else { return false }
            let items: [(group: AIHunkGroup, file: AIHunkGroupFile)] = session.result.groups.flatMap { group in
                project.orderedGroupFiles(for: group, in: session, flat: settings.flatList).map { (group, $0) }
            }
            guard !items.isEmpty else { return false }
            let currentIndex = items.firstIndex {
                $0.group.id == session.selectedGroupID && $0.file.path == session.selectedGroupFilePath
            }
            let nextIndex = currentIndex.map { $0 + delta } ?? (delta > 0 ? 0 : items.count - 1)
            guard items.indices.contains(nextIndex) else { return false }
            let target = items[nextIndex]
            for id in ChangeTree.ancestors(of: target.file.path, in: project.groupCollapsed) {
                project.groupCollapsed.remove(id)
            }
            openGroupItem(project: project, group: target.group, filePath: target.file.path, hunkIndex: target.file.hunkIndices.first ?? 0)
        case .log:
            let files = ChangeTree.orderedFiles(changes: project.commitFiles, flat: settings.flatList,
                                                filter: "", splitUnversioned: false)
            guard let target = neighbour(in: files, of: project.selectedCommitFileID, delta: delta) else { return false }
            for id in ChangeTree.ancestors(of: target.path, in: project.commitCollapsed) { project.commitCollapsed.remove(id) }
            project.selectedCommitFileID = ChangeRow.fileID(target.path)
            commitFileSelectionChanged(project)
        case .files:
            return stepTreeFile(in: project, currentPath: nil, delta: delta)
        }
        return true
    }

    private func stepTreeFile(in project: Project, currentPath: String?, delta: Int) -> Bool {
        let files = project.treeRows(showHidden: settings.showHiddenFiles).filter { !$0.isDirectory }
        guard !files.isEmpty else { return false }
        let current = currentPath.flatMap { path in files.firstIndex { $0.path == path } }
            ?? files.firstIndex { $0.id == project.treeSelectedID }
        let index = current.map { $0 + delta } ?? (delta > 0 ? 0 : files.count - 1)
        guard files.indices.contains(index) else { return false }
        project.treeSelectedID = files[index].id
        treeSelectionChanged(project)
        return true
    }

    private func neighbour(in files: [FileChange], of selected: String?, delta: Int) -> FileChange? {
        guard !files.isEmpty else { return nil }
        let index: Int
        if let current = files.firstIndex(where: { ChangeRow.fileID($0.path) == selected }) {
            index = current + delta
        } else {
            index = delta > 0 ? 0 : files.count - 1
        }
        return index >= 0 && index < files.count ? files[index] : nil
    }

    /// Opens a file by path (from the tree, search, or LSP jump) directly as plain file content.
    func openFile(
        in project: Project,
        path: String,
        line: Int?,
        endLine: Int? = nil,
        column: Int? = nil,
        preserveChangesSelectionIfUnchanged: Bool = false,
        recordRecent: Bool = true
    ) {
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        switchSelectedProjectForNavigation(to: project, showViewer: true)
        browse(
            path,
            in: project,
            line: line,
            endLine: endLine,
            column: column,
            preserveChangesSelectionIfUnchanged: preserveChangesSelectionIfUnchanged,
            recordRecent: recordRecent
        )
        follow(path, in: project)
    }

    /// Opens a cross-file LSP jump target in `project` honoring `settings.lspJumpOpenMode`.
    /// When set to `.diff` and the target file has changes (in the active comparison or working tree),
    /// opens its diff view at `line`/`column`; otherwise falls back to plain file view while keeping
    /// the Changes list anchored on the origin diff file if the target has no changes.
    func openFileForLSP(in project: Project, path: String, line: Int?, column: Int? = nil) {
        guard settings.lspJumpOpenMode == .diff else {
            openFile(
                in: project,
                path: path,
                line: line,
                column: column,
                preserveChangesSelectionIfUnchanged: true
            )
            return
        }
        switchSelectedProjectForNavigation(to: project, showViewer: true)
        if project.tab == .changes, let turnChanges = project.turnChanges {
            if let file = turnChanges.turnFile(forPath: path) {
                for id in ChangeTree.ancestors(of: path, in: project.turnChangesCollapsed) {
                    project.turnChangesCollapsed.remove(id)
                }
                project.turnChangesSelectedID = ChangeRow.fileID(path)
                let rawRequest = Self.turnChangedFileDiffRequest(
                    for: file,
                    repoRoot: project.url,
                    ignoreWhitespace: settings.ignoreWhitespace
                )
                let baseStamp = Self.turnChangedFileBaseStamp(for: file, headOID: project.status.headOID)
                openDiffForLSP(rawRequest: rawRequest, path: path, in: project, line: line, column: column, baseStamp: baseStamp)
                return
            }
            // Not part of the active turn changes: fall back to plain file without cancelling turn changes.
            openFile(
                in: project,
                path: path,
                line: line,
                column: column,
                preserveChangesSelectionIfUnchanged: true
            )
            return
        }
        if project.tab == .changes, let comparison = project.comparison {
            if let compared = project.comparedChange(path) {
                for id in ChangeTree.ancestors(of: path, in: project.compareCollapsed) {
                    project.compareCollapsed.remove(id)
                }
                project.compareSelectedID = ChangeRow.fileID(path)
                let rawRequest = project.request(
                    compared: compared,
                    with: comparison,
                    ignoreWhitespace: settings.ignoreWhitespace
                )
                openDiffForLSP(rawRequest: rawRequest, path: path, in: project, line: line, column: column)
                return
            }
            // Not part of the active comparison: fall back to plain file without cancelling comparison.
            openFile(
                in: project,
                path: path,
                line: line,
                column: column,
                preserveChangesSelectionIfUnchanged: true
            )
            return
        }
        if let change = project.change(forPath: path) {
            if project.tab != .changes { project.tab = .changes }
            for id in ChangeTree.ancestors(of: path, in: project.collapsed) {
                project.collapsed.remove(id)
            }
            let id = ChangeRow.fileID(path)
            project.selectedChangeID = id
            project.selectedChangeIDs = [id]
            let rawRequest = project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace)
            openDiffForLSP(rawRequest: rawRequest, path: path, in: project, line: line, column: column)
            return
        }
        openFile(
            in: project,
            path: path,
            line: line,
            column: column,
            preserveChangesSelectionIfUnchanged: true
        )
    }

    private func openDiffForLSP(
        rawRequest: DiffRequest,
        path: String,
        in project: Project,
        line: Int?,
        column: Int?,
        baseStamp: String?? = nil
    ) {
        showViewerFromReplaceAgentIfNeeded()
        exitExternalFileMode()
        pendingGroupHunkFocus = nil
        project.browsedPath = nil
        let request = resolvedRequest(rawRequest)
        viewer.setBaseStamp(baseStamp ?? project.status.headOID)
        syncGroupHunkFilter(nil, for: request)
        noteRecent(project, path)
        viewer.open(request, line: line, column: column, preserveScroll: false)
        follow(path, in: project)
    }

    private func browse(
        _ path: String,
        in project: Project,
        line: Int?,
        endLine: Int? = nil,
        column: Int? = nil,
        preserveChangesSelectionIfUnchanged: Bool = false,
        recordRecent: Bool = true
    ) {
        exitExternalFileMode()
        pendingGroupHunkFocus = nil
        if recordRecent {
            noteRecent(project, path)
        }
        project.browsedPath = path
        project.browsedPreservesChangesSelection = preserveChangesSelectionIfUnchanged
        viewer.setBaseStamp(project.status.headOID)
        let request = resolvedRequest(plainFileRequest(for: path, in: project))
        syncGroupHunkFilter(nil, for: request)
        markInChanges(path, in: project, preserveIfUnchanged: preserveChangesSelectionIfUnchanged)
        let sameFile = viewer.request?.path == path && viewer.request?.root == project.url
        var targetLine = line
        var targetEndLine = endLine
        var targetColumn = column
        if targetLine == nil, sameFile, viewer.request?.source != .file,
           viewer.isTextDocument, viewer.document != nil, !viewer.isLoading {
            let pos = viewer.currentCaretPosition()
            targetLine = pos.row + 1
            targetEndLine = nil
            targetColumn = pos.column
        }
        let preserveScroll = sameFile && viewer.request?.source == .file && targetLine == nil
        viewer.open(request, line: targetLine, endLine: targetEndLine, column: targetColumn, preserveScroll: preserveScroll)
    }

    /// True when the viewer is currently showing a non-plain diff/commit view of a working-tree file that exists on disk.
    var canOpenCurrentFile: Bool {
        let _ = currentFileDiskCheckRevision
        guard let project = currentProject,
              let request = viewer.request,
              request.root == project.url,
              request.source != .file,
              !request.isExternalFile,
              !viewer.isSpreadsheet else { return false }
        let change = project.change(forPath: request.path)
        if change?.kind == .deleted {
            return false
        }
        if request.kind == .deleted && !request.isCommitDiff {
            return false
        }
        var hasher = Hasher()
        hasher.combine(project.status.headOID)
        hasher.combine(project.changes.count)
        hasher.combine(change?.kind)
        hasher.combine(request.source)
        let stamp = hasher.finalize()
        let optimistic = change != nil || request.kind != .deleted
        return cachedCurrentFileExistsOnDisk(path: request.fileURL.path, stamp: stamp, optimistic: optimistic)
    }

    private func cachedCurrentFileExistsOnDisk(path: String, stamp: Int, optimistic: Bool) -> Bool {
        if let cache = currentFileDiskCache, cache.path == path, cache.stamp == stamp {
            return cache.exists
        }
        let checkKey = "\(path)#\(stamp)"
        if currentFileDiskCheckKey != checkKey {
            currentFileDiskCheckKey = checkKey
            currentFileDiskCheckTask?.cancel()
            currentFileDiskCheckTask = Task { @MainActor [weak self] in
                let exists = await Task.detached(priority: .utility) { () -> Bool in
                    var isDir: ObjCBool = false
                    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
                }.value
                guard let self, !Task.isCancelled, self.currentFileDiskCheckKey == checkKey else { return }
                let previous = self.currentFileDiskCache
                self.currentFileDiskCache = (path: path, stamp: stamp, exists: exists)
                if previous?.path != path || previous?.stamp != stamp || previous?.exists != exists {
                    self.currentFileDiskCheckRevision &+= 1
                }
            }
        }
        if let cache = currentFileDiskCache, cache.path == path {
            return cache.exists
        }
        return optimistic
    }

    private func isLiveMarkdownModeSwitch(for request: DiffRequest) -> Bool {
        !request.isCommitDiff
            && !request.isExternalFile
            && LanguageSpec.detect(path: request.path).family == .markdown
    }

    /// Opens the file currently shown in Diff / Commit view directly as editable plain file content, keeping the caret line.
    func openCurrentFile() {
        lastFocusedContentSurface = .viewer
        showViewerFromReplaceAgentIfNeeded()
        guard let project = currentProject,
              let request = viewer.request,
              request.root == project.url else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            showToast(L("This file is not in the working tree", "这个文件不在当前工作区里"))
            return
        }
        let isMarkdownModeSwitch = isLiveMarkdownModeSwitch(for: request)
        var line: Int?
        var column: Int?
        if viewer.isTextDocument, viewer.document != nil, !viewer.isLoading {
            let pos = viewer.currentCaretPosition()
            line = pos.row + 1
            column = pos.column
            if !isMarkdownModeSwitch {
                recordJumpOrigin(from: request, line0Based: pos.row, column: pos.column)
            }
        }
        let shouldRecordRecent = !isMarkdownModeSwitch || !recent.contains(RecentFile(projectID: project.id, path: request.path))
        openFile(in: project, path: request.path, line: line, column: column, recordRecent: shouldRecordRecent)
        viewer.focusCanvas()
    }

    /// True when the viewer is showing a plain working-tree file that has changes to compare against.
    var canShowDiffForCurrentFile: Bool {
        guard let project = currentProject,
              let request = viewer.request,
              request.root == project.url,
              request.source == .file,
              !viewer.isSpreadsheet else { return false }
        if project.tab == .changes, let turnChanges = project.turnChanges {
            return turnChanges.turnFile(forPath: request.path) != nil
        }
        if project.tab == .changes, project.comparison != nil {
            return project.comparedChange(request.path) != nil
        }
        return project.change(forPath: request.path) != nil
    }

    /// Switches from the current plain-file view back to its diff view, keeping the caret line.
    func showDiffForCurrentFile() {
        suppressPassiveViewerSync = false
        lastFocusedContentSurface = .viewer
        showViewerFromReplaceAgentIfNeeded()
        guard let project = currentProject,
              let request = viewer.request,
              request.root == project.url else { return }
        let path = request.path
        let diffRequest: DiffRequest
        let targetBaseStamp: String?
        if project.tab == .changes, let turnChanges = project.turnChanges, let file = turnChanges.turnFile(forPath: path) {
            for id in ChangeTree.ancestors(of: path, in: project.turnChangesCollapsed) {
                project.turnChangesCollapsed.remove(id)
            }
            project.turnChangesSelectedID = ChangeRow.fileID(path)
            diffRequest = resolvedRequest(
                Self.turnChangedFileDiffRequest(
                    for: file,
                    repoRoot: project.url,
                    ignoreWhitespace: settings.ignoreWhitespace
                )
            )
            targetBaseStamp = Self.turnChangedFileBaseStamp(for: file, headOID: project.status.headOID)
        } else if project.tab == .changes, project.turnChanges == nil, let comparison = project.comparison, let compared = project.comparedChange(path) {
            for id in ChangeTree.ancestors(of: path, in: project.compareCollapsed) { project.compareCollapsed.remove(id) }
            project.compareSelectedID = ChangeRow.fileID(path)
            diffRequest = resolvedRequest(project.request(compared: compared, with: comparison, ignoreWhitespace: settings.ignoreWhitespace))
            targetBaseStamp = project.status.headOID
        } else if let change = project.change(forPath: path) {
            if project.tab != .changes { project.tab = .changes }
            if project.turnChanges != nil { endTurnChanges(in: project, sync: false) }
            if project.comparison != nil { project.comparison = nil }
            for id in ChangeTree.ancestors(of: path, in: project.collapsed) { project.collapsed.remove(id) }
            let id = ChangeRow.fileID(path)
            project.selectedChangeID = id
            project.selectedChangeIDs = [id]
            diffRequest = resolvedRequest(project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace))
            targetBaseStamp = project.status.headOID
        } else {
            return
        }
        exitExternalFileMode()
        pendingGroupHunkFocus = nil
        project.browsedPath = nil
        viewer.setBaseStamp(targetBaseStamp)
        syncGroupHunkFilter(nil, for: diffRequest)
        let isMarkdownModeSwitch = isLiveMarkdownModeSwitch(for: request)
        var line: Int?
        var column: Int?
        if viewer.isTextDocument, viewer.document != nil, !viewer.isLoading {
            let pos = viewer.currentCaretPosition()
            line = pos.row + 1
            column = pos.column
            if !isMarkdownModeSwitch {
                recordJumpOrigin(from: request, line0Based: pos.row, column: pos.column)
            }
        }
        if !isMarkdownModeSwitch || !recent.contains(RecentFile(projectID: project.id, path: path)) {
            noteRecent(project, path)
        }
        viewer.open(diffRequest, line: line, column: column, preserveScroll: false)
        viewer.focusCanvas()
    }

    /// Opens the working-tree diff for `change` (from the file tree's context menu or an external `dif` target).
    func showChangeDiff(_ change: FileChange, in project: Project, line: Int? = nil, endLine: Int? = nil, column: Int? = nil) {
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        switchSelectedProjectForNavigation(to: project, showViewer: true)
        exitExternalFileMode()
        pendingGroupHunkFocus = nil
        project.browsedPath = nil
        if project.turnChanges != nil { endTurnChanges(in: project, sync: false) }
        if project.comparison != nil { endComparison(in: project, sync: false) }
        if project.tab != .changes { project.tab = .changes }
        for id in ChangeTree.ancestors(of: change.path, in: project.collapsed) { project.collapsed.remove(id) }
        let id = ChangeRow.fileID(change.path)
        project.selectedChangeID = id
        project.selectedChangeIDs = [id]
        viewer.setBaseStamp(project.status.headOID)
        let request = resolvedRequest(project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace))
        syncGroupHunkFilter(nil, for: request)
        if request == viewer.request {
            viewer.reloadIfStale(base: project.status.headOID)
        }
        viewer.open(request, line: line, endLine: endLine, column: column, preserveScroll: false)
        noteRecent(project, change.path)
        follow(change.path, in: project)
        viewer.focusCanvas()
    }

    // MARK: Panels and focus

    func changeInterfaceFontSize(by delta: Double) {
        let range = Settings.uiFontRange
        let size = min(range.upperBound, max(range.lowerBound, settings.uiFontSize + delta))
        guard size != settings.uiFontSize else { return }
        settings.uiFontSize = size
        settings.save()
    }

    /// A font family picked in Settings for interface text; `nil` restores the system UI font.
    func chooseInterfaceFont(_ family: String?) {
        let normalized = (family?.isEmpty == false) ? family : nil
        guard normalized != settings.uiFontFamily else { return }
        settings.uiFontFamily = normalized
        settings.save()
    }

    func chooseInterfaceFontWeight(_ weight: CodeFontWeight) {
        guard weight != settings.uiFontWeight else { return }
        settings.uiFontWeight = weight
        settings.save()
    }

    /// A font family picked in Settings for Agent responses and Markdown previews; `nil` follows the interface font.
    func chooseMarkdownFont(_ family: String?) {
        chooseMarkdownSlotFont(family, for: .body)
    }

    /// A font family picked in Settings for Markdown headings; `nil` follows the Markdown body font.
    func chooseMarkdownHeadingFont(_ family: String?) {
        chooseMarkdownSlotFont(family, for: .headingDefault)
    }

    func changeMarkdownFontSize(by delta: Double) {
        let range = Settings.markdownFontRange
        let size = min(range.upperBound, max(range.lowerBound, settings.markdownFontSize + delta))
        guard size != settings.markdownFontSize else { return }
        settings.markdownFontSize = size
        settings.save()
    }

    func chooseMarkdownFontWeight(_ weight: CodeFontWeight) {
        guard weight != settings.markdownFontWeight else { return }
        settings.markdownFontWeight = weight
        settings.save()
    }

    func chooseMarkdownBoldFontWeight(_ weight: CodeFontWeight) {
        guard weight != settings.markdownBoldFontWeight else { return }
        settings.markdownBoldFontWeight = weight
        settings.save()
    }

    func changeMarkdownLineSpacing(by delta: Double) {
        setMarkdownLineSpacing(settings.markdownLineSpacing + delta)
    }

    func setMarkdownLineSpacing(_ value: Double) {
        let range = Settings.markdownLineSpacingRange
        let clamped = min(range.upperBound, max(range.lowerBound, (value * 2).rounded() / 2))
        guard clamped != settings.markdownLineSpacing else { return }
        settings.markdownLineSpacing = clamped
        settings.saveSingleKey(clamped, forKey: "markdownLineSpacing")
    }

    func changeMarkdownCodeLineSpacing(by delta: Double) {
        setMarkdownCodeLineSpacing(settings.markdownCodeLineSpacing + delta)
    }

    func setMarkdownCodeLineSpacing(_ value: Double) {
        let range = Settings.markdownCodeLineSpacingRange
        let clamped = min(range.upperBound, max(range.lowerBound, (value * 2).rounded() / 2))
        guard clamped != settings.markdownCodeLineSpacing else { return }
        settings.markdownCodeLineSpacing = clamped
        settings.saveSingleKey(clamped, forKey: "markdownCodeLineSpacing")
    }

    func changePopupListLineSpacing(by delta: Double) {
        setPopupListLineSpacing(settings.popupListLineSpacing + delta)
    }

    func setPopupListLineSpacing(_ value: Double) {
        let clamped = PopupCandidateListLayout.clampedLineSpacing(value)
        guard clamped != settings.popupListLineSpacing else { return }
        settings.popupListLineSpacing = clamped
        settings.saveSingleKey(clamped, forKey: "popupListLineSpacing")
    }

    func changeMarkdownFauxBoldStrength(by delta: Double) {
        setMarkdownFauxBoldStrength(settings.markdownFauxBoldStrength + delta)
    }

    func setMarkdownFauxBoldStrength(_ value: Double) {
        let range = Settings.markdownFauxBoldStrengthRange
        let clamped = min(range.upperBound, max(range.lowerBound, (value * 2).rounded() / 2))
        guard clamped != settings.markdownFauxBoldStrength else { return }
        settings.markdownFauxBoldStrength = clamped
        settings.saveSingleKey(clamped, forKey: "markdownFauxBoldStrength")
    }

    func chooseMarkdownSlotFont(_ family: String?, for slot: MarkdownFontSlot) {
        let normalized = (family?.isEmpty == false) ? family : nil
        guard normalized != settings.markdownFontFamily(for: slot) else { return }
        settings.setMarkdownFontFamily(normalized, for: slot)
    }

    func chooseMarkdownSlotWeight(_ weight: CodeFontWeight?, for slot: MarkdownFontSlot) {
        var style = settings.markdownSlotStyle(for: slot)
        guard style.fontWeight != weight else { return }
        style.fontWeight = weight
        settings.setMarkdownSlotStyle(style, for: slot)
    }

    func setMarkdownSlotFontSize(_ size: Double?, for slot: MarkdownFontSlot) {
        var style = settings.markdownSlotStyle(for: slot)
        let normalized = size.map {
            min(
                Settings.markdownSlotFontSizeRange.upperBound,
                max(Settings.markdownSlotFontSizeRange.lowerBound, ($0 * 2).rounded() / 2)
            )
        }
        guard style.fontSize != normalized else { return }
        style.fontSize = normalized
        settings.setMarkdownSlotStyle(style, for: slot)
    }

    func changeMarkdownSlotFontSize(by delta: Double, for slot: MarkdownFontSlot) {
        let current = settings.markdownSlotStyle(for: slot).fontSize
            ?? slot.suggestedDefaultFontSize(baseFontSize: settings.markdownFontSize)
        setMarkdownSlotFontSize(current + delta, for: slot)
    }

    func setMarkdownSlotEmphasis(_ emphasis: MarkdownSlotEmphasis, for slot: MarkdownFontSlot) {
        var style = settings.markdownSlotStyle(for: slot)
        guard style.emphasis != emphasis else { return }
        style.emphasis = emphasis
        settings.setMarkdownSlotStyle(style, for: slot)
    }

    func resetMarkdownSlotStyle(for slot: MarkdownFontSlot) {
        settings.setMarkdownSlotStyle(MarkdownSlotStyle(), for: slot)
    }

    func resetAllMarkdownFonts() {
        settings.resetAllMarkdownFontOverrides()
    }

    func setMarkdownTextBrightness(_ value: Double, for role: MarkdownTextToneRole) {
        settings.setMarkdownBrightness(value, for: role)
    }

    func changeMarkdownTextBrightness(by delta: Double, for role: MarkdownTextToneRole) {
        setMarkdownTextBrightness(settings.markdownBrightness(for: role) + delta, for: role)
    }

    func applyMarkdownTextBrightnessPreset(_ preset: MarkdownTextBrightnessPreset) {
        settings.applyMarkdownBrightnessPreset(preset)
    }

    func resetMarkdownTextBrightness(for role: MarkdownTextToneRole? = nil) {
        settings.resetMarkdownTextBrightness(for: role)
    }

    func changeTerminalFontSize(by delta: Double) {
        let range = Settings.terminalFontRange
        let size = min(range.upperBound, max(range.lowerBound, settings.terminalFontSize + delta))
        guard size != settings.terminalFontSize else { return }
        settings.terminalFontSize = size
        settings.save()
        terminals.applyFont(size: size, family: settings.terminalFontFamily, weight: settings.terminalFontWeight)
    }

    /// A font family picked in Settings for code; nil puts back the default face.
    func chooseCodeFont(_ family: String?) {
        guard family != settings.codeFontFamily else { return }
        settings.codeFontFamily = family
        settings.save()
        viewer.applyCodeFont()
        finder.applyCodeFont()
        references.applyCodeFont()
        selectionHistory.applyCodeFont()
        mergeSession?.applyCodeFont()
    }

    func chooseCodeFontMainWeight(_ weight: CodeFontWeight) {
        guard weight != settings.codeFontMainWeight else { return }
        settings.codeFontMainWeight = weight
        settings.save()
        viewer.applyCodeFont()
        finder.applyCodeFont()
        references.applyCodeFont()
        selectionHistory.applyCodeFont()
        mergeSession?.applyCodeFont()
    }

    func chooseCodeFontBoldWeight(_ weight: CodeFontWeight) {
        guard weight != settings.codeFontBoldWeight else { return }
        settings.codeFontBoldWeight = weight
        settings.save()
        viewer.applyCodeFont()
        finder.applyCodeFont()
        references.applyCodeFont()
        selectionHistory.applyCodeFont()
        mergeSession?.applyCodeFont()
    }

    func setCodeFontLigatures(_ enabled: Bool) {
        guard enabled != settings.codeFontLigatures else { return }
        settings.codeFontLigatures = enabled
        settings.save()
        viewer.applyCodeFont()
        finder.applyCodeFont()
        references.applyCodeFont()
        selectionHistory.applyCodeFont()
        mergeSession?.applyCodeFont()
    }

    /// A font family picked in Settings for terminals; nil puts back the default face.
    func chooseTerminalFont(_ family: String?) {
        guard family != settings.terminalFontFamily else { return }
        settings.terminalFontFamily = family
        settings.save()
        terminals.applyFont(size: settings.terminalFontSize, family: family, weight: settings.terminalFontWeight)
    }

    func chooseTerminalFontWeight(_ weight: CodeFontWeight) {
        guard weight != settings.terminalFontWeight else { return }
        settings.terminalFontWeight = weight
        settings.save()
        terminals.applyFont(size: settings.terminalFontSize, family: settings.terminalFontFamily, weight: weight)
    }

    func toggleSidebar() {
        applyLeftColumnsChange(sidebar: !sidebarVisible)
    }

    func toggleList() {
        let hiding = listVisible
        if !hiding && hasDisplayedMainWindowContent {
            suppressPassiveViewerSync = true
            currentProject?.suppressPassiveLogViewerSync = true
        }
        applyLeftColumnsChange(list: !hiding)
        if hiding, focusedListName != nil {
            viewer.focusCanvas()
        }
    }

    /// The custom list that has the keyboard, by the name it was given ("tree", "list", …).
    var focusedListName: String? {
        (window?.firstResponder as? KeyCatcher.CatcherView)?.identifier?.rawValue
    }

    /// ⌘0 / ⌘7 / ⌘8 / ⌘9: show that tool window, or hide the list if it is already showing it.
    func toggleTab(_ tab: ProjectTab) {
        if AppEnvironment.isAppStore && tab == .groups { return }
        guard let project = currentProject else { return }
        if listVisible, project.tab == tab {
            // As in the IDE: the first press brings the keyboard to the tool window, the next one hides it.
            let targetListName = tab == .files ? KeyboardListName.tree : KeyboardListName.list
            if focusedListName == targetListName {
                applyLeftColumnsChange(list: false)
                viewer.focusCanvas()
            } else if tab == .files {
                focusTree()
            } else {
                focusList()
            }
        } else {
            suppressListOpenDefaultTab = true
            applyLeftColumnsChange(list: true)
            suppressListOpenDefaultTab = false
            setTab(tab)
        }
    }

    /// ⌘1, the IDE's Project tool window: the file tree in the middle list column. Pressed again with the tree focused, it hides the column.
    func toggleFileTree() {
        guard let project = currentProject else {
            toggleSidebar()
            return
        }
        if listVisible, project.tab == .files, focusedListName == KeyboardListName.tree {
            applyLeftColumnsChange(list: false)
            viewer.focusCanvas()
        } else {
            focusTree()
        }
    }

    func focusTree(preserveMainContent: Bool? = nil) {
        guard let project = currentProject else { return }
        let hadMainContent = preserveMainContent ?? hasDisplayedMainWindowContent
        if !hadMainContent && !isAgentReplacingMainViewer {
            lastFocusedContentSurface = .viewer
        }
        project.hasUserChosenTab = true
        let wasExternal = externalRequest != nil
        if !hadMainContent {
            suppressPassiveViewerSync = false
            project.suppressPassiveLogViewerSync = false
            exitExternalFileMode()
        } else {
            suppressPassiveViewerSync = true
        }
        if !listVisible {
            suppressListOpenDefaultTab = true
            applyLeftColumnsChange(list: true)
            suppressListOpenDefaultTab = false
        }
        if project.tab != .files || (!hadMainContent && wasExternal) {
            pendingGroupHunkFocus = nil
            project.tab = .files
            if !hadMainContent {
                project.browsedPath = nil
                syncViewer()
            }
            schedulePersistLogState(for: project)
        }
        project.loadTree()
        treeFocusToken += 1
        KeyCatcher.pending = (treeFocusToken, CACurrentMediaTime())
    }

    func toggleMaximizeViewer() {
        suppressListVisiblePersistence = true
        suppressListOpenDefaultTab = true
        defer {
            suppressListOpenDefaultTab = false
            suppressListVisiblePersistence = false
        }
        if let saved = panelsBeforeMaximize, !sidebarVisible, !listVisible {
            panelsBeforeMaximize = nil
            applyLeftColumnsChange(sidebar: saved.sidebar, list: saved.list)
            if listVisible, currentProject?.tab == .files {
                currentProject?.loadTree()
            }
        } else {
            panelsBeforeMaximize = (sidebarVisible, listVisible)
            applyLeftColumnsChange(sidebar: false, list: false)
        }
    }

    func focusList(preserveContentFocus: Bool = false) {
        if !preserveContentFocus && !isAgentReplacingMainViewer {
            lastFocusedContentSurface = .viewer
        }
        if !listVisible { applyLeftColumnsChange(list: true) }
        listFocusToken += 1
        KeyCatcher.pending = (listFocusToken, CACurrentMediaTime())
    }

    func focusViewer() {
        lastFocusedContentSurface = .viewer
        viewer.focusCanvas()
    }

    /// Closes only the currently open file/diff/external-file in `viewer` and clears list/tree selection so it does not reopen.
    @discardableResult
    func closeCurrentViewerDocument() -> Bool {
        suppressPassiveViewerSync = false
        currentProject?.suppressPassiveLogViewerSync = false
        let hasViewerTarget = viewer.request != nil
            || externalRequest != nil
            || currentProject?.browsedPath != nil
        guard hasViewerTarget else { return false }
        if viewer.findVisible {
            viewer.hideFind()
        }
        viewer.selectionOverlay = nil
        viewer.highlightedGroupHunks = nil
        pendingGroupHunkFocus = nil
        exitExternalFileMode()
        if let project = currentProject {
            project.browsedPath = nil
            if project.turnChanges != nil {
                project.turnChangesSelectedID = nil
            }
            if project.comparison != nil {
                project.compareSelectedID = nil
            }
            project.selectedChangeID = nil
            project.selectedChangeIDs.removeAll()
            project.selectedCommitFileID = nil
            project.selectedGroupRowID = nil
            if let session = project.activeAIGroupSession {
                project.mutateAIGroupSession(id: session.id) { s in
                    s.selectedGroupFilePath = nil
                    s.selectedGroupHunkIndex = nil
                }
            }
            if project.treeSelectedID?.hasPrefix("f:") == true {
                project.treeSelectedID = nil
            }
            project.treeSelectedIDs.removeAll()
            project.syncActiveLogTabFromLive()
            schedulePersistLogState(for: project)
            schedulePersistFileCache(for: project)
        }
        viewer.clear()
        returnToReplaceAgentSessionAfterClosingViewerIfNeeded()
        return true
    }

    private func viewerResponderOwnsDirectFocus(in targetWindow: NSWindow?) -> Bool {
        guard let responderView = targetWindow?.firstResponder as? NSView else { return false }
        if let container = viewer.container, responderView.isDescendant(of: container) {
            return true
        }
        return responderView is NSTableView || responderView is NSOutlineView || responderView is KeyCatcher.CatcherView
    }

    private func agentResponderOwnsDirectFocus(in targetWindow: NSWindow?) -> Bool {
        if agentWorkspace.isMainComposerFocused || agentWorkspace.isSideChatComposerFocused {
            return true
        }
        return targetWindow?.firstResponder is AlmaComposerEditor.TextView
    }

    /// Handles `⌘W` by closing only the active modal/terminal/merge/file/diff/agent-session target,
    /// never closing the main or detached application window itself.
    @discardableResult
    func closeActiveTargetWithCommandW(keyWindow explicitKeyWindow: NSWindow? = nil) -> CommandWTargetKind {
        if terminals.closeFocused() {
            return .terminal
        }

        let effectiveKeyWindow = explicitKeyWindow ?? NSApp.keyWindow
        let detachedWindow = agentServices?.detachedWindowController?.window

        if let effectiveKeyWindow,
           effectiveKeyWindow !== window,
           effectiveKeyWindow !== detachedWindow {
            if let sheetParent = effectiveKeyWindow.sheetParent {
                sheetParent.endSheet(effectiveKeyWindow)
            } else {
                effectiveKeyWindow.performClose(nil)
            }
            return .secondaryWindowOrSheet
        }

        if let effectiveKeyWindow,
           let detachedWindow,
           effectiveKeyWindow === detachedWindow {
            switch agentWorkspace.closeActiveSession() {
            case .closedImagePreview: return .imagePreview
            case .closedSubagentPreview: return .subagentPreview
            case .closedProjectPicker: return .projectPicker
            case .closedSideChat, .closedDraft, .closedThread: return .agentSession
            case .none: return .none
            }
        }

        if popup != nil {
            dismissPopup()
            return .popup
        }

        if !AppEnvironment.isAppStore,
           agentWorkspace.layoutMode != .detachedWindow,
           agentWorkspace.activeImagePreview != nil {
            agentWorkspace.activeImagePreview = nil
            return .imagePreview
        }

        if !AppEnvironment.isAppStore,
           agentWorkspace.layoutMode != .detachedWindow,
           agentWorkspace.activeSubagentPreview != nil {
            agentWorkspace.activeSubagentPreview = nil
            return .subagentPreview
        }

        if mergeSession != nil {
            requestCloseMergeSession()
            return .mergeSession
        }

        if !AppEnvironment.isAppStore,
           agentWorkspace.layoutMode != .detachedWindow,
           agentPaneVisible,
           settings.agentLayoutMode == .replaceViewer {
            let outcome = agentWorkspace.closeActiveSession()
            switch outcome {
            case .closedImagePreview:
                return .imagePreview
            case .closedSubagentPreview:
                return .subagentPreview
            case .closedProjectPicker:
                return .projectPicker
            case .closedSideChat:
                return .agentSession
            case .closedDraft, .closedThread:
                hideIntegratedAgentPaneFromCommandW()
                return .agentSession
            case .none:
                hideIntegratedAgentPaneFromCommandW()
                return .agentPane
            }
        }

        let hasViewerTarget = viewer.request != nil
            || externalRequest != nil
            || currentProject?.browsedPath != nil
        let isRightPaneAgentVisible = !AppEnvironment.isAppStore
            && agentPaneVisible
            && settings.agentLayoutMode == .rightPane
        let hasOpenAgentSession = isRightPaneAgentVisible && (
            agentWorkspace.hasActiveSideChat
                || agentWorkspace.activeDraft != nil
                || agentWorkspace.selectedThread != nil
        )

        if isRightPaneAgentVisible {
            let agentFocused = agentResponderOwnsDirectFocus(in: effectiveKeyWindow)
            let viewerFocused = viewerResponderOwnsDirectFocus(in: effectiveKeyWindow)
            let preferAgent = agentFocused || (!viewerFocused && lastFocusedContentSurface == .agent && (hasOpenAgentSession || !hasViewerTarget))
            if preferAgent {
                switch agentWorkspace.closeActiveSession() {
                case .closedImagePreview:
                    return .imagePreview
                case .closedSubagentPreview:
                    return .subagentPreview
                case .closedProjectPicker:
                    return .projectPicker
                case .closedSideChat:
                    return .agentSession
                case .closedDraft, .closedThread:
                    return .agentSession
                case .none:
                    hideIntegratedAgentPaneFromCommandW()
                    return .agentPane
                }
            }
        }

        if closeCurrentViewerDocument() {
            return .viewerDocument
        }

        if isRightPaneAgentVisible {
            switch agentWorkspace.closeActiveSession() {
            case .closedImagePreview:
                return .imagePreview
            case .closedSubagentPreview:
                return .subagentPreview
            case .closedProjectPicker:
                return .projectPicker
            case .closedSideChat:
                return .agentSession
            case .closedDraft, .closedThread:
                return .agentSession
            case .none:
                hideIntegratedAgentPaneFromCommandW()
                return .agentPane
            }
        }

        return .none
    }

    // MARK: Vim

    var vimModeEnabled: Bool {
        get { viewer.vimModeEnabled }
        set { viewer.setVimMode(newValue) }
    }

    func expandSelection() {
        viewer.expandSelection()
    }

    func shrinkSelection() {
        viewer.shrinkSelection()
    }

    func handleVimAction(_ action: VimAction, line: Int, column: Int) {
        switch action {
        case .goToDefinition:
            smartLSPNavigate(line: line, character: column)
        case .goToTypeDefinition:
            goToTypeDefinition(atLine: line, utf16Column: column)
        case .goToImplementation:
            goToImplementation(atLine: line, utf16Column: column)
        case .findReferences:
            findAllReferences(atLine: line, utf16Column: column)
        case .goToFile:
            showQuickOpen(.files)
        case .goToSymbol:
            showQuickOpen(.symbols)
        case .searchEverywhere:
            showQuickOpen(.all)
        case .findAction:
            showQuickOpen(.actions)
        case .gitPull:
            pull()
        case .gitPush:
            push()
        case .toggleGitGraph:
            toggleGitGraph()
        case .toggleMaximizeViewer:
            toggleMaximizeViewer()
        case .locateInTree:
            locateInTree()
        case .toggleFileTree:
            toggleFileTree()
        case .navigateBack:
            navigateBack()
        case .navigateForward:
            navigateForward()
        case .focusLeftPane:
            if currentProject?.tab == .files {
                focusTree()
            } else {
                focusList()
            }
        case .focusRightPane:
            focusViewer()
        case .quit:
            if popup != nil {
                dismissPopup()
            } else if viewer.findVisible {
                viewer.hideFind()
            } else if externalRequest != nil {
                exitExternalFileMode()
                syncViewer()
            } else {
                viewer.onExit?()
            }
        default:
            break
        }
    }

    // MARK: Popups

    func present(_ kind: Popup) {
        if popup == nil { responderBeforePopup = window?.firstResponder }
        // Another popup over an unanswered question cancels the question, so whoever asked hears back.
        if popup == .dialog, kind != .dialog, let request = dialog {
            dialog = nil
            request.onCancel()
        }
        if popup == .rebindThreadProjectPicker, kind != .rebindThreadProjectPicker,
           let pending = agentWorkspace.pendingThreadWorktreeRebind {
            agentWorkspace.pendingThreadWorktreeRebind = nil
            agentWorkspace.onCancelThreadWorktreeRebind?(pending.id)
        }
        if popup == .gitGraph, kind != .gitGraph { gitGraph.release() }
        if popup == .references, kind != .references { references.release() }
        if popup == .fileSymbols, kind != .fileSymbols { fileSymbols.release() }
        if popup == .selectionHistory, kind != .selectionHistory { selectionHistory.release() }
        popup = kind
    }

    func dismissPopup(restoreFocus: Bool = true) {
        guard popup != nil else { return }
        let unanswered = popup == .dialog ? dialog : nil
        let cancelledRebind = popup == .rebindThreadProjectPicker ? agentWorkspace.pendingThreadWorktreeRebind : nil
        if popup == .rebindThreadProjectPicker {
            agentWorkspace.pendingThreadWorktreeRebind = nil
        }
        if popup == .gitGraph { gitGraph.release() }
        if popup == .references { references.release() }
        if popup == .fileSymbols { fileSymbols.release() }
        if popup == .selectionHistory { selectionHistory.release() }
        dialog = nil
        popup = nil
        window?.undoManager?.removeAllActions()
        let previousResponder = responderBeforePopup
        responderBeforePopup = nil
        if restoreFocus {
            if let responder = previousResponder as? NSView, responder.window != nil {
                window?.makeFirstResponder(responder)
            } else {
                viewer.focusCanvas()
            }
        } else if let firstView = window?.firstResponder as? NSView {
            let isFieldEditor = (firstView as? NSTextView)?.isFieldEditor == true
            if isFieldEditor || firstView !== previousResponder {
                // Resign popup field editor immediately so its fade-out removal never resets firstResponder later.
                window?.makeFirstResponder(nil)
            }
        }
        unanswered?.onCancel()
        if let cancelledRebind {
            agentWorkspace.onCancelThreadWorktreeRebind?(cancelledRebind.id)
        }
        clearDeliveredNotificationsForActiveAgentThreadIfVisible()
    }

    func showQuickOpen(_ scope: QuickOpenModel.Scope) {
        let effectiveScope: QuickOpenModel.Scope = (scope == .threads && AppEnvironment.isAppStore) ? .all : scope
        let allowsWithoutProject = effectiveScope == .actions
            || effectiveScope == .threads
            || (effectiveScope == .all && !AppEnvironment.isAppStore)
        guard currentProject != nil || allowsWithoutProject else {
            presentAddProject()
            return
        }
        if effectiveScope == .threads, window?.isKeyWindow != true {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if popup == .quickOpen, quickOpen.scope == effectiveScope {
            dismissPopup()
            return
        }
        quickOpen.prepare(scope: effectiveScope)
        present(.quickOpen)
    }

    /// Shortcut (`⌘⇧P`): presents a searchable Project / Worktree picker and switches main-window focus to the chosen project.
    func presentProjectSwitcher() {
        if window?.isKeyWindow != true {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if popup == .projectPicker {
            dismissPopup()
            return
        }
        projectPickerFocusToken += 1
        present(.projectPicker)
    }

    /// Builds hierarchical `WorkspaceProjectItem` snapshots for the project switcher and Agent workspace.
    func workspaceProjectItemsSnapshot() -> [WorkspaceProjectItem] {
        projects.map { proj in
            let ownerPath = iconOwnerPath(for: proj)
            return WorkspaceProjectItem(
                id: proj.id,
                name: proj.name,
                branch: proj.branchLabel,
                path: proj.url.path,
                isWorktree: proj.worktreeOf != nil,
                parentID: proj.worktreeOf,
                changesCount: proj.changes.count,
                customIconData: settings.projectCustomIconData(forRepoPath: ownerPath)
            )
        }
    }

    func showFindInPath() {
        guard currentProject != nil else { return }
        let selected = viewer.container?.canvas.selectedText()
        finder.prepare(seed: selected.flatMap { $0.contains("\n") || $0.isEmpty ? nil : $0 })
        present(.findInPath)
    }

    func showFileSymbols() {
        if popup == .fileSymbols {
            dismissPopup()
            return
        }
        guard viewer.isTextDocument else { return }
        fileSymbols.prepare()
        present(.fileSymbols)
    }

    func showToast(_ text: String, action: ToastAction? = nil, duration: TimeInterval? = nil) {
        toastWork?.cancel()
        let resolvedDuration = max(0.5, duration ?? (action == nil ? 2.6 : 6.0))
        let currentID = UUID()
        toastID = currentID
        toastDuration = resolvedDuration
        toastAction = action
        withAnimation(.snappy(duration: 0.2)) { toast = text }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.toastID == currentID else { return }
            withAnimation(.easeOut(duration: 0.25)) { self.toast = nil }
            self.toastAction = nil
        }
        toastWork = work
        // Long enough to reach for the button when there is one.
        DispatchQueue.main.asyncAfter(deadline: .now() + resolvedDuration, execute: work)
    }

    func dismissToast() {
        toastWork?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { toast = nil }
        toastAction = nil
    }

    // MARK: File actions

    var currentFileURL: URL? {
        viewer.request.map { $0.root.appendingPathComponent($0.path) }
    }

    func copyPathString(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(L("Copied \(text)", "已复制 \(text)"))
    }

    func resolvedViewerPaths() -> ResolvedProjectPaths? {
        guard let request = viewer.request else { return nil }
        return ProjectPathResolver.resolve(request: request, activeRepoURL: currentProject?.url)
    }

    func copyRelativePath(withLine: Bool = false) {
        guard let resolved = resolvedViewerPaths() else { return }
        let line = (withLine && viewer.isTextDocument) ? viewer.container?.canvas.currentLineNumber() : nil
        guard let text = resolved.formatted(relative: true, lineNumber: line) else {
            showToast(L("File is outside the current project", "文件不在当前工程目录内"))
            return
        }
        copyPathString(text)
    }

    func copyAbsolutePath(withLine: Bool = false) {
        guard let resolved = resolvedViewerPaths() else { return }
        let line = (withLine && viewer.isTextDocument) ? viewer.container?.canvas.currentLineNumber() : nil
        guard let text = resolved.formatted(relative: false, lineNumber: line) else { return }
        copyPathString(text)
    }

    func addCopyPathMenuItems(for resolved: ResolvedProjectPaths, to menu: NSMenu) {
        let relativeItem = ClosureMenuItem(L("Copy Relative Path", "复制相对工程路径")) { [weak self] in
            guard let relative = resolved.relativePath else { return }
            self?.copyPathString(relative)
        }
        relativeItem.isEnabled = resolved.relativePath != nil
        menu.addItem(relativeItem)

        menu.addItem(ClosureMenuItem(L("Copy Absolute Path", "复制绝对路径")) { [weak self] in
            self?.copyPathString(resolved.absolutePath)
        })
    }

    func addCopyPathMenuItems(forProjectPath path: String, in project: Project, to menu: NSMenu) {
        addCopyPathMenuItems(for: ProjectPathResolver.resolve(path: path, in: project.url), to: menu)
    }

    func revealInFinder() {
        guard let url = currentFileURL else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
        }
    }

    func canOpenFileWithDefaultApp(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    /// True when the viewer is showing a directly opened file that exists on disk.
    var canOpenCurrentFileWithDefaultApp: Bool {
        let _ = currentFileDiskCheckRevision
        guard let request = viewer.request, request.isDirectFile else { return false }
        var hasher = Hasher()
        if let project = currentProject, request.root == project.url {
            hasher.combine(project.status.headOID)
            hasher.combine(project.changes.count)
        }
        hasher.combine(viewer.document != nil)
        hasher.combine(viewer.isLoading)
        let stamp = hasher.finalize()
        let optimistic = viewer.document != nil
        return cachedCurrentFileExistsOnDisk(path: request.fileURL.path, stamp: stamp, optimistic: optimistic)
    }

    @discardableResult
    func openFileWithDefaultApp(_ url: URL) -> Bool {
        if viewer.isDirty, viewer.request?.fileURL.standardizedFileURL == url.standardizedFileURL {
            viewer.saveNow()
        }
        guard canOpenFileWithDefaultApp(at: url) else {
            showToast(L("File not found on disk", "磁盘上找不到该文件"))
            return false
        }
        guard openWithDefaultApplication(url) else {
            showToast(L("Could not open \(url.lastPathComponent) with default app", "无法使用默认程序打开 \(url.lastPathComponent)"))
            return false
        }
        return true
    }

    @discardableResult
    func openCurrentFileWithDefaultApp() -> Bool {
        guard let url = currentFileURL else { return false }
        return openFileWithDefaultApp(url)
    }

    @discardableResult
    func addOpenWithDefaultAppMenuItem(for url: URL, to menu: NSMenu) -> Bool {
        guard canOpenFileWithDefaultApp(at: url) else { return false }
        menu.addItem(ClosureMenuItem(L("Open with Default App", "使用默认程序打开")) { [weak self] in
            self?.openFileWithDefaultApp(url)
        })
        return true
    }

    func fileRenameProblem(newName: String, currentPath: String, in project: Project) -> String? {
        let currentURL = project.url.appendingPathComponent(currentPath)
        let currentName = currentURL.lastPathComponent
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return L("Enter a file name.", "请输入文件名。")
        }
        if trimmed == "." || trimmed == ".." {
            return L("Invalid file name.", "无效的文件名。")
        }
        if trimmed.contains("/") || trimmed.contains(":") || trimmed.contains("\0") {
            return L("File name cannot contain / or :.", "文件名不能包含 / 或 :。")
        }
        if trimmed == currentName {
            return nil
        }
        let destURL = currentURL.deletingLastPathComponent().appendingPathComponent(trimmed)
        if FileManager.default.fileExists(atPath: destURL.path) {
            let sameID: Bool = {
                guard let oldID = (try? currentURL.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject,
                      let newID = (try? destURL.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject else {
                    return trimmed.lowercased() == currentName.lowercased()
                }
                return oldID.isEqual(newID)
            }()
            if !sameID {
                return L("“\(trimmed)” already exists.", "“\(trimmed)”已存在。")
            }
        }
        return nil
    }

    func promptRenameFile(path: String, in project: Project) {
        let url = project.url.appendingPathComponent(path)
        guard canOpenFileWithDefaultApp(at: url) else {
            showToast(L("File not found on disk", "磁盘上找不到该文件"))
            return
        }
        let currentName = url.lastPathComponent
        var request = DialogRequest(
            style: .info,
            symbol: "pencil",
            title: L("Rename \(currentName)", "重命名 \(currentName)"),
            message: "",
            confirmTitle: L("Rename", "重命名")
        )
        request.input = .init(
            placeholder: L("File name", "文件名"),
            text: currentName,
            problem: { [weak self] name in
                self?.fileRenameProblem(newName: name, currentPath: path, in: project)
            }
        )
        request.onSubmit = { [weak self] name in
            self?.renameFile(at: path, to: name, in: project)
        }
        ask(request)
    }

    @discardableResult
    func renameFile(at path: String, to rawName: String, in project: Project) -> Bool {
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldURL = project.url.appendingPathComponent(path)
        let oldName = oldURL.lastPathComponent
        guard newName != oldName else { return false }
        if let problem = fileRenameProblem(newName: newName, currentPath: path, in: project) {
            showToast(problem)
            return false
        }
        guard canOpenFileWithDefaultApp(at: oldURL) else {
            showToast(L("File not found on disk", "磁盘上找不到该文件"))
            return false
        }
        if viewer.isDirty, viewer.request?.fileURL.standardizedFileURL == oldURL.standardizedFileURL {
            viewer.saveNow()
        }
        let parentPath = (path as NSString).deletingLastPathComponent
        let newPath = parentPath.isEmpty ? newName : "\(parentPath)/\(newName)"
        let newURL = project.url.appendingPathComponent(newPath)
        do {
            try FileManager.default.moveItem(at: oldURL, to: newURL)
        } catch {
            showFailure(L("Could not rename \(oldName)", "无法重命名 \(oldName)"), error)
            return false
        }
        project.invalidateFiles()
        project.refresh()
        project.loadTree()
        let oldID = TreeRow.fileID(path)
        let newID = TreeRow.fileID(newPath)
        if project.treeSelectedID == oldID {
            project.treeSelectedID = newID
        }
        if project.treeSelectedIDs.remove(oldID) != nil {
            project.treeSelectedIDs.insert(newID)
        }
        if viewer.request?.root == project.url, viewer.request?.path == path, viewer.request?.source == .file {
            openFile(in: project, path: newPath, line: nil)
        }
        showToast(L("Renamed \(oldName) to \(newName)", "已将 \(oldName) 重命名为 \(newName)"))
        return true
    }

    @discardableResult
    func addRenameFileMenuItem(for path: String, in project: Project, to menu: NSMenu) -> Bool {
        let url = project.url.appendingPathComponent(path)
        guard canOpenFileWithDefaultApp(at: url) else { return false }
        menu.addItem(ClosureMenuItem(L("Rename…", "重命名…")) { [weak self] in
            self?.promptRenameFile(path: path, in: project)
        })
        return true
    }

    /// ⌥⌘T: types the file on screen — with the selected lines, if any — into the terminal, ready to hand to an agent.
    func insertReferenceInTerminal() {
        guard let project = currentProject, let request = viewer.request, request.root == project.url else { return }
        var text = Shell.quote(request.path)
        if let lines = viewer.container?.canvas.selectedLineRange() {
            text += lines.count > 1 ? ":\(lines.lowerBound)-\(lines.upperBound)" : ":\(lines.lowerBound)"
        }
        terminals.type(text + " ", in: project)
    }

    func viewerContextMenu() -> NSMenu? {
        guard viewer.request != nil else { return nil }
        let menu = NSMenu()
        if let canvas = viewer.container?.canvas, let sticky = canvas.contextStickyLine {
            menu.addItem(ClosureMenuItem(L("Jump to Line \(sticky.line + 1)", "跳转到第 \(sticky.line + 1) 行")) { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                self.viewer.canvas(canvas, didClickStickyLine: sticky.line, side: sticky.side, slotIndex: 0)
            })
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(L("Hide Sticky Lines", "隐藏粘性行")) { [weak self] in
                self?.viewer.setStickyLines(false)
            })
            return menu
        }
        if AppEnvironment.hasLSP,
           let canvas = viewer.container?.canvas,
           canvas.isLSPEnabled,
           let target = canvas.contextLSPSymbol {
            menu.addItem(ClosureMenuItem(L("Go to Definition", "跳转到声明")) { [weak self] in
                self?.goToDefinition(atLine: target.line, utf16Column: target.utf16Column)
            })
            menu.addItem(ClosureMenuItem(L("Go to Implementation", "跳转到实现")) { [weak self] in
                self?.goToImplementation(atLine: target.line, utf16Column: target.utf16Column)
            })
            menu.addItem(ClosureMenuItem(L("Go to Type Definition", "跳转到类型定义")) { [weak self] in
                self?.goToTypeDefinition(atLine: target.line, utf16Column: target.utf16Column)
            })
            menu.addItem(ClosureMenuItem(L("Find All References", "查找所有引用")) { [weak self] in
                self?.findAllReferences(atLine: target.line, utf16Column: target.utf16Column)
            })
            menu.addItem(.separator())
        }
        if let canvas = viewer.container?.canvas, canvas.editSelection != nil {
            menu.addItem(ClosureMenuItem(L("Cut", "剪切")) { [weak canvas] in canvas?.cut(nil) })
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak canvas] in canvas?.copy(nil) })
            if NSPasteboard.general.availableType(from: [.string]) != nil {
                menu.addItem(ClosureMenuItem(L("Paste", "粘贴")) { [weak canvas] in canvas?.paste(nil) })
            }
            menu.addItem(.separator())
        } else if viewer.container?.canvas.selectedText() != nil {
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak self] in self?.viewer.container?.canvas.copy(nil) })
            menu.addItem(.separator())
        }
        if let project = currentProject, let change = viewerChange(in: project) {
            var added = false
            if viewer.canRevertHunks, let hunk = viewer.container?.canvas.contextHunk {
                menu.addItem(ClosureMenuItem(L("Rollback This Change", "回滚这一处变更")) { [weak self] in self?.rollbackHunk(hunk) })
                added = true
            }
            if Self.canRollback(change) {
                menu.addItem(ClosureMenuItem(L("Rollback File…", "回滚整个文件…")) { [weak self] in self?.rollback([change], in: project) })
                added = true
            }
            if Self.canDelete(change) {
                menu.addItem(ClosureMenuItem(L("Delete File…", "删除文件…")) { [weak self] in self?.delete([change], in: project) })
                added = true
            }
            if added { menu.addItem(.separator()) }
            if addCommitPickItems(to: menu, project: project) { menu.addItem(.separator()) }
        }
        if let project = currentProject { addHistoryItems(to: menu, project: project) }
        if canOpenCurrentFile {
            menu.addItem(ClosureMenuItem(L("Open File Content", "直接打开当前文件内容")) { [weak self] in self?.openCurrentFile() })
        } else if canShowDiffForCurrentFile {
            menu.addItem(ClosureMenuItem(L("Show Diff", "查看差异")) { [weak self] in self?.showDiffForCurrentFile() })
        }
        menu.addItem(ClosureMenuItem(L("Select in File Tree", "在文件树中定位")) { [weak self] in self?.locateInTree() })
        if AppEnvironment.hasTerminal {
            menu.addItem(ClosureMenuItem(L("Insert Path into Terminal", "把路径插入终端")) { [weak self] in self?.insertReferenceInTerminal() })
        }
        if let url = currentFileURL {
            addOpenWithDefaultAppMenuItem(for: url, to: menu)
        }
        menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) { [weak self] in self?.revealInFinder() })
        menu.addItem(.separator())
        if let resolved = resolvedViewerPaths() {
            addCopyPathMenuItems(for: resolved, to: menu)
            if viewer.isTextDocument {
                let relativeLineItem = ClosureMenuItem(L("Copy Relative Path with Line Number", "复制相对工程路径和行号")) { [weak self] in
                    self?.copyRelativePath(withLine: true)
                }
                relativeLineItem.isEnabled = resolved.relativePath != nil
                menu.addItem(relativeLineItem)

                menu.addItem(ClosureMenuItem(L("Copy Absolute Path with Line Number", "复制绝对路径和行号")) { [weak self] in
                    self?.copyAbsolutePath(withLine: true)
                })
            }
        }
        return menu
    }
}
