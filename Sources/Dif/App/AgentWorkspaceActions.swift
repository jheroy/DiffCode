import AppKit
import Foundation
import SwiftUI

/// Coalesces high-frequency streaming deltas (`messageDelta`, `thinkingDelta`, non-terminal `toolCallUpdated`)
/// into ~30Hz batches while preserving strict event ordering before any discrete lifecycle event.
struct StreamingDeltaCoalescer: Sendable {
    struct Entry: Sendable {
        let threadID: UUID
        let turnID: UUID
        var delta: ProviderStreamDelta
    }

    private(set) var pending: [Entry] = []

    var isEmpty: Bool { pending.isEmpty }

    static func isCoalescable(_ delta: ProviderStreamDelta) -> Bool {
        switch delta {
        case .messageDelta, .thinkingDelta:
            return true
        case .toolCallUpdated(_, _, let status, _, _):
            return !status.isTerminal
        case .subagentChildEvent(_, _, let payload):
            switch payload {
            case .messageDelta, .thinkingDelta:
                return true
            case .toolCallUpdated(_, _, let status, _, _):
                return !status.isTerminal
            default:
                return false
            }
        default:
            return false
        }
    }

    mutating func append(threadID: UUID, turnID: UUID, delta: ProviderStreamDelta) {
        if let lastIndex = pending.indices.last,
           pending[lastIndex].threadID == threadID,
           pending[lastIndex].turnID == turnID {
            switch (pending[lastIndex].delta, delta) {
            case (.messageDelta(let existing), .messageDelta(let incoming)):
                pending[lastIndex].delta = .messageDelta(existing + incoming)
                return
            case (.thinkingDelta(let existing), .thinkingDelta(let incoming)):
                pending[lastIndex].delta = .thinkingDelta(existing + incoming)
                return
            default:
                break
            }
        }
        pending.append(Entry(threadID: threadID, turnID: turnID, delta: delta))
    }

    mutating func drain() -> [Entry] {
        guard !pending.isEmpty else { return [] }
        let drained = pending
        pending.removeAll(keepingCapacity: true)
        return drained
    }
}

/// Thread-safe monotonic sequence generator used to prevent out-of-order background progress callbacks
/// from reverting or resurrecting transient timeline indicators.
private final class SkillExtractionProgressSequencer: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        counter &+= 1
        return counter
    }
}

/// Payload dispatched to `MacDeviceService` (or test hooks) for local macOS notifications.
struct LocalNotificationPayload: Equatable, Sendable {
    let title: String
    let body: String
    let identifier: String
    let threadID: UUID?
    let showInForeground: Bool
}

/// Holds a source thread's completion notification while auto-review eligibility is evaluated
/// or while an automatic code review workflow (including any source-session fix-and-reverify turns) runs.
struct DeferredAutoReviewCompletionNotification: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case awaitingEvaluation
        case reviewRunning(taskToken: UInt64, reviewThreadID: UUID?)
    }

    var sourceThreadID: UUID
    var sourceTurnID: UUID
    var threadTitle: String
    var sourcePreview: String
    var phase: Phase
    var observedDesktopBanner: Bool = false
    var observedDirectNotify: Bool = false
    var isAppActiveOverride: Bool? = nil
    var windowVisibleOverride: Bool? = nil
}

/// Deterministic per-turn outcome of auto-review gating so out-of-order `.turnFinished` banners
/// and `DirectNotifyHook` callbacks converge without duplicate or dropped pushes.
enum AutoReviewNotificationTurnOutcome: Equatable, Sendable {
    case skipped
    case superseded
    case handledByAutoReview
}

/// Terminal outcome passed when an auto-review workflow finishes and settles its deferred completion push.
enum AutoReviewFinalNotificationOutcome: Equatable, Sendable {
    case completed(reviewMarkdown: String, reviewThreadID: UUID?)
    case failed(message: String, reviewThreadID: UUID?)
    case noChangesToReview
}

/// Coordinates Direct-edition agent orchestration, Connect server/relay, scheduler, skills, and device hooks.
@MainActor
final class AgentServicesCoordinator {
    enum ChangedFilesAITaskKind: Hashable, Sendable {
        case review
        case commitMessage
        case aiCommit
        case commitDraft
    }

    struct ChangedFilesAITaskKey: Hashable, Sendable {
        let threadID: UUID
        let kind: ChangedFilesAITaskKind
    }

    let authService = ConnectAuthService()
    let relayService: CloudRelayAndNotifyService
    let orchestration: OrchestrationEngine
    let sessionShareService: SessionShareService
    let terminalManager = ConnectTerminalManager()
    var rpcRouter: EffectRPCRouter?
    var httpServer: ConnectHTTPServer?
    var cliControlServer: LocalCLIControlServer?
    var detachedWindowController: AgentDetachedWindowController?
    var eventStreamTask: Task<Void, Never>?
    var sessionShareEventTask: Task<Void, Never>?
    var deltaCoalescer = StreamingDeltaCoalescer()
    var deltaFlushTask: Task<Void, Never>?
    var lastDeltaFlushAt: Date = .distantPast
    var keepAwakeToken: UUID?
    var wasAnyTurnActive = false
    var activeConnectPort: UInt16 = 0
    var hasStarted = false
    var hasCompletedBootstrap = false
    var callbacksWired = false
    var pendingNotificationThreadID: UUID?
    var openThreadNavigationToken: UInt64 = 0
    var openThreadNavigationTask: Task<Void, Never>?
    var hydratingThreadTasks: [UUID: Task<AgentThreadRecord?, Never>] = [:]
    var titleGenerationEpochByThread: [UUID: Int] = [:]
    var titleGenerationTaskByThread: [UUID: Task<Void, Never>] = [:]
    var pendingModelSelectionByThreadID: [UUID: (token: UUID, selection: ModelSelection, task: Task<Void, Never>)] = [:]
    var pendingOptimisticTurnsByThreadID: [UUID: AgentTurnRecord] = [:]
    var pendingOptimisticSteerItemsByThreadID: [UUID: [(turnID: UUID?, item: AgentTurnItem)]] = [:]
    var pendingWorktreeRenameThreadIDs: Set<UUID> = []
    var inflightForkSourceThreadIDs: Set<UUID> = []
    var pendingRestoreRebindQueue: [(threadID: UUID, missingPath: String?)] = []
    var activeRestoreRebindThreadID: UUID? = nil
    var quotaIdleRefreshTask: Task<Void, Never>?
    var orphanAttachmentCleanupTask: Task<Void, Never>?
    var isRunningMaintenanceCleanup = false
    var wakeObserverTask: Task<Void, Never>?
    var dayChangedObserverTask: Task<Void, Never>?
    var inFlightDailyResetThreadIDs: Set<UUID> = []
    var activeScheduledTaskThreadIDs: [UUID: UUID] = [:]
    var lastQuotaRefreshAt: Date = .distantPast
    var lastAgentTurnActivityAt: Date = Date()
    var workspaceSlashSyncTask: Task<Void, Never>?
    var activeSlashWorkspaceKey: String?
    var changedFilesAITasks: [ChangedFilesAITaskKey: (token: UInt64, task: Task<Void, Never>)] = [:]
    var nextChangedFilesAITaskToken: UInt64 = 0
    /// Tracks the latest turn ID already covered by a manual or automatic changed-files review for each thread.
    var lastReviewedTurnIDByThread: [UUID: UUID] = [:]
    var skillExtractionTasksByThreadID: [UUID: Task<Void, Never>] = [:]
    var savingExtractedSkillTurnKeys: Set<String> = []
    var activeSkillExtractionProgressByTurnID: [UUID: (runToken: UInt64, lastSequence: UInt64)] = [:]
    var nextSkillExtractionRunToken: UInt64 = 0
    var changedFilesHunkPreviewTasks: [UUID: (token: UInt64, task: Task<Void, Never>)] = [:]
    var nextChangedFilesHunkPreviewToken: UInt64 = 0
    var systemIdleTimeProvider: any SystemIdleTimeProviding
    var recentNotificationDecisions: [String: (decision: NotificationRoutingDecision, decidedAt: Date)] = [:]
    var dispatchedTerminalDirectNotifyTurnIDs: Set<UUID> = []
    var dispatchedTerminalDirectNotifyOrder: [UUID] = []
    var deferredAutoReviewNotificationsByThreadID: [UUID: DeferredAutoReviewCompletionNotification] = [:]
    var autoReviewNotificationOutcomeByTurnID: [UUID: AutoReviewNotificationTurnOutcome] = [:]
    var autoReviewNotificationOutcomeOrder: [UUID] = []
    var suppressedAutoReviewBannerTurnIDs: Set<UUID> = []
    var suppressedAutoReviewBannerOrder: [UUID] = []
    var guestApprovalRelayThreadIDs: Set<UUID> = []
    var localNotificationSender: (@MainActor @Sendable (LocalNotificationPayload) async -> Void)?

    init(
        settings: Settings,
        relayService: CloudRelayAndNotifyService? = nil,
        systemIdleTimeProvider: any SystemIdleTimeProviding = MacSystemIdleTimeProvider()
    ) {
        let relayConfig = settings.relayConfiguration
        let relay = relayService ?? CloudRelayAndNotifyService(
            authService: authService,
            relayConfig: relayConfig,
            environmentCredential: relayConfig.environmentCredential
        )
        self.relayService = relay
        self.systemIdleTimeProvider = systemIdleTimeProvider
        let engine = OrchestrationEngine(
            driverLookup: { kind in
                await ProviderRegistry.shared.driver(for: kind)
            },
            configLookup: { kind, instanceID in
                await ProviderRegistry.shared.config(for: kind, instanceID: instanceID)
            }
        )
        self.orchestration = engine
        self.sessionShareService = SessionShareService(
            orchestration: engine,
            policyProvider: {
                await MainActor.run {
                    SessionShareRuntimePolicy(
                        defaultRiskModelSelection: Settings.shared.sessionShareRiskModelSelection,
                        customRiskRulesPrompt: Settings.shared.sessionShareRiskPrompt
                    )
                }
            }
        )
    }
}

extension AppStore {
    // MARK: - Lifecycle

    /// Starts Direct-edition agent orchestration, scheduler, skill discovery, and optional Connect server.
    func startAgentServicesIfNeeded() {
        guard !AppEnvironment.isAppStore else { return }
        let coordinator: AgentServicesCoordinator
        if let existing = agentServices {
            coordinator = existing
        } else {
            let created = AgentServicesCoordinator(settings: settings)
            agentServices = created
            coordinator = created
        }

        if !coordinator.callbacksWired {
            agentWorkspace.isAwaitingInitialDraftHydration = true
            wireAgentWorkspaceCallbacks(coordinator: coordinator)
            coordinator.callbacksWired = true
        }

        guard !coordinator.hasStarted else { return }
        coordinator.hasStarted = true

        agentWorkspace.relayConfig = settings.relayConfiguration
        agentWorkspace.directNotifyConfigs = settings.directNotifyConfigs
        agentWorkspace.notificationRoutingConfig = settings.notificationRoutingConfig
        let initialSelection = settings.defaultAgentModelSelection
        agentWorkspace.selectedModelSelection = initialSelection
        agentWorkspace.selectedRuntimeMode = settings.runtimeMode(for: initialSelection.provider)
        agentWorkspace.layoutMode = settings.agentLayoutMode
        agentWorkspace.chatWidthMode = settings.agentChatWidthMode
        agentWorkspace.activeTurnSendPreference = settings.agentActiveTurnSendPreference
        agentWorkspace.selectedPersonaID = settings.defaultAgentPersonaID ?? "soul-engineer"

        if agentPaneVisible && settings.agentLayoutMode == .detachedWindow {
            openDetachedAgentWindow(coordinator: coordinator)
        }

        Task { [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            await coordinator.relayService.updateRelayConfiguration(self.settings.relayConfiguration)
            await coordinator.relayService.setOnRelayConfigChanged { [weak self] updatedConfig in
                guard let self else { return }
                self.settings.relayConfiguration = updatedConfig
                self.settings.save()
                self.agentWorkspace.relayConfig = updatedConfig
            }
            await coordinator.relayService.updateDirectNotifyConfigs(self.settings.directNotifyConfigs)

            await coordinator.orchestration.setDirectNotifyHook { [weak self, weak coordinator] payload in
                guard let self, let coordinator else { return }
                await self.handleDirectNotifyHook(payload, coordinator: coordinator)
            }

            await self.startOrchestrationEventSubscription(coordinator: coordinator)
            await self.startSessionShareSubscription(coordinator: coordinator)
            await self.startLocalCLIControlServer(coordinator: coordinator)
            await self.configureScheduler(coordinator: coordinator)
            await self.reloadAgentBootstrapState(coordinator: coordinator)
            self.startQuotaIdleMonitor(coordinator: coordinator)
            self.startRelayWakeObserver(coordinator: coordinator)
            self.startDayChangedObserver(coordinator: coordinator)
            self.scheduleIdleOrphanAttachmentCleanup(coordinator: coordinator)

            let shareSnapshot = await coordinator.sessionShareService.currentWorkspaceSnapshot()
            if self.settings.connectAutoStart || !shareSnapshot.sharesByThreadID.isEmpty {
                await self.startConnectServer(port: UInt16(self.settings.connectPort), coordinator: coordinator)
            }
        }
    }

    /// Gracefully stops background agent subscriptions, HTTP/WebSocket server, scheduler, tunnels, and keep-awake assertions.
    func shutdownAgentServices() {
        shutdownServicesForTermination(includeLSP: false)
    }

    /// Tears down Agent services (and optionally LSP servers) concurrently with a short main-thread budget
    /// so app termination stays responsive while still flushing orchestration state and stopping child processes.
    func shutdownServicesForTermination(includeLSP: Bool) {
        let agentTeardown: (@Sendable () async -> Void)?
        if !AppEnvironment.isAppStore, let coordinator = agentServices {
            coordinator.eventStreamTask?.cancel()
            coordinator.eventStreamTask = nil
            coordinator.sessionShareEventTask?.cancel()
            coordinator.sessionShareEventTask = nil
            coordinator.deltaFlushTask?.cancel()
            coordinator.deltaFlushTask = nil
            _ = coordinator.deltaCoalescer.drain()
            coordinator.quotaIdleRefreshTask?.cancel()
            coordinator.quotaIdleRefreshTask = nil
            coordinator.orphanAttachmentCleanupTask?.cancel()
            coordinator.orphanAttachmentCleanupTask = nil
            coordinator.wakeObserverTask?.cancel()
            coordinator.wakeObserverTask = nil
            coordinator.dayChangedObserverTask?.cancel()
            coordinator.dayChangedObserverTask = nil
            coordinator.inFlightDailyResetThreadIDs.removeAll()
            coordinator.activeScheduledTaskThreadIDs.removeAll()
            coordinator.workspaceSlashSyncTask?.cancel()
            coordinator.workspaceSlashSyncTask = nil
            for (_, entry) in coordinator.changedFilesAITasks {
                entry.task.cancel()
            }
            coordinator.changedFilesAITasks.removeAll()
            for (_, entry) in coordinator.changedFilesHunkPreviewTasks {
                entry.task.cancel()
            }
            coordinator.changedFilesHunkPreviewTasks.removeAll()
            for (_, task) in coordinator.titleGenerationTaskByThread {
                task.cancel()
            }
            coordinator.titleGenerationTaskByThread.removeAll()
            for (_, task) in coordinator.skillExtractionTasksByThreadID {
                task.cancel()
            }
            coordinator.skillExtractionTasksByThreadID.removeAll()
            coordinator.savingExtractedSkillTurnKeys.removeAll()
            coordinator.activeSkillExtractionProgressByTurnID.removeAll()
            coordinator.dispatchedTerminalDirectNotifyTurnIDs.removeAll()
            coordinator.dispatchedTerminalDirectNotifyOrder.removeAll()
            coordinator.deferredAutoReviewNotificationsByThreadID.removeAll()
            coordinator.autoReviewNotificationOutcomeByTurnID.removeAll()
            coordinator.autoReviewNotificationOutcomeOrder.removeAll()
            coordinator.suppressedAutoReviewBannerTurnIDs.removeAll()
            coordinator.suppressedAutoReviewBannerOrder.removeAll()
            if let token = coordinator.keepAwakeToken {
                MacDeviceService.shared.endKeepAwake(token: token)
                coordinator.keepAwakeToken = nil
            }
            MacDeviceService.shared.endAllKeepAwake()
            MacDeviceService.shared.setDockBadge(nil)

            if !agentWorkspace.isAwaitingInitialDraftHydration {
                if let currentID = agentWorkspace.selectedThread?.id {
                    agentWorkspace.syncActiveRealThreadUnsentState(for: currentID)
                } else if agentWorkspace.activeDraftID != nil {
                    agentWorkspace.syncActiveDraftContent()
                }
                AgentDraftStorage.shared.saveImmediately(agentWorkspace.persistedDraftStateSnapshot())
            }

            coordinator.detachedWindowController?.closeProgrammatically()
            coordinator.detachedWindowController = nil
            coordinator.terminalManager.terminateAll()
            transientTerminalHostsByPath.removeAll()
            transientTerminalHostOrder.removeAll()
            let server = coordinator.httpServer
            let cliServer = coordinator.cliControlServer
            let router = coordinator.rpcRouter
            coordinator.httpServer = nil
            coordinator.cliControlServer = nil
            coordinator.rpcRouter = nil
            coordinator.activeConnectPort = 0
            let relay = coordinator.relayService
            let orchestration = coordinator.orchestration
            let sessionShareService = coordinator.sessionShareService
            let draftsSnapshot = Dictionary(uniqueKeysWithValues: agentWorkspace.threads.compactMap { thread in
                thread.questionDraftsByRequestID.isEmpty ? nil : (thread.id, thread.questionDraftsByRequestID)
            })
            coordinator.hasStarted = false
            coordinator.hasCompletedBootstrap = false
            coordinator.pendingNotificationThreadID = nil
            coordinator.openThreadNavigationTask?.cancel()
            coordinator.openThreadNavigationTask = nil
            coordinator.openThreadNavigationToken &+= 1
            for (_, task) in coordinator.hydratingThreadTasks {
                task.cancel()
            }
            coordinator.hydratingThreadTasks.removeAll()
            agentTeardown = {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await orchestration.syncAndFlushBeforeTermination(draftsByThreadID: draftsSnapshot)
                    }
                    group.addTask {
                        await SchedulerService.shared.stop()
                    }
                    group.addTask {
                        await router?.shutdownTerminals()
                    }
                    group.addTask {
                        await sessionShareService.stopWatchingOrchestration()
                    }
                    group.addTask {
                        await server?.stop()
                    }
                    group.addTask {
                        await cliServer?.stop()
                    }
                    group.addTask {
                        await relay.shutdownActivityTasks()
                        await relay.stopCloudflaredTunnel()
                    }
                    await group.waitForAll()
                }
            }
        } else {
            transientTerminalHostsByPath.removeAll()
            transientTerminalHostOrder.removeAll()
            agentTeardown = nil
        }

        guard agentTeardown != nil || includeLSP else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: Void.self) { group in
                if let agentTeardown {
                    group.addTask {
                        await agentTeardown()
                    }
                }
                if includeLSP {
                    group.addTask {
                        await LSPManager.shared.shutdownAll()
                    }
                }
                await group.waitForAll()
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.35)
    }

    /// Active running agent threads shown if the user tries to quit mid-turn.
    var activeAgentThreadsForTermination: [AgentThreadRecord] {
        guard !AppEnvironment.isAppStore else { return [] }
        return agentWorkspace.threads.filter { $0.isRunning && $0.pendingInputKind != .question }
    }

    // MARK: - Pane, Layout & Command Helpers

    private func setIntegratedAgentPaneVisible(
        _ visible: Bool,
        duration: TimeInterval,
        animated: Bool,
        alongside: () -> Void = {}
    ) {
        if animated {
            withAnimation(.snappy(duration: duration)) {
                agentPaneVisible = visible
                alongside()
            }
        } else {
            cancelAgentLayoutCoverTransition()
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                agentPaneVisible = visible
                alongside()
            }
        }
    }

    func toggleAgentPane(autoCollapseListIfNeeded: Bool = true) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if !agentPaneVisible {
            recordViewerJumpOriginBeforeEnteringReplaceAgent()
        }
        setIntegratedAgentPaneVisible(
            !agentPaneVisible,
            duration: 0.2,
            animated: settings.agentLayoutMode != .replaceViewer
        ) {
            if agentPaneVisible,
               settings.agentLayoutMode == .rightPane,
               autoCollapseListIfNeeded,
               shouldAutoCollapseListForAgentPane() {
                setListVisibleWithoutWindowResize(false)
            }
        }
        if !agentPaneVisible {
            replaceViewerReturnAgentSession = nil
            syncViewerIfDeferredForReplaceAgent()
        }
        if settings.agentLayoutMode != .detachedWindow, let project = currentProject {
            let key = Self.canonicalWorktreeKey(for: project.url.path)
            integratedAgentVisibleByWorktree[key] = agentPaneVisible
            project.preferredAgentPaneVisible = agentPaneVisible
            if agentPaneVisible {
                markWorktreeAgentOpened(for: project)
            }
            schedulePersistFileCache(for: project)
        }
        settings.agentPaneVisible = agentPaneVisible
        settings.save()
        if settings.agentLayoutMode == .detachedWindow {
            if agentPaneVisible {
                openDetachedAgentWindow()
            } else {
                closeDetachedAgentWindow()
            }
        }
        if agentPaneVisible {
            lastFocusedContentSurface = .agent
            syncAgentWorkspaceContext()
            refreshAgentWorkspaceFiles()
            markSelectedAgentThreadRead()
            clearSessionAttentionAlertsForCurrentlyViewedThreads()
        } else {
            lastFocusedContentSurface = .viewer
        }
        terminals.syncVisibilityForCurrentProject()
    }

    /// Shows the Agent Workspace using the currently configured layout mode (opening the detached window when needed).
    func openAgentWorkspace(
        autoCollapseListIfNeeded: Bool = false,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil,
        recordJumpOrigin: Bool = false
    ) {
        guard !AppEnvironment.isAppStore else { return }
        if existingCoordinator == nil {
            startAgentServicesIfNeeded()
        }
        if recordJumpOrigin {
            recordViewerJumpOriginBeforeEnteringReplaceAgent()
        }
        lastFocusedContentSurface = .agent
        if agentWorkspace.layoutMode != settings.agentLayoutMode {
            agentWorkspace.layoutMode = settings.agentLayoutMode
        }
        if settings.agentLayoutMode == .replaceViewer {
            cancelAgentLayoutCoverTransition()
        }
        if !agentPaneVisible {
            setIntegratedAgentPaneVisible(
                true,
                duration: 0.2,
                animated: settings.agentLayoutMode != .replaceViewer
            ) {
                if settings.agentLayoutMode == .rightPane,
                   autoCollapseListIfNeeded,
                   shouldAutoCollapseListForAgentPane() {
                    setListVisibleWithoutWindowResize(false)
                }
            }
            settings.agentPaneVisible = true
            settings.save()
        }
        if settings.agentLayoutMode != .detachedWindow, let project = currentProject {
            let key = Self.canonicalWorktreeKey(for: project.url.path)
            integratedAgentVisibleByWorktree[key] = true
            project.preferredAgentPaneVisible = true
            markWorktreeAgentOpened(for: project)
            schedulePersistFileCache(for: project)
        }
        if settings.agentLayoutMode == .detachedWindow {
            openDetachedAgentWindow(coordinator: existingCoordinator)
        } else {
            closeDetachedAgentWindow()
        }
        if let selectedID = agentWorkspace.selectedThreadID {
            ensureThreadHydrated(selectedID, includeParent: true, coordinator: existingCoordinator)
        }
        syncAgentWorkspaceContext()
        refreshAgentWorkspaceFiles()
        markSelectedAgentThreadRead()
        clearSessionAttentionAlertsForCurrentlyViewedThreads()
        terminals.syncVisibilityForCurrentProject()
    }

    /// Persists `mode` and transitions between `.rightPane`, `.replaceViewer`, and `.detachedWindow`.
    func setAgentLayoutMode(_ mode: AgentWorkspaceLayoutMode) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        let previousMode = settings.agentLayoutMode
        let wasPaneVisible = agentPaneVisible
        let wasReplacingMainViewer = isAgentReplacingMainViewer
        let switchingBetweenRightAndReplace = wasPaneVisible
            && ((previousMode == .rightPane && mode == .replaceViewer)
                || (previousMode == .replaceViewer && mode == .rightPane))
        if mode != .replaceViewer {
            replaceViewerReturnAgentSession = nil
            mutateAllJumpHistories { $0.removeAllAgentSessions() }
        }
        lastFocusedContentSurface = .agent
        if mode == .replaceViewer, !wasReplacingMainViewer {
            if !wasPaneVisible {
                recordViewerJumpOriginBeforeEnteringReplaceAgent()
            } else if !isNavigatingJumpHistory,
                      let req = viewer.request,
                      requestBelongsToActiveProject(req) {
                let pos = viewer.currentCaretPosition()
                jumpHistory.push(makeJumpLocation(from: req, line1Based: pos.row + 1, column: pos.column))
            }
        }
        if switchingBetweenRightAndReplace {
            beginAgentLayoutCoverTransition(mode == .replaceViewer ? .toReplaceViewer : .toRightPane)
            withAnimation(.snappy(duration: 0.24)) {
                settings.agentLayoutMode = mode
                agentWorkspace.layoutMode = mode
            }
        } else if (!wasPaneVisible && mode != .detachedWindow)
                    || (wasPaneVisible && (previousMode == .detachedWindow) != (mode == .detachedWindow)) {
            cancelAgentLayoutCoverTransition()
            let involvesReplaceViewer = (mode == .replaceViewer || previousMode == .replaceViewer)
            let applyChanges = {
                self.settings.agentLayoutMode = mode
                self.agentWorkspace.layoutMode = mode
                if !self.agentPaneVisible {
                    self.agentPaneVisible = true
                }
            }
            if involvesReplaceViewer {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    applyChanges()
                }
            } else {
                withAnimation(.snappy(duration: 0.2)) {
                    applyChanges()
                }
            }
            settings.agentPaneVisible = true
        } else {
            cancelAgentLayoutCoverTransition()
            settings.agentLayoutMode = mode
            agentWorkspace.layoutMode = mode
            if !agentPaneVisible {
                agentPaneVisible = true
                settings.agentPaneVisible = true
            }
        }
        if !settings.agentPaneVisible {
            settings.agentPaneVisible = true
        }
        if mode != .detachedWindow, let project = currentProject {
            let key = Self.canonicalWorktreeKey(for: project.url.path)
            integratedAgentVisibleByWorktree[key] = true
            project.preferredAgentPaneVisible = true
            markWorktreeAgentOpened(for: project)
            schedulePersistFileCache(for: project)
        }
        settings.save()
        if mode == .detachedWindow {
            openDetachedAgentWindow()
        } else {
            closeDetachedAgentWindow()
            window?.makeKeyAndOrderFront(nil)
            if mode == .rightPane {
                syncViewerIfDeferredForReplaceAgent()
            }
        }
        syncAgentWorkspaceContext()
        refreshAgentWorkspaceFiles()
        markSelectedAgentThreadRead()
        clearSessionAttentionAlertsForCurrentlyViewedThreads()
        terminals.syncVisibilityForCurrentProject()
    }

    /// Closes only the integrated Agent pane inside the main window (after closing active session via ⌘W) without closing the window.
    func hideIntegratedAgentPaneFromCommandW() {
        guard !AppEnvironment.isAppStore else { return }
        replaceViewerReturnAgentSession = nil
        if agentPaneVisible {
            setIntegratedAgentPaneVisible(
                false,
                duration: 0.18,
                animated: settings.agentLayoutMode != .replaceViewer
            )
        }
        if settings.agentLayoutMode != .detachedWindow, let project = currentProject {
            integratedAgentVisibleByWorktree[Self.canonicalWorktreeKey(for: project.url.path)] = false
            project.preferredAgentPaneVisible = false
            schedulePersistFileCache(for: project)
        }
        settings.agentPaneVisible = false
        settings.save()
        agentWorkspace.isMainComposerFocused = false
        agentWorkspace.isSideChatComposerFocused = false
        lastFocusedContentSurface = .viewer
        syncViewerIfDeferredForReplaceAgent()
        terminals.syncVisibilityForCurrentProject()
    }

    /// Re-syncs the main viewer when leaving `.replaceViewer` Agent mode if a cross-project Agent switch skipped eager viewer loading.
    private func syncViewerIfDeferredForReplaceAgent() {
        guard let project = currentProject else { return }
        if viewer.pendingWorktreeRestore != nil || viewer.request?.root != project.url {
            syncViewer()
        }
    }

    /// Switches out of `.replaceViewer` back to Diff/File `ViewerPanel` when a user explicitly opens a file, change, diff, or commit.
    func showViewerFromReplaceAgentIfNeeded() {
        lastFocusedContentSurface = .viewer
        guard !AppEnvironment.isAppStore,
              agentPaneVisible,
              settings.agentLayoutMode == .replaceViewer else {
            return
        }
        if let activeSession = currentReplaceModeAgentJumpTarget(),
           activeSession.projectID == selectedProjectID {
            replaceViewerReturnAgentSession = activeSession
            if !isNavigatingJumpHistory {
                jumpHistory.push(.agentSession(activeSession))
            }
            if let currentReq = viewer.request {
                suppressedOutgoingViewerRequestForReplaceAgent = currentReq
                Task { @MainActor [weak self] in
                    self?.suppressedOutgoingViewerRequestForReplaceAgent = nil
                }
            }
        } else {
            replaceViewerReturnAgentSession = nil
        }
        // Swap out `.replaceViewer` synchronously without a removal transition so heavy AppKit/WebKit
        // subviews never stall on top of `ViewerPanel` when opening a file (e.g. via Cmd+P).
        setIntegratedAgentPaneVisible(false, duration: 0.18, animated: false)
        if let project = currentProject {
            integratedAgentVisibleByWorktree[Self.canonicalWorktreeKey(for: project.url.path)] = false
            project.preferredAgentPaneVisible = false
            schedulePersistFileCache(for: project)
        }
        settings.agentPaneVisible = false
        settings.save()
        terminals.syncVisibilityForCurrentProject()
    }

    nonisolated static func canonicalWorktreeKey(for path: String) -> String {
        CanonicalPathCache.resolve(path)
    }

    /// True when the Agent workspace is currently replacing the main viewer (e.g. `.replaceViewer` layout).
    var isAgentReplacingMainViewer: Bool {
        !AppEnvironment.isAppStore && agentPaneVisible && settings.agentLayoutMode == .replaceViewer
    }

    private func transientTerminalHost(for directory: URL) -> Project {
        let key = Self.canonicalWorktreeKey(for: directory.path)
        if let existing = transientTerminalHostsByPath[key] {
            transientTerminalHostOrder.removeAll { $0 == key }
            transientTerminalHostOrder.append(key)
            return existing
        }
        pruneUnusedTransientTerminalHosts(maxCached: 15)
        let created = Project(url: directory)
        transientTerminalHostsByPath[key] = created
        transientTerminalHostOrder.append(key)
        return created
    }

    /// Drops transient terminal hosts that no longer own any active terminal sessions (and bounds cache growth).
    func pruneUnusedTransientTerminalHosts(maxCached: Int = 16) {
        guard !transientTerminalHostsByPath.isEmpty else { return }
        let activeProjectIDs = Set(terminals.sessions.map(\.projectID))
        var keptOrder: [String] = []
        keptOrder.reserveCapacity(transientTerminalHostOrder.count)
        for key in transientTerminalHostOrder {
            guard let host = transientTerminalHostsByPath[key] else { continue }
            if activeProjectIDs.contains(host.id) {
                keptOrder.append(key)
            } else {
                host.stopWatching()
                transientTerminalHostsByPath.removeValue(forKey: key)
            }
        }
        // Clean up any stray keys not tracked in `transientTerminalHostOrder`.
        for (key, host) in transientTerminalHostsByPath where !activeProjectIDs.contains(host.id) {
            host.stopWatching()
            transientTerminalHostsByPath.removeValue(forKey: key)
        }
        // If callers keep too many inactive/custom entries, evict oldest unused ones beyond `maxCached`.
        if keptOrder.count > maxCached {
            let overflow = keptOrder.count - maxCached
            var evicted = 0
            keptOrder.removeAll { key in
                guard evicted < overflow,
                      let host = transientTerminalHostsByPath[key],
                      !activeProjectIDs.contains(host.id) else {
                    return false
                }
                host.stopWatching()
                transientTerminalHostsByPath.removeValue(forKey: key)
                evicted += 1
                return true
            }
        }
        transientTerminalHostOrder = keptOrder
    }

    /// Resolves the project and working directory for `Cmd+T` / main-window integrated terminals:
    /// when Agent is currently displayed in the main window (`.replaceViewer` + visible), uses the active
    /// Agent session's associated project directory regardless of sidebar selection; otherwise uses `currentProject`.
    func resolveMainWindowTerminalTarget() -> (project: Project?, directory: URL?) {
        if isAgentReplacingMainViewer {
            if let thread = agentWorkspace.selectedThread {
                let owner = owningProject(forThread: thread)
                let rawPath = ProviderInstanceConfig.nonEmpty(thread.worktreePath)
                    ?? ProviderInstanceConfig.nonEmpty(thread.repoRootPath)
                let dirURL = rawPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? owner?.url
                if let owner {
                    return (owner, dirURL ?? owner.url)
                }
                if let dirURL {
                    let host = currentProject ?? transientTerminalHost(for: dirURL)
                    return (host, dirURL)
                }
            } else if let draft = agentWorkspace.activeDraft {
                let owner = owningProject(forDraft: draft)
                let rawPath = ProviderInstanceConfig.nonEmpty(draft.worktreePath)
                    ?? ProviderInstanceConfig.nonEmpty(draft.repoRootPath)
                let dirURL = rawPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? owner?.url
                if let owner {
                    return (owner, dirURL ?? owner.url)
                }
                if let dirURL {
                    let host = currentProject ?? transientTerminalHost(for: dirURL)
                    return (host, dirURL)
                }
            }
        }
        return (currentProject, currentProject?.url)
    }

    /// The `Project` whose terminals are hosted in the main window's bottom `TerminalPanel`.
    var terminalPanelProject: Project? {
        resolveMainWindowTerminalTarget().project ?? currentProject
    }

    /// Pure visibility resolver for integrated Agent pane switching between projects/worktrees.
    nonisolated static func resolveIntegratedVisibilityOnSwitch(
        layoutMode: AgentWorkspaceLayoutMode,
        targetWorktreeHasSession: Bool,
        targetWorktreeHasOpenedFileOrDiff: Bool = false,
        rememberedVisible: Bool?
    ) -> Bool? {
        guard layoutMode != .detachedWindow else { return nil }
        guard targetWorktreeHasSession else { return false }
        if layoutMode == .replaceViewer {
            return !targetWorktreeHasOpenedFileOrDiff
        }
        if !targetWorktreeHasOpenedFileOrDiff {
            return true
        }
        return rememberedVisible ?? true
    }

    /// Resolves the owning `Project` (preferring specific linked worktrees over parent repositories) for `thread`.
    func owningProject(forThread thread: AgentThreadRecord) -> Project? {
        let (byID, byPath) = SidebarView.projectLookup(for: projects)
        if thread.isNestedChildThread,
           let parentID = thread.nestedParentThreadID,
           let parent = agentWorkspace.threads.first(where: { $0.id == parentID }),
           let parentOwner = SidebarView.owningProject(for: parent, byID: byID, byPath: byPath) {
            return parentOwner
        }
        return SidebarView.owningProject(for: thread, byID: byID, byPath: byPath)
    }

    /// Resolves the owning `Project` for `draft` (`nil` for No-Project scratch drafts).
    func owningProject(forDraft draft: AgentDraftThread) -> Project? {
        guard draft.projectID != nil || draft.repoRootPath != nil || draft.worktreePath != nil else {
            return nil
        }
        let (byID, byPath) = SidebarView.projectLookup(for: projects)
        return SidebarView.owningDraftProject(for: draft, projects: projects, byID: byID, byPath: byPath)
    }

    func ownedActiveThreads(for project: Project) -> [AgentThreadRecord] {
        let (byID, byPath) = SidebarView.projectLookup(for: projects)
        return agentWorkspace.visibleThreads
            .filter { !$0.isNestedChildThread && !$0.isSettled && !$0.isArchived }
            .filter { SidebarView.owningProject(for: $0, byID: byID, byPath: byPath)?.id == project.id }
    }

    func ownedVisibleDrafts(for project: Project) -> [AgentDraftThread] {
        let (byID, byPath) = SidebarView.projectLookup(for: projects)
        return agentWorkspace.visibleDraftThreads
            .filter { SidebarView.owningDraftProject(for: $0, projects: projects, byID: byID, byPath: byPath)?.id == project.id }
    }

    func hasOpenedFileOrDiff(for project: Project, savedState: WorktreeWorkspaceState?) -> Bool {
        if savedState?.viewerRestore != nil || savedState?.externalRequest != nil {
            return true
        }
        if project.id == selectedProjectID {
            if externalRequest != nil {
                return true
            }
            if let req = viewer.request,
               LSPURI.canonicalFileURL(req.root) == LSPURI.canonicalFileURL(project.url) {
                return true
            }
        }
        if project.browsedPath != nil {
            return true
        }
        switch project.tab {
        case .changes:
            if let turnChanges = project.turnChanges {
                if let id = project.turnChangesSelectedID, id.hasPrefix("f:") {
                    let path = String(id.dropFirst(2))
                    return turnChanges.turnFile(forPath: path) != nil
                        || viewer.isEditing(root: project.url, path: path)
                }
                return false
            }
            if project.comparison != nil {
                if let id = project.compareSelectedID, id.hasPrefix("f:") {
                    if project.isLoadingCompare { return true }
                    let path = String(id.dropFirst(2))
                    return project.compareChanges.contains(where: { $0.path == path })
                        || viewer.isEditing(root: project.url, path: path)
                }
                return false
            }
            if let id = project.selectedChangeID, id.hasPrefix("f:") {
                let path = String(id.dropFirst(2))
                if !project.hasLoaded { return true }
                return project.change(forPath: path) != nil
                    || viewer.isEditing(root: project.url, path: path)
            }
            return false
        case .groups:
            if let session = project.activeAIGroupSession,
               let group = session.activeGroup,
               let selectedPath = session.selectedGroupFilePath {
                return group.files.contains(where: { $0.path == selectedPath })
            }
            return false
        case .log:
            if !project.selectedCommits.isEmpty,
               let id = project.selectedCommitFileID, id.hasPrefix("f:") {
                if project.isLoadingCommit { return true }
                return project.commitFiles.contains(where: { ChangeRow.fileID($0.path) == id })
            }
            return false
        case .files:
            if let id = project.treeSelectedID, id.hasPrefix("f:") {
                let path = String(id.dropFirst(2))
                return FileManager.default.fileExists(atPath: project.url.appendingPathComponent(path).path)
            }
            return false
        }
    }

    func hasOpenedAgentSession(for project: Project) -> Bool {
        if let saved = worktreeStates[project.id] {
            if let draftID = saved.activeAgentDraftID,
               agentWorkspace.draftThreads.contains(where: { $0.id == draftID && $0.hasUserContent }) {
                return true
            }
            if let threadID = saved.selectedAgentThreadID,
               let thread = agentWorkspace.threads.first(where: { $0.id == threadID && !$0.isArchived }) {
                if saved.selectedAgentThreadWasSettled || !thread.isSettled || agentWorkspace.hasUnsentInput(for: thread.id) {
                    return true
                }
            }
            if saved.hasClosedAgentSession {
                return false
            }
        }
        if let selected = agentWorkspace.selectedThread,
           !selected.isArchived,
           owningProject(forThread: selected)?.id == project.id,
           (!selected.isSettled || agentWorkspace.hasUnsentInput(for: selected.id)) {
            return true
        }
        return !ownedVisibleDrafts(for: project).isEmpty || !ownedActiveThreads(for: project).isEmpty
    }

    func markWorktreeAgentOpened(for project: Project?) {
        guard let project else { return }
        let key = Self.canonicalWorktreeKey(for: project.url.path)
        if !settings.openedAgentWorktreePaths.contains(where: { Self.canonicalWorktreeKey(for: $0) == key }) {
            settings.openedAgentWorktreePaths.append(key)
            settings.save()
        }
    }

    /// Captures all viewer, list-panel, and agent state for `project` right before switching away from it.
    func captureWorktreeState(for project: Project) {
        let viewerRestore: ViewerModel.PendingWorktreeRestore? = {
            let matchesProjectRoot = viewer.request.map {
                LSPURI.canonicalFileURL($0.root) == LSPURI.canonicalFileURL(project.url)
            } ?? false
            if externalRequest != nil || matchesProjectRoot {
                return viewer.captureWorktreeState()
            }
            return nil
        }()

        let resolvedAgentPaneVisible: Bool
        let resolvedSurface: WorkspaceContentSurface
        let resolvedThreadID: UUID?
        let resolvedThreadWasSettled: Bool
        let resolvedDraftID: UUID?
        let resolvedSideChatID: UUID?
        let resolvedClosedSession: Bool

        // Never save a No-Project (or unowned) session onto `project`'s worktree state.
        let isActiveSessionOwnedByProject: Bool = {
            if let draft = agentWorkspace.activeDraft {
                return owningProject(forDraft: draft)?.id == project.id
            }
            if let thread = agentWorkspace.selectedThread {
                return owningProject(forThread: thread)?.id == project.id
            }
            return true
        }()

        if !isActiveSessionOwnedByProject {
            let previous = worktreeStates[project.id]
            resolvedAgentPaneVisible = previous?.agentPaneVisible ?? false
            resolvedSurface = previous?.lastFocusedContentSurface ?? .viewer
            resolvedThreadID = previous?.selectedAgentThreadID
            resolvedThreadWasSettled = previous?.selectedAgentThreadWasSettled ?? false
            resolvedDraftID = previous?.activeAgentDraftID
            resolvedSideChatID = previous?.activeSideChatThreadID
            resolvedClosedSession = previous?.hasClosedAgentSession ?? true
        } else {
            resolvedAgentPaneVisible = agentPaneVisible
            resolvedSurface = lastFocusedContentSurface
            if let draft = agentWorkspace.activeDraft, draft.hasUserContent {
                resolvedDraftID = draft.id
                resolvedThreadID = nil
                resolvedThreadWasSettled = false
                resolvedSideChatID = nil
                resolvedClosedSession = false
            } else if let thread = agentWorkspace.selectedThread {
                resolvedDraftID = nil
                resolvedThreadID = thread.id
                resolvedThreadWasSettled = thread.isSettled
                resolvedSideChatID = agentWorkspace.activeSideChatThreadID
                resolvedClosedSession = false
            } else {
                resolvedDraftID = nil
                resolvedThreadID = nil
                resolvedThreadWasSettled = false
                resolvedSideChatID = nil
                resolvedClosedSession = true
            }
        }

        worktreeStates[project.id] = WorktreeWorkspaceState(
            listVisible: listVisible,
            lastFocusedContentSurface: resolvedSurface,
            agentPaneVisible: resolvedAgentPaneVisible,
            selectedAgentThreadID: resolvedThreadID,
            selectedAgentThreadWasSettled: resolvedThreadWasSettled,
            activeAgentDraftID: resolvedDraftID,
            activeSideChatThreadID: resolvedSideChatID,
            hasClosedAgentSession: resolvedClosedSession,
            externalRequest: externalRequest,
            isMarkdownRendered: viewer.isMarkdownRendered,
            viewerRestore: viewerRestore
        )
        let key = Self.canonicalWorktreeKey(for: project.url.path)
        integratedAgentVisibleByWorktree[key] = resolvedAgentPaneVisible
        schedulePersistFileCache(for: project)
    }

    func restoreWorktreeState(for project: Project, reconcileAgentPane: Bool) {
        let saved = worktreeStates[project.id]
        if let saved {
            if listVisible != saved.listVisible {
                suppressListVisiblePersistence = true
                suppressListOpenDefaultTab = true
                listVisible = saved.listVisible
                suppressListOpenDefaultTab = false
                suppressListVisiblePersistence = false
                settings.listVisible = saved.listVisible
                settings.save()
            }
            externalRequest = saved.externalRequest
            viewer.applyPreferredMarkdownRendered(saved.isMarkdownRendered)
            viewer.pendingWorktreeRestore = saved.viewerRestore
        } else {
            viewer.pendingWorktreeRestore = nil
            if let preferredMD = project.preferredMarkdownRendered {
                viewer.applyPreferredMarkdownRendered(preferredMD)
            } else {
                viewer.syncMarkdownPreviewSettings()
            }
        }
        if reconcileAgentPane {
            restoreAgentStateOnWorktreeSwitch(for: project, savedState: saved)
        }
    }

    @discardableResult
    private func selectDefaultOwnedSessionIfAvailable(for project: Project, fallbackToEmpty: Bool) -> Bool {
        if let currentDraft = agentWorkspace.activeDraft,
           currentDraft.hasUserContent,
           owningProject(forDraft: currentDraft)?.id == project.id {
            return true
        }
        if let currentThread = agentWorkspace.selectedThread,
           !currentThread.isArchived,
           (!currentThread.isSettled || agentWorkspace.hasUnsentInput(for: currentThread.id)),
           owningProject(forThread: currentThread)?.id == project.id {
            return true
        }
        let drafts = ownedVisibleDrafts(for: project)
        let threads = ownedActiveThreads(for: project)
        if let newestDraft = drafts.first,
           threads.first == nil || newestDraft.updatedAt >= threads.first!.updatedAt {
            agentWorkspace.selectDraft(newestDraft.id)
            return true
        }
        if let newestThread = threads.first {
            agentWorkspace.selectRealThread(newestThread.id)
            if agentWorkspace.selectedRuntimeMode != newestThread.runtimeMode {
                agentWorkspace.selectedRuntimeMode = newestThread.runtimeMode
            }
            if agentWorkspace.selectedCLIControlMode != newestThread.cliControlMode {
                agentWorkspace.selectedCLIControlMode = newestThread.cliControlMode
            }
            if agentWorkspace.selectedAutoReviewOnFinish != newestThread.autoReviewOnFinish {
                agentWorkspace.selectedAutoReviewOnFinish = newestThread.autoReviewOnFinish
            }
            if agentWorkspace.selectedAutoReviewPromptPresetID != newestThread.autoReviewPromptPresetID {
                agentWorkspace.selectedAutoReviewPromptPresetID = newestThread.autoReviewPromptPresetID
            }
            return true
        }
        if fallbackToEmpty {
            agentWorkspace.clearActiveSelectionForWorktreeSwitch()
            applyRememberedAgentComposerDefaults(for: project)
        }
        return false
    }

    private func canonicalOwnerProjectPath(for project: Project?) -> String? {
        guard let project else { return nil }
        let owner = project.worktreeOf.flatMap { self.project($0) } ?? project
        return owner.url.path
    }

    private func applyRememberedAgentComposerDefaults(for project: Project?) {
        agentWorkspace.applyRememberedComposerDefaults(forProjectPath: canonicalOwnerProjectPath(for: project))
    }

    private nonisolated static func nonScratchProjectPath(_ path: String?) -> String? {
        guard let nonEmpty = ProviderInstanceConfig.nonEmpty(path),
              !Self.isScratchWorkspacePath(nonEmpty) else {
            return nil
        }
        return nonEmpty
    }

    static func resolveComposerDefaultsProjectPath(
        threadID: UUID?,
        threads: [AgentThreadRecord],
        activeDraft: AgentDraftThread?,
        activeRepoRootPath: String?,
        currentProjectPath: String?
    ) -> String? {
        if let threadID,
           let thread = threads.first(where: { $0.id == threadID }) {
            return nonScratchProjectPath(thread.repoRootPath)
                ?? nonScratchProjectPath(thread.worktreePath)
        }
        if let draft = activeDraft {
            return nonScratchProjectPath(draft.repoRootPath)
                ?? nonScratchProjectPath(draft.worktreePath)
        }
        return nonScratchProjectPath(activeRepoRootPath)
            ?? nonScratchProjectPath(currentProjectPath)
    }

    func composerDefaultsProjectPath(forThreadID threadID: UUID?) -> String? {
        Self.resolveComposerDefaultsProjectPath(
            threadID: threadID,
            threads: agentWorkspace.threads,
            activeDraft: agentWorkspace.activeDraft,
            activeRepoRootPath: agentWorkspace.activeRepoRootPath,
            currentProjectPath: canonicalOwnerProjectPath(for: currentProject)
        )
    }

    func restoreAgentStateOnWorktreeSwitch(for project: Project, savedState: WorktreeWorkspaceState?) {
        guard !AppEnvironment.isAppStore else { return }
        let key = Self.canonicalWorktreeKey(for: project.url.path)

        let hasOpenedFile = hasOpenedFileOrDiff(for: project, savedState: savedState)
        var hasSession = false
        if let saved = savedState {
            if let draftID = saved.activeAgentDraftID,
               agentWorkspace.draftThreads.contains(where: {
                   $0.id == draftID && $0.hasUserContent && owningProject(forDraft: $0)?.id == project.id
               }) {
                agentWorkspace.selectDraft(draftID)
                hasSession = true
            } else if let threadID = saved.selectedAgentThreadID,
                      let thread = agentWorkspace.threads.first(where: {
                          $0.id == threadID && !$0.isArchived && owningProject(forThread: $0)?.id == project.id
                      }) {
                if !saved.selectedAgentThreadWasSettled && thread.isSettled {
                    hasSession = selectDefaultOwnedSessionIfAvailable(for: project, fallbackToEmpty: true)
                } else {
                    agentWorkspace.selectRealThread(thread.id)
                    if agentWorkspace.selectedRuntimeMode != thread.runtimeMode {
                        agentWorkspace.selectedRuntimeMode = thread.runtimeMode
                    }
                    if agentWorkspace.selectedCLIControlMode != thread.cliControlMode {
                        agentWorkspace.selectedCLIControlMode = thread.cliControlMode
                    }
                    if agentWorkspace.selectedAutoReviewOnFinish != thread.autoReviewOnFinish {
                        agentWorkspace.selectedAutoReviewOnFinish = thread.autoReviewOnFinish
                    }
                    if agentWorkspace.selectedAutoReviewPromptPresetID != thread.autoReviewPromptPresetID {
                        agentWorkspace.selectedAutoReviewPromptPresetID = thread.autoReviewPromptPresetID
                    }
                    if let sideID = saved.activeSideChatThreadID,
                       agentWorkspace.threads.contains(where: { $0.id == sideID && !$0.isArchived && $0.parentThreadID == thread.id }) {
                        agentWorkspace.pendingSideChatDraft = nil
                        agentWorkspace.activeSideChatThreadID = sideID
                    }
                    hasSession = true
                }
            } else if saved.hasClosedAgentSession && hasOpenedFile {
                agentWorkspace.clearActiveSelectionForWorktreeSwitch()
                applyRememberedAgentComposerDefaults(for: project)
                hasSession = false
            } else {
                hasSession = selectDefaultOwnedSessionIfAvailable(for: project, fallbackToEmpty: true)
            }
        } else {
            hasSession = selectDefaultOwnedSessionIfAvailable(for: project, fallbackToEmpty: true)
        }

        guard settings.agentLayoutMode != .detachedWindow else { return }
        let rememberedVisible = savedState?.agentPaneVisible
            ?? integratedAgentVisibleByWorktree[key]
            ?? project.preferredAgentPaneVisible
        let targetVisible = Self.resolveIntegratedVisibilityOnSwitch(
            layoutMode: settings.agentLayoutMode,
            targetWorktreeHasSession: hasSession,
            targetWorktreeHasOpenedFileOrDiff: hasOpenedFile,
            rememberedVisible: rememberedVisible
        ) ?? agentPaneVisible
        if agentPaneVisible != targetVisible {
            agentPaneVisible = targetVisible
            settings.agentPaneVisible = targetVisible
            settings.save()
        }
        if settings.agentLayoutMode == .replaceViewer {
            lastFocusedContentSurface = targetVisible ? .agent : .viewer
        } else if targetVisible {
            lastFocusedContentSurface = hasOpenedFile ? (savedState?.lastFocusedContentSurface ?? .viewer) : .agent
        } else {
            lastFocusedContentSurface = .viewer
        }
        terminals.syncVisibilityForCurrentProject()
    }

    func reconcileAgentVisibilityOnProjectSwitch(from oldProjectID: UUID?, to newProjectID: UUID?) {
        guard !AppEnvironment.isAppStore else { return }
        if let oldProjectID, let oldProject = projects.first(where: { $0.id == oldProjectID }) {
            captureWorktreeState(for: oldProject)
        }
        if let newProjectID, let newProject = projects.first(where: { $0.id == newProjectID }) {
            restoreAgentStateOnWorktreeSwitch(for: newProject, savedState: worktreeStates[newProject.id])
        } else {
            agentWorkspace.clearActiveSelectionForWorktreeSwitch()
            applyRememberedAgentComposerDefaults(for: nil)
            guard settings.agentLayoutMode != .detachedWindow else { return }
            if agentPaneVisible {
                agentPaneVisible = false
                settings.agentPaneVisible = false
                settings.save()
            }
            terminals.syncVisibilityForCurrentProject()
        }
    }

    /// Opens the Agent Workspace panel/window and focuses `threadID` (used when opening `.review`, `.grouping`, or notification threads).
    /// Handles side-chat threads by selecting their parent thread and activating the side-chat pane, degrades gracefully if the parent was deleted,
    /// and falls back to opening the workspace if the thread itself was deleted.
    func openAgentThreadInPanel(
        _ threadID: UUID,
        autoCollapseListIfNeeded: Bool = false,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil,
        recordJumpOrigin: Bool = false
    ) {
        guard !AppEnvironment.isAppStore else { return }
        if existingCoordinator == nil {
            startAgentServicesIfNeeded()
        }
        let coordinator = existingCoordinator ?? agentServices
        let navigationToken: UInt64
        if let coordinator {
            coordinator.openThreadNavigationTask?.cancel()
            coordinator.openThreadNavigationTask = nil
            coordinator.openThreadNavigationToken &+= 1
            navigationToken = coordinator.openThreadNavigationToken
        } else {
            navigationToken = 0
        }

        if let existing = agentWorkspace.threads.first(where: { $0.id == threadID }),
           existing.isBodyHydrated {
            if existing.origin == .sideChat,
               let parentID = existing.parentThreadID,
               agentWorkspace.threads.first(where: { $0.id == parentID })?.isBodyHydrated != true,
               let coordinator {
                coordinator.openThreadNavigationTask = Task { @MainActor [weak self, weak coordinator] in
                    guard let self, let coordinator else { return }
                    if let parentRecord = await coordinator.orchestration.thread(id: parentID) {
                        guard !Task.isCancelled, coordinator.openThreadNavigationToken == navigationToken else { return }
                        self.upsertThreadInViewModel(parentRecord)
                    }
                    guard !Task.isCancelled, coordinator.openThreadNavigationToken == navigationToken else { return }
                    coordinator.openThreadNavigationTask = nil
                    self.focusAgentThreadForPanel(
                        existing,
                        autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                        coordinator: existingCoordinator,
                        recordJumpOrigin: recordJumpOrigin
                    )
                    self.openAgentWorkspace(
                        autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                        coordinator: existingCoordinator,
                        recordJumpOrigin: false
                    )
                }
                return
            }
            focusAgentThreadForPanel(
                existing,
                autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                coordinator: existingCoordinator,
                recordJumpOrigin: recordJumpOrigin
            )
            openAgentWorkspace(
                autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                coordinator: existingCoordinator,
                recordJumpOrigin: false
            )
            return
        }
        if let coordinator {
            coordinator.openThreadNavigationTask = Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let record = await coordinator.orchestration.thread(id: threadID)
                guard !Task.isCancelled, coordinator.openThreadNavigationToken == navigationToken else { return }
                if let record {
                    self.upsertThreadInViewModel(record)
                    if record.origin == .sideChat,
                       let parentID = record.parentThreadID,
                       self.agentWorkspace.threads.first(where: { $0.id == parentID })?.isBodyHydrated != true {
                        if let parentRecord = await coordinator.orchestration.thread(id: parentID) {
                            guard !Task.isCancelled, coordinator.openThreadNavigationToken == navigationToken else { return }
                            self.upsertThreadInViewModel(parentRecord)
                        }
                    }
                    guard !Task.isCancelled, coordinator.openThreadNavigationToken == navigationToken else { return }
                    coordinator.openThreadNavigationTask = nil
                    self.focusAgentThreadForPanel(
                        record,
                        autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                        coordinator: existingCoordinator,
                        recordJumpOrigin: recordJumpOrigin
                    )
                    self.openAgentWorkspace(
                        autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                        coordinator: existingCoordinator,
                        recordJumpOrigin: false
                    )
                } else {
                    coordinator.openThreadNavigationTask = nil
                    self.openAgentWorkspace(
                        autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                        coordinator: existingCoordinator,
                        recordJumpOrigin: recordJumpOrigin
                    )
                }
            }
            return
        }
        openAgentWorkspace(
            autoCollapseListIfNeeded: autoCollapseListIfNeeded,
            coordinator: existingCoordinator,
            recordJumpOrigin: recordJumpOrigin
        )
    }

    private func focusAgentThreadForPanel(
        _ thread: AgentThreadRecord,
        autoCollapseListIfNeeded: Bool = false,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil,
        recordJumpOrigin: Bool = false
    ) {
        if thread.origin == .sideChat,
           let parentID = thread.parentThreadID,
           agentWorkspace.threads.contains(where: { $0.id == parentID }) {
            selectAgentThreadFromUI(
                parentID,
                autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                coordinator: existingCoordinator,
                recordJumpOrigin: recordJumpOrigin
            )
            agentWorkspace.pendingSideChatDraft = nil
            agentWorkspace.activeSideChatThreadID = thread.id
            agentWorkspace.isSideChatMinimizedToOrb = false
            markAgentThreadRead(thread.id)
        } else {
            selectAgentThreadFromUI(
                thread.id,
                autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                coordinator: existingCoordinator,
                recordJumpOrigin: recordJumpOrigin,
                allowSideChatRedirect: false
            )
        }
        agentWorkspace.sessionAttentionAlertQueue.clear(threadID: thread.id)
        if agentWorkspace.activeGuestRiskAlert?.threadID == thread.id {
            agentWorkspace.activeGuestRiskAlert = nil
        }
    }

    /// Safely navigates to `threadID` from a top banner or completion toast, cleanly handling
    /// active merge sessions (prompting on unsaved edits) and dismissing any open popup first.
    func openAgentThreadSafelyFromBanner(_ threadID: UUID) {
        if settings.agentLayoutMode != .detachedWindow, let session = mergeSession {
            if session.hasUnsavedChanges {
                requestCloseMergeSession(confirmed: false) { [weak self] in
                    self?.openAgentThreadSafelyFromBanner(threadID)
                }
                return
            }
            closeMergeSession(rememberDismissal: true)
        }
        if popup != nil {
            dismissPopup(restoreFocus: false)
        }
        openAgentThreadInPanel(
            threadID,
            autoCollapseListIfNeeded: false,
            recordJumpOrigin: true
        )
    }

    /// Handles a user click on a local macOS notification for `threadID`.
    /// Defers the jump until cold-start bootstrap finishes, and safely handles active 3-way merge overlays without losing edits or clearing unread prematurely.
    func openAgentThreadFromNotification(
        _ threadID: UUID,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil
    ) {
        guard !AppEnvironment.isAppStore else { return }
        if existingCoordinator == nil {
            startAgentServicesIfNeeded()
        }
        let coordinator = existingCoordinator ?? agentServices

        if settings.agentLayoutMode != .detachedWindow, let session = mergeSession {
            if session.hasUnsavedChanges {
                requestCloseMergeSession(confirmed: false) { [weak self, weak existingCoordinator] in
                    self?.openAgentThreadFromNotification(threadID, coordinator: existingCoordinator)
                }
                return
            }
            closeMergeSession(rememberDismissal: true)
        }

        if popup != nil {
            dismissPopup(restoreFocus: false)
        }

        if let coordinator, !coordinator.hasCompletedBootstrap {
            coordinator.pendingNotificationThreadID = threadID
            if settings.agentLayoutMode == .detachedWindow {
                openDetachedAgentWindow(coordinator: coordinator)
            }
            return
        }

        MacDeviceService.shared.removeDeliveredNotifications(forThreadID: threadID, forceQuery: true)
        openAgentThreadInPanel(threadID, coordinator: coordinator)
    }

    /// Finalizes cold-start bootstrap and replays any queued notification tap after persisted draft restoration.
    func completeBootstrapPendingNotificationJumpIfNeeded(coordinator: AgentServicesCoordinator) {
        coordinator.hasCompletedBootstrap = true
        if let pendingThreadID = coordinator.pendingNotificationThreadID {
            coordinator.pendingNotificationThreadID = nil
            openAgentThreadFromNotification(pendingThreadID, coordinator: coordinator)
        }
    }

    /// Returns `true` when the user is already actively looking at `threadID` on screen, so a redundant foreground banner can be skipped.
    func isActivelyViewingAgentThread(
        _ threadID: UUID,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) -> Bool {
        let isAppActive = isAppActiveOverride ?? (NSApp?.isActive ?? false)
        let isAppHidden = isAppActiveOverride == nil ? (NSApp?.isHidden ?? false) : false
        guard isAppActive, !isAppHidden else { return false }
        guard isCurrentlyViewingAgentThreadInApp(
            threadID,
            windowVisibleOverride: windowVisibleOverride
        ) else {
            return false
        }
        if windowVisibleOverride != nil { return true }

        if settings.agentLayoutMode == .detachedWindow {
            guard let detachedWindow = agentServices?.detachedWindowController?.window else { return false }
            return detachedWindow.occlusionState.contains(.visible)
        }

        guard let mainWindow = window else { return false }
        return mainWindow.isVisible
            && !mainWindow.isMiniaturized
            && mainWindow.occlusionState.contains(.visible)
    }

    /// Returns `true` when the user is currently on `threadID`'s page inside DiffCode
    /// (regardless of whether the app is frontmost), used to decide whether to show
    /// the in-app cross-thread attention banner at the top of the workspace.
    func isCurrentlyViewingAgentThreadInApp(
        _ threadID: UUID,
        windowVisibleOverride: Bool? = nil
    ) -> Bool {
        let isSelectedMainThread = agentWorkspace.selectedThreadID == threadID
            && agentWorkspace.activeDraftID == nil
            && !agentWorkspace.hasClosedActiveSession
        let isActiveSideChat = agentWorkspace.activeSideChatThreadID == threadID
            && agentWorkspace.activeDraftID == nil
            && agentWorkspace.selectedThreadID != nil
            && agentWorkspace.selectedThread != nil
            && !agentWorkspace.isSideChatMinimizedToOrb
            && !agentWorkspace.hasClosedActiveSession
        guard isSelectedMainThread || isActiveSideChat else { return false }

        if settings.agentLayoutMode == .detachedWindow {
            if let windowVisibleOverride { return windowVisibleOverride }
            if let detachedWindow = agentServices?.detachedWindowController?.window {
                return detachedWindow.isVisible && !detachedWindow.isMiniaturized
            }
            return isDetachedAgentWindowVisible
        }

        guard agentPaneVisible, mergeSession == nil, popup == nil else { return false }
        return windowVisibleOverride ?? true
    }

    /// Removes any pending top-banner alerts for threads the user is already viewing in-app.
    func clearSessionAttentionAlertsForCurrentlyViewedThreads() {
        agentWorkspace.sessionAttentionAlertQueue.clearMatching { alert in
            isCurrentlyViewingAgentThreadInApp(alert.threadID)
        }
    }

    nonisolated static func sessionAttentionSnippet(primary: String?, fallback: String) -> String {
        let normalize: (String) -> String = {
            $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let primaryTrimmed = primary.map(normalize) ?? ""
        return String((primaryTrimmed.isEmpty ? normalize(fallback) : primaryTrimmed).prefix(180))
    }

    func enqueueBootstrapRecoveryAttentionAlerts(
        recoveredThreads: [AgentThreadRecord],
        resumedThreadIDs: Set<UUID>,
        windowVisibleOverride: Bool? = nil
    ) {
        for recoveredThread in recoveredThreads {
            guard recoveredThread.origin != .subagent,
                  !recoveredThread.isArchived,
                  !recoveredThread.isSettled,
                  !resumedThreadIDs.contains(recoveredThread.id),
                  !isCurrentlyViewingAgentThreadInApp(
                      recoveredThread.id,
                      windowVisibleOverride: windowVisibleOverride
                  ) else {
                continue
            }

            if let pendingReq = Self.latestUnresolvedRuntimeRequest(in: recoveredThread) {
                let hasQuestions = !pendingReq.questions.isEmpty
                let snippet = Self.sessionAttentionSnippet(
                    primary: hasQuestions ? pendingReq.questions.first?.question : pendingReq.detail,
                    fallback: pendingReq.title
                )
                agentWorkspace.sessionAttentionAlertQueue.enqueue(SessionAttentionAlertInfo(
                    threadID: recoveredThread.id,
                    threadTitle: recoveredThread.title,
                    reason: hasQuestions
                        ? .question(requestID: pendingReq.requestID)
                        : .approval(requestID: pendingReq.requestID),
                    detail: snippet
                ))
            } else {
                agentWorkspace.sessionAttentionAlertQueue.enqueue(SessionAttentionAlertInfo(
                    threadID: recoveredThread.id,
                    threadTitle: recoveredThread.title,
                    reason: .abnormalExit,
                    detail: L(
                        "Previous run exited abnormally and could not auto-resume.",
                        "上次运行异常中断且未能自动恢复。"
                    )
                ))
            }
        }
    }

    private nonisolated static func latestUnresolvedRuntimeRequest(
        in thread: AgentThreadRecord
    ) -> (requestID: String, title: String, detail: String?, questions: [UserInputQuestion])? {
        for turn in thread.turns.reversed() {
            for item in turn.items.reversed() {
                if case let .runtimeRequest(requestID, title, detail, questions, resolution) = item.kind,
                   resolution == nil {
                    return (requestID, title, detail, questions)
                }
            }
        }
        return nil
    }

    /// Clears delivered Notification Center entries and in-app top attention banners for whichever thread(s) are currently visible on screen.
    func clearDeliveredNotificationsForActiveAgentThreadIfVisible() {
        clearSessionAttentionAlertsForCurrentlyViewedThreads()
        guard !AppEnvironment.isAppStore else { return }
        var visibleIDs: Set<UUID> = []
        if let sideID = agentWorkspace.activeSideChatThreadID, isActivelyViewingAgentThread(sideID) {
            visibleIDs.insert(sideID)
        }
        if let selectedID = agentWorkspace.selectedThreadID, isActivelyViewingAgentThread(selectedID) {
            visibleIDs.insert(selectedID)
        }
        if !visibleIDs.isEmpty {
            MacDeviceService.shared.removeDeliveredNotifications(forThreadIDs: visibleIDs)
        }
    }

    /// Selects a thread from UI (`SidebarView` / switcher / citations), switching project focus when owned by an open project.
    func selectAgentThreadFromUI(
        _ threadID: UUID,
        autoCollapseListIfNeeded: Bool = true,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil,
        recordJumpOrigin: Bool = true,
        allowSideChatRedirect: Bool = true
    ) {
        let navigationToken: UInt64
        let coordinator = existingCoordinator ?? agentServices
        if let coordinator {
            coordinator.openThreadNavigationTask?.cancel()
            coordinator.openThreadNavigationTask = nil
            coordinator.openThreadNavigationToken &+= 1
            navigationToken = coordinator.openThreadNavigationToken
        } else {
            navigationToken = 0
        }

        let targetThread = agentWorkspace.threads.first(where: { $0.id == threadID })
        if allowSideChatRedirect,
           let targetThread,
           targetThread.origin == .sideChat,
           targetThread.parentThreadID != nil {
            openAgentThreadInPanel(
                threadID,
                autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                coordinator: existingCoordinator,
                recordJumpOrigin: recordJumpOrigin
            )
            return
        }
        // If the target historical/settled thread is an unhydrated stub, hydrate its single JSON file first (~2ms)
        // before switching selection so SwiftUI mounts the complete timeline once instead of flashing a placeholder
        // and rebuilding the entire view tree twice.
        if let targetThread,
           !targetThread.isBodyHydrated,
           targetThread.hasPersistedTurns,
           let coordinator {
            coordinator.openThreadNavigationTask = Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let hydrated = await coordinator.orchestration.thread(id: threadID)
                guard !Task.isCancelled, coordinator.openThreadNavigationToken == navigationToken else { return }
                if let hydrated {
                    self.upsertThreadInViewModel(hydrated)
                }
                self.finishSelectAgentThreadFromUI(
                    threadID,
                    autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                    coordinator: existingCoordinator,
                    recordJumpOrigin: recordJumpOrigin
                )
            }
            return
        }

        finishSelectAgentThreadFromUI(
            threadID,
            autoCollapseListIfNeeded: autoCollapseListIfNeeded,
            coordinator: existingCoordinator,
            recordJumpOrigin: recordJumpOrigin
        )
    }

    private func finishSelectAgentThreadFromUI(
        _ threadID: UUID,
        autoCollapseListIfNeeded: Bool,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil,
        recordJumpOrigin: Bool = true
    ) {
        let targetThread = agentWorkspace.threads.first(where: { $0.id == threadID })
        let targetOwner = targetThread.flatMap { owningProject(forThread: $0) }
        let switchesProject = settings.agentLayoutMode != .detachedWindow
            && targetOwner != nil
            && selectedProjectID != targetOwner?.id
        if recordJumpOrigin, !isNavigatingJumpHistory, !AppEnvironment.isAppStore,
           settings.agentLayoutMode == .replaceViewer, !switchesProject {
            if !agentPaneVisible {
                recordViewerJumpOriginBeforeEnteringReplaceAgent()
            } else if let prevSession = currentReplaceModeAgentJumpTarget(),
                      prevSession.threadID != threadID,
                      prevSession.projectID == selectedProjectID {
                jumpHistory.push(.agentSession(prevSession))
            }
        }
        if settings.agentLayoutMode != .detachedWindow {
            if let owner = targetOwner {
                if selectedProjectID != owner.id {
                    select(
                        owner,
                        reconcileAgentPane: false,
                        syncViewerImmediately: settings.agentLayoutMode != .replaceViewer
                    )
                }
            } else if let current = currentProject {
                captureWorktreeState(for: current)
            }
        }

        agentWorkspace.selectRealThread(threadID)
        agentWorkspace.sessionAttentionAlertQueue.clear(threadID: threadID)
        ensureThreadHydrated(threadID, includeParent: true, coordinator: existingCoordinator)
        if let selected = agentWorkspace.threads.first(where: { $0.id == threadID }) {
            if agentWorkspace.selectedRuntimeMode != selected.runtimeMode {
                agentWorkspace.selectedRuntimeMode = selected.runtimeMode
            }
            if agentWorkspace.selectedCLIControlMode != selected.cliControlMode {
                agentWorkspace.selectedCLIControlMode = selected.cliControlMode
            }
            if agentWorkspace.selectedAutoReviewOnFinish != selected.autoReviewOnFinish {
                agentWorkspace.selectedAutoReviewOnFinish = selected.autoReviewOnFinish
            }
            if agentWorkspace.selectedAutoReviewPromptPresetID != selected.autoReviewPromptPresetID {
                agentWorkspace.selectedAutoReviewPromptPresetID = selected.autoReviewPromptPresetID
            }
        }
        markAgentThreadRead(threadID)
        if settings.agentLayoutMode != .detachedWindow {
            openAgentWorkspace(
                autoCollapseListIfNeeded: autoCollapseListIfNeeded,
                coordinator: existingCoordinator
            )
        }
        refreshAgentWorkspaceFiles()
        syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: false)
    }

    /// Selects a draft from UI, switching project focus when owned by an open project.
    func selectAgentDraftFromUI(_ draftID: UUID, recordJumpOrigin: Bool = true) {
        if let coordinator = agentServices {
            coordinator.openThreadNavigationTask?.cancel()
            coordinator.openThreadNavigationTask = nil
            coordinator.openThreadNavigationToken &+= 1
        }
        let targetDraft = agentWorkspace.draftThreads.first(where: { $0.id == draftID })
            ?? (agentWorkspace.pendingDraft?.id == draftID ? agentWorkspace.pendingDraft : nil)
        let targetOwner = targetDraft.flatMap { owningProject(forDraft: $0) }
        let switchesProject = settings.agentLayoutMode != .detachedWindow
            && targetOwner != nil
            && selectedProjectID != targetOwner?.id
        if recordJumpOrigin, !isNavigatingJumpHistory, !AppEnvironment.isAppStore,
           settings.agentLayoutMode == .replaceViewer, !switchesProject {
            if !agentPaneVisible {
                recordViewerJumpOriginBeforeEnteringReplaceAgent()
            } else if let prevSession = currentReplaceModeAgentJumpTarget(),
                      prevSession.draftID != draftID,
                      prevSession.projectID == selectedProjectID {
                jumpHistory.push(.agentSession(prevSession))
            }
        }
        if settings.agentLayoutMode != .detachedWindow {
            if let owner = targetOwner {
                if selectedProjectID != owner.id {
                    select(
                        owner,
                        reconcileAgentPane: false,
                        syncViewerImmediately: settings.agentLayoutMode != .replaceViewer
                    )
                }
            } else if let current = currentProject {
                captureWorktreeState(for: current)
            }
        }

        agentWorkspace.selectDraft(draftID)
        if settings.agentLayoutMode != .detachedWindow {
            openAgentWorkspace(autoCollapseListIfNeeded: true)
        }
        refreshAgentWorkspaceFiles()
        syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: false)
    }

    func openDetachedAgentWindow(coordinator existingCoordinator: AgentServicesCoordinator? = nil) {
        guard !AppEnvironment.isAppStore,
              let coordinator = existingCoordinator ?? agentServices else { return }
        if coordinator.detachedWindowController == nil {
            coordinator.detachedWindowController = AgentDetachedWindowController(store: self)
        }
        if let selectedID = agentWorkspace.selectedThreadID {
            ensureThreadHydrated(selectedID, includeParent: true, coordinator: coordinator)
        }
        coordinator.detachedWindowController?.showAndFocus()
        clearSessionAttentionAlertsForCurrentlyViewedThreads()
    }

    func closeDetachedAgentWindow() {
        agentServices?.detachedWindowController?.closeProgrammatically()
    }

    func handleDetachedAgentWindowClosedByUser() {
        guard settings.agentLayoutMode == .detachedWindow else { return }
        settings.agentLayoutMode = .rightPane
        agentWorkspace.layoutMode = .rightPane
        agentPaneVisible = false
        settings.agentPaneVisible = false
        settings.save()
    }

    /// Resolves the target project/worktree for `⌘N` new-thread creation based on active window context.
    func resolveCurrentProjectForNewThread(preferDetachedThreadContext: Bool = false) -> Project? {
        let selectedThreadOwner: Project? = {
            guard let thread = agentWorkspace.selectedThread else { return nil }
            if let pid = thread.projectID, let direct = project(pid) {
                return direct
            }
            if let wtPath = thread.worktreePath, let match = matchingOpenProject(forPath: wtPath) {
                return match
            }
            if let repoPath = thread.repoRootPath, let match = matchingOpenProject(forPath: repoPath) {
                return match
            }
            return nil
        }()
        if preferDetachedThreadContext {
            return selectedThreadOwner ?? currentProject ?? projects.first
        }
        return currentProject ?? selectedThreadOwner ?? projects.first
    }

    /// Shortcut (`⌘N`): immediately starts a new Agent thread in the active project/worktree and focuses the composer.
    func createAgentThreadShortcut() {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if popup != nil {
            dismissPopup(restoreFocus: false)
        }
        agentWorkspace.newThreadProjectPickerPresented = false

        let isDetachedKey = agentServices?.detachedWindowController?.window.map { NSApp.keyWindow === $0 } ?? false
        let target = resolveCurrentProjectForNewThread(preferDetachedThreadContext: isDetachedKey)
        openNewAgentDraft(
            in: target,
            createNewWorktree: false,
            selectProjectInMainWindow: settings.agentLayoutMode != .detachedWindow
        )
    }

    /// Shortcut (`⌘⇧N`): presents a searchable Project / Worktree picker and opens a draft thread in the chosen workspace.
    func presentNewAgentThreadProjectPicker() {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        syncAgentWorkspaceContext()
        let isDetachedKey = agentServices?.detachedWindowController?.window.map { NSApp.keyWindow === $0 } ?? false
        if isDetachedKey {
            agentWorkspace.newThreadProjectPickerPresented.toggle()
            if agentWorkspace.newThreadProjectPickerPresented {
                agentWorkspace.newThreadProjectPickerFocusToken += 1
            }
            return
        }
        if popup == .newThreadProjectPicker {
            dismissPopup()
            return
        }
        agentWorkspace.newThreadProjectPickerFocusToken += 1
        present(.newThreadProjectPicker)
    }

    func createAgentThreadAndOpenPane(origin: AgentThreadOrigin = .chat) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        openNewAgentDraft(
            in: resolveCurrentProjectForNewThread(),
            createNewWorktree: false,
            selectProjectInMainWindow: settings.agentLayoutMode != .detachedWindow
        )
    }

    nonisolated static let scratchWorkspaceDirectoryPrefix = "dif-scratch-"

    /// Creates a dedicated temporary working directory under `/tmp/` for project-free ("No Project") agent threads.
    nonisolated static func createScratchWorkspaceDirectory(id: UUID = UUID()) -> String {
        let baseURL = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let folderName = "\(scratchWorkspaceDirectoryPrefix)\(id.uuidString.prefix(8).lowercased())"
        let dirURL = baseURL.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        return dirURL.path
    }

    nonisolated static func isScratchWorkspacePath(_ path: String?) -> Bool {
        guard let path else { return false }
        let standardized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        let parent = (standardized as NSString).deletingLastPathComponent
        let name = (standardized as NSString).lastPathComponent
        return (parent == "/tmp" || parent == "/private/tmp") && name.hasPrefix(scratchWorkspaceDirectoryPrefix)
    }

    /// Opens an empty composer draft unbound from any project, backed by a fresh `/tmp/` working directory.
    func openNewNoProjectAgentDraft(selectProjectInMainWindow: Bool = true) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if selectProjectInMainWindow {
            recordViewerJumpOriginBeforeEnteringReplaceAgent()
            if let current = currentProject {
                captureWorktreeState(for: current)
            }
            openAgentWorkspace(autoCollapseListIfNeeded: true)
        }
        syncAgentWorkspaceContext()

        let scratchPath = Self.createScratchWorkspaceDirectory()
        let modelSelection = settings.defaultAgentModelSelection
        let runtimeMode = settings.runtimeMode(for: modelSelection.provider)
        let personaID = settings.defaultAgentPersonaID
            ?? agentWorkspace.selectedPersonaID
            ?? agentWorkspace.availablePersonas.first(where: \.isDefault)?.id
            ?? "soul-engineer"

        agentWorkspace.beginNewDraft(
            projectID: nil,
            repoRootPath: nil,
            worktreePath: scratchPath,
            createNewWorktree: false,
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: agentWorkspace.selectedInteractionMode,
            personaID: personaID
        )
        refreshAgentWorkspaceFiles()
        terminals.syncVisibilityForCurrentProject()
    }

    /// Opens an empty composer draft bound to `project` (optionally marked to provision a random worktree upon Send),
    /// matching t3code so nothing appears in the sidebar or touches disk until the user types or sends.
    func openNewAgentDraft(
        in project: Project?,
        createNewWorktree: Bool,
        selectProjectInMainWindow: Bool = true
    ) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        let switchesProject = selectProjectInMainWindow
            && project != nil
            && !createNewWorktree
            && selectedProjectID != project?.id
        if selectProjectInMainWindow, !switchesProject {
            recordViewerJumpOriginBeforeEnteringReplaceAgent()
        }
        if let project {
            guard !project.needsAccess, !gitMissing || !createNewWorktree else { return }
            if !createNewWorktree, selectProjectInMainWindow {
                if selectedProjectID != project.id {
                    select(project)
                }
            }
        }
        if selectProjectInMainWindow {
            openAgentWorkspace(autoCollapseListIfNeeded: true)
        }
        syncAgentWorkspaceContext()

        let ownerProject = project.flatMap { p in p.worktreeOf.flatMap { self.project($0) } ?? p }
        let repoRootPath = ownerProject?.url.path ?? agentWorkspace.activeRepoRootPath
        let worktreePath = project?.url.path ?? repoRootPath
        let baseBranch: String? = createNewWorktree
            ? (ProviderInstanceConfig.nonEmpty(project?.status.branch)
                ?? agentWorkspace.resolvedBranchName(forPath: worktreePath, projectID: project?.id ?? ownerProject?.id))
            : nil
        let modelSelection = settings.defaultAgentModelSelection
        let runtimeMode = settings.runtimeMode(for: modelSelection.provider)
        let personaID = settings.defaultAgentPersonaID
            ?? agentWorkspace.selectedPersonaID
            ?? agentWorkspace.availablePersonas.first(where: \.isDefault)?.id
            ?? "soul-engineer"

        let rememberedComposer = settings.agentComposerDefaults(forProjectPath: repoRootPath ?? worktreePath)

        agentWorkspace.beginNewDraft(
            projectID: project?.id ?? ownerProject?.id,
            repoRootPath: repoRootPath,
            worktreePath: worktreePath,
            createNewWorktree: createNewWorktree,
            baseBranch: baseBranch,
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            interactionMode: agentWorkspace.selectedInteractionMode,
            personaID: personaID,
            cliControlMode: rememberedComposer.cliControlMode,
            autoReviewOnFinish: rememberedComposer.autoReviewOnFinish,
            autoReviewPromptPresetID: rememberedComposer.autoReviewPromptPresetID
        )
        if let worktreePath {
            refreshBranchesForAgent(at: worktreePath)
        }
    }

    /// Opens a new Agent composer draft (or rebinds an existing empty thread to a random worktree).
    func createAgentThread(
        in project: Project,
        createNewWorktree: Bool,
        selectProjectInMainWindow: Bool = true,
        rebindingThreadID: UUID? = nil
    ) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if rebindingThreadID == nil {
            openNewAgentDraft(
                in: project,
                createNewWorktree: createNewWorktree,
                selectProjectInMainWindow: selectProjectInMainWindow
            )
            return
        }

        guard let rebindingThreadID, createNewWorktree, !project.needsAccess, !gitMissing else { return }
        let ownerProject = project.worktreeOf.flatMap { self.project($0) } ?? (project.worktreeOf == nil ? project : nil)
        let wasViewingThread = (agentWorkspace.selectedThreadID == rebindingThreadID && agentWorkspace.activeDraftID == nil)
        let perform: @MainActor () async -> Void = { [weak self] in
            guard let self,
                  let provisioned = await self.provisionRandomWorktree(
                    from: project,
                    fallbackRepoPath: ownerProject?.url.path,
                    transitioningThreadID: rebindingThreadID,
                    selectInMainWindow: selectProjectInMainWindow
                  ) else { return }
            if let coordinator = self.agentServices,
               let existing = self.agentWorkspace.threads.first(where: { $0.id == rebindingThreadID }),
               !existing.hasPersistedTurns,
               let rebound = try? await coordinator.orchestration.execute(
                   .setThreadWorktree(
                       threadID: rebindingThreadID,
                       projectID: provisioned.project?.id,
                       repoRootPath: provisioned.repoRootPath,
                       worktreePath: provisioned.worktreePath
                   )
               ) {
                self.upsertThreadInViewModel(rebound)
                if wasViewingThread && self.agentWorkspace.selectedThreadID != rebound.id {
                    self.agentWorkspace.selectRealThread(rebound.id)
                }
                self.refreshAgentWorkspaceFiles()
            }
            self.agentWorkspace.composerFocusToken += 1
        }

        if let activityTarget = ownerProject ?? (projects.contains(where: { $0.id == project.id }) ? project : nil) {
            runActivity(L("Creating worktree…", "正在创建 Worktree…"), in: activityTarget, perform)
        } else {
            Task { @MainActor in await perform() }
        }
    }

    /// Creates a new sibling Git worktree on disk using a pure random branch placeholder (`agent-wt-<random>`),
    /// deferring semantic slug/title generation until the user actually sends a message.
    func provisionRandomWorktree(
        from project: Project?,
        fallbackRepoPath: String?,
        fallbackSourcePath: String? = nil,
        baseRef: String? = nil,
        transitioningThreadID: UUID? = nil,
        selectInMainWindow: Bool
    ) async -> (project: Project?, repoRootPath: String, worktreePath: String)? {
        guard !AppEnvironment.isAppStore, !gitMissing else { return nil }
        let ownerProject = project.flatMap { p in p.worktreeOf.flatMap { self.project($0) } ?? (p.worktreeOf == nil ? p : nil) }
        let mainURL: URL
        if let ownerProject {
            mainURL = ownerProject.url
        } else if let project {
            mainURL = (await Git.mainWorktreeRoot(for: project.url)) ?? project.url
        } else if let fallbackRepoPath, !fallbackRepoPath.isEmpty {
            let url = URL(fileURLWithPath: fallbackRepoPath, isDirectory: true)
            mainURL = (await Git.mainWorktreeRoot(for: url)) ?? url
        } else {
            return nil
        }

        let mainKey = Self.canonicalWorktreeKey(for: mainURL.path)
        let mainProject = ownerProject ?? projects.first {
            Self.canonicalWorktreeKey(for: $0.url.path) == mainKey
        }

        let sourceURL: URL? = {
            if let project { return project.url }
            if let fallbackSourcePath, !fallbackSourcePath.isEmpty {
                return URL(fileURLWithPath: fallbackSourcePath, isDirectory: true)
            }
            if let fallbackRepoPath, !fallbackRepoPath.isEmpty {
                return URL(fileURLWithPath: fallbackRepoPath, isDirectory: true)
            }
            return mainURL
        }()

        let resolvedBaseRef: String? = await {
            if let explicit = ProviderInstanceConfig.nonEmpty(baseRef) {
                return explicit
            }
            if let projectBranch = ProviderInstanceConfig.nonEmpty(project?.status.branch) {
                return projectBranch
            }
            if let sourceURL {
                if let branch = await Worktree.currentBranch(in: sourceURL), !branch.isEmpty {
                    return branch
                }
                if let headOID = try? await Git.runString(["rev-parse", "--verify", "--quiet", "HEAD"], in: sourceURL)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !headOID.isEmpty {
                    return headOID
                }
            }
            return nil
        }()

        let existingLocalBranches: Set<String> = Set(
            ((try? await Git.branches(in: mainURL)) ?? [])
                .filter { $0.kind == .local }
                .map(\.shortName)
        )
        let randomBranch = ThreadTitleService.makeRandomWorktreeBranch()
        let resolvedTarget = Git.uniqueWorktreeTarget(
            for: mainURL,
            slug: randomBranch,
            existingLocalBranches: existingLocalBranches
        )
        let branchName = resolvedTarget.branch
        let destination = resolvedTarget.destination

        let parentDir = destination.deletingLastPathComponent()
        if FolderAccess.shared.isNeeded, !FolderAccess.shared.covers(parentDir.path) {
            let granted = await requestWorktreeFolderAccess(parentDir)
            guard granted else {
                showToast(L(
                    "Folder access is needed to create the work tree there",
                    "需要授权访问该文件夹才能在那里创建工作树"
                ))
                return nil
            }
        }

        do {
            try await Git.addWorktree(
                in: mainURL,
                at: destination,
                branch: branchName,
                createBranch: true,
                baseRef: resolvedBaseRef
            )
            let createdProject = await registerCreatedWorktree(
                at: destination,
                under: mainProject,
                selectInMainWindow: false
            )
            let newKey = Self.canonicalWorktreeKey(for: destination.path)
            agentWorkspace.branchCacheByWorktreePath[newKey] = branchName

            let wasViewingTransitioningThread = transitioningThreadID.map {
                agentWorkspace.selectedThreadID == $0
                    && agentWorkspace.activeDraftID == nil
                    && !agentWorkspace.hasClosedActiveSession
            } ?? false

            if let transitioningThreadID,
               let idx = agentWorkspace.threads.firstIndex(where: { $0.id == transitioningThreadID }) {
                agentWorkspace.threads[idx].projectID = createdProject?.id
                agentWorkspace.threads[idx].repoRootPath = mainURL.path
                agentWorkspace.threads[idx].worktreePath = destination.path
            }

            if let createdProject {
                markWorktreeAgentOpened(for: createdProject)
                integratedAgentVisibleByWorktree[newKey] = true
            }

            if selectInMainWindow {
                if let transitioningThreadID {
                    if wasViewingTransitioningThread {
                        if let createdProject, selectedProjectID != createdProject.id {
                            select(createdProject, reconcileAgentPane: false)
                        }
                        if agentWorkspace.selectedThreadID != transitioningThreadID {
                            agentWorkspace.selectedThreadID = transitioningThreadID
                        }
                        agentWorkspace.hasClosedActiveSession = false
                        lastFocusedContentSurface = .agent
                        if !agentPaneVisible {
                            openAgentWorkspace(autoCollapseListIfNeeded: true)
                        } else {
                            syncAgentWorkspaceContext()
                            refreshAgentWorkspaceFiles()
                        }
                    }
                } else {
                    if let createdProject, selectedProjectID != createdProject.id {
                        select(createdProject)
                    }
                    openAgentWorkspace(autoCollapseListIfNeeded: true)
                }
            } else {
                syncAgentWorkspaceContext()
            }
            return (createdProject, mainURL.path, destination.path)
        } catch {
            showFailure(L("Could not create worktree", "无法创建 Worktree"), error)
            return nil
        }
    }

    func openAgentConnectSheet() {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        openAgentWorkspace(autoCollapseListIfNeeded: true)
        agentWorkspace.connectSheetToken += 1
        refreshConnectState()
    }

    func openAgentSchedulesSheet() {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        openAgentWorkspace(autoCollapseListIfNeeded: true)
        agentWorkspace.schedulesSheetToken += 1
        Task { [weak self] in
            await self?.refreshSchedulesSkillsAndTCC()
        }
    }

    /// Synchronizes active DiffCode project/worktree context and full project list snapshot onto `agentWorkspace`.
    func syncAgentWorkspaceContext() {
        guard !AppEnvironment.isAppStore else { return }
        agentWorkspace.activeProjectID = currentProject?.id
        let snapshot = workspaceProjectItemsSnapshot()
        var branchCache = agentWorkspace.branchCacheByWorktreePath
        for item in snapshot where !item.branch.isEmpty {
            branchCache[Self.canonicalWorktreeKey(for: item.path)] = item.branch
        }
        agentWorkspace.projectsSnapshot = snapshot
        agentWorkspace.branchCacheByWorktreePath = branchCache
        if let project = currentProject {
            agentWorkspace.activeWorktreePath = project.url.path
            if let parentID = project.worktreeOf,
               let mainProject = projects.first(where: { $0.id == parentID }) {
                agentWorkspace.activeRepoRootPath = mainProject.url.path
            } else {
                agentWorkspace.activeRepoRootPath = project.url.path
            }
            agentWorkspace.activeBranchName = project.status.branch
        } else {
            agentWorkspace.activeRepoRootPath = nil
            agentWorkspace.activeWorktreePath = nil
            agentWorkspace.activeBranchName = nil
        }
        if agentWorkspace.selectedThread == nil && agentWorkspace.activeDraft == nil {
            applyRememberedAgentComposerDefaults(for: currentProject)
        }
        syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: false)
    }

    // MARK: - Event Stream & Bootstrap

    /// Lazily hydrates a single thread record (and optionally its parent) from `ThreadStore` into `agentWorkspace.threads`
    /// when only a lightweight index stub is resident in memory.
    func ensureThreadHydrated(
        _ threadID: UUID,
        includeParent: Bool = true,
        coordinator existingCoordinator: AgentServicesCoordinator? = nil
    ) {
        guard let coordinator = existingCoordinator ?? agentServices else { return }
        if let existing = agentWorkspace.threads.first(where: { $0.id == threadID }),
           existing.isBodyHydrated {
            if includeParent,
               let parentID = existing.parentThreadID,
               agentWorkspace.threads.first(where: { $0.id == parentID })?.isBodyHydrated != true {
                ensureThreadHydrated(parentID, includeParent: false, coordinator: coordinator)
            }
            return
        }
        guard coordinator.hydratingThreadTasks[threadID] == nil else { return }
        let task = Task<AgentThreadRecord?, Never> { @MainActor [weak self, weak coordinator] in
            defer { coordinator?.hydratingThreadTasks.removeValue(forKey: threadID) }
            guard let self, let coordinator else { return nil }
            let hydrated = await coordinator.orchestration.thread(id: threadID)
            guard !Task.isCancelled else { return nil }
            if let hydrated {
                self.upsertThreadInViewModel(hydrated)
                if includeParent,
                   let parentID = hydrated.parentThreadID,
                   self.agentWorkspace.threads.first(where: { $0.id == parentID })?.isBodyHydrated != true {
                    self.ensureThreadHydrated(parentID, includeParent: false, coordinator: coordinator)
                }
            }
            return hydrated
        }
        coordinator.hydratingThreadTasks[threadID] = task
    }

    /// Batch-hydrates only the specified thread IDs that are not yet hydrated in `agentWorkspace.threads`.
    func hydrateThreadsIfNeeded(
        ids: [UUID],
        coordinator: AgentServicesCoordinator
    ) async {
        var missingIDs: [UUID] = []
        var inflightTasks: [Task<AgentThreadRecord?, Never>] = []
        var seen = Set<UUID>()
        for id in ids where seen.insert(id).inserted {
            if agentWorkspace.threads.first(where: { $0.id == id })?.isBodyHydrated == true {
                continue
            }
            if let existingTask = coordinator.hydratingThreadTasks[id] {
                inflightTasks.append(existingTask)
                continue
            }
            missingIDs.append(id)
        }
        if !missingIDs.isEmpty {
            let loaded = await coordinator.orchestration.threads(ids: missingIDs)
            for record in loaded {
                upsertThreadInViewModel(record)
            }
        }
        for task in inflightTasks {
            _ = await task.value
        }
    }

    func reloadAgentBootstrapState(coordinator: AgentServicesCoordinator) async {
        syncAgentWorkspaceContext()
        let recovery = await coordinator.orchestration.recoverInterruptedRuns(prepareAutoResume: true)
        let indexEntries = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
        let emptySideChats = indexEntries.filter { $0.origin == .sideChat && $0.turnCount == 0 && !$0.isRunning }
        let remainingEntries: [ThreadIndexEntry]
        if !emptySideChats.isEmpty {
            let emptyIDs = Set(emptySideChats.map(\.id))
            for orphan in emptySideChats {
                _ = try? await coordinator.orchestration.execute(.deleteThread(threadID: orphan.id))
            }
            remainingEntries = indexEntries.filter { !emptyIDs.contains($0.id) }
        } else {
            remainingEntries = indexEntries
        }

        let recoveredByID = Dictionary(uniqueKeysWithValues: recovery.recovered.map { ($0.id, $0) })
        let existingHydratedByID = Dictionary(
            uniqueKeysWithValues: agentWorkspace.threads
                .filter(\.isBodyHydrated)
                .map { ($0.id, $0) }
        )

        var merged: [AgentThreadRecord] = remainingEntries.map { entry in
            if let recovered = recoveredByID[entry.id] {
                return recovered
            }
            if let existingHydrated = existingHydratedByID[entry.id],
               existingHydrated.updatedAt >= entry.updatedAt {
                return existingHydrated
            }
            return AgentThreadRecord(indexEntry: entry)
        }

        // Preserve any concurrent in-flight, newly created context, or actively selected threads while bootstrap was loading.
        let activeSelectedThreadID = agentWorkspace.selectedThreadID
        for existing in agentWorkspace.threads
            where existing.isRunning || existing.origin.isContextArtifactOrigin || existing.id == activeSelectedThreadID {
            if !merged.contains(where: { $0.id == existing.id }) {
                merged.append(existing)
            }
        }
        agentWorkspace.threads = merged
        pruneInvalidAgentTargetsFromJumpHistory()
        let persistedDrafts = AgentDraftStorage.shared.load()
        agentWorkspace.restorePersistedDraftState(persistedDrafts)
        if agentWorkspace.selectedThreadID == nil && agentWorkspace.activeDraftID == nil {
            if hasAwaitedLaunchSelection {
                // Keep launch visibility intact while waiting for the persisted derived worktree to finish loading.
            } else if settings.agentLayoutMode != .detachedWindow, let currentProject {
                _ = selectDefaultOwnedSessionIfAvailable(for: currentProject, fallbackToEmpty: true)
            } else {
                agentWorkspace.selectedThreadID = agentWorkspace.visibleThreads.first?.id
                if let selectedID = agentWorkspace.selectedThreadID {
                    agentWorkspace.restoreComposerForRealThread(selectedID)
                }
            }
        }
        if settings.agentLayoutMode != .detachedWindow, let currentProject, !hasAwaitedLaunchSelection {
            let hasActiveUISelection = agentPaneVisible
                && (agentWorkspace.selectedThreadID != nil
                    || agentWorkspace.activeDraftID != nil
                    || coordinator.pendingNotificationThreadID != nil)
            let hasSession = agentWorkspace.restoredPersistedActiveSelectionOnLaunch
                || hasOpenedAgentSession(for: currentProject)
                || hasActiveUISelection
            if !agentPaneVisible && currentProject.preferredAgentPaneVisible == true && hasSession {
                agentPaneVisible = true
                settings.agentPaneVisible = true
                settings.save()
            }
            if agentPaneVisible && !hasSession {
                agentPaneVisible = false
                settings.agentPaneVisible = false
                settings.save()
            } else if agentPaneVisible && hasSession {
                integratedAgentVisibleByWorktree[Self.canonicalWorktreeKey(for: currentProject.url.path)] = true
                if settings.agentLayoutMode == .replaceViewer {
                    lastFocusedContentSurface = .agent
                }
            }
        }
        completeBootstrapPendingNotificationJumpIfNeeded(coordinator: coordinator)

        // Hydrate only the currently selected thread, active side chat, running/waiting threads, and auto-resume targets.
        var eagerHydrateIDs: [UUID] = []
        let entryByID = Dictionary(uniqueKeysWithValues: remainingEntries.map { ($0.id, $0) })
        func enqueueWithParent(_ id: UUID?) {
            guard let id else { return }
            eagerHydrateIDs.append(id)
            if let parentID = entryByID[id]?.parentThreadID {
                eagerHydrateIDs.append(parentID)
            }
        }
        enqueueWithParent(agentWorkspace.selectedThreadID)
        enqueueWithParent(agentWorkspace.activeSideChatThreadID)
        for entry in remainingEntries where entry.isRunning || entry.latestTurnStatus?.isActive == true {
            enqueueWithParent(entry.id)
        }
        for candidate in recovery.autoResumeCandidates {
            enqueueWithParent(candidate.threadID)
        }
        await hydrateThreadsIfNeeded(ids: eagerHydrateIDs, coordinator: coordinator)

        syncActiveRunDeviceState(coordinator: coordinator)
        let bootConfigs = await ProviderRegistry.shared.loadConfigs()
        agentWorkspace.providerInstances = bootConfigs
        let cachedBootModels = await ProviderRegistry.shared.cachedModels(for: bootConfigs)
        if !cachedBootModels.isEmpty {
            agentWorkspace.availableModels = cachedBootModels
        }
        let resumedIDs: Set<UUID>
        if !recovery.autoResumeCandidates.isEmpty {
            resumedIDs = Set(await coordinator.orchestration.resumeInterruptedThreads(recovery.autoResumeCandidates))
        } else {
            resumedIDs = []
        }
        enqueueBootstrapRecoveryAttentionAlerts(
            recoveredThreads: recovery.recovered,
            resumedThreadIDs: resumedIDs
        )
        let activeCwd = agentWorkspace.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        coordinator.activeSlashWorkspaceKey = agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
        agentWorkspace.providerSlashCommandsByProvider = await ProviderRegistry.shared.cachedSlashCommands(
            for: bootConfigs,
            cwd: activeCwd
        )
        await refreshProvidersAndModels()
        await refreshSchedulesSkillsAndTCC()
        agentWorkspace.pairedDevices = await coordinator.authService.listConnectedDevices()
        refreshAgentWorkspaceFiles()
        // Run cloud Relay reconciliation in the background so a slow/unreachable relay never blocks startup
        // or delays binding the local LAN Connect server (`connectPort`).
        Task { [weak coordinator] in
            guard let coordinator else { return }
            let latestEntriesForRelay = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
            await coordinator.relayService.reconcileAgentActivities(entries: latestEntriesForRelay)
        }
    }

    private static let streamingDeltaBatchIntervalSeconds: TimeInterval = 0.033

    private func startOrchestrationEventSubscription(coordinator: AgentServicesCoordinator) async {
        coordinator.eventStreamTask?.cancel()
        coordinator.deltaFlushTask?.cancel()
        coordinator.deltaFlushTask = nil
        _ = coordinator.deltaCoalescer.drain()
        let stream = await coordinator.orchestration.eventStream(for: nil)
        coordinator.eventStreamTask = Task { [weak self, weak coordinator] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard let self, let coordinator else { break }
                self.applyOrchestrationEvent(event, coordinator: coordinator)
            }
        }
    }

    private func startSessionShareSubscription(coordinator: AgentServicesCoordinator) async {
        coordinator.sessionShareEventTask?.cancel()
        await coordinator.sessionShareService.startWatchingOrchestration()
        let stream = await coordinator.sessionShareService.subscribeDesktopEvents()
        coordinator.sessionShareEventTask = Task { [weak self, weak coordinator] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard let self, let coordinator else { break }
                switch event {
                case .stateChanged(let snapshot):
                    self.applySessionShareWorkspaceSnapshot(snapshot, coordinator: coordinator)

                case let .approvalRequired(threadID, message, threadTitle):
                    self.agentWorkspace.activeGuestRiskAlert = GuestRiskAlertInfo(
                        threadID: threadID,
                        threadTitle: threadTitle,
                        message: message
                    )
                    Task { @MainActor [weak self, weak coordinator] in
                        guard let self, let coordinator else { return }
                        await self.handleGuestMessageApprovalNotification(
                            threadID: threadID,
                            message: message,
                            threadTitle: threadTitle,
                            coordinator: coordinator,
                            shouldStillNotify: { [weak self] in
                                self?.agentWorkspace.pendingGuestMessagesByThreadID[threadID]?
                                    .contains(where: { $0.id == message.id && $0.status == .pendingApproval }) ?? false
                            }
                        )
                    }
                }
            }
        }
    }

    private func enqueueCoalescableDelta(
        _ delta: ProviderStreamDelta,
        threadID: UUID,
        turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        let now = Date()
        if coordinator.deltaCoalescer.isEmpty,
           now.timeIntervalSince(coordinator.lastDeltaFlushAt) >= Self.streamingDeltaBatchIntervalSeconds {
            coordinator.lastDeltaFlushAt = now
            agentWorkspace.recordRunDelta(delta, threadID: threadID, turnID: turnID, at: now)
            applyDeltaToViewModel(delta, threadID: threadID, turnID: turnID)
            return
        }
        coordinator.deltaCoalescer.append(threadID: threadID, turnID: turnID, delta: delta)
        guard coordinator.deltaFlushTask == nil else { return }
        coordinator.deltaFlushTask = Task { [weak self, weak coordinator] in
            try? await Task.sleep(for: .milliseconds(33))
            guard !Task.isCancelled, let self, let coordinator else { return }
            self.flushPendingTurnDeltas(coordinator: coordinator)
        }
    }

    private func flushPendingTurnDeltas(coordinator: AgentServicesCoordinator) {
        coordinator.deltaFlushTask?.cancel()
        coordinator.deltaFlushTask = nil
        let batch = coordinator.deltaCoalescer.drain()
        guard !batch.isEmpty else { return }
        let now = Date()
        coordinator.lastDeltaFlushAt = now

        // Apply consecutive deltas for the same (threadID, turnID) onto a single local copy so `@Observable` fires once per turn.
        var cursor = 0
        while cursor < batch.count {
            let threadID = batch[cursor].threadID
            let turnID = batch[cursor].turnID
            var end = cursor + 1
            while end < batch.count && batch[end].threadID == threadID && batch[end].turnID == turnID {
                end += 1
            }
            let turnDeltas = batch[cursor..<end].map(\.delta)
            agentWorkspace.recordRunDeltas(turnDeltas, threadID: threadID, turnID: turnID, at: now)
            let hasMutatingDelta = turnDeltas.contains(where: Self.deltaMutatesTurnRecord)
            if hasMutatingDelta {
                let mayAffectSidebar = turnDeltas.contains(where: Self.deltaMayAffectSidebarMetadata)
                agentWorkspace.applyStreamingTurnDeltas(
                    threadID: threadID,
                    turnID: turnID,
                    mayAffectSidebarMetadata: mayAffectSidebar
                ) { turn in
                    for delta in turnDeltas {
                        Self.applyDelta(delta, to: &turn)
                    }
                }
            }
            cursor = end
        }
    }

    func applyOrchestrationEvent(_ event: OrchestrationEvent, coordinator: AgentServicesCoordinator) {
        if case .turnDelta(let threadID, let turnID, let delta) = event {
            if StreamingDeltaCoalescer.isCoalescable(delta) {
                enqueueCoalescableDelta(delta, threadID: threadID, turnID: turnID, coordinator: coordinator)
                return
            }
            flushPendingTurnDeltas(coordinator: coordinator)
            agentWorkspace.recordRunDelta(delta, threadID: threadID, turnID: turnID)
            applyDeltaToViewModel(delta, threadID: threadID, turnID: turnID)
            return
        }
        flushPendingTurnDeltas(coordinator: coordinator)
        switch event {
        case .threadSnapshot(let record), .threadCreated(let record), .threadUpdated(let record):
            let previous = agentWorkspace.threads.first(where: { $0.id == record.id })
            upsertThreadInViewModel(record)
            if case .threadCreated = event {
                coordinator.lastAgentTurnActivityAt = Date()
                if !record.origin.isChildThread,
                   !record.origin.isContextArtifactOrigin,
                   !agentWorkspace.hasActiveDraftInput {
                    agentWorkspace.selectRealThread(record.id)
                }
            }
            let stoppedWithoutNotification =
                (previous?.isRunning == true || previous?.latestTurnStatus == .waitingApproval)
                && !record.isRunning
                && record.latestTurnStatus != .waitingApproval
                && record.turns.last?.status != .waitingApproval
                && record.latestTurnStatus != .completed
                && record.latestTurnStatus?.isFailed != true
            if record.isArchived || (previous != nil && !previous!.isSettled && record.isSettled) {
                removeAgentSessionFromNavigationHistory(threadID: record.id)
            }
            if record.isArchived {
                let activeSideParentID = agentWorkspace.activeSideChatThreadID.flatMap { sideID in
                    agentWorkspace.threads.first(where: { $0.id == sideID })?.parentThreadID
                }
                agentWorkspace.forgetRememberedSideChat(threadID: record.id)
                if agentWorkspace.activeSideChatThreadID == record.id
                    || activeSideParentID == record.id
                    || agentWorkspace.pendingSideChatDraft?.parentThreadID == record.id {
                    agentWorkspace.closeSideChat()
                }
            }
            if record.isArchived || record.isSettled,
               let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[record.id] {
                switch deferred.phase {
                case .awaitingEvaluation:
                    resolveAutoReviewEvaluationSuperseded(
                        threadID: record.id,
                        turnID: deferred.sourceTurnID,
                        coordinator: coordinator
                    )
                case .reviewRunning(let taskToken, let reviewThreadID):
                    cancelDeferredAutoReviewCompletion(
                        threadID: record.id,
                        taskToken: taskToken,
                        reviewThreadIDOverride: reviewThreadID,
                        coordinator: coordinator
                    )
                }
            }
            if record.origin != .subagent,
               !record.isRunning && (record.isSettled || record.isArchived || stoppedWithoutNotification) {
                let projTitle = projectTitle(forThreadID: record.id)
                Task {
                    await coordinator.relayService.scheduleAgentActivity(
                        threadID: record.id,
                        projectTitle: projTitle,
                        threadTitle: record.title,
                        phase: nil
                    )
                }
            }
            if record.origin == .subagent {
                let transitionedToIdle = previous?.isRunning == true && !record.isRunning
                let isNewlyCreatedCompleted = previous == nil && !record.isRunning
                if transitionedToIdle {
                    schedulePostTaskQuotaRefresh(
                        coordinator: coordinator,
                        preferredSelection: record.modelSelection
                    )
                }
                let needsInitialOrRefinedTitle = settings.autoGenerateThreadTitles
                    && !record.hasCustomTitle
                    && (record.titleNeedsRefinement || AgentThreadRecord.isPlaceholderTitle(record.title))
                if needsInitialOrRefinedTitle && (previous == nil || transitionedToIdle || isNewlyCreatedCompleted) {
                    scheduleSubagentTitleGenerationIfNeeded(for: record, coordinator: coordinator)
                }
            }
        case .threadDeleted(let threadID):
            let activeSideParentID = agentWorkspace.activeSideChatThreadID.flatMap { sideID in
                agentWorkspace.threads.first(where: { $0.id == sideID })?.parentThreadID
            }
            agentWorkspace.forgetRememberedSideChat(threadID: threadID)
            if agentWorkspace.activeSideChatThreadID == threadID
                || activeSideParentID == threadID
                || agentWorkspace.pendingSideChatDraft?.parentThreadID == threadID {
                agentWorkspace.closeSideChat()
            }
            agentWorkspace.clearTimelineScrollMemory(for: threadID)
            agentWorkspace.threads.removeAll { $0.id == threadID }
            removeAgentSessionFromNavigationHistory(threadID: threadID)
            if agentWorkspace.selectedThreadID == threadID {
                if let nextID = agentWorkspace.visibleThreads.first?.id {
                    agentWorkspace.selectRealThread(nextID)
                } else {
                    agentWorkspace.selectedThreadID = nil
                    applyRememberedAgentComposerDefaults(for: currentProject)
                }
            }
            clearChangedFilesReviewState(forDeletedReviewThread: threadID)
            cancelThreadChangedFilesAIReview(threadID: threadID, coordinatorOverride: coordinator)
            agentWorkspace.changedFilesAIStateByThreadID.removeValue(forKey: threadID)
            if let deferred = coordinator.deferredAutoReviewNotificationsByThreadID.removeValue(forKey: threadID),
               case .reviewRunning(_, let reviewThreadID) = deferred.phase,
               let reviewThreadID {
                Task { @MainActor [weak self, weak coordinator] in
                    guard let self, let coordinator else { return }
                    await self.clearReviewThreadRelayActivity(reviewThreadID: reviewThreadID, coordinator: coordinator)
                }
            }
            coordinator.skillExtractionTasksByThreadID.removeValue(forKey: threadID)?.cancel()
            let threadKeyPrefix = "\(threadID.uuidString):"
            coordinator.savingExtractedSkillTurnKeys = coordinator.savingExtractedSkillTurnKeys.filter {
                !$0.hasPrefix(threadKeyPrefix)
            }
            if let removedProgress = agentWorkspace.skillExtractionProgressByThreadID.removeValue(forKey: threadID) {
                for turnID in removedProgress.keys {
                    coordinator.activeSkillExtractionProgressByTurnID.removeValue(forKey: turnID)
                }
            }
            MacDeviceService.shared.removeDeliveredNotifications(forThreadID: threadID)
            agentWorkspace.sessionAttentionAlertQueue.clear(threadID: threadID)
            Task {
                await coordinator.cliControlServer?.revokeToken(forThreadID: threadID)
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: threadID,
                    projectTitle: "",
                    threadTitle: "",
                    phase: nil,
                    debounceSeconds: 0
                )
            }
        case .turnStarted(let threadID, let turn):
            coordinator.lastAgentTurnActivityAt = Date()
            if let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
               deferred.phase == .awaitingEvaluation,
               deferred.sourceTurnID != turn.id {
                resolveAutoReviewEvaluationSuperseded(
                    threadID: threadID,
                    turnID: deferred.sourceTurnID,
                    coordinator: coordinator
                )
            }
            agentWorkspace.clearTimelineScrollMemory(for: threadID)
            agentWorkspace.sessionAttentionAlertQueue.clear(threadID: threadID)
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                if !agentWorkspace.threads[idx].isBodyHydrated {
                    ensureThreadHydrated(threadID, includeParent: true, coordinator: coordinator)
                }
                if !agentWorkspace.threads[idx].turns.contains(where: { $0.id == turn.id }) {
                    agentWorkspace.threads[idx].turns.append(turn)
                }
                agentWorkspace.threads[idx].isRunning = true
                agentWorkspace.threads[idx].latestTurnStatus = turn.status
                agentWorkspace.threads[idx].updatedAt = Date()
            } else {
                ensureThreadHydrated(threadID, includeParent: true, coordinator: coordinator)
            }
            agentWorkspace.recordRunStarted(threadID: threadID, turn: turn)
            if !turn.isFromGuestShare {
                if let thread = self.agentWorkspace.threads.first(where: { $0.id == threadID }) {
                    if thread.origin != .subagent {
                        let projTitle = self.projectTitle(forThread: thread)
                        let modelTitle = turn.modelSelection?.modelID ?? turn.modelSelection?.provider.displayName ?? "Agent"
                        Task {
                            await coordinator.relayService.scheduleAgentActivity(
                                threadID: threadID,
                                projectTitle: projTitle,
                                threadTitle: thread.title,
                                phase: .running,
                                headline: "Running turn",
                                detail: turn.userMessage,
                                modelTitle: modelTitle
                            )
                        }
                    }
                } else {
                    let turnModelSelection = turn.modelSelection
                    let userMessage = turn.userMessage
                    Task {
                        guard let fetched = await coordinator.orchestration.thread(id: threadID),
                              fetched.origin != .subagent,
                              fetched.isRunning else {
                            return
                        }
                        let projTitle = self.projectTitle(forThread: fetched)
                        let modelTitle = turnModelSelection?.modelID
                            ?? turnModelSelection?.provider.displayName
                            ?? fetched.modelSelection.modelID
                            ?? fetched.modelSelection.provider.displayName
                        await coordinator.relayService.scheduleAgentActivity(
                            threadID: threadID,
                            projectTitle: projTitle,
                            threadTitle: fetched.title,
                            phase: .running,
                            headline: "Running turn",
                            detail: userMessage,
                            modelTitle: modelTitle
                        )
                    }
                }
            }
        case .turnDelta:
            // All `.turnDelta` events are intercepted and coalesced above before the switch.
            break
        case .turnFinished(let threadID, let turn):
            agentWorkspace.clearRunLiveness(threadID: threadID)
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                if !agentWorkspace.threads[idx].isBodyHydrated {
                    ensureThreadHydrated(threadID, includeParent: true, coordinator: coordinator)
                }
                if let tIdx = agentWorkspace.threads[idx].turns.firstIndex(where: { $0.id == turn.id }) {
                    agentWorkspace.threads[idx].turns[tIdx] = turn
                    agentWorkspace.threads[idx].isRunning = false
                    agentWorkspace.threads[idx].latestTurnStatus = turn.status
                    agentWorkspace.threads[idx].questionDraftsByRequestID.removeAll()
                    if let boardState = agentWorkspace.threads[idx].swarmBoardState, boardState.needsFinalization {
                        agentWorkspace.threads[idx].swarmBoardState = boardState.finalizedForEndedSession()
                    }
                }
            }
            let finishedThread = self.agentWorkspace.threads.first(where: { $0.id == threadID })
            if finishedThread?.dailyResetKeepFirstTurnEnabled == true,
               finishedThread?.isArchived != true {
                Task { @MainActor [weak self, weak coordinator] in
                    guard let self, let coordinator else { return }
                    await self.runDailyThreadResetIfNeeded(forThreadID: threadID, coordinator: coordinator)
                }
            }
            let shouldClearRelayActivityOnFinish: Bool = {
                if turn.status == .cancelled || finishedThread?.isSettled == true || finishedThread?.isArchived == true {
                    return true
                }
                if turn.status == .completed {
                    if finishedThread?.isMuted == true {
                        return true
                    }
                    if finishedThread?.origin.isContextArtifactOrigin == true {
                        return true
                    }
                }
                return false
            }()
            if finishedThread?.origin != .subagent, shouldClearRelayActivityOnFinish {
                let projTitle = self.projectTitle(forThreadID: threadID)
                let threadTitle = finishedThread?.title ?? "Thread"
                Task {
                    await coordinator.relayService.scheduleAgentActivity(
                        threadID: threadID,
                        projectTitle: projTitle,
                        threadTitle: threadTitle,
                        phase: nil
                    )
                }
            }
            if !turn.status.isFailed {
                agentWorkspace.sessionAttentionAlertQueue.clearNonFailureAlerts(threadID: threadID)
            }
            let finishedSelection = agentWorkspace.threads.first(where: { $0.id == threadID })?.modelSelection ?? turn.modelSelection
            schedulePostTaskQuotaRefresh(coordinator: coordinator, preferredSelection: finishedSelection)
            handleTurnFinishedBanner(threadID: threadID, turn: turn, coordinator: coordinator)
            scheduleAutoReviewIfEligible(threadID: threadID, finishedTurn: turn, coordinator: coordinator)
            scheduleSkillExtractionIfEligible(threadID: threadID, finishedTurn: turn, coordinator: coordinator)
            let pendingWorktreeRename = coordinator.pendingWorktreeRenameThreadIDs.contains(threadID)
            if settings.autoGenerateThreadTitles,
               let thread = agentWorkspace.threads.first(where: { $0.id == threadID }),
               pendingWorktreeRename
                || (!thread.hasCustomTitle && (thread.titleNeedsRefinement || AgentThreadRecord.isPlaceholderTitle(thread.title))) {
                scheduleThreadTitleGeneration(
                    threadID: threadID,
                    userMessage: thread.turns.first?.userMessage ?? turn.userMessage,
                    assistantPreview: turn.assistantMarkdown,
                    previousTitle: (thread.titleNeedsRefinement || AgentThreadRecord.isPlaceholderTitle(thread.title)) ? nil : thread.title,
                    attachmentNames: thread.turns.first?.attachments.map(\.name) ?? turn.attachments.map(\.name),
                    forceEvenIfCustom: pendingWorktreeRename && thread.hasCustomTitle,
                    coordinator: coordinator
                )
            } else if pendingWorktreeRename {
                // Even if title generation is disabled, refine random placeholder worktree once idle.
                coordinator.titleGenerationTaskByThread[threadID]?.cancel()
                let nextEpoch = (coordinator.titleGenerationEpochByThread[threadID] ?? 0) + 1
                coordinator.titleGenerationEpochByThread[threadID] = nextEpoch
                coordinator.titleGenerationTaskByThread[threadID] = Task { [weak self, weak coordinator] in
                    await self?.generateAndApplyThreadTitle(
                        threadID: threadID,
                        userMessage: turn.userMessage,
                        assistantPreview: turn.assistantMarkdown,
                        previousTitle: nil,
                        attachmentNames: turn.attachments.map(\.name),
                        forceEvenIfCustom: false,
                        renameWorktreeOnlyIfCustomTitle: true,
                        expectedEpoch: nextEpoch,
                        coordinator: coordinator
                    )
                }
            }
        case .runtimeRequestOpened(let threadID, let turnID, let requestID, let title, let detail, let questions):
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                if !agentWorkspace.threads[idx].isBodyHydrated {
                    ensureThreadHydrated(threadID, includeParent: true, coordinator: coordinator)
                }
                if let tIdx = agentWorkspace.threads[idx].turns.firstIndex(where: { $0.id == turnID }) {
                    if !agentWorkspace.threads[idx].turns[tIdx].items.contains(where: {
                        if case .runtimeRequest(let id, _, _, _, _) = $0.kind { return id == requestID }
                        return false
                    }) {
                        let reqItemID = AgentTurnRecord.stableDeltaItemID(
                            turnID: turnID,
                            namespace: "runtimeRequest",
                            key: requestID,
                            existingItems: agentWorkspace.threads[idx].turns[tIdx].items
                        )
                        agentWorkspace.threads[idx].turns[tIdx].items.append(
                            AgentTurnItem(id: reqItemID, kind: .runtimeRequest(
                                requestID: requestID,
                                title: title,
                                detail: detail,
                                questions: questions,
                                resolution: nil
                            ))
                        )
                    }
                    agentWorkspace.threads[idx].turns[tIdx].status = .waitingApproval
                    agentWorkspace.threads[idx].latestTurnStatus = .waitingApproval
                }
            }
            handleRuntimeRequestBanner(
                threadID: threadID,
                turnID: turnID,
                requestID: requestID,
                title: title,
                detail: detail,
                questions: questions,
                hasQuestions: !questions.isEmpty,
                coordinator: coordinator
            )
        case .runtimeRequestResolved(let threadID, let requestID, let resolution):
            MacDeviceService.shared.removeDeliveredNotifications(withIdentifiers: ["req-\(requestID)"])
            agentWorkspace.sessionAttentionAlertQueue.clearRequest(threadID: threadID, requestID: requestID)
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                if !agentWorkspace.threads[idx].isBodyHydrated {
                    ensureThreadHydrated(threadID, includeParent: true, coordinator: coordinator)
                }
                agentWorkspace.threads[idx].questionDraftsByRequestID.removeValue(forKey: requestID)
                let isCancelled = resolution.decision == .cancel || resolution.decision == .denyOnce || resolution.decision == .denyAlways
                for tIdx in agentWorkspace.threads[idx].turns.indices {
                    for iIdx in agentWorkspace.threads[idx].turns[tIdx].items.indices {
                        if case .runtimeRequest(let id, let title, let detail, let questions, _) = agentWorkspace.threads[idx].turns[tIdx].items[iIdx].kind,
                           id == requestID {
                            agentWorkspace.threads[idx].turns[tIdx].items[iIdx].kind = .runtimeRequest(
                                requestID: id,
                                title: title,
                                detail: detail,
                                questions: questions,
                                resolution: resolution
                            )
                        }
                    }
                    if agentWorkspace.threads[idx].turns[tIdx].status == .waitingApproval {
                        let nextStatus: AgentTurnStatus = isCancelled ? .cancelled : .running
                        agentWorkspace.threads[idx].turns[tIdx].status = nextStatus
                        agentWorkspace.threads[idx].latestTurnStatus = nextStatus
                    }
                }
                if !isCancelled && agentWorkspace.threads[idx].isRunning {
                    agentWorkspace.refreshRunActivity(threadID: threadID)
                }
                let updatedThread = agentWorkspace.threads[idx]
                let projTitle = self.projectTitle(forThreadID: threadID)
                let modelTitle = updatedThread.modelSelection.modelID ?? updatedThread.modelSelection.provider.displayName
                Task {
                    await coordinator.relayService.scheduleAgentActivity(
                        threadID: threadID,
                        projectTitle: projTitle,
                        threadTitle: updatedThread.title,
                        phase: isCancelled ? nil : .running,
                        headline: isCancelled ? "" : "Running turn",
                        modelTitle: modelTitle
                    )
                }
            }
        case .checkpointRestored(let threadID, _, _):
            Task {
                if let latest = await coordinator.orchestration.thread(id: threadID) {
                    self.upsertThreadInViewModel(latest)
                }
            }
        }

        syncActiveRunDeviceState(coordinator: coordinator)
    }

    func upsertThreadInViewModel(_ record: AgentThreadRecord) {
        var normalized = record
        if let existing = agentWorkspace.threads.first(where: { $0.id == record.id }) {
            normalized = normalized.preservingExistingItemIDs(from: existing)
        }
        if let pending = agentServices?.pendingOptimisticTurnsByThreadID[record.id] {
            if normalized.turns.contains(where: { $0.id == pending.id }) {
                agentServices?.pendingOptimisticTurnsByThreadID.removeValue(forKey: record.id)
            } else {
                normalized.turns.append(pending)
                normalized.isRunning = true
                normalized.latestTurnStatus = pending.status
            }
        }
        if !normalized.isRunning {
            agentWorkspace.clearRunLiveness(threadID: normalized.id)
        }
        if var pendingSteers = agentServices?.pendingOptimisticSteerItemsByThreadID[record.id], !pendingSteers.isEmpty {
            let existingItemIDs = Set(normalized.turns.flatMap { $0.items.map(\.id) })
            pendingSteers.removeAll { existingItemIDs.contains($0.item.id) }
            if pendingSteers.isEmpty {
                agentServices?.pendingOptimisticSteerItemsByThreadID.removeValue(forKey: record.id)
            } else {
                agentServices?.pendingOptimisticSteerItemsByThreadID[record.id] = pendingSteers
                if normalized.isRunning {
                    for entry in pendingSteers {
                        let targetTurnIdx = entry.turnID.flatMap { tid in
                            normalized.turns.lastIndex(where: { $0.id == tid })
                        } ?? normalized.turns.lastIndex(where: { $0.status.isActive })
                            ?? normalized.turns.indices.last
                        if let targetTurnIdx,
                           !normalized.turns[targetTurnIdx].items.contains(where: { $0.id == entry.item.id }) {
                            if case .thinking(_, true, _) = normalized.turns[targetTurnIdx].items.last?.kind {
                                normalized.turns[targetTurnIdx].finalizeOpenThinking(durationSeconds: nil)
                            }
                            normalized.turns[targetTurnIdx].items.append(entry.item)
                        }
                    }
                }
            }
        }
        if normalized.isRunning || normalized.isSettled || normalized.isArchived {
            agentWorkspace.clearTimelineScrollMemory(for: normalized.id)
        }
        if normalized.isSettled || normalized.isArchived {
            agentWorkspace.timelineVisibleWindowByThreadID.removeValue(forKey: normalized.id)
            agentWorkspace.sessionAttentionAlertQueue.clear(threadID: normalized.id)
        }
        if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == normalized.id }) {
            let existing = agentWorkspace.threads[idx]
            // Never downgrade an already-hydrated record back to an unhydrated index stub.
            if existing.isBodyHydrated && !normalized.isBodyHydrated {
                return
            }
            let transitionedFromStub = !existing.isBodyHydrated && normalized.isBodyHydrated
            if !threadsEqualFast(existing, normalized) {
                agentWorkspace.threads[idx] = normalized
            }
            if transitionedFromStub {
                if agentWorkspace.selectedThreadID == normalized.id {
                    if agentWorkspace.selectedRuntimeMode != normalized.runtimeMode {
                        agentWorkspace.selectedRuntimeMode = normalized.runtimeMode
                    }
                    if agentWorkspace.selectedCLIControlMode != normalized.cliControlMode {
                        agentWorkspace.selectedCLIControlMode = normalized.cliControlMode
                    }
                    if agentWorkspace.selectedAutoReviewOnFinish != normalized.autoReviewOnFinish {
                        agentWorkspace.selectedAutoReviewOnFinish = normalized.autoReviewOnFinish
                    }
                    if agentWorkspace.selectedAutoReviewPromptPresetID != normalized.autoReviewPromptPresetID {
                        agentWorkspace.selectedAutoReviewPromptPresetID = normalized.autoReviewPromptPresetID
                    }
                }
                agentWorkspace.retriggerPendingTimelineJumpIfNeeded(for: normalized.id)
            }
        } else {
            agentWorkspace.threads.append(normalized)
            if normalized.isBodyHydrated {
                agentWorkspace.retriggerPendingTimelineJumpIfNeeded(for: normalized.id)
            }
        }
    }

    private func applyDeltaToViewModel(_ delta: ProviderStreamDelta, threadID: UUID, turnID: UUID) {
        guard let idx = agentWorkspace.threadIndex(forID: threadID) else {
            return
        }
        if case .swarmBoardUpdated(let boardState) = delta {
            agentWorkspace.threads[idx].swarmBoardState = boardState
            agentWorkspace.threads[idx].updatedAt = Date()
            return
        }
        if case .slashCommandsUpdated(let commands) = delta, !commands.isEmpty {
            guard let tIdx = agentWorkspace.threads[idx].turns.firstIndex(where: { $0.id == turnID }) else {
                return
            }
            let thread = agentWorkspace.threads[idx]
            let selection = thread.turns[tIdx].modelSelection ?? thread.modelSelection
            let providerKind = selection.provider
            let threadRoot = thread.worktreePath ?? thread.repoRootPath ?? agentWorkspace.activeRepoOrWorktreeRoot
            let threadCwdURL = threadRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let threadKey = threadRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
            let activeKey = agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""

            if threadKey == activeKey {
                let existing = agentWorkspace.providerSlashCommandsByProvider[providerKind] ?? []
                agentWorkspace.providerSlashCommandsByProvider[providerKind] =
                    ProviderRegistry.ProviderCommandDiscovery.merge([commands, existing])
            }
            Task {
                await ProviderRegistry.shared.recordRuntimeSlashCommands(
                    commands,
                    for: providerKind,
                    instanceID: selection.instanceID,
                    cwd: threadCwdURL
                )
            }
            return
        }
        guard Self.deltaMutatesTurnRecord(delta) else {
            return
        }
        agentWorkspace.applyStreamingTurnDeltas(
            threadID: threadID,
            turnID: turnID,
            mayAffectSidebarMetadata: Self.deltaMayAffectSidebarMetadata(delta)
        ) { turn in
            Self.applyDelta(delta, to: &turn)
        }
    }

    nonisolated static func deltaMutatesTurnRecord(_ delta: ProviderStreamDelta) -> Bool {
        switch delta {
        case .sessionStarted, .turnCursor, .permissionRequested, .userInputRequested,
             .turnCompleted, .slashCommandsUpdated, .swarmBoardUpdated, .subagentUpdated, .subagentChildEvent:
            return false
        default:
            return true
        }
    }

    nonisolated static func deltaMayAffectSidebarMetadata(_ delta: ProviderStreamDelta) -> Bool {
        switch delta {
        case .toolCallStarted, .toolCallUpdated, .turnFailed:
            return true
        default:
            return false
        }
    }

    nonisolated static func applyDelta(_ delta: ProviderStreamDelta, to turn: inout AgentTurnRecord) {
        guard deltaMutatesTurnRecord(delta) else { return }
        _ = turn.apply(delta: delta)
    }

    private func syncActiveRunDeviceState(coordinator: AgentServicesCoordinator) {
        let activeCount = agentWorkspace.threads.filter(\.isRunning).count
        MacDeviceService.shared.setDockBadge(activeCount > 0 ? "\(activeCount)" : nil)
        let isAnyActive = activeCount > 0
        if isAnyActive != coordinator.wasAnyTurnActive {
            coordinator.wasAnyTurnActive = isAnyActive
            if isAnyActive {
                coordinator.keepAwakeToken = MacDeviceService.shared.beginKeepAwake(reason: "DiffCode agent run")
            } else if let token = coordinator.keepAwakeToken {
                MacDeviceService.shared.endKeepAwake(token: token)
                coordinator.keepAwakeToken = nil
            }
        }
    }

    func resolveNotificationRoutingDecision(
        eventKey: String,
        eventKind: DirectNotifyEventKind,
        coordinator: AgentServicesCoordinator,
        now: Date = Date()
    ) -> NotificationRoutingDecision {
        // Keep the paired OrchestrationEvent banner and DirectNotifyHook atomic within a short 5s window.
        coordinator.recentNotificationDecisions = coordinator.recentNotificationDecisions.filter {
            now.timeIntervalSince($0.value.decidedAt) <= 30
        }
        if let cached = coordinator.recentNotificationDecisions[eventKey],
           now.timeIntervalSince(cached.decidedAt) <= 5 {
            return cached.decision
        }
        let idleSeconds = coordinator.systemIdleTimeProvider.systemIdleSeconds()
        let hasMobile = NotificationRoutingEvaluator.hasActiveMobileChannel(
            directNotifyConfigs: settings.directNotifyConfigs,
            relayConfig: settings.relayConfiguration,
            eventKind: eventKind
        )
        var decision = NotificationRoutingEvaluator.evaluate(
            config: settings.notificationRoutingConfig,
            idleSeconds: idleSeconds,
            hasActiveMobileChannel: hasMobile
        )
        // A failed run must always reach the phone: quota exhaustion or a crashed session is exactly what the
        // idle-based mobile suppression must not swallow while the user happens to be sitting at the Mac.
        if eventKind == .failed, hasMobile {
            decision.deliverMobile = true
        }
        coordinator.recentNotificationDecisions[eventKey] = (decision, now)
        return decision
    }

    func deliverLocalNotification(
        title: String,
        body: String,
        identifier: String,
        threadID: UUID? = nil,
        showInForeground: Bool = false,
        coordinator: AgentServicesCoordinator
    ) async {
        let payload = LocalNotificationPayload(
            title: title,
            body: body,
            identifier: identifier,
            threadID: threadID,
            showInForeground: showInForeground
        )
        if let sender = coordinator.localNotificationSender {
            await sender(payload)
        } else {
            await MacDeviceService.shared.postLocalNotification(
                title: payload.title,
                body: payload.body,
                identifier: payload.identifier,
                threadID: payload.threadID,
                showInForeground: payload.showInForeground
            )
        }
    }

    func handleRuntimeRequestBanner(
        threadID: UUID,
        turnID: UUID,
        requestID: String,
        title: String,
        detail: String? = nil,
        questions: [UserInputQuestion] = [],
        hasQuestions: Bool,
        coordinator: AgentServicesCoordinator,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) {
        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        if thread?.origin != .subagent,
           thread?.isArchived != true,
           thread?.isSettled != true,
           !isCurrentlyViewingAgentThreadInApp(
               threadID,
               windowVisibleOverride: windowVisibleOverride
           ) {
            let threadTitle = thread?.title ?? "Agent"
            let snippet = Self.sessionAttentionSnippet(
                primary: hasQuestions ? questions.first?.question : detail,
                fallback: title
            )
            agentWorkspace.sessionAttentionAlertQueue.enqueue(SessionAttentionAlertInfo(
                threadID: threadID,
                threadTitle: threadTitle,
                reason: hasQuestions
                    ? .question(requestID: requestID)
                    : .approval(requestID: requestID),
                detail: snippet
            ))
        }

        let requestNotifyKind: DirectNotifyEventKind = hasQuestions ? .userInputRequested : .approvalRequested
        let requestDecision = resolveNotificationRoutingDecision(
            eventKey: "request-\(turnID.uuidString)-\(requestNotifyKind.rawValue)",
            eventKind: requestNotifyKind,
            coordinator: coordinator
        )
        guard requestDecision.deliverDesktop else { return }
        Task {
            guard !self.isActivelyViewingAgentThread(
                threadID,
                isAppActiveOverride: isAppActiveOverride,
                windowVisibleOverride: windowVisibleOverride
            ) else { return }
            let threadTitle = self.agentWorkspace.threads.first(where: { $0.id == threadID })?.title ?? "Agent"
            let notifTitle = hasQuestions
                ? L("Input Needed: \(threadTitle)", "需要输入：\(threadTitle)")
                : L("Approval Required: \(threadTitle)", "需要审批：\(threadTitle)")
            await self.deliverLocalNotification(
                title: notifTitle,
                body: title,
                identifier: "req-\(requestID)",
                threadID: threadID,
                showInForeground: true,
                coordinator: coordinator
            )
        }
    }

    func applySessionShareWorkspaceSnapshot(
        _ snapshot: SessionShareWorkspaceSnapshot,
        coordinator: AgentServicesCoordinator
    ) {
        let previousPending = agentWorkspace.pendingGuestMessagesByThreadID
        var previousPendingIDs = Set<UUID>()
        var previousPendingThreadIDs = Set<UUID>()
        for (threadID, messages) in previousPending {
            let pending = messages.filter { $0.status == .pendingApproval }
            if !pending.isEmpty {
                previousPendingThreadIDs.insert(threadID)
                for msg in pending {
                    previousPendingIDs.insert(msg.id)
                }
            }
        }

        agentWorkspace.sessionSharesByThreadID = snapshot.sharesByThreadID
        agentWorkspace.pendingGuestMessagesByThreadID = snapshot.pendingMessagesByThreadID
        if let currentAlert = agentWorkspace.activeGuestRiskAlert {
            let stillPending = snapshot.pendingMessagesByThreadID[currentAlert.threadID]?
                .contains(where: { $0.id == currentAlert.message.id && $0.status == .pendingApproval }) ?? false
            if !stillPending {
                agentWorkspace.activeGuestRiskAlert = nil
            }
        }

        var nextPendingIDs = Set<UUID>()
        var nextPendingThreadIDs = Set<UUID>()
        for (threadID, messages) in snapshot.pendingMessagesByThreadID {
            let pending = messages.filter { $0.status == .pendingApproval }
            if !pending.isEmpty {
                nextPendingThreadIDs.insert(threadID)
                for msg in pending {
                    nextPendingIDs.insert(msg.id)
                }
            }
        }

        let removedPendingIDs = previousPendingIDs.subtracting(nextPendingIDs)
        if !removedPendingIDs.isEmpty {
            let identifiers = removedPendingIDs.map { "share-approval-\($0.uuidString)" }.sorted()
            MacDeviceService.shared.removeDeliveredNotifications(withIdentifiers: identifiers)
        }

        let clearedThreadIDs = previousPendingThreadIDs.subtracting(nextPendingThreadIDs)
        for threadID in clearedThreadIDs {
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                await self.reconcileGuestApprovalRelayActivityIfNeeded(
                    threadID: threadID,
                    coordinator: coordinator
                )
            }
        }
    }

    func reconcileGuestApprovalRelayActivityIfNeeded(
        threadID: UUID,
        coordinator: AgentServicesCoordinator,
        debounceSeconds: TimeInterval = 5.0
    ) async {
        guard coordinator.guestApprovalRelayThreadIDs.contains(threadID) else { return }
        let stillHasPending = agentWorkspace.pendingGuestMessagesByThreadID[threadID]?
            .contains(where: { $0.status == .pendingApproval }) ?? false
        guard !stillHasPending else { return }

        coordinator.guestApprovalRelayThreadIDs.remove(threadID)

        let authoritativeThread = await coordinator.orchestration.thread(id: threadID)
        let liveThread = authoritativeThread ?? agentWorkspace.threads.first(where: { $0.id == threadID })

        // Re-check after suspension in case a new guest message entered pendingApproval concurrently.
        let pendingAfterAwait = agentWorkspace.pendingGuestMessagesByThreadID[threadID]?
            .contains(where: { $0.status == .pendingApproval }) ?? false
        guard !pendingAfterAwait else { return }

        let projTitle = projectTitle(forThread: liveThread)
        let threadTitle = liveThread?.title ?? "Agent"
        let modelTitle = liveThread?.modelSelection.modelID
            ?? liveThread?.modelSelection.provider.displayName
            ?? "Agent"

        if let liveThread {
            if liveThread.pendingInputKind == .question {
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: threadID,
                    projectTitle: projTitle,
                    threadTitle: threadTitle,
                    phase: .waitingForInput,
                    headline: "Input needed",
                    detail: nil,
                    modelTitle: modelTitle
                )
                return
            }
            if liveThread.pendingInputKind == .approval || liveThread.latestTurnStatus == .waitingApproval {
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: threadID,
                    projectTitle: projTitle,
                    threadTitle: threadTitle,
                    phase: .waitingForApproval,
                    headline: "Approval needed",
                    detail: nil,
                    modelTitle: modelTitle
                )
                return
            }
            if liveThread.isRunning || !liveThread.queuedMessages.isEmpty {
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: threadID,
                    projectTitle: projTitle,
                    threadTitle: threadTitle,
                    phase: .running,
                    headline: "Running turn",
                    detail: nil,
                    modelTitle: modelTitle
                )
                return
            }
        }

        await coordinator.relayService.scheduleAgentActivity(
            threadID: threadID,
            projectTitle: projTitle,
            threadTitle: threadTitle,
            phase: nil,
            debounceSeconds: debounceSeconds
        )
    }

    func handleGuestMessageApprovalNotification(
        threadID: UUID,
        message: SessionShareGuestMessage,
        threadTitle: String,
        coordinator: AgentServicesCoordinator,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil,
        shouldStillNotify: (@MainActor () -> Bool)? = nil
    ) async {
        if let shouldStillNotify, !shouldStillNotify() {
            return
        }

        let isRisk = message.riskVerdict?.isRisky == true
        let notifTitle: String
        let relayHeadline: String
        if message.isQuestionResponse {
            notifTitle = isRisk
                ? L("Risky Shared Question Answer: \(threadTitle)", "检测到高风险提问单回答：\(threadTitle)")
                : L("Shared Question Answer: \(threadTitle)", "访客提问单回答待确认：\(threadTitle)")
            relayHeadline = isRisk
                ? L("Risky shared question answer", "高风险访客提问单回答")
                : L("Shared question answer needed", "访客提问单回答待确认")
        } else {
            notifTitle = isRisk
                ? L("Risky Shared Message: \(threadTitle)", "检测到高风险访客消息：\(threadTitle)")
                : L("Shared Guest Message: \(threadTitle)", "访客消息待确认：\(threadTitle)")
            relayHeadline = isRisk
                ? L("Risky shared message", "高风险访客消息")
                : L("Guest approval needed", "访客消息待确认")
        }
        let snippet = message.text.isEmpty ? L("[Image attachment]", "[图片附件]") : String(message.text.prefix(120))
        let reasonSuffix = (isRisk && !(message.riskVerdict?.reason.isEmpty ?? true))
            ? " — \(message.riskVerdict!.reason)"
            : ""
        let notifBody = "\(message.guestName): \(snippet)\(reasonSuffix)"

        let decision = resolveNotificationRoutingDecision(
            eventKey: "share-approval-\(message.id.uuidString)-\(DirectNotifyEventKind.approvalRequested.rawValue)",
            eventKind: .approvalRequested,
            coordinator: coordinator
        )

        if decision.deliverDesktop {
            if !isActivelyViewingAgentThread(
                threadID,
                isAppActiveOverride: isAppActiveOverride,
                windowVisibleOverride: windowVisibleOverride
            ) {
                if let shouldStillNotify, !shouldStillNotify() {
                    return
                }
                await deliverLocalNotification(
                    title: notifTitle,
                    body: notifBody,
                    identifier: "share-approval-\(message.id.uuidString)",
                    threadID: threadID,
                    showInForeground: true,
                    coordinator: coordinator
                )
            }
        }

        if decision.deliverMobile {
            let thread = await coordinator.orchestration.thread(id: threadID)
            if let shouldStillNotify, !shouldStillNotify() {
                return
            }
            let resolvedThread = thread ?? agentWorkspace.threads.first(where: { $0.id == threadID })
            let projTitle = projectTitle(forThread: resolvedThread)
            let modelTitle = resolvedThread?.modelSelection.modelID
                ?? resolvedThread?.modelSelection.provider.displayName
                ?? "Agent"

            let relayCfg = settings.relayConfiguration
            let relayActive = relayCfg.isEnabled
                && relayCfg.publishAgentActivity
                && !(relayCfg.environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if relayActive {
                coordinator.guestApprovalRelayThreadIDs.insert(threadID)
            }

            await coordinator.relayService.scheduleAgentActivity(
                threadID: threadID,
                projectTitle: projTitle,
                threadTitle: threadTitle,
                phase: .waitingForApproval,
                headline: relayHeadline,
                detail: notifBody,
                modelTitle: modelTitle
            )
            if let shouldStillNotify, !shouldStillNotify() {
                await reconcileGuestApprovalRelayActivityIfNeeded(threadID: threadID, coordinator: coordinator)
                return
            }
            await coordinator.relayService.dispatchDirectNotification(DirectNotifyEvent(
                kind: .approvalRequested,
                title: notifTitle,
                preview: notifBody,
                threadID: threadID,
                deepLink: CloudRelayAndNotifyService.buildDirectNotifyDeepLink(
                    environmentID: coordinator.authService.environmentID,
                    threadID: threadID.uuidString.lowercased()
                )
            ))
        }
    }

    private static let boundedNotificationCacheLimit = 512

    private static func normalizedNotificationPreview(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "Turn completed" {
            return ""
        }
        return trimmed
    }

    func recordAutoReviewNotificationOutcome(
        _ outcome: AutoReviewNotificationTurnOutcome,
        forTurnID turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        if coordinator.autoReviewNotificationOutcomeByTurnID[turnID] == nil {
            coordinator.autoReviewNotificationOutcomeOrder.append(turnID)
        }
        coordinator.autoReviewNotificationOutcomeByTurnID[turnID] = outcome
        while coordinator.autoReviewNotificationOutcomeByTurnID.count > Self.boundedNotificationCacheLimit,
              !coordinator.autoReviewNotificationOutcomeOrder.isEmpty {
            let oldest = coordinator.autoReviewNotificationOutcomeOrder.removeFirst()
            coordinator.autoReviewNotificationOutcomeByTurnID.removeValue(forKey: oldest)
        }
    }

    func suppressAutoReviewBanner(
        forTurnID turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        if coordinator.suppressedAutoReviewBannerTurnIDs.insert(turnID).inserted {
            coordinator.suppressedAutoReviewBannerOrder.append(turnID)
        }
        while coordinator.suppressedAutoReviewBannerTurnIDs.count > Self.boundedNotificationCacheLimit,
              !coordinator.suppressedAutoReviewBannerOrder.isEmpty {
            let oldest = coordinator.suppressedAutoReviewBannerOrder.removeFirst()
            coordinator.suppressedAutoReviewBannerTurnIDs.remove(oldest)
        }
    }

    private func recordDispatchedTerminalDirectNotify(
        turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) -> Bool {
        guard coordinator.dispatchedTerminalDirectNotifyTurnIDs.insert(turnID).inserted else {
            return false
        }
        coordinator.dispatchedTerminalDirectNotifyOrder.append(turnID)
        while coordinator.dispatchedTerminalDirectNotifyTurnIDs.count > Self.boundedNotificationCacheLimit,
              !coordinator.dispatchedTerminalDirectNotifyOrder.isEmpty {
            let oldest = coordinator.dispatchedTerminalDirectNotifyOrder.removeFirst()
            coordinator.dispatchedTerminalDirectNotifyTurnIDs.remove(oldest)
        }
        return true
    }

    private func activeReviewTaskToken(
        forThreadID threadID: UUID,
        coordinator: AgentServicesCoordinator
    ) -> UInt64? {
        let key = AgentServicesCoordinator.ChangedFilesAITaskKey(threadID: threadID, kind: .review)
        return coordinator.changedFilesAITasks[key]?.token
    }

    private func isActivelyViewingAnyAgentThread(
        _ threadIDs: [UUID],
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) -> Bool {
        threadIDs.contains { id in
            isActivelyViewingAgentThread(
                id,
                isAppActiveOverride: isAppActiveOverride,
                windowVisibleOverride: windowVisibleOverride
            )
        }
    }

    /// Returns `true` when DiffCode is the active frontmost app with a visible window and the user
    /// had recent keyboard/mouse input within the configured idle threshold.
    func isDiffCodeFrontmostWithRecentInput(
        coordinator: AgentServicesCoordinator,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) -> Bool {
        let isAppActive = isAppActiveOverride ?? (NSApp?.isActive ?? false)
        let isAppHidden = isAppActiveOverride == nil ? (NSApp?.isHidden ?? false) : false
        guard isAppActive, !isAppHidden else { return false }

        let hasVisibleWindow: Bool
        if let windowVisibleOverride {
            hasVisibleWindow = windowVisibleOverride
        } else {
            let mainVisible = window.map { $0.isVisible && !$0.isMiniaturized } ?? false
            let detachedVisible = agentServices?.detachedWindowController?.window.map {
                $0.isVisible && !$0.isMiniaturized
            } ?? false
            hasVisibleWindow = mainVisible || detachedVisible
        }
        guard hasVisibleWindow else { return false }

        guard let idleSeconds = coordinator.systemIdleTimeProvider.systemIdleSeconds(),
              idleSeconds.isFinite,
              idleSeconds >= 0 else {
            return false
        }
        let threshold = NotificationRoutingConfig.clampedThreshold(
            settings.notificationRoutingConfig.idleThresholdSeconds
        )
        return idleSeconds < threshold
    }

    /// Shows a 5-second auto-dismissing top toast with a countdown progress bar when a background
    /// session completes while DiffCode is the active window and the user recently interacted.
    @discardableResult
    func showForegroundTurnCompletedToastIfEligible(
        threadID: UUID,
        title: String,
        viewingIDs: [UUID],
        coordinator: AgentServicesCoordinator,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) -> Bool {
        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        guard thread?.origin != .subagent,
              thread?.isArchived != true,
              thread?.isSettled != true else {
            return false
        }
        guard !isActivelyViewingAnyAgentThread(
            viewingIDs,
            isAppActiveOverride: isAppActiveOverride,
            windowVisibleOverride: windowVisibleOverride
        ) else {
            return false
        }
        guard isDiffCodeFrontmostWithRecentInput(
            coordinator: coordinator,
            isAppActiveOverride: isAppActiveOverride,
            windowVisibleOverride: windowVisibleOverride
        ) else {
            return false
        }

        let toastText = L("Session completed · \(title)", "会话已完成 · \(title)")
        let action = ToastAction(title: L("View", "查看"), triggersOnBodyTap: true) { [weak self] in
            self?.openAgentThreadSafelyFromBanner(threadID)
        }

        let showInDetachedWindow: Bool = {
            guard settings.agentLayoutMode == .detachedWindow,
                  let detachedWindow = agentServices?.detachedWindowController?.window,
                  detachedWindow.isVisible,
                  !detachedWindow.isMiniaturized else {
                return false
            }
            if detachedWindow.isKeyWindow {
                return true
            }
            let mainVisible = window.map { $0.isVisible && !$0.isMiniaturized } ?? false
            return !mainVisible
        }()

        if showInDetachedWindow {
            agentWorkspace.showStandaloneToast(toastText, action: action, duration: 5.0)
        } else {
            showToast(toastText, action: action, duration: 5.0)
        }
        return true
    }

    private func dispatchDesktopTurnCompletedBanner(
        threadID: UUID,
        turnID: UUID,
        title: String,
        body: String,
        rawHeartbeatCheckText: String?,
        scheduledTaskID: UUID?,
        eventKey: String,
        eventKind: DirectNotifyEventKind = .completed,
        notificationTitleOverride: String? = nil,
        notificationIdentifier: String? = nil,
        suppressIfViewingThreadIDs: [UUID]? = nil,
        coordinator: AgentServicesCoordinator,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) {
        if eventKind == .completed,
           agentWorkspace.threads.first(where: { $0.id == threadID })?.isMuted == true {
            return
        }
        let decision = resolveNotificationRoutingDecision(
            eventKey: eventKey,
            eventKind: eventKind,
            coordinator: coordinator
        )
        let viewingIDs = suppressIfViewingThreadIDs ?? [threadID]
        let resolvedTitle = notificationTitleOverride ?? L("Completed: \(title)", "已完成：\(title)")
        let resolvedIdentifier = notificationIdentifier ?? "turn-\(turnID.uuidString)"
        Task {
            if let rawHeartbeatCheckText,
               let taskID = scheduledTaskID,
               let task = await SchedulerService.shared.task(id: taskID),
               task.isHeartbeat,
               SchedulerService.isHeartbeatOK(rawHeartbeatCheckText) {
                return
            }
            if eventKind == .completed {
                _ = self.showForegroundTurnCompletedToastIfEligible(
                    threadID: threadID,
                    title: title,
                    viewingIDs: viewingIDs,
                    coordinator: coordinator,
                    isAppActiveOverride: isAppActiveOverride,
                    windowVisibleOverride: windowVisibleOverride
                )
            }
            guard decision.deliverDesktop else { return }
            guard !self.isActivelyViewingAnyAgentThread(
                viewingIDs,
                isAppActiveOverride: isAppActiveOverride,
                windowVisibleOverride: windowVisibleOverride
            ) else { return }
            await self.deliverLocalNotification(
                title: resolvedTitle,
                body: body,
                identifier: resolvedIdentifier,
                threadID: threadID,
                showInForeground: true,
                coordinator: coordinator
            )
        }
    }

    private func dispatchDirectNotifyPayloadNow(
        _ payload: DirectNotifyPayload,
        resolvedThread: AgentThreadRecord?,
        eventKey: String,
        headlineOverride: String? = nil,
        checkHeartbeat: Bool = false,
        rawHeartbeatCheckText: String? = nil,
        coordinator: AgentServicesCoordinator
    ) async {
        if payload.kind == .completed,
           resolvedThread?.isMuted == true {
            let projTitle = projectTitle(forThread: resolvedThread)
            await coordinator.relayService.scheduleAgentActivity(
                threadID: payload.threadID,
                projectTitle: projTitle,
                threadTitle: payload.threadTitle,
                phase: nil
            )
            return
        }
        if checkHeartbeat,
           payload.kind == .completed,
           let taskID = resolvedThread?.scheduledTaskID,
           let task = await SchedulerService.shared.task(id: taskID),
           task.isHeartbeat,
           SchedulerService.isHeartbeatOK(rawHeartbeatCheckText ?? payload.message) {
            let projTitle = projectTitle(forThread: resolvedThread)
            await coordinator.relayService.scheduleAgentActivity(
                threadID: payload.threadID,
                projectTitle: projTitle,
                threadTitle: payload.threadTitle,
                phase: nil
            )
            return
        }
        if payload.kind == .completed || payload.kind == .failed {
            guard recordDispatchedTerminalDirectNotify(turnID: payload.turnID, coordinator: coordinator) else {
                return
            }
        }
        let decision = resolveNotificationRoutingDecision(
            eventKey: eventKey,
            eventKind: payload.kind,
            coordinator: coordinator
        )

        let projTitle = projectTitle(forThread: resolvedThread)
        let modelTitle = resolvedThread?.modelSelection.modelID ?? resolvedThread?.modelSelection.provider.displayName ?? "Agent"

        if !decision.deliverMobile {
            // Suppress mobile push while user is active at the Mac, and quietly clear any prior `.running` Relay Live Activity on turn end.
            if payload.kind == .completed || payload.kind == .failed {
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: payload.threadID,
                    projectTitle: projTitle,
                    threadTitle: payload.threadTitle,
                    phase: nil,
                    headline: "",
                    detail: nil,
                    modelTitle: modelTitle
                )
            }
            return
        }

        let phase: RelayAwarenessPhase?
        let headline: String
        switch payload.kind {
        case .completed:
            if resolvedThread?.isSettled == true || resolvedThread?.isArchived == true {
                phase = nil
                headline = ""
            } else {
                phase = .completed
                headline = headlineOverride ?? "Turn completed"
            }
        case .failed:
            phase = .failed
            headline = headlineOverride ?? "Turn failed"
        case .approvalRequested:
            phase = .waitingForApproval
            headline = headlineOverride ?? "Approval needed"
        case .userInputRequested:
            phase = .waitingForInput
            headline = headlineOverride ?? "Input needed"
        }

        await coordinator.relayService.scheduleAgentActivity(
            threadID: payload.threadID,
            projectTitle: projTitle,
            threadTitle: payload.threadTitle,
            phase: phase,
            headline: headline,
            detail: payload.message,
            modelTitle: modelTitle
        )
        await coordinator.relayService.dispatchDirectNotification(DirectNotifyEvent(
            kind: payload.kind,
            title: payload.threadTitle,
            preview: payload.message,
            threadID: payload.threadID,
            deepLink: CloudRelayAndNotifyService.buildDirectNotifyDeepLink(
                environmentID: coordinator.authService.environmentID,
                threadID: payload.threadID.uuidString.lowercased()
            )
        ))
    }

    func resolveAutoReviewEvaluationSkipped(
        threadID: UUID,
        turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        recordAutoReviewNotificationOutcome(.skipped, forTurnID: turnID, coordinator: coordinator)
        guard let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
              deferred.phase == .awaitingEvaluation,
              deferred.sourceTurnID == turnID else {
            return
        }
        coordinator.deferredAutoReviewNotificationsByThreadID.removeValue(forKey: threadID)

        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        let resolvedTitle = thread?.title ?? deferred.threadTitle
        let preview = deferred.sourcePreview.trimmingCharacters(in: .whitespacesAndNewlines)
        let eventKey = "turn-\(turnID.uuidString)-\(DirectNotifyEventKind.completed.rawValue)"

        if deferred.observedDesktopBanner {
            dispatchDesktopTurnCompletedBanner(
                threadID: threadID,
                turnID: turnID,
                title: resolvedTitle,
                body: preview.isEmpty ? L("Agent finished turn.", "Agent 已完成本轮响应。") : String(preview.prefix(160)),
                rawHeartbeatCheckText: preview,
                scheduledTaskID: thread?.scheduledTaskID,
                eventKey: eventKey,
                coordinator: coordinator,
                isAppActiveOverride: deferred.isAppActiveOverride,
                windowVisibleOverride: deferred.windowVisibleOverride
            )
        }
        if deferred.observedDirectNotify {
            let payload = DirectNotifyPayload(
                threadID: threadID,
                threadTitle: resolvedTitle,
                turnID: turnID,
                kind: .completed,
                message: preview.isEmpty ? "Turn completed" : String(preview.prefix(240))
            )
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let liveThread = await coordinator.orchestration.thread(id: threadID)
                    ?? self.agentWorkspace.threads.first(where: { $0.id == threadID })
                await self.dispatchDirectNotifyPayloadNow(
                    payload,
                    resolvedThread: liveThread,
                    eventKey: eventKey,
                    checkHeartbeat: true,
                    rawHeartbeatCheckText: preview,
                    coordinator: coordinator
                )
            }
        }
    }

    func resolveAutoReviewEvaluationSuperseded(
        threadID: UUID,
        turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        recordAutoReviewNotificationOutcome(.superseded, forTurnID: turnID, coordinator: coordinator)
        guard let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
              deferred.phase == .awaitingEvaluation,
              deferred.sourceTurnID == turnID else {
            return
        }
        coordinator.deferredAutoReviewNotificationsByThreadID.removeValue(forKey: threadID)
    }

    func attachDeferredCompletionToAutoReview(
        threadID: UUID,
        turnID: UUID,
        taskToken: UInt64,
        reviewThreadID: UUID? = nil,
        fallbackTurn: AgentTurnRecord? = nil,
        fallbackThread: AgentThreadRecord? = nil,
        coordinator: AgentServicesCoordinator
    ) {
        recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: turnID, coordinator: coordinator)
        let thread = fallbackThread ?? agentWorkspace.threads.first(where: { $0.id == threadID })
        let title = thread?.title ?? "Agent"
        let preview = fallbackTurn?.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if var existing = coordinator.deferredAutoReviewNotificationsByThreadID[threadID] {
            let resolvedReviewThreadID: UUID?
            if let reviewThreadID {
                resolvedReviewThreadID = reviewThreadID
            } else if case .reviewRunning(_, let existingReviewID) = existing.phase {
                resolvedReviewThreadID = existingReviewID
            } else {
                resolvedReviewThreadID = nil
            }
            existing.phase = .reviewRunning(taskToken: taskToken, reviewThreadID: resolvedReviewThreadID)
            if existing.threadTitle.isEmpty || existing.threadTitle == "Agent" {
                existing.threadTitle = title
            }
            if existing.sourcePreview.isEmpty && !preview.isEmpty {
                existing.sourcePreview = preview
            }
            coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = existing
        } else {
            // Never synthesize a host-facing deferred completion push for guest-shared turns.
            if fallbackTurn?.isFromGuestShare == true {
                return
            }
            coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = DeferredAutoReviewCompletionNotification(
                sourceThreadID: threadID,
                sourceTurnID: turnID,
                threadTitle: title,
                sourcePreview: preview,
                phase: .reviewRunning(taskToken: taskToken, reviewThreadID: reviewThreadID),
                observedDesktopBanner: true,
                observedDirectNotify: true
            )
        }
        if let thread, thread.origin != .subagent, !thread.isMuted {
            let projTitle = projectTitle(forThread: thread)
            let modelTitle = thread.modelSelection.modelID ?? thread.modelSelection.provider.displayName
            Task {
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: threadID,
                    projectTitle: projTitle,
                    threadTitle: thread.title,
                    phase: .running,
                    headline: "Auto reviewing",
                    detail: L("Running automatic code review…", "正在自动代码审核…"),
                    modelTitle: modelTitle
                )
            }
        }
    }

    private func clearReviewThreadRelayActivity(
        reviewThreadID: UUID?,
        coordinator: AgentServicesCoordinator
    ) async {
        guard let reviewThreadID else { return }
        let reviewThread = await coordinator.orchestration.thread(id: reviewThreadID)
            ?? agentWorkspace.threads.first(where: { $0.id == reviewThreadID })
        let projTitle = projectTitle(forThread: reviewThread)
        let reviewTitle = reviewThread?.title ?? "Review"
        await coordinator.relayService.scheduleAgentActivity(
            threadID: reviewThreadID,
            projectTitle: projTitle,
            threadTitle: reviewTitle,
            phase: nil
        )
    }

    func finishDeferredAutoReviewCompletion(
        threadID: UUID,
        taskToken: UInt64,
        outcome: AutoReviewFinalNotificationOutcome,
        coordinator: AgentServicesCoordinator
    ) async {
        guard let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
              case .reviewRunning(let existingToken, let storedReviewThreadID) = deferred.phase,
              existingToken == taskToken else {
            switch outcome {
            case .completed(_, let reviewThreadID), .failed(_, let reviewThreadID):
                await clearReviewThreadRelayActivity(reviewThreadID: reviewThreadID, coordinator: coordinator)
            case .noChangesToReview:
                break
            }
            return
        }
        coordinator.deferredAutoReviewNotificationsByThreadID.removeValue(forKey: threadID)

        let effectiveReviewThreadID: UUID?
        switch outcome {
        case .completed(_, let reviewThreadID), .failed(_, let reviewThreadID):
            effectiveReviewThreadID = reviewThreadID ?? storedReviewThreadID
        case .noChangesToReview:
            effectiveReviewThreadID = storedReviewThreadID
        }
        await clearReviewThreadRelayActivity(reviewThreadID: effectiveReviewThreadID, coordinator: coordinator)

        let liveThread = await coordinator.orchestration.thread(id: threadID)
            ?? agentWorkspace.threads.first(where: { $0.id == threadID })
        guard let liveThread, !liveThread.isArchived, !liveThread.isSettled else {
            let projTitle = projectTitle(forThread: liveThread)
            await coordinator.relayService.scheduleAgentActivity(
                threadID: threadID,
                projectTitle: projTitle,
                threadTitle: liveThread?.title ?? deferred.threadTitle,
                phase: nil
            )
            return
        }
        let threadTitle = liveThread.title
        let viewingIDs: [UUID] = effectiveReviewThreadID.map { [threadID, $0] } ?? [threadID]

        switch outcome {
        case .noChangesToReview:
            let preview = deferred.sourcePreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let eventKey = "auto-review-\(threadID.uuidString)-\(deferred.sourceTurnID.uuidString)-\(DirectNotifyEventKind.completed.rawValue)"
            dispatchDesktopTurnCompletedBanner(
                threadID: threadID,
                turnID: deferred.sourceTurnID,
                title: threadTitle,
                body: preview.isEmpty ? L("Agent finished turn.", "Agent 已完成本轮响应。") : String(preview.prefix(160)),
                rawHeartbeatCheckText: preview,
                scheduledTaskID: liveThread.scheduledTaskID,
                eventKey: eventKey,
                suppressIfViewingThreadIDs: viewingIDs,
                coordinator: coordinator,
                isAppActiveOverride: deferred.isAppActiveOverride,
                windowVisibleOverride: deferred.windowVisibleOverride
            )
            let payload = DirectNotifyPayload(
                threadID: threadID,
                threadTitle: threadTitle,
                turnID: deferred.sourceTurnID,
                kind: .completed,
                message: preview.isEmpty ? "Turn completed" : String(preview.prefix(240))
            )
            await dispatchDirectNotifyPayloadNow(
                payload,
                resolvedThread: liveThread,
                eventKey: eventKey,
                checkHeartbeat: true,
                rawHeartbeatCheckText: preview,
                coordinator: coordinator
            )

        case .completed(let reviewMarkdown, _):
            let reviewSummary = AutoReviewTriggerPolicy.summarizeReviewMarkdownForNotification(reviewMarkdown, maxLength: 200)
            let fallbackSource = deferred.sourcePreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let desktopBody: String
            let mobileMessage: String
            if !reviewSummary.isEmpty {
                desktopBody = String(L("Auto review completed · \(reviewSummary)", "自动审核已完成 · \(reviewSummary)").prefix(180))
                mobileMessage = String(L("Auto review completed · \(reviewSummary)", "自动审核已完成 · \(reviewSummary)").prefix(240))
            } else if !fallbackSource.isEmpty {
                desktopBody = String(L("Auto review completed · \(fallbackSource)", "自动审核已完成 · \(fallbackSource)").prefix(180))
                mobileMessage = String(L("Auto review completed · \(fallbackSource)", "自动审核已完成 · \(fallbackSource)").prefix(240))
            } else {
                desktopBody = L("Task and auto review completed.", "任务及自动审核已完成。")
                mobileMessage = L("Task and auto review completed.", "任务及自动审核已完成。")
            }
            let eventKey = "auto-review-\(threadID.uuidString)-\(deferred.sourceTurnID.uuidString)-\(DirectNotifyEventKind.completed.rawValue)"
            dispatchDesktopTurnCompletedBanner(
                threadID: threadID,
                turnID: deferred.sourceTurnID,
                title: threadTitle,
                body: desktopBody,
                rawHeartbeatCheckText: nil,
                scheduledTaskID: liveThread.scheduledTaskID,
                eventKey: eventKey,
                notificationIdentifier: "auto-review-\(deferred.sourceTurnID.uuidString)",
                suppressIfViewingThreadIDs: viewingIDs,
                coordinator: coordinator,
                isAppActiveOverride: deferred.isAppActiveOverride,
                windowVisibleOverride: deferred.windowVisibleOverride
            )
            let payload = DirectNotifyPayload(
                threadID: threadID,
                threadTitle: threadTitle,
                turnID: deferred.sourceTurnID,
                kind: .completed,
                message: mobileMessage
            )
            await dispatchDirectNotifyPayloadNow(
                payload,
                resolvedThread: liveThread,
                eventKey: eventKey,
                headlineOverride: "Turn & review completed",
                coordinator: coordinator
            )

        case .failed(let errorMessage, _):
            let trimmedError = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmedError.isEmpty
                ? L("Task finished, but auto review failed.", "任务已完成，但自动审核失败。")
                : L("Task finished, but auto review failed: \(trimmedError)", "任务已完成，但自动审核失败：\(trimmedError)")
            let eventKey = "auto-review-\(threadID.uuidString)-\(deferred.sourceTurnID.uuidString)-\(DirectNotifyEventKind.failed.rawValue)"
            dispatchDesktopTurnCompletedBanner(
                threadID: threadID,
                turnID: deferred.sourceTurnID,
                title: threadTitle,
                body: String(detail.prefix(180)),
                rawHeartbeatCheckText: nil,
                scheduledTaskID: liveThread.scheduledTaskID,
                eventKey: eventKey,
                eventKind: .failed,
                notificationTitleOverride: L("Auto Review Failed: \(threadTitle)", "自动审核失败：\(threadTitle)"),
                notificationIdentifier: "auto-review-failed-\(deferred.sourceTurnID.uuidString)",
                suppressIfViewingThreadIDs: viewingIDs,
                coordinator: coordinator,
                isAppActiveOverride: deferred.isAppActiveOverride,
                windowVisibleOverride: deferred.windowVisibleOverride
            )
            let payload = DirectNotifyPayload(
                threadID: threadID,
                threadTitle: threadTitle,
                turnID: deferred.sourceTurnID,
                kind: .failed,
                message: String(detail.prefix(240))
            )
            await dispatchDirectNotifyPayloadNow(
                payload,
                resolvedThread: liveThread,
                eventKey: eventKey,
                headlineOverride: "Auto review failed",
                coordinator: coordinator
            )
        }
    }

    func reconcileDeferredAutoReviewOnReviewTaskReplaced(
        threadID: UUID,
        newTaskToken: UInt64,
        isAutoTriggered: Bool,
        coordinator: AgentServicesCoordinator
    ) {
        guard var deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
              case .reviewRunning(let oldToken, let oldReviewThreadID) = deferred.phase,
              oldToken != newTaskToken else {
            return
        }
        if isAutoTriggered {
            deferred.phase = .reviewRunning(taskToken: newTaskToken, reviewThreadID: nil)
            coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = deferred
            if let oldReviewThreadID {
                Task { @MainActor [weak self, weak coordinator] in
                    guard let self, let coordinator else { return }
                    await self.clearReviewThreadRelayActivity(reviewThreadID: oldReviewThreadID, coordinator: coordinator)
                }
            }
        } else {
            cancelDeferredAutoReviewCompletion(
                threadID: threadID,
                taskToken: oldToken,
                reviewThreadIDOverride: oldReviewThreadID,
                coordinator: coordinator
            )
        }
    }

    func cancelDeferredAutoReviewCompletion(
        threadID: UUID,
        taskToken: UInt64?,
        reviewThreadIDOverride: UUID? = nil,
        coordinator: AgentServicesCoordinator
    ) {
        var reviewThreadIDToClear = reviewThreadIDOverride
        if let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
           case .reviewRunning(let existingToken, let storedReviewThreadID) = deferred.phase,
           taskToken == nil || taskToken == existingToken {
            coordinator.deferredAutoReviewNotificationsByThreadID.removeValue(forKey: threadID)
            reviewThreadIDToClear = reviewThreadIDToClear ?? storedReviewThreadID
            let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
            let projTitle = projectTitle(forThread: thread)
            let threadTitle = thread?.title ?? deferred.threadTitle
            Task {
                await coordinator.relayService.scheduleAgentActivity(
                    threadID: threadID,
                    projectTitle: projTitle,
                    threadTitle: threadTitle,
                    phase: nil
                )
            }
        }
        if let reviewThreadIDToClear {
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                await self.clearReviewThreadRelayActivity(reviewThreadID: reviewThreadIDToClear, coordinator: coordinator)
            }
        }
    }

    func handleTurnFinishedBanner(
        threadID: UUID,
        turn: AgentTurnRecord,
        coordinator: AgentServicesCoordinator,
        isAppActiveOverride: Bool? = nil,
        windowVisibleOverride: Bool? = nil
    ) {
        if turn.isFromGuestShare {
            return
        }
        if coordinator.suppressedAutoReviewBannerTurnIDs.remove(turn.id) != nil {
            return
        }
        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        let title = thread?.title ?? "Agent"
        switch turn.status {
        case .completed:
            let preview = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if let outcome = coordinator.autoReviewNotificationOutcomeByTurnID[turn.id] {
                switch outcome {
                case .handledByAutoReview, .superseded:
                    return
                case .skipped:
                    break
                }
            } else {
                if var deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID] {
                    switch deferred.phase {
                    case .reviewRunning:
                        recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: turn.id, coordinator: coordinator)
                        deferred.observedDesktopBanner = true
                        if let isAppActiveOverride { deferred.isAppActiveOverride = isAppActiveOverride }
                        if let windowVisibleOverride { deferred.windowVisibleOverride = windowVisibleOverride }
                        coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = deferred
                        return
                    case .awaitingEvaluation where deferred.sourceTurnID == turn.id:
                        deferred.observedDesktopBanner = true
                        if !preview.isEmpty { deferred.sourcePreview = preview }
                        if !title.isEmpty && title != "Agent" { deferred.threadTitle = title }
                        if let isAppActiveOverride { deferred.isAppActiveOverride = isAppActiveOverride }
                        if let windowVisibleOverride { deferred.windowVisibleOverride = windowVisibleOverride }
                        coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = deferred
                        return
                    case .awaitingEvaluation:
                        resolveAutoReviewEvaluationSuperseded(
                            threadID: threadID,
                            turnID: deferred.sourceTurnID,
                            coordinator: coordinator
                        )
                    }
                }
                let isReviewFixTurnDuringActiveReview =
                    agentWorkspace.changedFilesAIState(for: threadID).review.isRunning
                    && AutoReviewTriggerPolicy.isDispatchedByReviewSession(turn: turn)
                if isReviewFixTurnDuringActiveReview {
                    // Intermediate fix turn dispatched by a manual review: suppress noisy source-turn push
                    // without creating a fake auto-review deferral (let the review session deliver its own notification).
                    recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: turn.id, coordinator: coordinator)
                    return
                }
                if AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: thread) {
                    coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = DeferredAutoReviewCompletionNotification(
                        sourceThreadID: threadID,
                        sourceTurnID: turn.id,
                        threadTitle: title,
                        sourcePreview: preview,
                        phase: .awaitingEvaluation,
                        observedDesktopBanner: true,
                        observedDirectNotify: false,
                        isAppActiveOverride: isAppActiveOverride,
                        windowVisibleOverride: windowVisibleOverride
                    )
                    return
                }
            }
            dispatchDesktopTurnCompletedBanner(
                threadID: threadID,
                turnID: turn.id,
                title: title,
                body: preview.isEmpty ? L("Agent finished turn.", "Agent 已完成本轮响应。") : String(preview.prefix(160)),
                rawHeartbeatCheckText: preview,
                scheduledTaskID: thread?.scheduledTaskID,
                eventKey: "turn-\(turn.id.uuidString)-\(DirectNotifyEventKind.completed.rawValue)",
                coordinator: coordinator,
                isAppActiveOverride: isAppActiveOverride,
                windowVisibleOverride: windowVisibleOverride
            )
        case .failed(let message):
            if thread?.origin != .subagent,
               thread?.isArchived != true,
               thread?.isSettled != true,
               !isCurrentlyViewingAgentThreadInApp(
                   threadID,
                   windowVisibleOverride: windowVisibleOverride
               ) {
                let snippet = Self.sessionAttentionSnippet(
                    primary: message,
                    fallback: L(
                        "The session exited abnormally and did not recover.",
                        "会话异常退出且未能恢复。"
                    )
                )
                agentWorkspace.sessionAttentionAlertQueue.enqueue(SessionAttentionAlertInfo(
                    threadID: threadID,
                    threadTitle: title,
                    reason: .abnormalExit,
                    detail: snippet
                ))
            }
            if let deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
               deferred.phase == .awaitingEvaluation {
                resolveAutoReviewEvaluationSuperseded(
                    threadID: threadID,
                    turnID: deferred.sourceTurnID,
                    coordinator: coordinator
                )
            }
            let decision = resolveNotificationRoutingDecision(
                eventKey: "turn-\(turn.id.uuidString)-\(DirectNotifyEventKind.failed.rawValue)",
                eventKind: .failed,
                coordinator: coordinator
            )
            guard decision.deliverDesktop else { return }
            Task {
                guard !self.isActivelyViewingAgentThread(
                    threadID,
                    isAppActiveOverride: isAppActiveOverride,
                    windowVisibleOverride: windowVisibleOverride
                ) else { return }
                await self.deliverLocalNotification(
                    title: L("Failed: \(title)", "执行失败：\(title)"),
                    body: String(message.prefix(160)),
                    identifier: "turn-\(turn.id.uuidString)",
                    threadID: threadID,
                    showInForeground: true,
                    coordinator: coordinator
                )
            }
        default:
            break
        }
    }

    func handleDirectNotifyHook(_ payload: DirectNotifyPayload, coordinator: AgentServicesCoordinator) async {
        if payload.kind == .completed || payload.kind == .failed {
            guard !coordinator.dispatchedTerminalDirectNotifyTurnIDs.contains(payload.turnID) else {
                return
            }
        }
        let thread = await coordinator.orchestration.thread(id: payload.threadID)
        let resolvedThread = thread ?? agentWorkspace.threads.first(where: { $0.id == payload.threadID })
        if let resolvedThread {
            if resolvedThread.origin == .subagent {
                return
            }
            if resolvedThread.origin == .sideChat && resolvedThread.turns.isEmpty && resolvedThread.queuedMessages.isEmpty {
                return
            }
        }
        if payload.kind == .completed,
           resolvedThread?.isMuted == true {
            let projTitle = projectTitle(forThread: resolvedThread)
            await coordinator.relayService.scheduleAgentActivity(
                threadID: payload.threadID,
                projectTitle: projTitle,
                threadTitle: payload.threadTitle,
                phase: nil
            )
            return
        }
        if payload.kind == .completed,
           let taskID = resolvedThread?.scheduledTaskID,
           let task = await SchedulerService.shared.task(id: taskID),
           task.isHeartbeat,
           SchedulerService.isHeartbeatOK(payload.message) {
            let projTitle = projectTitle(forThread: resolvedThread)
            await coordinator.relayService.scheduleAgentActivity(
                threadID: payload.threadID,
                projectTitle: projTitle,
                threadTitle: payload.threadTitle,
                phase: nil
            )
            return
        }

        if payload.kind == .completed {
            if let outcome = coordinator.autoReviewNotificationOutcomeByTurnID[payload.turnID] {
                switch outcome {
                case .handledByAutoReview, .superseded:
                    return
                case .skipped:
                    break
                }
            } else {
                if var deferred = coordinator.deferredAutoReviewNotificationsByThreadID[payload.threadID] {
                    switch deferred.phase {
                    case .reviewRunning:
                        recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: payload.turnID, coordinator: coordinator)
                        deferred.observedDirectNotify = true
                        coordinator.deferredAutoReviewNotificationsByThreadID[payload.threadID] = deferred
                        return
                    case .awaitingEvaluation where deferred.sourceTurnID == payload.turnID:
                        deferred.observedDirectNotify = true
                        let normalizedPreview = Self.normalizedNotificationPreview(payload.message)
                        if deferred.sourcePreview.isEmpty && !normalizedPreview.isEmpty {
                            deferred.sourcePreview = normalizedPreview
                        }
                        if !payload.threadTitle.isEmpty {
                            deferred.threadTitle = payload.threadTitle
                        }
                        coordinator.deferredAutoReviewNotificationsByThreadID[payload.threadID] = deferred
                        return
                    case .awaitingEvaluation:
                        resolveAutoReviewEvaluationSuperseded(
                            threadID: payload.threadID,
                            turnID: deferred.sourceTurnID,
                            coordinator: coordinator
                        )
                    }
                }
                let matchingTurn = resolvedThread?.turns.last(where: { $0.id == payload.turnID })
                if matchingTurn?.isFromGuestShare == true {
                    return
                }
                let isReviewFixTurnDuringActiveReview: Bool = {
                    guard agentWorkspace.changedFilesAIState(for: payload.threadID).review.isRunning,
                          let matchingTurn else {
                        return false
                    }
                    return AutoReviewTriggerPolicy.isDispatchedByReviewSession(turn: matchingTurn)
                }()
                if isReviewFixTurnDuringActiveReview {
                    // Intermediate fix turn dispatched by a manual review: suppress noisy source-turn push
                    // without creating a fake auto-review deferral, and clear its own `.running` Relay state.
                    recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: payload.turnID, coordinator: coordinator)
                    let projTitle = projectTitle(forThread: resolvedThread)
                    await coordinator.relayService.scheduleAgentActivity(
                        threadID: payload.threadID,
                        projectTitle: projTitle,
                        threadTitle: payload.threadTitle,
                        phase: nil
                    )
                    return
                }
                if AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: resolvedThread) {
                    coordinator.deferredAutoReviewNotificationsByThreadID[payload.threadID] = DeferredAutoReviewCompletionNotification(
                        sourceThreadID: payload.threadID,
                        sourceTurnID: payload.turnID,
                        threadTitle: payload.threadTitle,
                        sourcePreview: Self.normalizedNotificationPreview(payload.message),
                        phase: .awaitingEvaluation,
                        observedDesktopBanner: false,
                        observedDirectNotify: true
                    )
                    return
                }
            }
        }

        let eventKey: String = switch payload.kind {
        case .completed, .failed:
            "turn-\(payload.turnID.uuidString)-\(payload.kind.rawValue)"
        case .approvalRequested, .userInputRequested:
            "request-\(payload.turnID.uuidString)-\(payload.kind.rawValue)"
        }
        await dispatchDirectNotifyPayloadNow(
            payload,
            resolvedThread: resolvedThread,
            eventKey: eventKey,
            coordinator: coordinator
        )
    }

    // MARK: - ViewModel Callbacks

    private func wireAgentWorkspaceCallbacks(coordinator: AgentServicesCoordinator) {
        agentWorkspace.onOpenLink = { [weak self] url in
            guard let self else { return .systemAction }
            if url.scheme == nil, url.path.isEmpty {
                return .handled
            }
            if let targets = self.parseAgentChatURL(url) {
                self.openTargetsFromAgentChat(targets, repoRootHint: self.agentWorkspace.activeRepoOrWorktreeRoot)
                return .handled
            }
            if !ExternalOpenParser.isSafeSystemOpenURL(url) {
                let display = url.path.isEmpty ? url.absoluteString : url.lastPathComponent
                if !display.isEmpty {
                    self.showToast(L("Path not found: \(display)", "路径不存在：\(display)"))
                }
                return .handled
            }
            return .systemAction
        }

        agentWorkspace.onClosePanel = { [weak self] in
            guard let self, self.agentPaneVisible else { return }
            self.toggleAgentPane(autoCollapseListIfNeeded: false)
        }
        agentWorkspace.onUserInteraction = { [weak self] in
            guard let self else { return }
            self.lastFocusedContentSurface = .agent
            self.markSelectedAgentThreadRead()
        }

        agentWorkspace.onChangeLayoutMode = { [weak self] mode in
            self?.setAgentLayoutMode(mode)
        }

        agentWorkspace.onChangeChatWidthMode = { [weak self] mode in
            guard let self else { return }
            self.settings.agentChatWidthMode = mode
            self.settings.save()
            self.agentWorkspace.chatWidthMode = mode
        }

        agentWorkspace.onChangeActiveTurnSendPreference = { [weak self] pref in
            guard let self else { return }
            self.settings.agentActiveTurnSendPreference = pref
            self.settings.save()
            self.agentWorkspace.activeTurnSendPreference = pref
        }

        agentWorkspace.onMarkThreadRead = { [weak self] threadID in
            self?.markAgentThreadRead(threadID)
        }

        agentWorkspace.onSelectProject = { [weak self] projectID in
            guard let self, let project = self.project(projectID) else { return }
            self.select(project)
        }

        agentWorkspace.onCreateWorktreeAndThread = { [weak self] projectID in
            guard let self else { return }
            let target = projectID.flatMap { self.project($0) } ?? self.resolveCurrentProjectForNewThread()
            self.openNewAgentDraft(
                in: target,
                createNewWorktree: true,
                selectProjectInMainWindow: self.settings.agentLayoutMode != .detachedWindow
            )
        }

        agentWorkspace.onCreateThreadInProject = { [weak self] projectID, createNewWorktree in
            guard let self, let target = self.project(projectID) else { return }
            self.openNewAgentDraft(
                in: target,
                createNewWorktree: createNewWorktree,
                selectProjectInMainWindow: self.settings.agentLayoutMode != .detachedWindow
            )
        }

        agentWorkspace.onCreateThreadWithoutProject = { [weak self] in
            guard let self else { return }
            self.openNewNoProjectAgentDraft(
                selectProjectInMainWindow: self.settings.agentLayoutMode != .detachedWindow
            )
        }

        agentWorkspace.onSwitchToNoProject = { [weak self, weak coordinator] threadID in
            guard let self else { return }
            let currentThread = threadID.flatMap { tid in self.agentWorkspace.threads.first(where: { $0.id == tid }) }
            let existingScratch = [currentThread?.worktreePath, self.agentWorkspace.activeDraft?.worktreePath]
                .compactMap { $0 }
                .first(where: { Self.isScratchWorkspacePath($0) })
            let scratchPath = existingScratch ?? Self.createScratchWorkspaceDirectory()
            try? FileManager.default.createDirectory(atPath: scratchPath, withIntermediateDirectories: true)

            if currentThread == nil {
                self.agentWorkspace.updateActiveDraftWorktree(
                    projectID: nil,
                    repoRootPath: nil,
                    worktreePath: scratchPath,
                    createNewWorktree: false
                )
                self.refreshAgentWorkspaceFiles()
                return
            }
            guard let currentThread, !currentThread.hasPersistedTurns, let coordinator else { return }
            Task { [weak self, weak coordinator] in
                if let updated = try? await coordinator?.orchestration.execute(
                    .setThreadWorktree(
                        threadID: currentThread.id,
                        projectID: nil,
                        repoRootPath: nil,
                        worktreePath: scratchPath
                    )
                ) {
                    self?.upsertThreadInViewModel(updated)
                    self?.refreshAgentWorkspaceFiles()
                }
            }
        }

        agentWorkspace.onSwitchThreadWorktree = { [weak self, weak coordinator] threadID, targetProjectID in
            guard let self else { return }
            let selectMain = self.settings.agentLayoutMode != .detachedWindow
            let currentThread = threadID.flatMap { tid in self.agentWorkspace.threads.first(where: { $0.id == tid }) }

            if let targetProjectID, let targetProj = self.project(targetProjectID) {
                let mainRoot: String = {
                    if let parentID = targetProj.worktreeOf,
                       let main = self.project(parentID) {
                        return main.url.path
                    }
                    return targetProj.url.path
                }()
                if currentThread == nil {
                    let keepCreateNewWorktree = self.agentWorkspace.activeDraft?.createNewWorktree ?? false
                    let baseBranch = keepCreateNewWorktree
                        ? (ProviderInstanceConfig.nonEmpty(targetProj.status.branch)
                            ?? self.agentWorkspace.resolvedBranchName(forPath: targetProj.url.path, projectID: targetProj.id))
                        : nil
                    self.agentWorkspace.updateActiveDraftWorktree(
                        projectID: targetProj.id,
                        repoRootPath: mainRoot,
                        worktreePath: targetProj.url.path,
                        createNewWorktree: keepCreateNewWorktree,
                        baseBranch: baseBranch
                    )
                    if selectMain {
                        if self.selectedProjectID != targetProj.id {
                            self.select(targetProj, reconcileAgentPane: false)
                        }
                        self.openAgentWorkspace(autoCollapseListIfNeeded: true)
                    }
                    self.refreshBranchesForAgent(at: targetProj.url.path)
                    self.refreshAgentWorkspaceFiles()
                    return
                }
                if selectMain {
                    self.markWorktreeAgentOpened(for: targetProj)
                    if self.selectedProjectID != targetProj.id {
                        self.select(targetProj)
                    }
                    self.openAgentWorkspace(autoCollapseListIfNeeded: true)
                }
                if let currentThread, !currentThread.hasPersistedTurns, let coordinator {
                    Task { [weak self, weak coordinator] in
                        if let updated = try? await coordinator?.orchestration.execute(
                            .setThreadWorktree(
                                threadID: currentThread.id,
                                projectID: targetProj.id,
                                repoRootPath: mainRoot,
                                worktreePath: targetProj.url.path
                            )
                        ) {
                            self?.upsertThreadInViewModel(updated)
                            self?.refreshAgentWorkspaceFiles()
                        }
                    }
                } else {
                    self.openNewAgentDraft(in: targetProj, createNewWorktree: false, selectProjectInMainWindow: selectMain)
                }
                return
            }

            let baseProject: Project? = {
                if let pid = currentThread?.projectID ?? self.agentWorkspace.activeDraft?.projectID,
                   let p = self.project(pid) {
                    return p
                }
                if let path = currentThread?.worktreePath ?? currentThread?.repoRootPath
                    ?? self.agentWorkspace.activeDraft?.worktreePath ?? self.agentWorkspace.activeDraft?.repoRootPath,
                   let p = self.matchingOpenProject(forPath: path) {
                    return p
                }
                return self.currentProject ?? self.projects.first
            }()
            if currentThread == nil {
                let mainRoot = baseProject.flatMap { p in p.worktreeOf.flatMap { self.project($0)?.url.path } ?? p.url.path }
                    ?? self.agentWorkspace.activeRepoRootPath
                let currentPath = self.agentWorkspace.activeDraft?.worktreePath ?? baseProject?.url.path ?? mainRoot
                let baseBranch = ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeDraft?.baseBranch)
                    ?? self.agentWorkspace.resolvedBranchName(forPath: currentPath, projectID: baseProject?.id)
                    ?? baseProject?.status.branch
                self.agentWorkspace.updateActiveDraftWorktree(
                    projectID: baseProject?.id,
                    repoRootPath: mainRoot,
                    worktreePath: currentPath,
                    createNewWorktree: true,
                    baseBranch: baseBranch
                )
                return
            }
            guard let baseProject else { return }
            self.createAgentThread(
                in: baseProject,
                createNewWorktree: true,
                selectProjectInMainWindow: selectMain,
                rebindingThreadID: (currentThread?.hasPersistedTurns == false) ? currentThread?.id : nil
            )
        }

        agentWorkspace.onSetDraftWorkspaceMode = { [weak self, weak coordinator] threadID, createNewWorktree in
            guard let self else { return }
            let currentThread = threadID.flatMap { tid in self.agentWorkspace.threads.first(where: { $0.id == tid }) }
            if currentThread == nil {
                let currentPath = self.agentWorkspace.activeDraft?.worktreePath
                    ?? self.agentWorkspace.activeDraft?.repoRootPath
                    ?? self.agentWorkspace.activeWorktreePath
                    ?? self.agentWorkspace.activeRepoRootPath
                let projectID = self.agentWorkspace.activeDraft?.projectID ?? self.agentWorkspace.activeProjectID
                let baseBranch = createNewWorktree
                    ? (ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeDraft?.baseBranch)
                        ?? self.agentWorkspace.resolvedBranchName(forPath: currentPath, projectID: projectID)
                        ?? projectID.flatMap { self.project($0)?.status.branch })
                    : nil
                self.agentWorkspace.updateActiveDraftWorkspaceMode(
                    createNewWorktree: createNewWorktree,
                    baseBranch: baseBranch
                )
                if let currentPath {
                    self.refreshBranchesForAgent(at: currentPath)
                }
                return
            }

            guard createNewWorktree,
                  let currentThread,
                  !currentThread.hasPersistedTurns else { return }
            let targetProject = currentThread.projectID.flatMap { self.project($0) }
                ?? currentThread.worktreePath.flatMap { self.matchingOpenProject(forPath: $0) }
                ?? self.currentProject
            guard let targetProject else { return }
            let baseBranch = self.agentWorkspace.resolvedBranchName(
                forPath: currentThread.worktreePath ?? currentThread.repoRootPath,
                projectID: targetProject.id
            ) ?? targetProject.status.branch
            let selectMain = self.settings.agentLayoutMode != .detachedWindow
            let wasViewingThread = (self.agentWorkspace.selectedThreadID == currentThread.id && self.agentWorkspace.activeDraftID == nil)
            let perform: @MainActor () async -> Void = { [weak self] in
                guard let self,
                      let provisioned = await self.provisionRandomWorktree(
                        from: targetProject,
                        fallbackRepoPath: currentThread.repoRootPath,
                        fallbackSourcePath: currentThread.worktreePath,
                        baseRef: baseBranch,
                        transitioningThreadID: currentThread.id,
                        selectInMainWindow: selectMain
                      ) else { return }
                if let coordinator,
                   let existing = self.agentWorkspace.threads.first(where: { $0.id == currentThread.id }),
                   !existing.hasPersistedTurns,
                   let rebound = try? await coordinator.orchestration.execute(
                       .setThreadWorktree(
                           threadID: currentThread.id,
                           projectID: provisioned.project?.id,
                           repoRootPath: provisioned.repoRootPath,
                           worktreePath: provisioned.worktreePath
                       )
                   ) {
                    self.upsertThreadInViewModel(rebound)
                    if wasViewingThread && self.agentWorkspace.selectedThreadID != rebound.id {
                        self.agentWorkspace.selectRealThread(rebound.id)
                    }
                    self.refreshAgentWorkspaceFiles()
                }
                self.agentWorkspace.composerFocusToken += 1
            }
            let activityTarget = targetProject.worktreeOf.flatMap { self.project($0) } ?? targetProject
            self.runActivity(L("Creating worktree…", "正在创建 Worktree…"), in: activityTarget, perform)
        }

        agentWorkspace.onSelectWorktreeBaseBranch = { [weak self] threadID, branchChoice in
            guard let self, threadID == nil else { return }
            let branchName = branchChoice.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !branchName.isEmpty else { return }
            self.agentWorkspace.updateActiveDraftBaseBranch(branchName)
        }

        agentWorkspace.onRefreshBranches = { [weak self] worktreePath in
            self?.refreshBranchesForAgent(at: worktreePath)
        }

        agentWorkspace.onSwitchGitBranch = { [weak self] threadID, branchChoice in
            guard let self else { return }
            let targetThread = threadID.flatMap { id in
                self.agentWorkspace.threads.first(where: { $0.id == id })
            }
            guard targetThread?.isRunning != true else {
                self.showToast(L("Wait for the agent turn to finish before switching branches", "请等待 Agent 停止工作后再切换分支"))
                return
            }

            let targetPath: String? = ProviderInstanceConfig.nonEmpty(targetThread?.worktreePath)
                ?? ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeDraft?.worktreePath)
                ?? ProviderInstanceConfig.nonEmpty(targetThread?.repoRootPath)
                ?? ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeDraft?.repoRootPath)
                ?? ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeWorktreePath)
                ?? ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeRepoRootPath)

            let targetProject: Project? = {
                if let targetPath,
                   FileManager.default.fileExists(atPath: targetPath),
                   let matched = self.matchingOpenProject(forPath: targetPath) {
                    return matched
                }
                if let pid = targetThread?.projectID ?? self.agentWorkspace.activeDraft?.projectID,
                   let direct = self.project(pid) {
                    return direct
                }
                if let repoRoot = ProviderInstanceConfig.nonEmpty(targetThread?.repoRootPath)
                    ?? ProviderInstanceConfig.nonEmpty(self.agentWorkspace.activeDraft?.repoRootPath),
                   let matchedRepo = self.matchingOpenProject(forPath: repoRoot) {
                    return matchedRepo
                }
                return self.currentProject
            }()

            guard let targetProject else {
                self.showToast(L("No repository found for this thread", "未找到当前会话对应的仓库或 Worktree"))
                return
            }

            let refKind: GitRef.Kind = branchChoice.isRemote ? .remote : .local
            let ref = GitRef(
                name: branchChoice.fullRef,
                shortName: branchChoice.shortName,
                kind: refKind,
                target: "",
                isHead: branchChoice.isHead,
                date: .now
            )
            self.checkout(ref, in: targetProject)
        }

        agentWorkspace.onRenameThread = { [weak self, weak coordinator] threadID, newTitle in
            guard let self, let coordinator else { return }
            let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            Task { [weak self] in
                if let updated = try? await coordinator.orchestration.execute(
                    .renameThread(threadID: threadID, title: trimmed, isManual: true)
                ) {
                    self?.upsertThreadInViewModel(updated)
                }
            }
        }

        agentWorkspace.onRegenerateThreadTitle = { [weak self, weak coordinator] threadID in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                await self?.regenerateThreadTitleManually(threadID: threadID, coordinator: coordinator)
            }
        }

        agentWorkspace.onOpenSettingsTab = { [weak self] tab in
            guard let self else { return }
            UserDefaults.standard.set(tab, forKey: "settings.selectedTab")
            self.present(.settings)
            if self.window?.isKeyWindow != true {
                self.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        agentWorkspace.onSaveProviderInstance = { [weak self] config in
            guard let self else { return }
            Task { [weak self] in
                do {
                    try await ProviderRegistry.shared.upsertConfig(config)
                    await ProviderRegistry.shared.clearModelCache(for: config.id)
                    await self?.refreshProvidersAndModels()
                    await self?.refreshProviderQuota(for: config, forceRefresh: true)
                    self?.notifyConnectProviderConfigChanged()
                    self?.showToast(L("Saved provider \(config.label)", "已保存 Provider \(config.label)"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onRemoveProviderInstance = { [weak self] instanceID in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    if let coordinator = self.agentServices {
                        await coordinator.orchestration.stopAndCloseSessions(forProviderInstanceID: instanceID)
                    }
                    try await ProviderRegistry.shared.removeConfig(id: instanceID)
                    await ProviderRegistry.shared.clearModelCache(for: instanceID)
                    try? await CodeBuddyAccountService.shared.removeCredential(for: instanceID)
                    await ProviderQuotaService.shared.clearCodeBuddyRemoteBalanceCache(for: instanceID)
                    self.agentWorkspace.codebuddyCheckInStateByInstanceID.removeValue(forKey: instanceID)
                    await self.refreshProvidersAndModels()
                    self.notifyConnectProviderConfigChanged()
                    self.showToast(L("Removed provider instance", "已移除 Provider 实例"))
                } catch {
                    self.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onProbeProviderHealth = { [weak self] config in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                let status = await ProviderRegistry.shared.probeHealth(
                    for: config,
                    checkUpdates: self.settings.enableProviderCLIUpdateChecks,
                    forceUpdateCheck: true
                )
                self.upsertAvailableProviderStatus(status)
                if let models = try? await ProviderRegistry.shared.listModels(for: config.kind, config: config, forceRefresh: true),
                   !models.isEmpty {
                    let configs = await ProviderRegistry.shared.loadConfigs()
                    let merged = await ProviderRegistry.shared.cachedModels(for: configs)
                    self.agentWorkspace.availableModels = merged.isEmpty ? models : merged
                }
                self.notifyConnectProviderConfigChanged()
            }
        }

        agentWorkspace.onDraftStateChanged = { state, immediate in
            if immediate {
                AgentDraftStorage.shared.saveImmediately(state)
            } else {
                AgentDraftStorage.shared.scheduleSave(state)
            }
        }

        agentWorkspace.onSelectThread = { [weak self] threadID in
            self?.selectAgentThreadFromUI(threadID)
        }

        agentWorkspace.onOpenSessionAttentionAlert = { [weak self] threadID in
            self?.openAgentThreadSafelyFromBanner(threadID)
        }

        agentWorkspace.onHydrateThread = { [weak self, weak coordinator] threadID in
            self?.ensureThreadHydrated(threadID, includeParent: true, coordinator: coordinator)
        }

        agentWorkspace.onOpenSubagentThread = { [weak self] childThreadID in
            self?.selectAgentThreadFromUI(childThreadID)
        }

        agentWorkspace.onCopySessionMetadata = { [weak self, weak coordinator] threadID in
            guard let self else { return }
            self.agentWorkspace.copySessionMetadataRequestToken &+= 1
            let requestToken = self.agentWorkspace.copySessionMetadataRequestToken
            let cached = self.agentWorkspace.thread(forID: threadID)
            if let cached, cached.isBodyHydrated {
                AgentSnapshotClipboard.copySessionMetadata(cached)
                self.agentWorkspace.showStandaloneToast(L("Copied Session Metadata", "已复制会话元数据"))
                return
            }
            Task { @MainActor [weak self, weak coordinator] in
                guard let self else { return }
                let hydrated = await coordinator?.orchestration.thread(id: threadID)
                if let hydrated {
                    self.upsertThreadInViewModel(hydrated)
                }
                guard self.agentWorkspace.copySessionMetadataRequestToken == requestToken else { return }
                guard let target = hydrated ?? self.agentWorkspace.thread(forID: threadID) else { return }
                AgentSnapshotClipboard.copySessionMetadata(target)
                self.agentWorkspace.showStandaloneToast(L("Copied Session Metadata", "已复制会话元数据"))
            }
        }

        agentWorkspace.onSelectDraft = { [weak self] draftID in
            self?.selectAgentDraftFromUI(draftID)
        }

        agentWorkspace.onDiscardDraft = { [weak self] draftID in
            guard let self else { return }
            let discarded = self.agentWorkspace.discardDraft(draftID)
            self.removeAgentSessionFromNavigationHistory(draftID: draftID)
            if let scratchPath = discarded?.worktreePath,
               Self.isScratchWorkspacePath(scratchPath),
               let coordinator = self.agentServices {
                let activeDraftPaths = self.collectActiveDraftScratchPaths()
                Task.detached(priority: .utility) {
                    _ = await coordinator.orchestration.cleanupDiscardedScratchWorkspaceIfUnused(
                        path: scratchPath,
                        activeDraftPaths: activeDraftPaths
                    )
                }
            }
        }

        agentWorkspace.onCreateThread = { [weak self] origin in
            guard let self else { return }
            self.openNewAgentDraft(
                in: self.resolveCurrentProjectForNewThread(),
                createNewWorktree: false,
                selectProjectInMainWindow: self.settings.agentLayoutMode != .detachedWindow
            )
            _ = origin
        }

        agentWorkspace.onForkThread = { [weak self, weak coordinator] sourceID in
            self?.forkAgentThread(sourceThreadID: sourceID, upToTurnID: nil, coordinator: coordinator)
        }

        agentWorkspace.onForkFromTurn = { [weak self, weak coordinator] sourceID, turnID in
            self?.forkAgentThread(sourceThreadID: sourceID, upToTurnID: turnID, coordinator: coordinator)
        }

        agentWorkspace.onPinThread = { [weak coordinator] threadID, pinned in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.pinThread(threadID: threadID, pinned: pinned))
            }
        }

        agentWorkspace.onStowThread = { [weak coordinator] threadID, stowed in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.stowThread(threadID: threadID, stowed: stowed))
            }
        }

        agentWorkspace.onMuteThread = { [weak coordinator] threadID, muted in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.muteThread(threadID: threadID, muted: muted))
            }
        }

        agentWorkspace.onSetThreadDailyResetKeepFirstTurn = { [weak self, weak coordinator] threadID, enabled in
            Task { [weak self, weak coordinator] in
                guard let updated = try? await coordinator?.orchestration.execute(
                    .setThreadDailyResetKeepFirstTurn(threadID: threadID, enabled: enabled)
                ) else { return }
                await MainActor.run {
                    guard let self else { return }
                    let message = updated.dailyResetKeepFirstTurnEnabled
                        ? L("Daily 00:00 reset enabled (keeps first turn)", "已开启每日 00:00 重置（仅保留首轮）")
                        : L("Daily 00:00 reset disabled", "已关闭每日 00:00 重置")
                    self.showToast(message)
                }
            }
        }

        agentWorkspace.onResetThreadToFirstTurn = { [weak self, weak coordinator] threadID in
            self?.requestConfirmedResetThreadToFirstTurn(threadID: threadID, coordinator: coordinator)
        }

        agentWorkspace.onArchiveThread = { [weak self, weak coordinator] threadID, archived in
            if archived {
                self?.agentWorkspace.clearTimelineScrollMemory(for: threadID)
                self?.removeAgentSessionFromNavigationHistory(threadID: threadID)
            }
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.archiveThread(threadID: threadID, archived: archived))
            }
        }

        agentWorkspace.onDeleteThread = { [weak self, weak coordinator] threadID in
            self?.requestConfirmedDeleteThreads([threadID], coordinator: coordinator)
        }

        agentWorkspace.onDeleteThreads = { [weak self, weak coordinator] threadIDs in
            self?.requestConfirmedDeleteThreads(threadIDs, coordinator: coordinator)
        }

        agentWorkspace.onRebindThreadWorktree = { [weak self] threadID, targetProjectID in
            self?.rebindThreads([threadID], toProjectID: targetProjectID)
        }

        agentWorkspace.onCompleteThreadWorktreeRebind = { [weak self, weak coordinator] threadID, targetProjectID, createNewWorktree, restoreAsActive in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                await self?.completeThreadWorktreeRebind(
                    threadID: threadID,
                    targetProjectID: targetProjectID,
                    createNewWorktree: createNewWorktree,
                    restoreAsActive: restoreAsActive,
                    coordinator: coordinator
                )
            }
        }

        agentWorkspace.onCancelThreadWorktreeRebind = { [weak self, weak coordinator] threadID in
            guard let self, let coordinator else { return }
            if coordinator.activeRestoreRebindThreadID == threadID {
                coordinator.activeRestoreRebindThreadID = nil
            }
            self.presentNextPendingRestoreRebindIfNeeded(coordinator: coordinator)
        }

        agentWorkspace.onSetThreadSettled = { [weak self, weak coordinator] threadID, settled in
            guard let self else { return }
            if settled {
                let settleTargetIDs = self.collectCascadingThreadIDs(
                    from: [threadID],
                    includeSideChat: false,
                    includeReviewChildren: true,
                    includeArchived: false
                )
                let shareSummary = SessionShareLifecycleGuard.summarizeSharedThreads(
                    threadIDs: settleTargetIDs,
                    sharesByThreadID: self.agentWorkspace.sessionSharesByThreadID
                )
                if shareSummary.hasSharedThreads {
                    self.requestConfirmedSettleSharedThread(
                        threadID: threadID,
                        shareSummary: shareSummary,
                        coordinator: coordinator
                    )
                } else {
                    self.performSetThreadSettled(threadID: threadID, coordinator: coordinator)
                }
                return
            }

            guard let coordinator else { return }
            Task { [weak self] in
                await self?.restoreSettledThreadWithWorktreeCheck(threadID: threadID, coordinator: coordinator)
            }
        }

        agentWorkspace.onSetThreadPersona = { [weak self, weak coordinator] threadID, personaID in
            guard let self else { return }
            let trimmed = personaID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved: String? = if let trimmed, !trimmed.isEmpty {
                AgentPersonaDefinition.isNoneID(trimmed) ? AgentPersonaDefinition.noneID : trimmed
            } else {
                nil
            }
            self.settings.defaultAgentPersonaID = resolved
            self.settings.save()
            self.agentWorkspace.selectedPersonaID = resolved
                ?? self.agentWorkspace.availablePersonas.first(where: \.isDefault)?.id
                ?? "soul-engineer"
            if threadID == nil {
                self.agentWorkspace.syncActiveDraftContent()
            }
            guard let threadID, let coordinator else { return }
            if let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                self.agentWorkspace.threads[idx].personaID = resolved
            }
            if self.agentWorkspace.pendingSideChatDraft?.id == threadID {
                self.agentWorkspace.pendingSideChatDraft?.personaID = resolved
            }
            Task {
                _ = try? await coordinator.orchestration.execute(.setThreadPersona(threadID: threadID, personaID: resolved))
            }
        }

        agentWorkspace.onSendMessage = { [weak self] threadID, text, attachments, mode in
            guard let self else { return }
            let consumedDraft = self.agentWorkspace.consumeDraftForSend(id: threadID)
            let consumedSideDraft = self.agentWorkspace.consumeSideChatDraftForSend(id: threadID)
            let turnID = UUID()
            self.applyOptimisticOutgoingMessage(
                threadID: threadID,
                turnID: turnID,
                text: text,
                attachments: attachments,
                mode: mode,
                draftContext: consumedDraft,
                sideChatDraft: consumedSideDraft
            )
            Task { [weak self] in
                await self?.sendAgentMessage(
                    threadID: threadID,
                    turnID: turnID,
                    text: text,
                    attachments: attachments,
                    mode: mode,
                    draftContext: consumedDraft,
                    sideChatDraft: consumedSideDraft
                )
            }
        }

        agentWorkspace.onInterruptRun = { [weak self, weak coordinator] threadID in
            if let self {
                self.agentWorkspace.markRunCanceling(threadID: threadID)
                if let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                    self.agentWorkspace.threads[idx].questionDraftsByRequestID.removeAll()
                }
            }
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.interruptRun(threadID: threadID, clearQueue: false))
            }
        }

        agentWorkspace.onForceReconnectRun = { [weak self, weak coordinator] threadID in
            if let self {
                self.agentWorkspace.clearRunLiveness(threadID: threadID)
                if let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                    self.agentWorkspace.threads[idx].questionDraftsByRequestID.removeAll()
                }
            }
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.forceReconnectThread(threadID: threadID))
            }
        }

        agentWorkspace.onUpdateModelSelection = { [weak self, weak coordinator] threadID, selection in
            guard let self else { return }
            let targetThread = threadID.flatMap { id in
                self.agentWorkspace.threads.first(where: { $0.id == id })
            }
            let previousProvider = threadID.flatMap { coordinator?.pendingModelSelectionByThreadID[$0]?.selection.provider }
                ?? targetThread?.modelSelection.provider
                ?? self.agentWorkspace.selectedModelSelection.provider
            let providerChanged = selection.provider != previousProvider
            let rememberedMode = self.settings.runtimeMode(for: selection.provider)

            self.settings.defaultAgentModelSelection = selection
            self.settings.save()
            self.agentWorkspace.selectedModelSelection = selection
            if providerChanged {
                self.agentWorkspace.selectedRuntimeMode = rememberedMode
            }
            if threadID == nil {
                self.agentWorkspace.syncActiveDraftContent()
            }
            if let threadID, let coordinator {
                let previousTask = coordinator.pendingModelSelectionByThreadID[threadID]?.task
                let selectionToken = UUID()
                let syncTask = Task { [weak coordinator] in
                    await previousTask?.value
                    guard let coordinator else { return }
                    _ = try? await coordinator.orchestration.execute(.setModelSelection(threadID: threadID, modelSelection: selection))
                    if providerChanged, targetThread?.hasPersistedTurns == false {
                        _ = try? await coordinator.orchestration.execute(.setRuntimeMode(threadID: threadID, runtimeMode: rememberedMode))
                    }
                    await MainActor.run {
                        if coordinator.pendingModelSelectionByThreadID[threadID]?.token == selectionToken {
                            coordinator.pendingModelSelectionByThreadID.removeValue(forKey: threadID)
                        }
                    }
                }
                coordinator.pendingModelSelectionByThreadID[threadID] = (
                    token: selectionToken,
                    selection: selection,
                    task: syncTask
                )
            }
            Task { [weak self] in
                await self?.refreshModels(for: selection.provider)
                if let activeInst = self?.agentWorkspace.activeInstance(for: selection) {
                    await self?.refreshProviderQuota(
                        for: activeInst,
                        preferredModelID: selection.modelID,
                        forceRefresh: selection.provider == .codebuddy
                    )
                }
            }
        }

        agentWorkspace.onUpdateRuntimeMode = { [weak self, weak coordinator] threadID, mode in
            guard let self else { return }
            let activeThread = threadID.flatMap { id in
                self.agentWorkspace.threads.first(where: { $0.id == id })
            }
            if activeThread?.origin.locksReadOnlyRuntimeMode == true {
                self.agentWorkspace.selectedRuntimeMode = .readOnly
                return
            }
            let provider = activeThread?.modelSelection.provider ?? self.agentWorkspace.selectedModelSelection.provider
            if activeThread?.origin.isContextArtifactOrigin != true {
                self.settings.setRuntimeMode(mode, for: provider)
            }
            self.agentWorkspace.selectedRuntimeMode = mode
            if threadID == nil {
                self.agentWorkspace.syncActiveDraftContent()
            }
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setRuntimeMode(threadID: threadID, runtimeMode: mode))
            }
        }

        agentWorkspace.onUpdateInteractionMode = { [weak self, weak coordinator] threadID, mode in
            if let self, threadID == nil {
                self.agentWorkspace.selectedInteractionMode = mode
                self.agentWorkspace.syncActiveDraftContent()
            }
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setInteractionMode(threadID: threadID, interactionMode: mode))
            }
        }

        agentWorkspace.onResolveProjectComposerDefaults = { [weak self] projectPath in
            self?.settings.agentComposerDefaults(forProjectPath: projectPath) ?? .default
        }

        agentWorkspace.onUpdateCLIControlMode = { [weak self, weak coordinator] threadID, mode in
            if let self {
                self.agentWorkspace.selectedCLIControlMode = mode
                if mode != .enabled && self.agentWorkspace.selectedAutoReviewOnFinish {
                    self.agentWorkspace.selectedAutoReviewOnFinish = false
                }
                if let threadID,
                   let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                    self.agentWorkspace.threads[idx].cliControlMode = mode
                    if mode != .enabled && self.agentWorkspace.threads[idx].autoReviewOnFinish {
                        self.agentWorkspace.threads[idx].autoReviewOnFinish = false
                    }
                }
                self.settings.updateAgentCLIControlMode(
                    mode,
                    forProjectPath: self.composerDefaultsProjectPath(forThreadID: threadID)
                )
                if threadID == nil {
                    self.agentWorkspace.syncActiveDraftContent()
                }
            }
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setCLIControlMode(threadID: threadID, mode: mode))
            }
        }

        agentWorkspace.onUpdateAutoReviewConfig = { [weak self, weak coordinator] threadID, enabled, presetID in
            if let self {
                if let threadID,
                   let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                    guard self.agentWorkspace.threads[idx].supportsAutoReviewOnFinish else {
                        return
                    }
                    self.agentWorkspace.threads[idx].autoReviewOnFinish = enabled
                    self.agentWorkspace.threads[idx].autoReviewPromptPresetID = presetID
                    if enabled && self.agentWorkspace.threads[idx].cliControlMode != .enabled {
                        self.agentWorkspace.threads[idx].cliControlMode = .enabled
                    }
                }
                self.agentWorkspace.selectedAutoReviewOnFinish = enabled
                self.agentWorkspace.selectedAutoReviewPromptPresetID = presetID
                if enabled && self.agentWorkspace.selectedCLIControlMode != .enabled {
                    self.agentWorkspace.selectedCLIControlMode = .enabled
                }
                self.settings.updateAgentAutoReviewConfig(
                    enabled: enabled,
                    promptPresetID: presetID,
                    forProjectPath: self.composerDefaultsProjectPath(forThreadID: threadID)
                )
                if threadID == nil {
                    self.agentWorkspace.syncActiveDraftContent()
                }
            }
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .setAutoReviewConfig(threadID: threadID, enabled: enabled, promptPresetID: presetID)
                )
            }
        }

        agentWorkspace.onResolveRuntimeRequest = { [weak self, weak coordinator] threadID, requestID, resolution in
            if let self, let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                self.agentWorkspace.threads[idx].questionDraftsByRequestID.removeValue(forKey: requestID)
            }
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .resolveRuntimeRequest(threadID: threadID, requestID: requestID, resolution: resolution)
                )
            }
        }

        agentWorkspace.onUpdateQuestionDraft = { [weak self, weak coordinator] threadID, requestID, draft in
            if let self, let idx = self.agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                let hasOpenRequest = self.agentWorkspace.threads[idx].turns.contains { turn in
                    turn.status.isActive && turn.items.contains {
                        if case .runtimeRequest(let id, _, _, _, nil) = $0.kind, id == requestID { return true }
                        return false
                    }
                }
                if hasOpenRequest {
                    if draft.isEmpty {
                        self.agentWorkspace.threads[idx].questionDraftsByRequestID.removeValue(forKey: requestID)
                    } else {
                        self.agentWorkspace.threads[idx].questionDraftsByRequestID[requestID] = draft
                    }
                }
            }
            guard let coordinator else { return }
            Task {
                await coordinator.orchestration.updateQuestionDraft(
                    threadID: threadID,
                    requestID: requestID,
                    draft: draft
                )
            }
        }

        agentWorkspace.onRollbackCheckpoint = { [weak self, weak coordinator] threadID, turnID, filesOnly in
            guard let self, let coordinator else { return }
            self.performCheckpointRollback(
                threadID: threadID,
                turnID: turnID,
                filesOnly: filesOnly,
                coordinator: coordinator,
                successToast: L("Checkpoint restored", "已回滚检查点")
            )
        }

        agentWorkspace.onRewindThread = { [weak self, weak coordinator] threadID, turnID in
            guard let self, let coordinator else { return }
            let capturedDraft = self.capturedTurnComposerDraft(threadID: threadID, turnID: turnID)
            Task { [weak self] in
                do {
                    _ = try await coordinator.orchestration.execute(
                        .rewindThread(threadID: threadID, upToTurnID: turnID)
                    )
                    self?.restoreComposerDraftAfterRollback(capturedDraft, threadID: threadID)
                    self?.showToast(L("Conversation rewound", "已回滚对话（文件未改动）"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onRollbackTurnFiles = { [weak self, weak coordinator] threadID, turnID, filesOnly in
            guard let self, let coordinator else { return }
            self.performCheckpointRollback(
                threadID: threadID,
                turnID: turnID,
                filesOnly: filesOnly,
                coordinator: coordinator,
                successToast: filesOnly
                    ? L("Restored files to pre-turn checkpoint", "已恢复文件到此轮开始前状态")
                    : L("Restored files and rewound conversation", "已恢复文件并回滚对话")
            )
        }

        agentWorkspace.onOpenTurnChangedFileDiff = { [weak self] file, scope in
            self?.openTurnChangedFileDiff(file, scope: scope)
        }

        agentWorkspace.onOpenQuotedCodeLocation = { [weak self] block in
            self?.openQuotedCodeLocation(block)
        }

        agentWorkspace.onAICommitChangedFiles = { [weak self] threadID, files in
            self?.startThreadChangedFilesAICommit(threadID: threadID, files: files)
        }

        agentWorkspace.onGenerateChangedFilesCommitMessage = { [weak self] threadID, files in
            self?.startThreadChangedFilesCommitMessage(threadID: threadID, files: files)
        }

        agentWorkspace.onReviewChangedFiles = { [weak self] threadID, files, promptPreset in
            self?.startThreadChangedFilesReview(threadID: threadID, files: files, promptPreset: promptPreset)
        }

        agentWorkspace.onCommitChangedFilesWithMessage = { [weak self] threadID, files, message in
            self?.commitThreadChangedFilesDraft(threadID: threadID, files: files, message: message)
        }

        agentWorkspace.onChangedFilesPopoverOpened = { [weak self] threadID, files in
            self?.refreshThreadChangedFilesHunkPreview(threadID: threadID, files: files)
        }

        agentWorkspace.onOpenChangedFilesReview = { [weak self] threadID in
            self?.openThreadChangedFilesReview(threadID: threadID)
        }

        agentWorkspace.onCancelChangedFilesCommitMessage = { [weak self] threadID in
            self?.cancelThreadChangedFilesCommitMessage(threadID: threadID)
        }

        agentWorkspace.onCancelChangedFilesAICommit = { [weak self] threadID in
            self?.cancelThreadChangedFilesAICommit(threadID: threadID)
        }

        agentWorkspace.onOpenReviewReportFile = { [weak self] url in
            self?.openReviewReportFile(url)
        }

        agentWorkspace.onOpenSideChat = { [weak self] parentThreadID, quote in
            guard let self else { return }
            let parentPersona = self.agentWorkspace.threads.first(where: { $0.id == parentThreadID })?.personaID
            let persona = parentPersona ?? self.agentWorkspace.selectedPersonaID ?? self.settings.defaultAgentPersonaID
            self.agentWorkspace.activeSideChatThreadID = nil
            self.agentWorkspace.isSideChatMinimizedToOrb = false
            self.agentWorkspace.pendingSideChatDraft = PendingSideChatDraft(
                id: UUID(),
                parentThreadID: parentThreadID,
                quote: quote,
                personaID: persona
            )
        }

        agentWorkspace.onSubmitSideChatCommand = { [weak self] parentThreadID, body, attachments in
            guard let self else { return }
            let parentPersona = self.agentWorkspace.threads.first(where: { $0.id == parentThreadID })?.personaID
            let persona = parentPersona ?? self.agentWorkspace.selectedPersonaID ?? self.settings.defaultAgentPersonaID
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let draftID = UUID()
            let draft = PendingSideChatDraft(
                id: draftID,
                parentThreadID: parentThreadID,
                quote: "",
                personaID: persona
            )
            self.agentWorkspace.activeSideChatThreadID = nil
            self.agentWorkspace.isSideChatMinimizedToOrb = false
            self.agentWorkspace.pendingSideChatDraft = draft
            guard !trimmedBody.isEmpty || !attachments.isEmpty else {
                return
            }
            let consumedSideDraft = self.agentWorkspace.consumeSideChatDraftForSend(id: draftID)
            let turnID = UUID()
            self.applyOptimisticOutgoingMessage(
                threadID: draftID,
                turnID: turnID,
                text: trimmedBody,
                attachments: attachments,
                mode: .startImmediately,
                draftContext: nil,
                sideChatDraft: consumedSideDraft
            )
            Task { [weak self] in
                await self?.sendAgentMessage(
                    threadID: draftID,
                    turnID: turnID,
                    text: trimmedBody,
                    attachments: attachments,
                    mode: .startImmediately,
                    draftContext: nil,
                    sideChatDraft: consumedSideDraft
                )
            }
        }

        agentWorkspace.onBringBackSideChat = { [weak self] sideThreadID in
            self?.bringBackSideChat(sideThreadID)
        }

        agentWorkspace.onEditQueuedMessage = { [weak coordinator] threadID, messageID, text in
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .editQueuedMessage(threadID: threadID, messageID: messageID, text: text)
                )
            }
        }

        agentWorkspace.onPromoteQueuedMessageToSteer = { [weak self, weak coordinator] threadID, messageID in
            guard let coordinator else { return }
            Task { @MainActor [weak self, weak coordinator] in
                guard let coordinator else { return }
                let dispatchID = UUID()
                do {
                    let outcome = try await coordinator.orchestration.promoteQueuedMessageToSteer(
                        threadID: threadID,
                        messageID: messageID,
                        turnID: dispatchID
                    )
                    switch outcome {
                    case .steered(let updated), .startedNewTurn(let updated):
                        self?.agentWorkspace.markRecentSentTurn(dispatchID)
                        if updated.origin == .sideChat {
                            self?.agentWorkspace.sideChatScrollToBottomOnSendToken += 1
                        } else {
                            self?.agentWorkspace.scrollToBottomOnSendToken += 1
                        }
                    case .declined(let reason):
                        self?.agentWorkspace.showStandaloneToast(
                            L(
                                "Could not steer active turn: \(reason)",
                                "当前无法插队，消息已留在队列中：\(reason)"
                            ),
                            duration: 4.0
                        )
                    case .notFound:
                        break
                    }
                } catch {
                    self?.agentWorkspace.showStandaloneToast(
                        L(
                            "Failed to steer queued message: \(error.localizedDescription)",
                            "排队消息插队失败：\(error.localizedDescription)"
                        ),
                        duration: 4.0
                    )
                }
            }
        }

        agentWorkspace.onRemoveQueuedMessage = { [weak coordinator] threadID, messageID in
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .removeQueuedMessage(threadID: threadID, messageID: messageID)
                )
            }
        }

        agentWorkspace.onReorderQueuedMessage = { [weak coordinator] threadID, messageID, toIndex in
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .reorderQueuedMessage(threadID: threadID, messageID: messageID, toIndex: toIndex)
                )
            }
        }

        agentWorkspace.onRefreshProviders = { [weak self] in
            Task { [weak self] in
                await self?.refreshProvidersAndModels(forceRefresh: true)
            }
        }

        agentWorkspace.onCheckProviderUpdates = { [weak self] in
            Task { [weak self] in
                await self?.checkProviderCLIUpdates(forceRefresh: true, showSummaryToast: true)
            }
        }

        agentWorkspace.onUpdateProviderCLI = { [weak self] config, targetVersion in
            Task { [weak self] in
                await self?.updateProviderCLI(config: config, targetVersion: targetVersion, showToastOnFinish: true)
            }
        }

        agentWorkspace.onUpdateAllProviderCLIs = { [weak self] in
            Task { [weak self] in
                await self?.updateAllOutdatedProviderCLIs()
            }
        }

        agentWorkspace.onResetProviderSessions = { [weak self, weak coordinator] providerKind, instanceID in
            guard let coordinator else { return }
            Task { @MainActor [weak self, weak coordinator] in
                guard let coordinator else { return }
                let count = await coordinator.orchestration.resetProviderSessions(for: providerKind, instanceID: instanceID)
                if count > 0 {
                    self?.agentWorkspace.showStandaloneToast(
                        L(
                            "Reset \(count) \(providerKind.displayName) session(s) after sign-in.",
                            "重新登录后已重置 \(count) 个 \(providerKind.displayName) 会话。"
                        ),
                        duration: 3.5
                    )
                }
            }
        }

        agentWorkspace.onRefreshProviderQuota = { [weak self] instanceID, forceRefresh in
            guard let self else { return }
            guard let inst = self.agentWorkspace.providerInstances.first(where: { $0.id == instanceID }) else { return }
            Task { [weak self] in
                await self?.refreshProviderQuota(for: inst, forceRefresh: forceRefresh)
            }
        }

        agentWorkspace.onQuotaByInstanceIDChanged = { [weak coordinator] in
            guard let router = coordinator?.rpcRouter else { return }
            Task {
                await router.notifyProviderConfigChanged()
            }
        }

        agentWorkspace.onTestProviderUsageScript = { config, script in
            var draftConfig = config
            draftConfig.usageScript = ProviderInstanceConfig.nonEmpty(script)
            let snap = await ProviderQuotaService.shared.fetchQuota(for: draftConfig, forceRefresh: true)
            await MainActor.run { [weak self] in
                self?.agentWorkspace.quotaByInstanceID[draftConfig.id] = snap
            }
            return snap
        }

        agentWorkspace.onCaptureScreenshot = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                if let shot = await MacDeviceService.shared.captureScreenshot() {
                    self.agentWorkspace.pendingAttachments.append(shot)
                    self.agentWorkspace.warnIfCodexSteeringWithImages([shot])
                } else {
                    self.showToast(L("Screen capture failed (check Screen Recording permission)", "截图失败，请检查屏幕录制权限"))
                }
            }
        }

        agentWorkspace.onShowWorkspaceToast = { [weak self] message in
            self?.showToast(message)
        }
        agentWorkspace.onShowWorkspaceToastWithAction = { [weak self] message, action, duration in
            self?.showToast(message, action: action, duration: duration)
        }

        agentWorkspace.onAttachFiles = { [weak self] in
            self?.presentAgentAttachmentPicker()
        }

        agentWorkspace.onRefreshWorkspaceFiles = { [weak self] in
            self?.refreshAgentWorkspaceFiles()
        }

        agentWorkspace.onAddProject = { [weak self] in
            self?.presentAddProject()
        }

        agentWorkspace.onToggleConnectServer = { [weak self, weak coordinator] enable in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                if enable {
                    await self?.startConnectServer(port: UInt16(self?.settings.connectPort ?? 0), coordinator: coordinator)
                } else {
                    await self?.stopConnectServer(coordinator: coordinator)
                }
            }
        }

        agentWorkspace.onStartOrUpdateSessionShare = { [weak self, weak coordinator] threadID, expiryPreset, enableRiskCheck, riskModelSelection, regenerate in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    if !self.agentWorkspace.isConnectRunning || coordinator.activeConnectPort == 0 {
                        await self.startConnectServer(port: UInt16(self.settings.connectPort), coordinator: coordinator)
                    }
                    let record = try await coordinator.sessionShareService.createOrUpdateShare(
                        threadID: threadID,
                        expiryPreset: expiryPreset,
                        enableRiskCheck: enableRiskCheck,
                        riskCheckModelSelection: riskModelSelection,
                        regenerateLink: regenerate
                    )
                    self.refreshConnectState()
                    if regenerate {
                        self.showToast(L("Share link regenerated.", "已重新生成局域网共享链接。"))
                    } else if record.expiresAt == nil {
                        self.showToast(L("LAN share active (permanent).", "局域网共享已开启（永久有效）。"))
                    } else {
                        self.showToast(L("LAN share updated.", "局域网共享设置已生效。"))
                    }
                } catch {
                    self.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onStopSessionShare = { [weak self, weak coordinator] threadID in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                await coordinator.sessionShareService.stopShare(threadID: threadID)
                self?.showToast(L("Stopped LAN session sharing.", "已停止该会话的局域网共享。"))
            }
        }

        agentWorkspace.onApproveGuestMessage = { [weak self, weak coordinator] messageID in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    _ = try await coordinator.sessionShareService.approveGuestMessage(messageID: messageID)
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onDismissGuestMessage = { [weak self, weak coordinator] messageID in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    _ = try await coordinator.sessionShareService.dismissGuestMessage(messageID: messageID)
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onGeneratePairingQR = { [weak self] in
            self?.refreshConnectPairingQR()
        }

        agentWorkspace.onApproveDevice = { [weak self, weak coordinator] id, approve in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                if approve {
                    _ = await coordinator.authService.approveConnectDevice(pairingLinkId: id)
                } else {
                    _ = await coordinator.authService.revokeConnectDevice(proofKeyThumbprint: id)
                }
                self?.agentWorkspace.pairedDevices = await coordinator.authService.listConnectedDevices()
            }
        }

        agentWorkspace.onRevokeDevice = { [weak self, weak coordinator] id in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                _ = await coordinator.authService.revokeConnectDevice(proofKeyThumbprint: id)
                self?.agentWorkspace.pairedDevices = await coordinator.authService.listConnectedDevices()
            }
        }

        agentWorkspace.onUpdateRelayConfig = { [weak self, weak coordinator] config in
            guard let self, let coordinator else { return }
            self.settings.relayConfiguration = config
            self.settings.save()
            Task { [weak self] in
                await coordinator.relayService.updateRelayConfiguration(config)
                if config.isEnabled && config.useCloudflared && coordinator.activeConnectPort > 0 {
                    do {
                        _ = try await coordinator.relayService.startCloudflaredTunnel(localPort: coordinator.activeConnectPort)
                        self?.refreshConnectState()
                        self?.showToast(L("Relay configuration saved", "Relay 配置已保存"))
                    } catch {
                        self?.refreshConnectState()
                        self?.showToast(L("cloudflared failed: \(error)", "cloudflared 启动失败：\(error)"))
                    }
                } else {
                    await coordinator.relayService.stopCloudflaredTunnel()
                    self?.refreshConnectState()
                    self?.showToast(L("Relay configuration saved", "Relay 配置已保存"))
                }
            }
        }

        agentWorkspace.onSaveDirectNotifyConfig = { [weak self, weak coordinator] config in
            guard let self, let coordinator else { return }
            var current = self.settings.directNotifyConfigs
            if let idx = current.firstIndex(where: { $0.channel == config.channel }) {
                current[idx] = config
            } else {
                current.append(config)
            }
            self.settings.directNotifyConfigs = current
            self.settings.save()
            self.agentWorkspace.directNotifyConfigs = current
            Task {
                await coordinator.relayService.updateDirectNotifyConfigs(current)
            }
        }

        agentWorkspace.onUpdateNotificationRoutingConfig = { [weak self] config in
            guard let self else { return }
            self.settings.notificationRoutingConfig = config
            self.settings.save()
            self.agentWorkspace.notificationRoutingConfig = self.settings.notificationRoutingConfig
        }

        agentWorkspace.onTestDirectNotify = { [weak self, weak coordinator] config in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    let targetThreadID = self?.agentWorkspace.selectedThreadID
                    let testDeepLink = targetThreadID.map {
                        CloudRelayAndNotifyService.buildDirectNotifyDeepLink(
                            environmentID: coordinator.authService.environmentID,
                            threadID: $0.uuidString.lowercased()
                        )
                    }
                    let req = try CloudRelayAndNotifyService.buildDirectNotifyRequest(
                        config: config,
                        event: DirectNotifyEvent(
                            kind: .completed,
                            title: "DiffCode Test Notification",
                            preview: "Test push from DiffCode Agent Workspace.",
                            threadID: targetThreadID,
                            deepLink: testDeepLink
                        )
                    )
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        self?.showToast("Test failed: HTTP \(http.statusCode)")
                    } else {
                        self?.showToast(L("Test notification sent", "测试通知已发送"))
                    }
                } catch {
                    self?.showToast(error.localizedDescription)
                }
                await coordinator.relayService.updateDirectNotifyConfigs(self?.settings.directNotifyConfigs ?? [])
            }
        }

        agentWorkspace.onStartTask = { [weak self] task in
            Task { [weak self] in
                _ = await SchedulerService.shared.runNow(id: task.id)
                self?.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
            }
        }

        agentWorkspace.onSaveScheduledTask = { [weak self] task in
            Task { [weak self] in
                _ = await SchedulerService.shared.upsert(task)
                self?.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
            }
        }

        agentWorkspace.onToggleScheduledTask = { [weak self] id, enabled in
            Task { [weak self] in
                _ = await SchedulerService.shared.toggle(id: id, isEnabled: enabled)
                self?.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
            }
        }

        agentWorkspace.onDeleteScheduledTask = { [weak self] id in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let currentTasks = await SchedulerService.shared.listTasks()
                let targetTask = currentTasks.first(where: { $0.id == id })
                    ?? self.agentWorkspace.scheduledTasks.first(where: { $0.id == id })
                let deletedTaskTargetThreadID = targetTask?.targetThreadID

                var historicalThreadIDs: [UUID] = []
                if let coordinator = self.agentServices {
                    let entries = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
                    historicalThreadIDs = entries
                        .filter { entry in
                            (entry.scheduledTaskID == id || entry.id == deletedTaskTargetThreadID) && !entry.isPinned
                        }
                        .map(\.id)
                }
                guard !historicalThreadIDs.isEmpty else {
                    _ = await SchedulerService.shared.delete(id: id)
                    self.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
                    return
                }
                let taskName = targetTask?.name ?? L("Scheduled Task", "定时任务")
                var request = DialogRequest(
                    style: .destructive,
                    symbol: "calendar.badge.minus",
                    title: L("Delete scheduled task “\(taskName)”?", "删除定时任务“\(taskName)”？"),
                    message: L(
                        "The schedule will stop running. You can choose whether to keep or remove its past run threads.",
                        "删除后该定时任务将停止运行。你可以选择保留或一并清理它之前产生的历史会话。"
                    ),
                    confirmTitle: L("Delete Task", "删除任务")
                )
                request.option = DialogRequest.Option(
                    title: L(
                        "Also delete \(historicalThreadIDs.count) historical thread(s) from this task (pinned threads are kept)",
                        "同时删除该任务产生的 \(historicalThreadIDs.count) 条历史会话（已置顶会话会保留）"
                    ),
                    isOn: false
                )
                request.onAnswer = { [weak self] answer in
                    guard let self else { return }
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        _ = await SchedulerService.shared.delete(id: id)
                        self.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
                        if answer.option, let coordinator = self.agentServices {
                            let latestEntries = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
                            let deletableThreadIDs = latestEntries
                                .filter { entry in
                                    (entry.scheduledTaskID == id || entry.id == deletedTaskTargetThreadID) && !entry.isPinned
                                }
                                .map(\.id)
                            for threadID in deletableThreadIDs {
                                _ = try? await coordinator.orchestration.execute(.deleteThread(threadID: threadID))
                            }
                            self.syncAgentWorkspaceContext()
                        }
                    }
                }
                self.ask(request)
            }
        }

        agentWorkspace.onToggleSkillEnabled = { [weak self] skillID, enabled in
            guard let self else { return }
            var disabled = Set(self.settings.disabledSkillIDs)
            if enabled {
                disabled.remove(skillID)
            } else {
                disabled.insert(skillID)
            }
            self.settings.disabledSkillIDs = Array(disabled).sorted()
            self.settings.save()
            for idx in self.agentWorkspace.discoveredSkills.indices where self.agentWorkspace.discoveredSkills[idx].id == skillID {
                self.agentWorkspace.discoveredSkills[idx].isEnabled = enabled
            }
        }

        agentWorkspace.onReloadSkills = { [weak self] in
            Task { [weak self] in
                await self?.reloadSkillsIntoViewModel()
            }
        }

        agentWorkspace.onSaveExtractedSkill = { [weak self, weak coordinator] threadID, turnID in
            guard let self, let coordinator else { return }
            self.saveSuggestedExtractedSkill(threadID: threadID, turnID: turnID, coordinator: coordinator)
        }

        agentWorkspace.onDismissExtractedSkill = { [weak self, weak coordinator] threadID, turnID in
            guard let self, let coordinator else { return }
            self.dismissSuggestedExtractedSkill(threadID: threadID, turnID: turnID, coordinator: coordinator)
        }

        agentWorkspace.onRevealExtractedSkillInFinder = { [weak self] filePath in
            guard let self else { return }
            let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let fm = FileManager.default
            if fm.fileExists(atPath: trimmed) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: trimmed)])
            } else {
                let parent = URL(fileURLWithPath: trimmed).deletingLastPathComponent().path
                if fm.fileExists(atPath: parent) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: parent, isDirectory: true))
                } else {
                    self.agentWorkspace.onShowWorkspaceToast?(L(
                        "Skill file does not exist on disk yet.",
                        "该技能文件尚未保存到磁盘。"
                    ))
                }
            }
        }

        agentWorkspace.onRefreshTCCPermissions = { [weak self] in
            Task { [weak self] in
                self?.agentWorkspace.tccPermissions = await MacDeviceService.shared.probeTCCPermissions()
            }
        }

        agentWorkspace.onOpenTCCSettings = { [weak self] id in
            let pane: MacDeviceService.PrivacyPane = switch id {
            case "screenRecording": .screenRecording
            case "accessibility": .accessibility
            case "notifications": .notifications
            case "localNetwork": .localNetwork
            default: .notifications
            }
            Task { [weak self] in
                let updated = await MacDeviceService.shared.requestAccessAndOpenSettingsIfNeeded(for: pane)
                self?.agentWorkspace.tccPermissions = updated
                try? await Task.sleep(for: .seconds(1.5))
                self?.agentWorkspace.tccPermissions = await MacDeviceService.shared.probeTCCPermissions()
            }
        }
    }

    // MARK: - Thread & Messaging Execution

    @discardableResult
    private func createAgentThread(
        origin: AgentThreadOrigin,
        id: UUID? = nil,
        title: String? = nil,
        project: Project? = nil,
        allowUnboundProject: Bool = false,
        repoRootPathOverride: String? = nil,
        worktreePathOverride: String? = nil,
        modelSelectionOverride: ModelSelection? = nil,
        runtimeModeOverride: RuntimeMode? = nil,
        interactionModeOverride: InteractionMode? = nil,
        cliControlModeOverride: CLIControlMode? = nil,
        autoReviewOnFinishOverride: Bool? = nil,
        autoReviewPromptPresetIDOverride: UUID? = nil,
        personaIDOverride: String? = nil
    ) async -> AgentThreadRecord? {
        guard let coordinator = agentServices else { return nil }
        syncAgentWorkspaceContext()
        let boundProject = allowUnboundProject ? project : (project ?? currentProject)
        let resolvedWorktree = worktreePathOverride
            ?? boundProject?.url.path
            ?? (allowUnboundProject ? nil : agentWorkspace.activeWorktreePath)
        let resolvedRepoRoot = repoRootPathOverride ?? {
            if let boundProject {
                if let parentID = boundProject.worktreeOf,
                   let mainProject = projects.first(where: { $0.id == parentID }) {
                    return mainProject.url.path
                }
                return boundProject.url.path
            }
            return allowUnboundProject ? nil : agentWorkspace.activeRepoRootPath
        }()
        if boundProject == nil,
           let resolvedWorktree,
           Self.isScratchWorkspacePath(resolvedWorktree),
           !FileManager.default.fileExists(atPath: resolvedWorktree) {
            try? FileManager.default.createDirectory(atPath: resolvedWorktree, withIntermediateDirectories: true)
        }
        let selection = modelSelectionOverride ?? agentWorkspace.selectedModelSelection
        let resolvedRuntimeMode = runtimeModeOverride ?? settings.runtimeMode(for: selection.provider)
        let resolvedInteractionMode = interactionModeOverride ?? agentWorkspace.selectedInteractionMode
        agentWorkspace.selectedRuntimeMode = resolvedRuntimeMode
        let initialProjectID = selectedProjectID
        let initialSelectedThreadID = agentWorkspace.selectedThreadID
        let initialActiveDraftID = agentWorkspace.activeDraftID
        guard var record = try? await coordinator.orchestration.execute(.createThread(
            id: id,
            title: title,
            origin: origin,
            projectID: boundProject?.id,
            repoRootPath: resolvedRepoRoot,
            worktreePath: resolvedWorktree,
            modelSelection: selection,
            runtimeMode: resolvedRuntimeMode,
            interactionMode: resolvedInteractionMode
        )) else {
            return nil
        }
        let defaultPersona = personaIDOverride ?? agentWorkspace.selectedPersonaID ?? settings.defaultAgentPersonaID
        if let defaultPersona, !defaultPersona.isEmpty, record.personaID != defaultPersona {
            if let updated = try? await coordinator.orchestration.execute(
                .setThreadPersona(threadID: record.id, personaID: defaultPersona)
            ) {
                record = updated
            }
        }
        let supportsAutoReview = record.supportsAutoReviewOnFinish
        let resolvedAutoReviewOnFinish = supportsAutoReview
            ? (autoReviewOnFinishOverride ?? agentWorkspace.selectedAutoReviewOnFinish)
            : false
        let resolvedAutoReviewPresetID = supportsAutoReview
            ? (autoReviewPromptPresetIDOverride ?? agentWorkspace.selectedAutoReviewPromptPresetID)
            : nil
        let rawCLIControlMode = cliControlModeOverride ?? agentWorkspace.selectedCLIControlMode
        let resolvedCLIControlMode: CLIControlMode = resolvedAutoReviewOnFinish ? .enabled : rawCLIControlMode
        if resolvedCLIControlMode != .off, record.cliControlMode != resolvedCLIControlMode {
            if let updated = try? await coordinator.orchestration.execute(
                .setCLIControlMode(threadID: record.id, mode: resolvedCLIControlMode)
            ) {
                record = updated
            }
        }
        if supportsAutoReview && (resolvedAutoReviewOnFinish || resolvedAutoReviewPresetID != nil) {
            if let updated = try? await coordinator.orchestration.execute(
                .setAutoReviewConfig(
                    threadID: record.id,
                    enabled: resolvedAutoReviewOnFinish,
                    promptPresetID: resolvedAutoReviewPresetID
                )
            ) {
                record = updated
            }
        }
        upsertThreadInViewModel(record)
        let stillOnTargetPlaceholder = (agentWorkspace.selectedThreadID == record.id && agentWorkspace.activeDraftID == nil)
        let stillOnInitiatingContext = (
            selectedProjectID == initialProjectID
                && agentWorkspace.selectedThreadID == initialSelectedThreadID
                && agentWorkspace.activeDraftID == initialActiveDraftID
        )
        if !record.origin.isChildThread && (stillOnTargetPlaceholder || stillOnInitiatingContext) {
            if agentWorkspace.activeDraftID == initialActiveDraftID {
                agentWorkspace.activeDraftID = nil
            }
            if agentWorkspace.pendingDraft?.id == initialActiveDraftID || agentWorkspace.pendingDraft?.id == record.id {
                agentWorkspace.pendingDraft = nil
            }
            agentWorkspace.selectedThreadID = record.id
            agentWorkspace.flushDraftPersistence()
        }
        refreshAgentWorkspaceFiles()
        return record
    }

    /// Inserts an immediate optimistic turn/thread on MainActor so user bubbles animate out in 0ms without awaiting I/O or git checkpoints.
    private func applyOptimisticOutgoingMessage(
        threadID: UUID,
        turnID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        draftContext: AgentDraftThread? = nil,
        sideChatDraft: PendingSideChatDraft? = nil
    ) {
        let extracted = AgentPromptContextEnvelope.extract(from: text)
        let displayText = extracted.userMessage
        let now = Date()
        let attachmentNames = attachments.map(\.name)
        let inputPrefix = ThreadTitleService.inputPrefixFallbackTitle(
            from: displayText,
            attachmentNames: attachmentNames
        )

        let isSideChatTarget: Bool = {
            if sideChatDraft != nil || agentWorkspace.activeSideChatThreadID == threadID {
                return true
            }
            return agentWorkspace.threads.first(where: { $0.id == threadID })?.origin == .sideChat
        }()

        if let existingIdx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
            let existing = agentWorkspace.threads[existingIdx]
            let optimisticModelSelection = agentServices?.pendingModelSelectionByThreadID[threadID]?.selection
                ?? existing.modelSelection
            if existing.isRunning {
                if mode == .queueAfterActive {
                    let queued = QueuedThreadMessage(
                        text: text,
                        attachments: attachments,
                        interactionMode: existing.interactionMode,
                        modelSelection: optimisticModelSelection
                    )
                    agentWorkspace.threads[existingIdx].queuedMessages.append(queued)
                    agentWorkspace.threads[existingIdx].updatedAt = now
                } else if mode == .steerActive {
                    let activeTurnIdx = agentWorkspace.threads[existingIdx].turns.lastIndex(where: { $0.status.isActive })
                        ?? agentWorkspace.threads[existingIdx].turns.indices.last
                    if let activeTurnIdx {
                        let targetTurnID = agentWorkspace.threads[existingIdx].turns[activeTurnIdx].id
                        let alreadyHasSteer = agentWorkspace.threads[existingIdx].turns[activeTurnIdx].items.contains {
                            $0.id == turnID
                        }
                        if !alreadyHasSteer {
                            agentWorkspace.threads[existingIdx].turns[activeTurnIdx].finalizeOpenThinking(durationSeconds: nil)
                            let steerItem = AgentTurnItem(
                                id: turnID,
                                createdAt: now,
                                kind: .userSteerMessage(
                                    text: displayText,
                                    fullPrompt: extracted.fullPrompt,
                                    attachments: attachments,
                                    timestamp: now
                                )
                            )
                            agentWorkspace.threads[existingIdx].turns[activeTurnIdx].items.append(steerItem)
                            agentWorkspace.threads[existingIdx].updatedAt = now
                            var pendingList = agentServices?.pendingOptimisticSteerItemsByThreadID[threadID] ?? []
                            if !pendingList.contains(where: { $0.item.id == turnID }) {
                                pendingList.append((turnID: targetTurnID, item: steerItem))
                                agentServices?.pendingOptimisticSteerItemsByThreadID[threadID] = pendingList
                            }
                        }
                    }
                    agentWorkspace.markRecentSentTurn(turnID)
                    if isSideChatTarget {
                        agentWorkspace.sideChatScrollToBottomOnSendToken += 1
                    } else {
                        agentWorkspace.scrollToBottomOnSendToken += 1
                    }
                }
                if mode != .restartActive {
                    return
                }
            }

            if AgentThreadRecord.isPlaceholderTitle(existing.title), let inputPrefix {
                agentWorkspace.threads[existingIdx].title = inputPrefix
                agentWorkspace.threads[existingIdx].titleNeedsRefinement = settings.autoGenerateThreadTitles
            }

            let optimisticSessionState = existing.resolveOptimisticTurnSessionState(for: optimisticModelSelection)
            let optimisticTurn = AgentTurnRecord(
                id: turnID,
                userMessage: displayText,
                fullPrompt: extracted.fullPrompt,
                attachments: attachments,
                interactionMode: existing.interactionMode,
                runtimeMode: existing.runtimeMode,
                modelSelection: optimisticModelSelection,
                providerSessionID: optimisticSessionState.providerSessionID,
                handover: optimisticSessionState.handover,
                status: .running,
                startedAt: now
            )
            agentServices?.pendingOptimisticTurnsByThreadID[threadID] = optimisticTurn
            agentWorkspace.clearTimelineScrollMemory(for: threadID)
            agentWorkspace.threads[existingIdx].turns.append(optimisticTurn)
            agentWorkspace.threads[existingIdx].isRunning = true
            agentWorkspace.threads[existingIdx].latestTurnStatus = .running
            agentWorkspace.threads[existingIdx].settledOverride = .active
            agentWorkspace.threads[existingIdx].unsettledAt = now
            agentWorkspace.threads[existingIdx].updatedAt = now
        } else if let sideChatDraft {
            let parent = agentWorkspace.threads.first(where: { $0.id == sideChatDraft.parentThreadID })
            let compactQuote = sideChatDraft.quote
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let titleSuffix = compactQuote.isEmpty ? "" : ": \(String(compactQuote.prefix(36)))"
            let selection = parent?.modelSelection ?? agentWorkspace.selectedModelSelection
            let rememberedRuntimeMode = parent?.runtimeMode ?? settings.runtimeMode(for: selection.provider)
            let personaID = sideChatDraft.personaID ?? parent?.personaID
            let optimisticTurn = AgentTurnRecord(
                id: turnID,
                userMessage: displayText,
                fullPrompt: extracted.fullPrompt,
                attachments: attachments,
                interactionMode: .default,
                runtimeMode: rememberedRuntimeMode,
                modelSelection: selection,
                status: .running,
                startedAt: now
            )
            let placeholderThread = AgentThreadRecord(
                id: threadID,
                title: "Side Chat\(titleSuffix)",
                origin: .sideChat,
                projectID: parent?.projectID,
                repoRootPath: parent?.repoRootPath,
                worktreePath: parent?.worktreePath,
                providerSessionID: nil,
                providerInstanceID: parent?.providerInstanceID ?? selection.instanceID,
                modelSelection: selection,
                runtimeMode: rememberedRuntimeMode,
                interactionMode: .default,
                turns: [optimisticTurn],
                isRunning: true,
                latestTurnStatus: .running,
                createdAt: now,
                updatedAt: now,
                parentThreadID: sideChatDraft.parentThreadID,
                sideChatSourceQuote: sideChatDraft.quote,
                personaID: personaID
            )
            agentServices?.pendingOptimisticTurnsByThreadID[threadID] = optimisticTurn
            agentWorkspace.threads.append(placeholderThread)
            agentWorkspace.activeSideChatThreadID = threadID
        } else {
            let isExplicitDraft = draftContext != nil
            let boundProject = isExplicitDraft
                ? draftContext?.projectID.flatMap { self.project($0) }
                : currentProject
            let fallbackTitle = inputPrefix ?? "New Thread"
            let resolvedRepoRoot: String? = if isExplicitDraft {
                draftContext?.repoRootPath ?? boundProject.map { proj in
                    proj.worktreeOf.flatMap { self.project($0)?.url.path } ?? proj.url.path
                }
            } else {
                boundProject.map { proj in
                    proj.worktreeOf.flatMap { self.project($0)?.url.path } ?? proj.url.path
                } ?? agentWorkspace.activeRepoRootPath
            }
            let resolvedWorktreePath: String? = if isExplicitDraft {
                draftContext?.worktreePath ?? boundProject?.url.path
            } else {
                boundProject?.url.path ?? agentWorkspace.activeWorktreePath
            }
            let selection = draftContext?.modelSelection ?? agentWorkspace.selectedModelSelection
            let rememberedRuntimeMode = draftContext?.runtimeMode ?? settings.runtimeMode(for: selection.provider)
            let interactionMode = draftContext?.interactionMode ?? agentWorkspace.selectedInteractionMode
            let autoReviewOnFinish = draftContext?.autoReviewOnFinish ?? agentWorkspace.selectedAutoReviewOnFinish
            let autoReviewPromptPresetID = draftContext?.autoReviewPromptPresetID ?? agentWorkspace.selectedAutoReviewPromptPresetID
            let rawCLIMode = draftContext?.cliControlMode ?? agentWorkspace.selectedCLIControlMode
            let cliControlMode: CLIControlMode = autoReviewOnFinish ? .enabled : rawCLIMode
            let personaID = draftContext?.personaID ?? agentWorkspace.selectedPersonaID ?? settings.defaultAgentPersonaID
            agentWorkspace.selectedRuntimeMode = rememberedRuntimeMode
            let optimisticTurn = AgentTurnRecord(
                id: turnID,
                userMessage: displayText,
                fullPrompt: extracted.fullPrompt,
                attachments: attachments,
                interactionMode: interactionMode,
                runtimeMode: rememberedRuntimeMode,
                cliControlMode: cliControlMode,
                modelSelection: selection,
                status: .running,
                startedAt: now
            )
            let placeholderThread = AgentThreadRecord(
                id: threadID,
                title: fallbackTitle,
                origin: .chat,
                projectID: boundProject?.id ?? draftContext?.projectID,
                repoRootPath: resolvedRepoRoot,
                worktreePath: resolvedWorktreePath,
                modelSelection: selection,
                runtimeMode: rememberedRuntimeMode,
                interactionMode: interactionMode,
                cliControlMode: cliControlMode,
                autoReviewOnFinish: autoReviewOnFinish,
                autoReviewPromptPresetID: autoReviewPromptPresetID,
                turns: [optimisticTurn],
                isRunning: true,
                latestTurnStatus: .running,
                unsettledAt: now,
                personaID: personaID,
                titleNeedsRefinement: settings.autoGenerateThreadTitles
            )
            agentServices?.pendingOptimisticTurnsByThreadID[threadID] = optimisticTurn
            agentWorkspace.threads.append(placeholderThread)
            agentWorkspace.activeDraftID = nil
            agentWorkspace.pendingDraft = nil
            agentWorkspace.selectedThreadID = threadID
        }

        agentWorkspace.markRecentSentTurn(turnID)
        if isSideChatTarget {
            agentWorkspace.sideChatScrollToBottomOnSendToken += 1
        } else {
            agentWorkspace.scrollToBottomOnSendToken += 1
        }
    }

    private func removeOptimisticTurnIfFailed(threadID: UUID, turnID: UUID, coordinator: AgentServicesCoordinator) {
        coordinator.pendingOptimisticTurnsByThreadID.removeValue(forKey: threadID)
        if var pendingSteers = coordinator.pendingOptimisticSteerItemsByThreadID[threadID] {
            pendingSteers.removeAll { $0.item.id == turnID }
            if pendingSteers.isEmpty {
                coordinator.pendingOptimisticSteerItemsByThreadID.removeValue(forKey: threadID)
            } else {
                coordinator.pendingOptimisticSteerItemsByThreadID[threadID] = pendingSteers
            }
        }
        guard let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) else { return }
        if agentWorkspace.threads[idx].turns.contains(where: { $0.id == turnID }) {
            agentWorkspace.threads[idx].turns.removeAll { $0.id == turnID }
            let lastTurn = agentWorkspace.threads[idx].turns.last
            agentWorkspace.threads[idx].isRunning = lastTurn?.status.isActive ?? false
            agentWorkspace.threads[idx].latestTurnStatus = lastTurn?.status
        }
        for turnIdx in agentWorkspace.threads[idx].turns.indices {
            agentWorkspace.threads[idx].turns[turnIdx].items.removeAll { item in
                if case .userSteerMessage = item.kind {
                    return item.id == turnID
                }
                return false
            }
        }
    }

    func sendAgentMessage(
        threadID: UUID,
        turnID: UUID = UUID(),
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode,
        draftContext: AgentDraftThread? = nil,
        sideChatDraft: PendingSideChatDraft? = nil
    ) async {
        guard let coordinator = agentServices else { return }
        while let pendingModelSelection = coordinator.pendingModelSelectionByThreadID[threadID] {
            await pendingModelSelection.task.value
            if coordinator.pendingModelSelectionByThreadID[threadID]?.token == pendingModelSelection.token {
                coordinator.pendingModelSelectionByThreadID.removeValue(forKey: threadID)
            }
        }
        let attachmentNames = attachments.map(\.name)
        let inputPrefix = ThreadTitleService.inputPrefixFallbackTitle(
            from: text,
            attachmentNames: attachmentNames
        )

        var thread = await coordinator.orchestration.thread(id: threadID)
        if thread == nil {
            if let sideChatDraft {
                thread = try? await coordinator.orchestration.createSideChatThread(
                    id: threadID,
                    parentThreadID: sideChatDraft.parentThreadID,
                    quote: sideChatDraft.quote,
                    personaID: sideChatDraft.personaID
                )
            } else {
                let initialTitle = inputPrefix ?? "New Thread"
                let draftProject = draftContext?.projectID.flatMap { self.project($0) }
                    ?? draftContext?.worktreePath.flatMap { self.matchingOpenProject(forPath: $0) }
                if draftContext?.createNewWorktree == true {
                    if let provisioned = await provisionRandomWorktree(
                        from: draftProject ?? currentProject,
                        fallbackRepoPath: draftContext?.repoRootPath,
                        fallbackSourcePath: draftContext?.worktreePath,
                        baseRef: draftContext?.baseBranch,
                        transitioningThreadID: threadID,
                        selectInMainWindow: settings.agentLayoutMode != .detachedWindow
                    ) {
                        thread = await createAgentThread(
                            origin: .chat,
                            id: threadID,
                            title: initialTitle,
                            project: provisioned.project ?? draftProject,
                            repoRootPathOverride: provisioned.repoRootPath,
                            worktreePathOverride: provisioned.worktreePath,
                            modelSelectionOverride: draftContext?.modelSelection,
                            runtimeModeOverride: draftContext?.runtimeMode,
                            interactionModeOverride: draftContext?.interactionMode,
                            cliControlModeOverride: draftContext?.cliControlMode,
                            autoReviewOnFinishOverride: draftContext?.autoReviewOnFinish,
                            autoReviewPromptPresetIDOverride: draftContext?.autoReviewPromptPresetID,
                            personaIDOverride: draftContext?.personaID
                        )
                    }
                } else {
                    thread = await createAgentThread(
                        origin: .chat,
                        id: threadID,
                        title: initialTitle,
                        project: draftProject,
                        allowUnboundProject: draftContext != nil,
                        repoRootPathOverride: draftContext?.repoRootPath,
                        worktreePathOverride: draftContext?.worktreePath,
                        modelSelectionOverride: draftContext?.modelSelection,
                        runtimeModeOverride: draftContext?.runtimeMode,
                        interactionModeOverride: draftContext?.interactionMode,
                        cliControlModeOverride: draftContext?.cliControlMode,
                        autoReviewOnFinishOverride: draftContext?.autoReviewOnFinish,
                        autoReviewPromptPresetIDOverride: draftContext?.autoReviewPromptPresetID,
                        personaIDOverride: draftContext?.personaID
                    )
                }
                if let created = thread, settings.autoGenerateThreadTitles {
                    if let persistedRefinement = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                        id: created.id,
                        title: created.title,
                        isManual: false,
                        needsRefinement: true
                    ) {
                        upsertThreadInViewModel(persistedRefinement)
                        thread = persistedRefinement
                    }
                }
            }
        }
        guard var activeThread = thread else {
            removeOptimisticTurnIfFailed(threadID: threadID, turnID: turnID, coordinator: coordinator)
            if sideChatDraft != nil {
                agentWorkspace.threads.removeAll { $0.id == threadID && !$0.hasPersistedTurns && $0.turns.isEmpty }
                if agentWorkspace.activeSideChatThreadID == threadID {
                    agentWorkspace.closeSideChat()
                }
            } else {
                // Remove any stranded empty optimistic placeholder thread and restore the user's draft so input is never lost.
                let wasViewingFailedPlaceholder = (agentWorkspace.selectedThreadID == threadID && agentWorkspace.activeDraftID == nil)
                agentWorkspace.threads.removeAll { $0.id == threadID && !$0.hasPersistedTurns && $0.turns.isEmpty }
                let recoveredText = AgentPromptContextEnvelope.extract(from: text).userMessage
                if var restoredDraft = draftContext {
                    restoredDraft.draftText = recoveredText
                    restoredDraft.pendingAttachments = attachments
                    restoredDraft.updatedAt = Date()
                    agentWorkspace.draftThreads.removeAll { $0.id == restoredDraft.id }
                    agentWorkspace.draftThreads.insert(restoredDraft, at: 0)
                    if wasViewingFailedPlaceholder {
                        agentWorkspace.selectedThreadID = nil
                        agentWorkspace.pendingDraft = nil
                        agentWorkspace.activeDraftID = restoredDraft.id
                        agentWorkspace.draftText = recoveredText
                        agentWorkspace.pendingAttachments = attachments
                        agentWorkspace.composerFocusToken += 1
                    }
                    agentWorkspace.flushDraftPersistence()
                } else if wasViewingFailedPlaceholder {
                    agentWorkspace.selectedThreadID = nil
                    if !recoveredText.isEmpty || !attachments.isEmpty {
                        agentWorkspace.draftText = recoveredText
                        agentWorkspace.pendingAttachments = attachments
                        agentWorkspace.composerFocusToken += 1
                    }
                }
            }
            return
        }

        if agentWorkspace.threads.first(where: { $0.id == activeThread.id })?.isBodyHydrated != true {
            upsertThreadInViewModel(activeThread)
        }

        let isFirstTurn = activeThread.turns.isEmpty
        if !activeThread.origin.isChildThread,
           isFirstTurn && AgentThreadRecord.isPlaceholderTitle(activeThread.title), let inputPrefix {
            if let prefixed = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                id: activeThread.id,
                title: inputPrefix,
                isManual: false,
                needsRefinement: settings.autoGenerateThreadTitles
            ) {
                activeThread = prefixed
                upsertThreadInViewModel(prefixed)
            }
        }

        var worktreePrep: (thread: AgentThreadRecord, titleGeneratedByAI: Bool) = (activeThread, false)
        if !activeThread.origin.isChildThread {
            worktreePrep = await prepareTitleAndWorktreeForFirstTurnIfNeeded(
                thread: activeThread,
                userMessage: text,
                attachmentNames: attachmentNames,
                coordinator: coordinator
            )
            activeThread = worktreePrep.thread
        }

        let needsAsyncTitle = settings.autoGenerateThreadTitles
            && !activeThread.origin.isChildThread
            && !activeThread.hasCustomTitle
            && !worktreePrep.titleGeneratedByAI
            && (isFirstTurn || activeThread.titleNeedsRefinement || AgentThreadRecord.isPlaceholderTitle(activeThread.title))

        let enrichedPrompt = await injectSkillContextIfNeeded(
            prompt: text,
            thread: activeThread,
            coordinator: coordinator
        )

        do {
            let dispatchedThread = try await coordinator.orchestration.dispatchMessage(
                threadID: activeThread.id,
                text: enrichedPrompt,
                attachments: attachments,
                mode: mode,
                turnID: turnID
            )
            coordinator.pendingOptimisticTurnsByThreadID.removeValue(forKey: activeThread.id)
            if var pendingSteers = coordinator.pendingOptimisticSteerItemsByThreadID[activeThread.id] {
                pendingSteers.removeAll { $0.item.id == turnID }
                if pendingSteers.isEmpty {
                    coordinator.pendingOptimisticSteerItemsByThreadID.removeValue(forKey: activeThread.id)
                } else {
                    coordinator.pendingOptimisticSteerItemsByThreadID[activeThread.id] = pendingSteers
                }
            }
            upsertThreadInViewModel(dispatchedThread)
            if needsAsyncTitle {
                scheduleThreadTitleGeneration(
                    threadID: activeThread.id,
                    userMessage: text,
                    assistantPreview: nil,
                    previousTitle: nil,
                    attachmentNames: attachmentNames,
                    forceEvenIfCustom: false,
                    coordinator: coordinator
                )
            }
        } catch {
            removeOptimisticTurnIfFailed(threadID: activeThread.id, turnID: turnID, coordinator: coordinator)
            showToast(error.localizedDescription)
        }
    }

    private func scheduleThreadTitleGeneration(
        threadID: UUID,
        userMessage: String,
        assistantPreview: String?,
        previousTitle: String?,
        attachmentNames: [String] = [],
        forceEvenIfCustom: Bool,
        coordinator: AgentServicesCoordinator
    ) {
        coordinator.titleGenerationTaskByThread[threadID]?.cancel()
        let nextEpoch = (coordinator.titleGenerationEpochByThread[threadID] ?? 0) + 1
        coordinator.titleGenerationEpochByThread[threadID] = nextEpoch
        let task = Task { [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            defer {
                if coordinator.titleGenerationEpochByThread[threadID] == nextEpoch {
                    coordinator.titleGenerationTaskByThread.removeValue(forKey: threadID)
                }
            }
            await self.generateAndApplyThreadTitle(
                threadID: threadID,
                userMessage: userMessage,
                assistantPreview: assistantPreview,
                previousTitle: previousTitle,
                attachmentNames: attachmentNames,
                forceEvenIfCustom: forceEvenIfCustom,
                expectedEpoch: nextEpoch,
                coordinator: coordinator
            )
        }
        coordinator.titleGenerationTaskByThread[threadID] = task
    }

    private func scheduleSubagentTitleGenerationIfNeeded(
        for subagentThread: AgentThreadRecord,
        coordinator: AgentServicesCoordinator
    ) {
        let meta = subagentThread.subagentMetadata
        let promptSource = [meta?.role, meta?.prompt ?? subagentThread.turns.first?.userMessage]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !promptSource.isEmpty else { return }
        let outputPreview = meta?.resultText
            ?? subagentThread.turns.first?.assistantMarkdown
        scheduleThreadTitleGeneration(
            threadID: subagentThread.id,
            userMessage: promptSource,
            assistantPreview: outputPreview,
            previousTitle: AgentThreadRecord.isPlaceholderTitle(subagentThread.title) ? nil : subagentThread.title,
            attachmentNames: [],
            forceEvenIfCustom: false,
            coordinator: coordinator
        )
    }

    private func generateAndApplyThreadTitle(
        threadID: UUID,
        userMessage: String,
        assistantPreview: String?,
        previousTitle: String?,
        attachmentNames: [String] = [],
        forceEvenIfCustom: Bool,
        renameWorktreeOnlyIfCustomTitle: Bool = false,
        expectedEpoch: Int,
        coordinator: AgentServicesCoordinator?
    ) async {
        guard !AppEnvironment.isAppStore,
              let coordinator,
              !Task.isCancelled,
              coordinator.titleGenerationEpochByThread[threadID] == expectedEpoch else {
            return
        }

        guard let snapshot = await coordinator.orchestration.thread(id: threadID),
              !Task.isCancelled,
              coordinator.titleGenerationEpochByThread[threadID] == expectedEpoch else { return }
        if !forceEvenIfCustom && !renameWorktreeOnlyIfCustomTitle && snapshot.hasCustomTitle {
            return
        }

        let projTitle = projectTitle(forThreadID: threadID)
        let forkTitle = snapshot.parentThreadID.flatMap { parentID in
            agentWorkspace.threads.first(where: { $0.id == parentID })?.title
        }
        let customInstructions = settings.threadTitleInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let workingDir = (snapshot.worktreePath ?? snapshot.repoRootPath).map { URL(fileURLWithPath: $0, isDirectory: true) }

        let placeholderWorktree = snapshot.origin.isChildThread ? nil : await activeAutoWorktreeInfo(for: snapshot)
        if let wt = placeholderWorktree {
            let combined = await ThreadTitleService.generateTitleAndWorktreeSlug(
                userMessage: userMessage,
                assistantPreview: assistantPreview,
                previousTitle: previousTitle,
                projectTitle: projTitle,
                forkSourceTitle: forkTitle,
                attachmentNames: attachmentNames,
                customInstructions: customInstructions.isEmpty ? nil : customInstructions,
                preferredModelSelection: settings.threadTitleModelSelection,
                threadModelSelection: snapshot.modelSelection,
                installedProviders: enabledAvailableProviderStatuses(),
                cwd: workingDir,
                timeoutSeconds: 15
            )
            guard !Task.isCancelled,
                  coordinator.titleGenerationEpochByThread[threadID] == expectedEpoch,
                  var latest = await coordinator.orchestration.thread(id: threadID) else { return }

            if settings.autoGenerateThreadTitles && (!latest.hasCustomTitle || forceEvenIfCustom) {
                if let newTitle = combined?.title {
                    if let updated = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                        id: threadID,
                        title: newTitle,
                        isManual: false,
                        needsRefinement: combined?.needsRefinement ?? false
                    ) {
                        upsertThreadInViewModel(updated)
                        latest = updated
                    }
                } else if AgentThreadRecord.isPlaceholderTitle(latest.title),
                          let inputPrefix = ThreadTitleService.inputPrefixFallbackTitle(from: userMessage, attachmentNames: attachmentNames) {
                    if let updated = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                        id: threadID,
                        title: inputPrefix,
                        isManual: false,
                        needsRefinement: true
                    ) {
                        upsertThreadInViewModel(updated)
                        latest = updated
                    }
                }
            }

            if let slug = combined?.worktreeSlug ?? ThreadTitleService.heuristicWorktreeSlugFallback(from: userMessage) {
                _ = await renamePlaceholderWorktreeAndBranch(
                    thread: latest,
                    oldBranch: wt.branch,
                    oldURL: wt.oldURL,
                    mainURL: wt.mainURL,
                    slug: slug,
                    moveDirectory: !latest.isRunning,
                    coordinator: coordinator
                )
            }
            return
        }

        guard settings.autoGenerateThreadTitles && (!snapshot.hasCustomTitle || forceEvenIfCustom) else { return }

        let generated = await ThreadTitleService.generateTitle(
            userMessage: userMessage,
            assistantPreview: assistantPreview,
            previousTitle: previousTitle,
            projectTitle: projTitle,
            forkSourceTitle: forkTitle,
            attachmentNames: attachmentNames,
            customInstructions: customInstructions.isEmpty ? nil : customInstructions,
            preferredModelSelection: settings.threadTitleModelSelection,
            threadModelSelection: snapshot.modelSelection,
            installedProviders: enabledAvailableProviderStatuses(),
            cwd: workingDir
        )

        guard !Task.isCancelled,
              coordinator.titleGenerationEpochByThread[threadID] == expectedEpoch,
              let latest = await coordinator.orchestration.thread(id: threadID) else { return }
        if !forceEvenIfCustom && latest.hasCustomTitle {
            return
        }

        if let generated {
            if let updated = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                id: threadID,
                title: generated.title,
                isManual: false,
                needsRefinement: generated.needsRefinement
            ) {
                upsertThreadInViewModel(updated)
            }
        } else if AgentThreadRecord.isPlaceholderTitle(latest.title),
                  let heuristic = ThreadTitleService.heuristicFallbackTitle(from: userMessage, projectTitle: projTitle)
                    ?? ThreadTitleService.inputPrefixFallbackTitle(from: userMessage, attachmentNames: attachmentNames) {
            if let updated = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                id: threadID,
                title: heuristic,
                isManual: false,
                needsRefinement: true
            ) {
                upsertThreadInViewModel(updated)
            }
        }
    }

    private func activeAutoWorktreeInfo(
        for thread: AgentThreadRecord
    ) async -> (branch: String, oldURL: URL, mainURL: URL)? {
        guard !AppEnvironment.isAppStore,
              !gitMissing,
              let worktreePath = thread.worktreePath,
              let repoRootPath = thread.repoRootPath else {
            return nil
        }
        let oldKey = Self.canonicalWorktreeKey(for: worktreePath)
        let repoKey = Self.canonicalWorktreeKey(for: repoRootPath)
        guard oldKey != repoKey else { return nil }

        let hasSiblingUsingWorktree = agentWorkspace.threads.contains { other in
            guard other.id != thread.id,
                  let otherPath = other.worktreePath,
                  Self.canonicalWorktreeKey(for: otherPath) == oldKey else {
                return false
            }
            return other.isRunning || other.hasPersistedTurns
        }
        guard !hasSiblingUsingWorktree else { return nil }

        let oldURL = URL(fileURLWithPath: worktreePath, isDirectory: true)
        let mainURL = URL(fileURLWithPath: repoRootPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: oldURL.path),
              let currentBranch = await Worktree.currentBranch(in: oldURL) else {
            return nil
        }
        let hasPendingRename = agentServices?.pendingWorktreeRenameThreadIDs.contains(thread.id) == true
        let hasPlaceholderFolder = oldURL.lastPathComponent.range(
            of: #"-agent-wt-[a-z0-9]{4,12}(?:-\d+)?$"#,
            options: .regularExpression
        ) != nil
        guard ThreadTitleService.isAutoGeneratedWorktreeBranch(currentBranch)
            || hasPendingRename
            || hasPlaceholderFolder else {
            return nil
        }
        return (currentBranch, oldURL, mainURL)
    }

    private func regenerateThreadTitleManually(
        threadID: UUID,
        coordinator: AgentServicesCoordinator
    ) async {
        guard let thread = await coordinator.orchestration.thread(id: threadID) else { return }
        let userContext = thread.turns.map(\.userMessage).joined(separator: "\n\n")
        let attachmentNames = thread.turns.flatMap { $0.attachments.map(\.name) }
        guard !userContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachmentNames.isEmpty else {
            showToast(L("Send a message first before regenerating a title", "请先发送一条消息再生成标题"))
            return
        }
        let assistantPreview = thread.turns.last?.assistantMarkdown
        coordinator.titleGenerationTaskByThread[threadID]?.cancel()
        let nextEpoch = (coordinator.titleGenerationEpochByThread[threadID] ?? 0) + 1
        coordinator.titleGenerationEpochByThread[threadID] = nextEpoch
        await generateAndApplyThreadTitle(
            threadID: threadID,
            userMessage: userContext,
            assistantPreview: assistantPreview,
            previousTitle: AgentThreadRecord.isPlaceholderTitle(thread.title) ? nil : thread.title,
            attachmentNames: attachmentNames,
            forceEvenIfCustom: true,
            expectedEpoch: nextEpoch,
            coordinator: coordinator
        )
    }

    /// Generates BOTH thread title and worktree/branch slug together in a single combined AI call before the
    /// first turn starts inside an auto-generated random worktree, so title, branch, and folder stay aligned.
    private func prepareTitleAndWorktreeForFirstTurnIfNeeded(
        thread: AgentThreadRecord,
        userMessage: String,
        attachmentNames: [String],
        coordinator: AgentServicesCoordinator
    ) async -> (thread: AgentThreadRecord, titleGeneratedByAI: Bool) {
        guard !AppEnvironment.isAppStore,
              !gitMissing,
              thread.turns.isEmpty,
              thread.providerSessionID == nil,
              let wt = await activeAutoWorktreeInfo(for: thread) else {
            return (thread, false)
        }

        let trimmedMessage = userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMessage.isEmpty || !attachmentNames.isEmpty else { return (thread, false) }

        var toggledOptimisticRunning = false
        if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == thread.id }),
           !agentWorkspace.threads[idx].isRunning {
            agentWorkspace.threads[idx].isRunning = true
            toggledOptimisticRunning = true
        }
        defer {
            if toggledOptimisticRunning,
               let idx = agentWorkspace.threads.firstIndex(where: { $0.id == thread.id }),
               agentWorkspace.threads[idx].turns.isEmpty {
                agentWorkspace.threads[idx].isRunning = false
            }
        }

        let projTitle = projectTitle(forThreadID: thread.id)
        let customInstructions = settings.threadTitleInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let cachedProviders = enabledAvailableProviderStatuses()

        let combined = await ThreadTitleService.generateTitleAndWorktreeSlug(
            userMessage: userMessage,
            projectTitle: projTitle,
            attachmentNames: attachmentNames,
            customInstructions: customInstructions.isEmpty ? nil : customInstructions,
            preferredModelSelection: settings.threadTitleModelSelection,
            threadModelSelection: thread.modelSelection,
            installedProviders: cachedProviders,
            cwd: wt.oldURL,
            timeoutSeconds: 8
        )

        var workingThread = thread
        var updatedTitleByAI = false
        if settings.autoGenerateThreadTitles && !workingThread.hasCustomTitle,
           let generatedTitle = combined?.title {
            if let titled = try? await coordinator.orchestration.applyGeneratedThreadTitle(
                id: workingThread.id,
                title: generatedTitle,
                isManual: false,
                needsRefinement: combined?.needsRefinement ?? false
            ) {
                workingThread = titled
                upsertThreadInViewModel(titled)
                updatedTitleByAI = !(combined?.needsRefinement ?? false)
            }
        }

        guard let resolvedSlug = combined?.worktreeSlug ?? ThreadTitleService.heuristicWorktreeSlugFallback(from: userMessage) else {
            // Short vague prompt (e.g. "test") or timeout: defer combined title+worktree rename to background / turn completion.
            coordinator.pendingWorktreeRenameThreadIDs.insert(workingThread.id)
            return (workingThread, updatedTitleByAI)
        }

        let renamed = await renamePlaceholderWorktreeAndBranch(
            thread: workingThread,
            oldBranch: wt.branch,
            oldURL: wt.oldURL,
            mainURL: wt.mainURL,
            slug: resolvedSlug,
            moveDirectory: true,
            coordinator: coordinator
        ) ?? workingThread
        return (renamed, updatedTitleByAI)
    }

    func renamePlaceholderWorktreeAndBranch(
        thread: AgentThreadRecord,
        oldBranch: String,
        oldURL: URL,
        mainURL: URL,
        slug: String,
        moveDirectory: Bool,
        coordinator: AgentServicesCoordinator
    ) async -> AgentThreadRecord? {
        let localBranchNames = Set(
            ((try? await Git.branches(in: mainURL)) ?? [])
                .filter { $0.kind == .local && $0.shortName != oldBranch }
                .map(\.shortName)
        )
        let needsBranchRename = ThreadTitleService.isAutoGeneratedWorktreeBranch(oldBranch)
        let effectiveSlug = needsBranchRename ? slug : oldBranch
        let target = Git.uniqueWorktreeTarget(
            for: mainURL,
            slug: effectiveSlug,
            parentDir: oldURL.deletingLastPathComponent(),
            existingLocalBranches: localBranchNames
        )

        let targetBranchName: String
        if needsBranchRename {
            do {
                try await Git.renameBranch(oldBranch, to: target.branch, in: oldURL)
                targetBranchName = target.branch
            } catch {
                return nil
            }
        } else {
            targetBranchName = oldBranch
        }

        let oldKey = Self.canonicalWorktreeKey(for: oldURL.path)
        let oldProjectID = projects.first(where: {
            Self.canonicalWorktreeKey(for: $0.url.path) == oldKey
        })?.id
        let boundThreadIDs = Set(
            agentWorkspace.threads.filter { candidate in
                candidate.id == thread.id
                    || candidate.worktreePath.map(Self.canonicalWorktreeKey(for:)) == oldKey
                    || (oldProjectID != nil && candidate.projectID == oldProjectID)
            }.map(\.id)
        )
        let activeViewingBoundThreadID: UUID? = (agentWorkspace.activeDraftID == nil && !agentWorkspace.hasClosedActiveSession)
            ? agentWorkspace.selectedThreadID.flatMap { boundThreadIDs.contains($0) ? $0 : nil }
            : nil
        let wasViewingBoundThread = activeViewingBoundThreadID != nil
        let wasOldProjectSelected = selectedProjectID.flatMap { self.project($0) }.map {
            Self.canonicalWorktreeKey(for: $0.url.path) == oldKey
        } ?? false

        let prevSuppressRemovalReconcile = suppressAgentReconcileOnProjectRemoval
        if moveDirectory && wasViewingBoundThread {
            // Keep the active conversation mounted while `syncWorktrees` removes the pre-rename worktree row.
            suppressAgentReconcileOnProjectRemoval = true
        }
        defer {
            suppressAgentReconcileOnProjectRemoval = prevSuppressRemovalReconcile
        }

        var finalURL = oldURL
        if moveDirectory,
           (!FolderAccess.shared.isNeeded || FolderAccess.shared.covers(target.destination.deletingLastPathComponent().path)) {
            if (try? await Git.moveWorktree(in: mainURL, from: oldURL, to: target.destination)) != nil {
                finalURL = target.destination
            }
        }

        let movedDirectory = Self.canonicalWorktreeKey(for: finalURL.path) != oldKey
        if movedDirectory {
            coordinator.pendingWorktreeRenameThreadIDs.remove(thread.id)
        }

        let mainKey = Self.canonicalWorktreeKey(for: mainURL.path)
        let mainProject = projects.first { Self.canonicalWorktreeKey(for: $0.url.path) == mainKey }
        let shouldSelectRenamedProject = wasOldProjectSelected
            || (settings.agentLayoutMode != .detachedWindow && wasViewingBoundThread)

        if movedDirectory {
            let newKey = Self.canonicalWorktreeKey(for: finalURL.path)
            if let openedIdx = settings.openedAgentWorktreePaths.firstIndex(where: {
                Self.canonicalWorktreeKey(for: $0) == oldKey
            }) {
                settings.openedAgentWorktreePaths[openedIdx] = newKey
                settings.save()
            }
            let updatedProject = await registerCreatedWorktree(
                at: finalURL,
                under: mainProject,
                selectInMainWindow: false
            )
            agentWorkspace.branchCacheByWorktreePath[newKey] = targetBranchName
            agentWorkspace.branchCacheByWorktreePath.removeValue(forKey: oldKey)
            agentWorkspace.branchesByWorktreePath.removeValue(forKey: oldKey)

            for idx in agentWorkspace.threads.indices where boundThreadIDs.contains(agentWorkspace.threads[idx].id) {
                agentWorkspace.threads[idx].projectID = updatedProject?.id
                agentWorkspace.threads[idx].repoRootPath = mainURL.path
                agentWorkspace.threads[idx].worktreePath = finalURL.path
            }

            var updatedTargetThread: AgentThreadRecord?
            // Note: do NOT exclude optimistically marked `isRunning` threads here — `oldURL` no longer exists on disk,
            // so every bound thread (especially the first-turn thread whose worktree just moved) must rebind to `finalURL`.
            let boundThreads = agentWorkspace.threads.filter { boundThreadIDs.contains($0.id) }
            for candidate in boundThreads {
                if let rebound = try? await coordinator.orchestration.execute(
                    .setThreadWorktree(
                        threadID: candidate.id,
                        projectID: updatedProject?.id,
                        repoRootPath: mainURL.path,
                        worktreePath: finalURL.path
                    )
                ) {
                    upsertThreadInViewModel(rebound)
                    if candidate.id == thread.id {
                        updatedTargetThread = rebound
                    }
                }
            }

            if let updatedProject {
                updatedProject.refresh()
                markWorktreeAgentOpened(for: updatedProject)
                integratedAgentVisibleByWorktree[newKey] = true
                if shouldSelectRenamedProject && selectedProjectID != updatedProject.id {
                    select(updatedProject, reconcileAgentPane: !wasViewingBoundThread)
                }
            }
            if let activeViewingBoundThreadID, settings.agentLayoutMode != .detachedWindow {
                if agentWorkspace.selectedThreadID != activeViewingBoundThreadID {
                    agentWorkspace.selectedThreadID = activeViewingBoundThreadID
                }
                agentWorkspace.hasClosedActiveSession = false
                lastFocusedContentSurface = .agent
                if !agentPaneVisible {
                    openAgentWorkspace(autoCollapseListIfNeeded: false)
                }
            }
            if let oldProject = projects.first(where: {
                Self.canonicalWorktreeKey(for: $0.url.path) == oldKey && $0.isDerived
            }) {
                remove(oldProject)
            }
            syncAgentWorkspaceContext()
            refreshBranchesForAgent(at: finalURL.path)
            refreshAgentWorkspaceFiles(force: true)
            return updatedTargetThread ?? thread
        } else {
            agentWorkspace.branchCacheByWorktreePath[oldKey] = targetBranchName
            if needsBranchRename {
                coordinator.pendingWorktreeRenameThreadIDs.insert(thread.id)
            }
            if let worktreeProject = projects.first(where: { Self.canonicalWorktreeKey(for: $0.url.path) == oldKey }) {
                worktreeProject.refresh()
            }
            if let mainProject {
                afterBranchesChanged(mainProject)
            }
            syncAgentWorkspaceContext()
            refreshBranchesForAgent(at: oldURL.path)
            return thread
        }
    }

    /// Result of validating whether a settled thread's bound worktree and branch still exist before restoring.
    enum ThreadRestoreWorkspaceValidation: Equatable, Sendable {
        case valid
        case missing(missingPath: String?)
    }

    /// Verifies that a project/worktree-bound thread still has an existing worktree directory (and recorded branch, if any)
    /// before reopening it as active.
    nonisolated static func validateThreadWorkspaceForRestore(_ record: AgentThreadRecord) async -> ThreadRestoreWorkspaceValidation {
        if record.projectID == nil && record.repoRootPath == nil {
            return .valid
        }

        let wtPath = ProviderInstanceConfig.nonEmpty(record.worktreePath)
        let repoPath = ProviderInstanceConfig.nonEmpty(record.repoRootPath)
        guard let effectivePath = wtPath ?? repoPath else {
            return .missing(missingPath: nil)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: effectivePath, isDirectory: &isDir),
              isDir.boolValue else {
            return .missing(missingPath: wtPath ?? repoPath)
        }

        let wtURL = URL(fileURLWithPath: effectivePath, isDirectory: true)
        let repoURL = repoPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let isLinkedWorktree: Bool = {
            guard let wtPath, let repoPath else { return false }
            return CanonicalPathCache.resolve(wtPath) != CanonicalPathCache.resolve(repoPath)
        }()

        let liveBranch = await Worktree.currentBranch(in: wtURL)

        if isLinkedWorktree {
            if let repoURL, FileManager.default.fileExists(atPath: repoURL.path) {
                let worktrees = await Git.worktrees(in: repoURL)
                let canonWT = CanonicalPathCache.resolve(effectivePath)
                if !worktrees.isEmpty {
                    if let matched = worktrees.first(where: { CanonicalPathCache.resolve($0.path) == canonWT }) {
                        if matched.isPrunable {
                            return .missing(missingPath: effectivePath)
                        }
                    } else {
                        return .missing(missingPath: effectivePath)
                    }
                }
            }
            if liveBranch == nil {
                return .missing(missingPath: ProviderInstanceConfig.nonEmpty(record.branch) ?? effectivePath)
            }
        }

        if let recordedBranch = ProviderInstanceConfig.nonEmpty(record.branch),
           liveBranch != recordedBranch {
            let branchRepoURL = (repoURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }) ?? wtURL
            let refs = (try? await Git.branches(in: branchRepoURL)) ?? []
            if !refs.contains(where: { $0.shortName == recordedBranch }) {
                return .missing(missingPath: recordedBranch)
            }
        }

        return .valid
    }

    private func preferredProjectIDForRebind(of record: AgentThreadRecord) -> UUID? {
        if let pid = record.projectID, project(pid) != nil {
            return pid
        }
        if let repoPath = ProviderInstanceConfig.nonEmpty(record.repoRootPath),
           let matchedRepo = matchingOpenProject(forPath: repoPath) {
            return matchedRepo.id
        }
        return currentProject?.id ?? projects.first?.id
    }

    private func restoreSettledThreadWithWorktreeCheck(
        threadID: UUID,
        coordinator: AgentServicesCoordinator
    ) async {
        let record = await coordinator.orchestration.thread(id: threadID)
            ?? agentWorkspace.threads.first(where: { $0.id == threadID })
        guard let record else { return }

        let validation = await Self.validateThreadWorkspaceForRestore(record)
        switch validation {
        case .valid:
            if let updated = try? await coordinator.orchestration.execute(.setThreadSettled(threadID: threadID, settled: false)) {
                upsertThreadInViewModel(updated)
            }
        case .missing(let missingPath):
            if coordinator.activeRestoreRebindThreadID != threadID,
               !coordinator.pendingRestoreRebindQueue.contains(where: { $0.threadID == threadID }) {
                coordinator.pendingRestoreRebindQueue.append((threadID: threadID, missingPath: missingPath))
            }
            presentNextPendingRestoreRebindIfNeeded(coordinator: coordinator)
        }
    }

    private func presentNextPendingRestoreRebindIfNeeded(coordinator: AgentServicesCoordinator) {
        guard coordinator.activeRestoreRebindThreadID == nil,
              agentWorkspace.pendingThreadWorktreeRebind == nil else {
            return
        }
        while !coordinator.pendingRestoreRebindQueue.isEmpty {
            let next = coordinator.pendingRestoreRebindQueue.removeFirst()
            guard let record = agentWorkspace.threads.first(where: { $0.id == next.threadID }),
                  record.isSettled else {
                continue
            }
            syncAgentWorkspaceContext()
            coordinator.activeRestoreRebindThreadID = record.id
            agentWorkspace.pendingThreadWorktreeRebind = AgentWorkspaceViewModel.PendingThreadWorktreeRebind(
                id: record.id,
                threadTitle: record.title,
                missingPath: next.missingPath,
                preferredProjectID: preferredProjectIDForRebind(of: record),
                restoreAsActive: true
            )
            agentWorkspace.rebindThreadProjectPickerFocusToken += 1

            let detachedWindow = coordinator.detachedWindowController?.window
            let showInDetached = detachedWindow?.isVisible == true
                && (NSApp.keyWindow === detachedWindow || settings.agentLayoutMode == .detachedWindow)
            if showInDetached {
                agentWorkspace.rebindThreadProjectPickerPresented = true
            } else {
                present(.rebindThreadProjectPicker)
            }
            return
        }
    }

    private func completeThreadWorktreeRebind(
        threadID: UUID,
        targetProjectID: UUID?,
        createNewWorktree: Bool,
        restoreAsActive: Bool,
        coordinator: AgentServicesCoordinator
    ) async {
        defer {
            if coordinator.activeRestoreRebindThreadID == threadID {
                coordinator.activeRestoreRebindThreadID = nil
            }
            presentNextPendingRestoreRebindIfNeeded(coordinator: coordinator)
        }

        let resolvedTarget: (projectID: UUID?, repoRootPath: String?, worktreePath: String?, displayName: String)?
        if let targetProjectID, let targetProj = project(targetProjectID) {
            if createNewWorktree {
                let baseBranch = ProviderInstanceConfig.nonEmpty(targetProj.status.branch)
                    ?? agentWorkspace.resolvedBranchName(forPath: targetProj.url.path, projectID: targetProj.id)
                let selectMain = (agentWorkspace.selectedThreadID == threadID && settings.agentLayoutMode != .detachedWindow)
                if let provisioned = await provisionRandomWorktree(
                    from: targetProj,
                    fallbackRepoPath: nil,
                    fallbackSourcePath: targetProj.url.path,
                    baseRef: baseBranch,
                    transitioningThreadID: threadID,
                    selectInMainWindow: selectMain
                ) {
                    let finalProj = provisioned.project ?? targetProj
                    resolvedTarget = (
                        projectID: finalProj.id,
                        repoRootPath: provisioned.repoRootPath,
                        worktreePath: provisioned.worktreePath,
                        displayName: finalProj.name
                    )
                } else {
                    return
                }
            } else {
                let mainRoot = targetProj.worktreeOf.flatMap { project($0)?.url.path } ?? targetProj.url.path
                resolvedTarget = (
                    projectID: targetProj.id,
                    repoRootPath: mainRoot,
                    worktreePath: targetProj.url.path,
                    displayName: targetProj.name
                )
            }
        } else if targetProjectID == nil {
            let scratchPath = Self.createScratchWorkspaceDirectory(id: threadID)
            try? FileManager.default.createDirectory(atPath: scratchPath, withIntermediateDirectories: true)
            resolvedTarget = (
                projectID: nil,
                repoRootPath: nil,
                worktreePath: scratchPath,
                displayName: L("No Project", "无项目")
            )
        } else {
            return
        }

        guard let target = resolvedTarget else { return }

        do {
            var updated = try await coordinator.orchestration.execute(
                .setThreadWorktree(
                    threadID: threadID,
                    projectID: target.projectID,
                    repoRootPath: target.repoRootPath,
                    worktreePath: target.worktreePath
                )
            )
            if restoreAsActive {
                updated = try await coordinator.orchestration.execute(
                    .setThreadSettled(threadID: threadID, settled: false)
                )
            }
            guard let updated else { return }
            upsertThreadInViewModel(updated)
            if let targetProjectID = target.projectID, let targetProj = project(targetProjectID) {
                uncollapseProjectHierarchy(targetProj)
            }
            if let wtPath = target.worktreePath {
                refreshBranchesForAgent(at: wtPath)
            }
            if agentWorkspace.selectedThreadID == updated.id {
                refreshAgentWorkspaceFiles(force: true)
                syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: false)
            }
            showToast(
                restoreAsActive
                    ? L("Mounted “\(updated.title)” to \(target.displayName) and restored", "已将「\(updated.title)」挂载到「\(target.displayName)」并恢复")
                    : L("Mounted “\(updated.title)” to \(target.displayName)", "已将「\(updated.title)」挂载到「\(target.displayName)」")
            )
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func uncollapseProjectHierarchy(_ project: Project) {
        collapsedProjects.remove(project.url.path)
        var cursorParentID = project.worktreeOf
        var steps = 0
        while let pid = cursorParentID, let parent = self.project(pid), steps < 8 {
            collapsedProjects.remove(parent.url.path)
            cursorParentID = parent.worktreeOf
            steps += 1
        }
    }

    /// Forcefully rebinds one or more sidebar threads (active or settled, empty or non-empty) onto `targetProjectID` (or No Project when `nil`).
    func rebindThreads(_ threadIDs: [UUID], toProjectID targetProjectID: UUID?) {
        guard !AppEnvironment.isAppStore,
              let coordinator = agentServices else { return }

        var uniqueIDs: [UUID] = []
        var seen: Set<UUID> = []
        for id in threadIDs where seen.insert(id).inserted {
            uniqueIDs.append(id)
        }
        guard !uniqueIDs.isEmpty else { return }

        let targetProject = targetProjectID.flatMap { project($0) }
        if targetProjectID != nil && targetProject == nil { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var movedTitles: [String] = []
            var movedIDs: Set<UUID> = []
            var skippedRunning = 0

            for threadID in uniqueIDs {
                guard let current = await coordinator.orchestration.thread(id: threadID)
                    ?? self.agentWorkspace.threads.first(where: { $0.id == threadID }) else {
                    continue
                }
                if current.isRunning {
                    skippedRunning += 1
                    continue
                }

                let nextProjectID: UUID?
                let nextRepoRootPath: String?
                let nextWorktreePath: String?

                if let targetProject {
                    let mainRoot = targetProject.worktreeOf.flatMap { self.project($0)?.url.path } ?? targetProject.url.path
                    let wtPath = targetProject.url.path
                    let sameProject = current.projectID == targetProject.id
                    let sameWT = current.worktreePath.map(Self.canonicalWorktreeKey(for:)) == Self.canonicalWorktreeKey(for: wtPath)
                    let sameRepo = current.repoRootPath.map(Self.canonicalWorktreeKey(for:)) == Self.canonicalWorktreeKey(for: mainRoot)
                    if sameProject && sameWT && sameRepo {
                        continue
                    }
                    nextProjectID = targetProject.id
                    nextRepoRootPath = mainRoot
                    nextWorktreePath = wtPath
                } else {
                    if current.projectID == nil && current.repoRootPath == nil {
                        continue
                    }
                    let existingScratch = current.worktreePath.flatMap { Self.isScratchWorkspacePath($0) ? $0 : nil }
                    let scratchPath = existingScratch ?? Self.createScratchWorkspaceDirectory(id: current.id)
                    try? FileManager.default.createDirectory(atPath: scratchPath, withIntermediateDirectories: true)
                    nextProjectID = nil
                    nextRepoRootPath = nil
                    nextWorktreePath = scratchPath
                }

                if let updated = try? await coordinator.orchestration.execute(
                    .setThreadWorktree(
                        threadID: threadID,
                        projectID: nextProjectID,
                        repoRootPath: nextRepoRootPath,
                        worktreePath: nextWorktreePath
                    )
                ) {
                    self.upsertThreadInViewModel(updated)
                    movedIDs.insert(updated.id)
                    movedTitles.append(updated.title)
                    if !updated.isSettled && !updated.isArchived, let targetProject {
                        self.uncollapseProjectHierarchy(targetProject)
                    }
                }
            }

            if !movedIDs.isEmpty {
                if let targetProject {
                    self.refreshBranchesForAgent(at: targetProject.url.path)
                }
                if let selectedID = self.agentWorkspace.selectedThreadID, movedIDs.contains(selectedID) {
                    self.refreshAgentWorkspaceFiles(force: true)
                    self.syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: false)
                }
                let targetName = targetProject?.name ?? L("No Project", "无项目")
                if movedTitles.count == 1, let title = movedTitles.first {
                    self.showToast(L("Mounted “\(title)” to \(targetName)", "已将「\(title)」挂载到「\(targetName)」"))
                } else {
                    self.showToast(L("Mounted \(movedTitles.count) threads to \(targetName)", "已将 \(movedTitles.count) 个会话挂载到「\(targetName)」"))
                }
            }

            if skippedRunning > 0 {
                self.showToast(L("Wait for running agent threads to stop before moving them", "请等待正在运行的会话结束后再移动所属项目"))
            }
        }
    }

    /// Loads local and remote branch references for the worktree/repo at `path` into `agentWorkspace`.
    func refreshBranchesForAgent(at path: String) {
        guard !AppEnvironment.isAppStore, !gitMissing else { return }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) else { return }
        let key = Self.canonicalWorktreeKey(for: trimmed)
        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
        Task.detached(priority: .utility) {
            let refs = (try? await Git.refs(in: url)) ?? []
            let headBranch = await Worktree.currentBranch(in: url)
            let choices: [WorkspaceBranchChoice] = refs.compactMap { ref in
                switch ref.kind {
                case .local:
                    return WorkspaceBranchChoice(
                        id: ref.name,
                        shortName: ref.shortName,
                        fullRef: ref.name,
                        isRemote: false,
                        isHead: ref.isHead || ref.shortName == headBranch
                    )
                case .remote:
                    return WorkspaceBranchChoice(
                        id: ref.name,
                        shortName: ref.shortName,
                        fullRef: ref.name,
                        isRemote: true,
                        isHead: false
                    )
                case .tag:
                    return nil
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.agentWorkspace.branchesByWorktreePath[key] = choices
                if let head = choices.first(where: \.isHead)?.shortName ?? headBranch, !head.isEmpty {
                    self.agentWorkspace.branchCacheByWorktreePath[key] = head
                }
            }
        }
    }

    /// Trims leading/trailing empty lines and strips common leading indentation across non-empty lines
    /// so quoted snippets stay aligned without dropping indentation from only the first line.
    nonisolated static func normalizeQuotedCode(_ rawCode: String) -> String {
        let normalized = rawCode
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let first = lines.first, first.allSatisfy({ $0 == " " || $0 == "\t" }) {
            lines.removeFirst()
        }
        while let last = lines.last, last.allSatisfy({ $0 == " " || $0 == "\t" }) {
            lines.removeLast()
        }
        guard !lines.isEmpty else { return "" }

        var commonPrefix: String? = nil
        for line in lines where !line.allSatisfy({ $0 == " " || $0 == "\t" }) {
            let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
            if let current = commonPrefix {
                commonPrefix = String(zip(current, indent).prefix(while: { $0 == $1 }).map(\.0))
            } else {
                commonPrefix = indent
            }
            if commonPrefix?.isEmpty == true { break }
        }

        let stripCount = commonPrefix?.count ?? 0
        guard stripCount > 0 else {
            return lines.joined(separator: "\n")
        }
        return lines.map { line in
            if line.count <= stripCount {
                return line.allSatisfy({ $0 == " " || $0 == "\t" }) ? "" : line
            }
            return String(line.dropFirst(stripCount))
        }.joined(separator: "\n")
    }

    /// Builds clean display + agent-enriched prompts from an editor/diff code selection.
    nonisolated static func composeViewerSelectionPrompt(
        filePath: String,
        lineRange: ClosedRange<Int>,
        paneSide: Side,
        isDiff: Bool,
        selectedText: String,
        question: String
    ) -> (displayText: String, fullPrompt: String) {
        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = normalizeQuotedCode(selectedText)
        let lineLabel = lineRange.lowerBound == lineRange.upperBound
            ? "L\(lineRange.lowerBound)"
            : "L\(lineRange.lowerBound)-L\(lineRange.upperBound)"
        let sideSuffix = isDiff ? (paneSide == .left ? ", HEAD" : ", Working Tree") : ""
        let langExt = URL(fileURLWithPath: filePath).pathExtension.lowercased()

        let displayText = trimmedQuestion.isEmpty
            ? "@\(filePath) (\(lineLabel))"
            : "@\(filePath) (\(lineLabel))\n\(trimmedQuestion)"

        let contextBlock = """
        Selected code from `\(filePath)` (\(lineLabel)\(sideSuffix)):
        ```\(langExt)
        \(trimmedCode)
        ```
        """
        let fullPrompt = AgentPromptContextEnvelope.wrap(
            context: contextBlock,
            userMessage: displayText
        )
        return (displayText, fullPrompt)
    }

    private func resolveViewerSelectionTargetProject(explicit targetProject: Project?) -> Project? {
        if let requestRoot = viewer.request?.root.path,
           let requestProject = matchingOpenProject(forPath: requestRoot) {
            return requestProject
        }
        return targetProject ?? currentProject
    }

    private func activeAgentComposerBelongs(to targetProject: Project?) -> Bool {
        guard !agentWorkspace.hasClosedActiveSession else { return false }
        if let thread = agentWorkspace.selectedThread {
            guard !thread.isArchived, !thread.isSettled else { return false }
            let owner = owningProject(forThread: thread)
            if let targetProject {
                return owner?.id == targetProject.id
            }
            return owner == nil && thread.projectID == nil && thread.repoRootPath == nil
        }
        if let draft = agentWorkspace.activeDraft {
            let owner = owningProject(forDraft: draft)
            if let targetProject {
                return owner?.id == targetProject.id
            }
            return owner == nil && draft.projectID == nil && draft.repoRootPath == nil
        }
        return false
    }

    /// Inserts a main editor/diff selection reference into the target project's active Agent thread/draft
    /// (creating a new draft bound to that project whenever no matching active thread/draft exists).
    func quoteViewerSelectionIntoCurrentThread(
        overlay: ViewerSelectionOverlay,
        targetProject: Project? = nil
    ) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()

        let resolvedProject = resolveViewerSelectionTargetProject(explicit: targetProject)
        let selectInMainWindow = settings.agentLayoutMode != .detachedWindow

        if activeAgentComposerBelongs(to: resolvedProject) {
            if selectInMainWindow, let resolvedProject, selectedProjectID != resolvedProject.id {
                select(resolvedProject, reconcileAgentPane: false)
            }
            openAgentWorkspace(autoCollapseListIfNeeded: true)
        } else {
            if let resolvedProject {
                openNewAgentDraft(
                    in: resolvedProject,
                    createNewWorktree: false,
                    selectProjectInMainWindow: selectInMainWindow
                )
            } else {
                openNewNoProjectAgentDraft(selectProjectInMainWindow: selectInMainWindow)
            }
            if !selectInMainWindow {
                openAgentWorkspace(autoCollapseListIfNeeded: true)
            }
        }

        let filePath = viewer.request?.path ?? "selection"
        let lineLabel = overlay.lineRange.lowerBound == overlay.lineRange.upperBound
            ? "L\(overlay.lineRange.lowerBound)"
            : "L\(overlay.lineRange.lowerBound)-L\(overlay.lineRange.upperBound)"
        let lang = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        let trimmedCode = Self.normalizeQuotedCode(overlay.text)
        let block = "@\(filePath) (\(lineLabel))\n```\(lang)\n\(trimmedCode)\n```\n\n"
        if agentWorkspace.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            agentWorkspace.draftText = block
        } else {
            agentWorkspace.draftText += "\n\n" + block
        }
        if let activeThreadID = agentWorkspace.selectedThread?.id {
            agentWorkspace.syncActiveRealThreadUnsentState(for: activeThreadID)
        } else {
            agentWorkspace.syncActiveDraftContent()
        }
        viewer.selectionOverlay = nil
        agentWorkspace.composerFocusToken += 1
    }

    /// Cursor-style Quick Ask: creates a brand-new Agent thread anchored to the selected editor/diff snippet and dispatches immediately.
    @discardableResult
    func createAgentThreadFromViewerSelection(
        overlay: ViewerSelectionOverlay,
        question: String,
        targetProject: Project? = nil
    ) -> UUID? {
        guard !AppEnvironment.isAppStore else { return nil }
        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuestion.isEmpty else { return nil }

        startAgentServicesIfNeeded()

        if let currentThreadID = agentWorkspace.selectedThread?.id {
            agentWorkspace.syncActiveRealThreadUnsentState(for: currentThreadID)
        } else if agentWorkspace.activeDraftID != nil {
            agentWorkspace.syncActiveDraftContent()
        }
        if !agentWorkspace.draftText.isEmpty {
            agentWorkspace.draftText = ""
        }
        if !agentWorkspace.pendingAttachments.isEmpty {
            agentWorkspace.pendingAttachments = []
        }

        let project = resolveViewerSelectionTargetProject(explicit: targetProject)
        if let project,
           settings.agentLayoutMode != .detachedWindow,
           selectedProjectID != project.id {
            select(project)
        }

        openAgentWorkspace(autoCollapseListIfNeeded: true)

        let filePath = viewer.request?.path ?? "selection"
        let isDiff = (viewer.document?.isPlainFile == false)
        let composed = Self.composeViewerSelectionPrompt(
            filePath: filePath,
            lineRange: overlay.lineRange,
            paneSide: overlay.pane,
            isDiff: isDiff,
            selectedText: overlay.text,
            question: trimmedQuestion
        )

        let newThreadID = UUID()
        let newTurnID = UUID()
        let activeProvider = agentWorkspace.selectedModelSelection.provider
        let runtimeMode = settings.runtimeMode(for: activeProvider)
        agentWorkspace.selectedRuntimeMode = runtimeMode

        let repoRootPathOverride: String? = project.map { proj in
            proj.worktreeOf.flatMap { self.project($0)?.url.path } ?? proj.url.path
        }
        let worktreePathOverride = project?.url.path
        let personaID = settings.defaultAgentPersonaID
            ?? agentWorkspace.selectedPersonaID
            ?? agentWorkspace.availablePersonas.first(where: \.isDefault)?.id
            ?? "soul-engineer"
        let now = Date()
        let explicitDraftContext = AgentDraftThread(
            id: newThreadID,
            projectID: project?.id,
            repoRootPath: repoRootPathOverride,
            worktreePath: worktreePathOverride,
            createNewWorktree: false,
            draftText: "",
            pendingAttachments: [],
            modelSelection: agentWorkspace.selectedModelSelection,
            runtimeMode: runtimeMode,
            interactionMode: agentWorkspace.selectedInteractionMode,
            personaID: personaID,
            createdAt: now,
            updatedAt: now
        )

        viewer.selectionOverlay = nil
        applyOptimisticOutgoingMessage(
            threadID: newThreadID,
            turnID: newTurnID,
            text: composed.fullPrompt,
            attachments: [],
            mode: .startImmediately,
            draftContext: explicitDraftContext
        )
        agentWorkspace.markRecentSentTurn(newTurnID)
        agentWorkspace.scrollToBottomOnSendToken += 1

        Task { [weak self] in
            guard let self else { return }
            _ = await self.createAgentThread(
                origin: .chat,
                id: newThreadID,
                title: nil,
                project: project,
                allowUnboundProject: project == nil,
                repoRootPathOverride: repoRootPathOverride,
                worktreePathOverride: worktreePathOverride
            )
            await self.sendAgentMessage(
                threadID: newThreadID,
                turnID: newTurnID,
                text: composed.fullPrompt,
                attachments: [],
                mode: .startImmediately
            )
        }
        return newThreadID
    }

    private func injectSkillContextIfNeeded(
        prompt: String,
        thread: AgentThreadRecord,
        coordinator: AgentServicesCoordinator
    ) async -> String {
        let provider = thread.modelSelection.provider
        let repoRootPath = thread.worktreePath ?? thread.repoRootPath
        let isFirstTurn = thread.turns.isEmpty

        let slashTokens: [String] = prompt
            .split(whereSeparator: \.isWhitespace)
            .compactMap { token -> String? in
                guard (token.hasPrefix("/") || token.hasPrefix("$")), token.count > 1 else { return nil }
                return String(token.dropFirst()).lowercased()
            }

        let disabledSkills = Set(settings.disabledSkillIDs)
        let cliSkillID = "\(SkillSourceKind.builtIn.rawValue):diffcode-cli"
        var selectedNames: [String] = []
        if !slashTokens.isEmpty || thread.interactionMode == .plan {
            let allSkills = await SkillRegistry.shared.listSkills(repoRootPath: repoRootPath)
            let enabledSkills = allSkills.filter { skill in
                guard !disabledSkills.contains(skill.id) else { return false }
                if skill.id == cliSkillID && thread.cliControlMode == .off {
                    return false
                }
                return true
            }
            if thread.interactionMode == .plan,
               enabledSkills.contains(where: { $0.name.caseInsensitiveCompare("plan-mode") == .orderedSame }) {
                selectedNames.append("plan-mode")
            }
            for skill in enabledSkills where slashTokens.contains(skill.name.lowercased()) {
                if !selectedNames.contains(skill.name) {
                    selectedNames.append(skill.name)
                }
            }
        }

        var contextSections: [String] = []
        let personaID = thread.personaID ?? agentWorkspace.selectedPersonaID ?? settings.defaultAgentPersonaID ?? "soul-engineer"

        if !AgentPersonaDefinition.isNoneID(personaID) {
            if isFirstTurn {
                let personaPreamble = await SkillRegistry.shared.buildPersonaPromptPreamble(
                    personaID: personaID,
                    repoRootPath: repoRootPath
                )
                if !personaPreamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    contextSections.append(personaPreamble)
                }
            } else {
                let turnReminder = await SkillRegistry.shared.buildPersonaTurnReminder(
                    personaID: personaID,
                    repoRootPath: repoRootPath
                )
                if !turnReminder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    contextSections.append(turnReminder)
                }
            }
        }

        if !selectedNames.isEmpty {
            let skillPreamble = await SkillRegistry.shared.buildContextPreamble(
                for: provider,
                activeSkillNames: selectedNames,
                repoRootPath: repoRootPath
            )
            if !skillPreamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                contextSections.append(skillPreamble)
            }
        }

        let hasRemoteEndpoint: Bool = {
            let instanceID = thread.modelSelection.instanceID ?? thread.providerInstanceID
            guard let cfg = agentWorkspace.providerInstances.first(where: {
                $0.kind == provider && (instanceID == nil || $0.id == instanceID)
            }),
                  let host = cfg.endpointURL?.host?.lowercased(),
                  !host.isEmpty else {
                return false
            }
            return host != "127.0.0.1" && host != "localhost" && host != "::1"
        }()
        let lastTurnCLIMode = thread.turns.last?.cliControlMode ?? .off
        let shouldInjectCLIReminder = isFirstTurn
            || lastTurnCLIMode != thread.cliControlMode
            || thread.turns.last?.runtimeMode != thread.runtimeMode
            || thread.turns.last?.interactionMode != thread.interactionMode
        let supportsLocalShellCLI = !AppEnvironment.isAppStore
            && thread.cliControlMode != .off
            && provider != .openAIAPI
            && provider != .anthropicAPI
            && !hasRemoteEndpoint
            && thread.runtimeMode != .disabled
            && shouldInjectCLIReminder
            && !disabledSkills.contains(cliSkillID)
            && !selectedNames.contains(where: { $0.caseInsensitiveCompare("diffcode-cli") == .orderedSame })
        if supportsLocalShellCLI {
            contextSections.append(
                SkillRegistry.diffCodeCLIReminderPreamble(
                    threadID: thread.id,
                    isChildSession: thread.isAgentChildSession,
                    runtimeMode: thread.runtimeMode,
                    interactionMode: thread.interactionMode,
                    cliControlMode: thread.cliControlMode
                )
            )
        }

        guard !contextSections.isEmpty else { return prompt }
        let combinedContext = contextSections.joined(separator: "\n\n---\n\n")
        return AgentPromptContextEnvelope.wrap(context: combinedContext, userMessage: prompt)
    }

    private func bringBackSideChat(_ sideThreadID: UUID) {
        guard let sideThread = agentWorkspace.threads.first(where: { $0.id == sideThreadID }) else { return }
        if let parentID = sideThread.parentThreadID,
           agentWorkspace.selectedThreadID != parentID || agentWorkspace.activeDraftID != nil {
            agentWorkspace.selectRealThread(parentID)
        }
        let token = AssistantCitationCodec.encodeThreadReferenceLink(
            threadID: sideThread.id,
            title: sideThread.title
        )
        let currentDraft = agentWorkspace.draftText
        if !currentDraft.contains("t3-context://v1/thread/thread_\(sideThread.id.uuidString)") {
            let trimmed = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                agentWorkspace.draftText = token + " "
            } else {
                let sep = currentDraft.hasSuffix("\n") || currentDraft.hasSuffix(" ") ? "" : " "
                agentWorkspace.draftText += sep + token + " "
            }
        }
        agentWorkspace.closeSideChat()
        agentWorkspace.composerFocusToken += 1
    }

    private func markSelectedAgentThreadRead() {
        if let id = agentWorkspace.selectedThreadID {
            markAgentThreadRead(id)
        }
    }

    func markAgentThreadRead(_ threadID: UUID) {
        MacDeviceService.shared.removeDeliveredNotifications(forThreadID: threadID)
        guard let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }),
              agentWorkspace.threads[idx].hasUnread else {
            return
        }
        agentWorkspace.threads[idx].hasUnread = false
        guard let coordinator = agentServices else { return }
        Task {
            _ = try? await coordinator.orchestration.markThreadRead(id: threadID)
        }
    }

    // MARK: - Providers, Files, Attachments, Skills & Scheduler

    func refreshProvidersAndModels(forceRefresh: Bool = false) async {
        guard !AppEnvironment.isAppStore else { return }
        let configs = await ProviderRegistry.shared.loadConfigs()
        agentWorkspace.providerInstances = configs

        // Hydrate persisted cached models & workspace-scoped slash commands before probing/fetching.
        let initialCached = await ProviderRegistry.shared.cachedModels(for: configs)
        if !initialCached.isEmpty {
            agentWorkspace.availableModels = initialCached
        }
        let targetWorkspaceKey = agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
        agentServices?.activeSlashWorkspaceKey = targetWorkspaceKey
        let cwd = agentWorkspace.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        agentWorkspace.providerSlashCommandsByProvider = await ProviderRegistry.shared.cachedSlashCommands(
            for: configs,
            cwd: cwd
        )

        let statuses = await ProviderRegistry.shared.probeAllHealth(configs: configs, checkUpdates: false)
        agentWorkspace.availableProviders = statuses

        let enabledConfigs = configs.filter(\.isEnabled)
        let statusByInstance = Dictionary(
            statuses.compactMap { s in s.instanceID.map { ($0, s) } },
            uniquingKeysWith: { first, _ in first }
        )

        var slashCommandsByProvider: [T3ProviderKind: [ProviderSlashCommandDescriptor]] = [:]
        await withTaskGroup(of: (T3ProviderKind, [ProviderSlashCommandDescriptor]).self) { group in
            for cfg in enabledConfigs {
                let status = statusByInstance[cfg.id]
                let canDiscoverModels = (status?.isInstalled ?? false)
                    || cfg.kind == .openAIAPI
                    || cfg.kind == .anthropicAPI
                group.addTask {
                    if canDiscoverModels {
                        _ = try? await ProviderRegistry.shared.listModels(
                            for: cfg.kind,
                            config: cfg,
                            cwd: cwd,
                            forceRefresh: forceRefresh
                        )
                    }
                    let cmds = await ProviderRegistry.shared.listSlashCommands(
                        for: cfg.kind,
                        config: cfg,
                        cwd: cwd,
                        forceRefresh: forceRefresh
                    )
                    return (cfg.kind, cmds)
                }
            }
            for await (kind, cmds) in group where !cmds.isEmpty {
                let existing = slashCommandsByProvider[kind] ?? []
                slashCommandsByProvider[kind] = ProviderRegistry.ProviderCommandDiscovery.merge([existing, cmds])
            }
        }

        let latestCached = await ProviderRegistry.shared.cachedModels(for: configs)
        if !latestCached.isEmpty {
            agentWorkspace.availableModels = latestCached
        }
        let currentWorkspaceKey = agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
        if currentWorkspaceKey == targetWorkspaceKey {
            agentWorkspace.providerSlashCommandsByProvider = slashCommandsByProvider
        }

        await refreshVisibleProviderQuotas(forceRefresh: forceRefresh)
        notifyConnectProviderConfigChanged()

        if settings.enableProviderCLIUpdateChecks {
            await checkProviderCLIUpdates(forceRefresh: forceRefresh, showSummaryToast: false)
        }
    }

    @MainActor
    private func upsertAvailableProviderStatus(_ status: ProviderHealthStatus) {
        if let idx = agentWorkspace.availableProviders.firstIndex(where: { $0.instanceID == status.instanceID }) {
            var merged = status
            if merged.updateState == nil {
                merged.updateState = agentWorkspace.availableProviders[idx].updateState
            }
            agentWorkspace.availableProviders[idx] = merged
        } else {
            agentWorkspace.availableProviders.append(status)
        }
    }

    private func enabledAvailableProviderStatuses() -> [ProviderHealthStatus]? {
        guard !agentWorkspace.availableProviders.isEmpty else { return nil }
        let enabledIDs = Set(agentWorkspace.providerInstances.filter(\.isEnabled).map(\.id))
        guard !enabledIDs.isEmpty else { return agentWorkspace.availableProviders }
        let filtered = agentWorkspace.availableProviders.filter { status in
            guard let id = status.instanceID else { return true }
            return enabledIDs.contains(id)
        }
        return filtered.isEmpty ? nil : filtered
    }

    func checkProviderCLIUpdates(forceRefresh: Bool, showSummaryToast: Bool) async {
        guard !AppEnvironment.isAppStore else { return }
        guard !agentWorkspace.isCheckingProviderUpdates else { return }
        agentWorkspace.isCheckingProviderUpdates = true
        defer { agentWorkspace.isCheckingProviderUpdates = false }

        let configs = await ProviderRegistry.shared.loadConfigs()
        let baseStatuses: [ProviderHealthStatus]
        if agentWorkspace.availableProviders.isEmpty || forceRefresh {
            baseStatuses = await ProviderRegistry.shared.probeAllHealth(
                configs: configs,
                checkUpdates: false,
                includeDisabled: true
            )
        } else {
            let existingIDs = Set(agentWorkspace.availableProviders.compactMap(\.instanceID))
            let missingConfigs = configs.filter { !existingIDs.contains($0.id) }
            if missingConfigs.isEmpty {
                baseStatuses = agentWorkspace.availableProviders
            } else {
                let extra = await ProviderRegistry.shared.probeAllHealth(
                    configs: missingConfigs,
                    checkUpdates: false,
                    includeDisabled: true
                )
                baseStatuses = agentWorkspace.availableProviders + extra
            }
        }
        let enriched = await ProviderRegistry.shared.enrichHealthStatuses(
            baseStatuses,
            configs: configs,
            checkUpdates: true,
            forceUpdateCheck: forceRefresh
        )
        for status in enriched {
            upsertAvailableProviderStatus(status)
        }
        notifyConnectProviderConfigChanged()

        let outdated = enriched.filter { $0.versionAdvisory?.status == .behindLatest }
        if showSummaryToast {
            if outdated.isEmpty {
                showToast(L("All installed provider CLIs are up to date.", "所有已安装的 Provider CLI 均为最新版本。"))
            } else {
                let names = outdated.map { status in
                    let label = configs.first(where: { $0.id == status.instanceID })?.label ?? status.provider.displayName
                    if let latest = status.versionAdvisory?.latestVersion {
                        return "\(label) (v\(latest))"
                    }
                    return label
                }.joined(separator: ", ")
                showToast(L("CLI updates available: \(names)", "发现 CLI 新版本：\(names)"))
            }
        }

        if settings.autoInstallProviderCLIUpdates {
            await autoInstallNewProviderCLIUpdates(configs: configs, statuses: enriched)
        }
    }

    private func autoInstallNewProviderCLIUpdates(
        configs: [ProviderInstanceConfig],
        statuses: [ProviderHealthStatus]
    ) async {
        let candidates: [(ProviderInstanceConfig, String)] = statuses.compactMap { status in
            guard status.isInstalled,
                  status.versionAdvisory?.status == .behindLatest,
                  status.versionAdvisory?.canUpdate == true,
                  let instanceID = status.instanceID,
                  let latest = status.versionAdvisory?.latestVersion,
                  let cfg = configs.first(where: { $0.id == instanceID && $0.isEnabled }) else {
                return nil
            }
            let attemptKey = "\(instanceID):\(latest)"
            guard !autoAttemptedCLIUpdateKeys.contains(attemptKey) else { return nil }
            autoAttemptedCLIUpdateKeys.insert(attemptKey)
            return (cfg, latest)
        }
        guard !candidates.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for (cfg, _) in candidates {
                group.addTask { [weak self] in
                    await self?.updateProviderCLI(config: cfg, targetVersion: nil, showToastOnFinish: false)
                }
            }
        }
    }

    @discardableResult
    func updateProviderCLI(
        config: ProviderInstanceConfig,
        targetVersion: String? = nil,
        showToastOnFinish: Bool = true
    ) async -> ProviderCLIUpdateState {
        guard !AppEnvironment.isAppStore else {
            return ProviderCLIUpdateState(status: .failed, message: ProviderDriverError.unavailableInAppStore.errorDescription)
        }
        agentWorkspace.updatingProviderInstanceIDs.insert(config.id)
        defer { agentWorkspace.updatingProviderInstanceIDs.remove(config.id) }

        let currentStatus = agentWorkspace.availableProviders.first(where: { $0.instanceID == config.id })
        let finalState = await ProviderCLIMaintenanceService.shared.updateProvider(
            config: config,
            currentStatus: currentStatus,
            targetVersion: targetVersion
        ) { [weak self] progressState in
            let storeRef = self
            await MainActor.run {
                guard let storeRef else { return }
                if let idx = storeRef.agentWorkspace.availableProviders.firstIndex(where: { $0.instanceID == config.id }) {
                    storeRef.agentWorkspace.availableProviders[idx].updateState = progressState
                }
            }
        }

        var refreshed = await ProviderRegistry.shared.probeHealth(
            for: config,
            checkUpdates: true,
            forceUpdateCheck: true
        )
        refreshed.updateState = finalState
        upsertAvailableProviderStatus(refreshed)

        let cwd = agentWorkspace.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let models = try? await ProviderRegistry.shared.listModels(
            for: config.kind,
            config: config,
            cwd: cwd,
            forceRefresh: true
        ), !models.isEmpty {
            let configs = await ProviderRegistry.shared.loadConfigs()
            let merged = await ProviderRegistry.shared.cachedModels(for: configs)
            agentWorkspace.availableModels = merged.isEmpty ? models : merged
        }
        notifyConnectProviderConfigChanged()

        if showToastOnFinish {
            switch finalState.status {
            case .succeeded:
                showToast(L("\(config.label): \(finalState.message ?? "Updated.")", "\(config.label)：\(finalState.message ?? "已更新。")"))
            case .failed, .unchanged:
                showToast(L("\(config.label) update issue: \(finalState.message ?? "Did not finish.")", "\(config.label) 更新异常：\(finalState.message ?? "未完成。")"))
            case .idle, .queued, .running:
                break
            }
        }
        return finalState
    }

    func updateAllOutdatedProviderCLIs() async {
        guard !AppEnvironment.isAppStore else { return }
        let configs = await ProviderRegistry.shared.loadConfigs()
        let updatableConfigs: [ProviderInstanceConfig] = agentWorkspace.availableProviders.compactMap { status in
            guard status.isInstalled,
                  status.versionAdvisory?.status == .behindLatest,
                  status.versionAdvisory?.canUpdate == true,
                  let instanceID = status.instanceID,
                  !agentWorkspace.updatingProviderInstanceIDs.contains(instanceID),
                  let cfg = configs.first(where: { $0.id == instanceID }) else {
                return nil
            }
            return cfg
        }
        guard !updatableConfigs.isEmpty else {
            showToast(L("No updatable provider CLIs found.", "暂无可一键更新的 Provider CLI。"))
            return
        }

        var results: [(String, ProviderCLIUpdateState)] = []
        await withTaskGroup(of: (String, ProviderCLIUpdateState).self) { group in
            for cfg in updatableConfigs {
                group.addTask { [weak self] in
                    guard let self else {
                        return (cfg.label, ProviderCLIUpdateState(status: .failed))
                    }
                    let state = await self.updateProviderCLI(config: cfg, targetVersion: nil, showToastOnFinish: false)
                    return (cfg.label, state)
                }
            }
            for await item in group {
                results.append(item)
            }
        }

        let failures = results.filter { $0.1.status == .failed || $0.1.status == .unchanged }
        if failures.isEmpty {
            showToast(L(
                "Updated \(results.count) provider CLI(s).",
                "已完成 \(results.count) 个 Provider CLI 的更新。"
            ))
        } else {
            let summary = failures.map { "\($0.0): \($0.1.message ?? "Failed")" }.joined(separator: "; ")
            showToast(L(
                "\(failures.count) of \(results.count) updates had issues: \(summary)",
                "\(results.count) 个更新中有 \(failures.count) 个异常：\(summary)"
            ))
        }
    }

    nonisolated static func shouldTriggerIdleQuotaRefresh(
        hasRunningThreads: Bool,
        lastActivityAt: Date,
        lastQuotaRefreshAt: Date,
        now: Date = Date(),
        idleInterval: TimeInterval = 300
    ) -> Bool {
        guard !hasRunningThreads else { return false }
        return now.timeIntervalSince(lastActivityAt) >= idleInterval
            && now.timeIntervalSince(lastQuotaRefreshAt) >= idleInterval
    }

    private func startQuotaIdleMonitor(coordinator: AgentServicesCoordinator) {
        coordinator.quotaIdleRefreshTask?.cancel()
        coordinator.quotaIdleRefreshTask = Task { [weak self, weak coordinator] in
            if let self, let coordinator {
                await self.runDailyThreadResetsIfNeeded(coordinator: coordinator)
                await self.runCodeBuddyAutoDailyCheckInIfNeeded()
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, let coordinator else { break }
                await self.runDailyThreadResetsIfNeeded(coordinator: coordinator)
                await self.runCodeBuddyAutoDailyCheckInIfNeeded()
                let hasRunning = self.agentWorkspace.threads.contains(where: \.isRunning)
                if Self.shouldTriggerIdleQuotaRefresh(
                    hasRunningThreads: hasRunning,
                    lastActivityAt: coordinator.lastAgentTurnActivityAt,
                    lastQuotaRefreshAt: coordinator.lastQuotaRefreshAt,
                    now: Date()
                ) {
                    coordinator.lastQuotaRefreshAt = Date()
                    await self.refreshVisibleProviderQuotas(forceRefresh: true)
                }
            }
        }
    }

    private func startRelayWakeObserver(coordinator: AgentServicesCoordinator) {
        coordinator.wakeObserverTask?.cancel()
        coordinator.wakeObserverTask = Task { [weak self, weak coordinator] in
            var pendingWakeCheckInTask: Task<Void, Never>?
            defer { pendingWakeCheckInTask?.cancel() }
            let notifications = NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification)
            for await _ in notifications {
                guard !Task.isCancelled, let coordinator else { break }
                let allEntries = await coordinator.orchestration.threadIndexEntries(includeArchived: true)
                await coordinator.relayService.reconcileAgentActivities(entries: allEntries)
                pendingWakeCheckInTask?.cancel()
                pendingWakeCheckInTask = Task { [weak self, weak coordinator] in
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, let self, let coordinator else { return }
                    await self.runDailyThreadResetsIfNeeded(coordinator: coordinator)
                    await self.runCodeBuddyAutoDailyCheckInIfNeeded()
                }
            }
        }
    }

    private func startDayChangedObserver(coordinator: AgentServicesCoordinator) {
        coordinator.dayChangedObserverTask?.cancel()
        coordinator.dayChangedObserverTask = Task { [weak self, weak coordinator] in
            let notifications = NotificationCenter.default.notifications(named: .NSCalendarDayChanged)
            for await _ in notifications {
                guard !Task.isCancelled, let self, let coordinator else { break }
                await self.runDailyThreadResetsIfNeeded(coordinator: coordinator)
            }
        }
    }

    /// Scans all threads opted into daily midnight reset and resets those that are due and currently idle.
    func runDailyThreadResetsIfNeeded(
        coordinator: AgentServicesCoordinator,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) async {
        let entries = await coordinator.orchestration.threadIndexEntries(includeArchived: false)
        let candidateIDs: [UUID] = entries.compactMap { entry in
            guard entry.dailyResetKeepFirstTurnEnabled == true else { return nil }
            let isBusy = entry.isRunning
                || entry.latestTurnStatus == .waitingApproval
                || entry.pendingInputKind != nil
                || (entry.queuedMessageCount ?? 0) > 0
            let decision = ThreadDailyResetPolicy.evaluate(
                enabled: true,
                lastResetDateKey: entry.lastDailyResetDateKey,
                isArchived: entry.isArchived,
                isSettled: entry.isSettled,
                isBusy: isBusy,
                turnCount: entry.turnCount,
                now: now,
                timeZone: timeZone
            )
            switch decision {
            case .resetToFirstTurn, .markAlreadyClean:
                return entry.id
            case .notDue, .deferredWhileBusy:
                return nil
            }
        }
        for threadID in candidateIDs {
            await runDailyThreadResetIfNeeded(
                forThreadID: threadID,
                coordinator: coordinator,
                now: now,
                timeZone: timeZone
            )
        }
    }

    func runDailyThreadResetIfNeeded(
        forThreadID threadID: UUID,
        coordinator: AgentServicesCoordinator,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) async {
        guard coordinator.inFlightDailyResetThreadIDs.insert(threadID).inserted else { return }
        defer { coordinator.inFlightDailyResetThreadIDs.remove(threadID) }
        let previousTurnCount = agentWorkspace.thread(forID: threadID)?.persistedTurnCount ?? 0
        if let updated = await coordinator.orchestration.performScheduledDailyResetIfDue(
            threadID: threadID,
            now: now,
            timeZone: timeZone
        ), updated.turns.count < previousTurnCount {
            agentWorkspace.clearTimelineScrollMemory(for: threadID)
        }
    }

    private func requestConfirmedResetThreadToFirstTurn(
        threadID: UUID,
        coordinator: AgentServicesCoordinator?
    ) {
        guard let coordinator else { return }
        guard let thread = agentWorkspace.thread(forID: threadID) else { return }
        guard thread.persistedTurnCount > 1 else {
            showToast(L("This session only has one turn.", "该会话目前只有第一轮对话。"))
            return
        }
        let isShared = agentWorkspace.sessionSharesByThreadID[threadID]?.isUsable() == true
        var warnings: [String] = [
            L(
                "Removes turn 2 and all subsequent turns, keeping only the first turn.",
                "将清空第 2 轮及之后的所有对话内容，仅保留第 1 轮对话。"
            ),
            L(
                "Local code files will not be modified.",
                "不会修改任何本地代码文件。"
            ),
        ]
        if isShared {
            warnings.append(L(
                "The share link stays valid and visitors will see the reset conversation.",
                "分享链接保持有效，访客刷新后将直接看到清空后的界面。"
            ))
        }
        var request = DialogRequest(
            style: .destructive,
            symbol: "clock.arrow.2.circlepath",
            title: L("Reset to First Turn?", "重置为仅保留首轮？"),
            message: L(
                "Reset \"\(thread.title)\" now so only its first turn remains?",
                "立即重置「\(thread.title)」，仅保留第一轮对话？"
            ),
            warnings: warnings,
            confirmTitle: L("Reset Now", "立即重置")
        )
        request.onConfirm = { [weak self, weak coordinator] in
            Task { @MainActor [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let isDailyResetEnabled = self.agentWorkspace.thread(forID: threadID)?.dailyResetKeepFirstTurnEnabled == true
                let dateKey = isDailyResetEnabled
                    ? ThreadDailyResetPolicy.localDateKey(for: Date())
                    : nil
                do {
                    _ = try await coordinator.orchestration.execute(
                        .resetThreadToFirstTurn(threadID: threadID, recordDailyResetDateKey: dateKey)
                    )
                    self.agentWorkspace.clearTimelineScrollMemory(for: threadID)
                    self.showToast(L("Reset to first turn", "已重置为仅保留首轮"))
                } catch {
                    self.showToast(L("Failed to reset session", "重置会话失败"))
                }
            }
        }
        presentConfirmation(
            request,
            coordinator: coordinator,
            alertStyle: .warning,
            preferredDetachedWindow: activeDetachedConfirmationWindow(coordinator: coordinator)
        )
    }

    private func runCodeBuddyAutoDailyCheckInIfNeeded() async {
        let activeCodeBuddyInstances = agentWorkspace.providerInstances.filter { $0.kind == .codebuddy }
        guard !activeCodeBuddyInstances.isEmpty else { return }
        let validIDs = Set(activeCodeBuddyInstances.map(\.id))
        let enabledInstanceIDs = await CodeBuddyAccountService.shared
            .authenticatedInstanceIDsWithAutoCheckInEnabled()
            .filter { validIDs.contains($0) }
        guard !enabledInstanceIDs.isEmpty else { return }
        for instanceID in enabledInstanceIDs {
            guard !Task.isCancelled else { break }
            let result = await CodeBuddyAccountService.shared.performAutoDailyCheckInIfNeeded(for: instanceID)
            let stillActiveInstance = agentWorkspace.providerInstances.contains { $0.id == instanceID && $0.kind == .codebuddy }
            let stillAuthenticated = await CodeBuddyAccountService.shared.credential(for: instanceID) != nil
            if stillActiveInstance && stillAuthenticated {
                let latestState = await CodeBuddyAccountService.shared.dailyCheckInState(for: instanceID)
                agentWorkspace.codebuddyCheckInStateByInstanceID[instanceID] = latestState
            } else {
                agentWorkspace.codebuddyCheckInStateByInstanceID.removeValue(forKey: instanceID)
            }
            if let result, result.didClaimNewCredits {
                await ProviderQuotaService.shared.clearCodeBuddyRemoteBalanceCache(for: instanceID)
                if let inst = agentWorkspace.providerInstances.first(where: { $0.id == instanceID && $0.kind == .codebuddy }),
                   stillAuthenticated {
                    await refreshProviderQuota(for: inst, forceRefresh: true)
                }
            }
        }
    }

    private func schedulePostTaskQuotaRefresh(
        coordinator: AgentServicesCoordinator,
        preferredSelection: ModelSelection?
    ) {
        coordinator.lastAgentTurnActivityAt = Date()
        coordinator.lastQuotaRefreshAt = Date()
        var targetInstances: [ProviderInstanceConfig] = []
        var seenIDs = Set<String>()
        if let preferredSelection,
           let preferredInst = agentWorkspace.activeInstance(for: preferredSelection),
           seenIDs.insert(preferredInst.id).inserted {
            targetInstances.append(preferredInst)
        }
        let activeSel = agentWorkspace.selectedThread?.modelSelection ?? agentWorkspace.selectedModelSelection
        if let activeInst = agentWorkspace.activeInstance(for: activeSel),
           seenIDs.insert(activeInst.id).inserted {
            targetInstances.append(activeInst)
        }
        guard !targetInstances.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            for inst in targetInstances {
                let modelHint = (preferredSelection?.provider == inst.kind ? preferredSelection?.modelID : nil)
                    ?? (activeSel.provider == inst.kind ? activeSel.modelID : nil)
                await self.refreshProviderQuota(for: inst, preferredModelID: modelHint, forceRefresh: true)
            }
        }
    }

    private func refreshVisibleProviderQuotas(forceRefresh: Bool) async {
        let activeSelection = agentWorkspace.selectedThread?.modelSelection ?? agentWorkspace.selectedModelSelection
        var targetInstances: [ProviderInstanceConfig] = []
        var seenIDs = Set<String>()
        if let activeInst = agentWorkspace.activeInstance(for: activeSelection),
           seenIDs.insert(activeInst.id).inserted {
            targetInstances.append(activeInst)
        }
        for kind in [T3ProviderKind.codex, .claude, .agy] {
            let sel = ModelSelection(provider: kind, modelID: "")
            if let inst = agentWorkspace.activeInstance(for: sel),
               seenIDs.insert(inst.id).inserted {
                targetInstances.append(inst)
            }
        }
        for inst in targetInstances {
            await refreshProviderQuota(for: inst, forceRefresh: forceRefresh)
        }
    }

    /// Synchronizes workspace-local skills and provider slash commands (including Antigravity ACP commands)
    /// immediately whenever the active repo/worktree or selected thread changes.
    func syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: Bool = false) {
        guard !AppEnvironment.isAppStore, let coordinator = agentServices else { return }
        let workspaceRoot = agentWorkspace.activeRepoOrWorktreeRoot
        let workspaceKey = workspaceRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
        let changed = (workspaceKey != coordinator.activeSlashWorkspaceKey) || forceRefreshProviders
        guard changed else { return }
        if workspaceKey != coordinator.activeSlashWorkspaceKey,
           !agentWorkspace.providerSlashCommandsByProvider.isEmpty {
            agentWorkspace.providerSlashCommandsByProvider = [:]
        }
        coordinator.activeSlashWorkspaceKey = workspaceKey
        coordinator.workspaceSlashSyncTask?.cancel()

        let cwdURL = workspaceRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        coordinator.workspaceSlashSyncTask = Task { [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            await self.reloadSkillsIntoViewModel()
            guard !Task.isCancelled else { return }

            let configs = await ProviderRegistry.shared.loadConfigs()
            let cachedCommands = await ProviderRegistry.shared.cachedSlashCommands(for: configs, cwd: cwdURL)
            guard !Task.isCancelled else { return }
            let stillSameAfterCache = (self.agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? "") == workspaceKey
            guard stillSameAfterCache else { return }
            if self.agentWorkspace.providerSlashCommandsByProvider != cachedCommands {
                self.agentWorkspace.providerSlashCommandsByProvider = cachedCommands
            }

            let enabledConfigs = configs.filter(\.isEnabled)
            var fetchedByProvider: [T3ProviderKind: [ProviderSlashCommandDescriptor]] = [:]
            await withTaskGroup(of: (T3ProviderKind, [ProviderSlashCommandDescriptor]).self) { group in
                for cfg in enabledConfigs {
                    group.addTask {
                        let cmds = await ProviderRegistry.shared.listSlashCommands(
                            for: cfg.kind,
                            config: cfg,
                            cwd: cwdURL,
                            forceRefresh: forceRefreshProviders
                        )
                        return (cfg.kind, cmds)
                    }
                }
                for await (kind, cmds) in group where !cmds.isEmpty {
                    let existing = fetchedByProvider[kind] ?? []
                    fetchedByProvider[kind] = ProviderRegistry.ProviderCommandDiscovery.merge([existing, cmds])
                }
            }
            guard !Task.isCancelled else { return }
            let stillSameAfterFetch = (self.agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? "") == workspaceKey
            guard stillSameAfterFetch else { return }
            _ = coordinator
            if self.agentWorkspace.providerSlashCommandsByProvider != fetchedByProvider {
                self.agentWorkspace.providerSlashCommandsByProvider = fetchedByProvider
            }
        }
    }

    /// Fetches rate limits or custom usage JSON for `instance` and updates `agentWorkspace.quotaByInstanceID`.
    func refreshProviderQuota(
        for instance: ProviderInstanceConfig,
        preferredModelID: String? = nil,
        forceRefresh: Bool = false
    ) async {
        guard !AppEnvironment.isAppStore else { return }
        let activeSel = agentWorkspace.selectedThread?.modelSelection ?? agentWorkspace.selectedModelSelection
        let resolvedModelID = ProviderInstanceConfig.nonEmpty(preferredModelID)
            ?? (activeSel.provider == instance.kind ? ProviderInstanceConfig.nonEmpty(activeSel.modelID) : nil)
        if !forceRefresh,
           instance.kind != .codebuddy,
           let cached = await ProviderQuotaService.shared.cachedSnapshot(for: instance.id) {
            agentWorkspace.quotaByInstanceID[instance.id] = cached
        }
        guard !agentWorkspace.refreshingQuotaInstanceIDs.contains(instance.id) else { return }
        agentWorkspace.refreshingQuotaInstanceIDs.insert(instance.id)
        defer { agentWorkspace.refreshingQuotaInstanceIDs.remove(instance.id) }
        let snap = await ProviderQuotaService.shared.fetchQuota(
            for: instance,
            preferredModelID: resolvedModelID,
            forceRefresh: forceRefresh
        )
        agentWorkspace.quotaByInstanceID[instance.id] = snap
        agentServices?.lastQuotaRefreshAt = Date()
        if instance.kind == .codebuddy {
            let promos = await CodeBuddyAccountService.shared.cachedPromotions(for: instance.id)
            if !promos.isEmpty {
                await refreshModels(for: .codebuddy, forceRefresh: false)
            }
        }
    }

    /// Refreshes discovered models and slash commands for `provider` (used by unified model menus).
    func refreshProviderModels(for provider: T3ProviderKind, forceRefresh: Bool = true) async {
        guard !AppEnvironment.isAppStore else { return }
        if agentWorkspace.providerInstances.isEmpty {
            let configs = await ProviderRegistry.shared.loadConfigs()
            agentWorkspace.providerInstances = configs
        }
        await refreshModels(for: provider, forceRefresh: forceRefresh)
    }

    private func refreshModels(for provider: T3ProviderKind, forceRefresh: Bool = false) async {
        let targetWorkspaceKey = agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
        let cwd = agentWorkspace.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let configs = await ProviderRegistry.shared.loadConfigs()
        var discoveredCommandGroups: [[ProviderSlashCommandDescriptor]] = []
        for cfg in configs where cfg.isEnabled && cfg.kind == provider {
            _ = try? await ProviderRegistry.shared.listModels(
                for: provider,
                config: cfg,
                cwd: cwd,
                forceRefresh: forceRefresh
            )
            let cmds = await ProviderRegistry.shared.listSlashCommands(
                for: provider,
                config: cfg,
                cwd: cwd,
                forceRefresh: forceRefresh
            )
            if !cmds.isEmpty {
                discoveredCommandGroups.append(cmds)
            }
        }
        let latest = await ProviderRegistry.shared.cachedModels(for: configs)
        if !latest.isEmpty {
            agentWorkspace.availableModels = latest
        }
        let mergedCommands = ProviderRegistry.ProviderCommandDiscovery.merge(discoveredCommandGroups)
        let currentWorkspaceKey = agentWorkspace.activeRepoOrWorktreeRoot.map { Self.canonicalWorktreeKey(for: $0) } ?? ""
        if currentWorkspaceKey == targetWorkspaceKey, !mergedCommands.isEmpty {
            agentWorkspace.providerSlashCommandsByProvider[provider] = mergedCommands
        }
    }

    private func refreshSchedulesSkillsAndTCC() async {
        agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
        await reloadSkillsIntoViewModel()
        agentWorkspace.tccPermissions = await MacDeviceService.shared.probeTCCPermissions()
    }

    private func reloadSkillsIntoViewModel() async {
        let disabled = Set(settings.disabledSkillIDs)
        let repo = agentWorkspace.activeRepoOrWorktreeRoot
        let targetRepoKey = repo.map(Self.canonicalWorktreeKey(for:)) ?? ""
        var list = await SkillRegistry.shared.listSkills(repoRootPath: repo)
        let currentRepoKeyAfterSkills = agentWorkspace.activeRepoOrWorktreeRoot.map(Self.canonicalWorktreeKey(for:)) ?? ""
        guard currentRepoKeyAfterSkills == targetRepoKey else { return }

        for idx in list.indices {
            list[idx].isEnabled = !disabled.contains(list[idx].id)
        }
        if agentWorkspace.discoveredSkills != list {
            agentWorkspace.discoveredSkills = list
        }

        let personas = await SkillRegistry.shared.listPersonas(repoRootPath: repo)
        let currentRepoKeyAfterPersonas = agentWorkspace.activeRepoOrWorktreeRoot.map(Self.canonicalWorktreeKey(for:)) ?? ""
        guard currentRepoKeyAfterPersonas == targetRepoKey else { return }

        if agentWorkspace.availablePersonas != personas {
            agentWorkspace.availablePersonas = personas
        }
        let targetPersonaID: String = {
            if let saved = settings.defaultAgentPersonaID {
                if AgentPersonaDefinition.isNoneID(saved) {
                    return AgentPersonaDefinition.noneID
                }
                if personas.contains(where: { $0.id == saved }) {
                    return saved
                }
            }
            return personas.first(where: \.isDefault)?.id ?? "soul-engineer"
        }()
        if agentWorkspace.selectedPersonaID != targetPersonaID {
            agentWorkspace.selectedPersonaID = targetPersonaID
        }
    }

    func refreshAgentWorkspaceFiles(force: Bool = false) {
        guard let rootPath = agentWorkspace.activeRepoOrWorktreeRoot else {
            agentWorkspace.workspaceFiles = []
            lastWorkspaceFilesRootKey = nil
            return
        }
        let targetKey = Self.canonicalWorktreeKey(for: rootPath)
        let now = Date()
        if !force,
           lastWorkspaceFilesRootKey == targetKey,
           !agentWorkspace.workspaceFiles.isEmpty,
           now.timeIntervalSince(lastWorkspaceFilesRefreshAt) < 10 {
            return
        }
        lastWorkspaceFilesRootKey = targetKey
        lastWorkspaceFilesRefreshAt = now
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        Task.detached(priority: .utility) {
            let files = await Self.resolveWorkspaceFiles(in: rootURL)
            await MainActor.run { [weak self] in
                guard let self,
                      let currentRoot = self.agentWorkspace.activeRepoOrWorktreeRoot,
                      Self.canonicalWorktreeKey(for: currentRoot) == targetKey else {
                    return
                }
                if self.agentWorkspace.workspaceFiles != files {
                    self.agentWorkspace.workspaceFiles = files
                }
            }
        }
    }

    /// Indexes all repository workspace files (`tracked` + `untracked` + `.gitignore`d, matching Cmd-P and the file tree) with a non-git directory fallback.
    nonisolated static func resolveWorkspaceFiles(in rootURL: URL, maxFiles: Int = 100_000) async -> [String] {
        let gitFiles = await Git.listFiles(in: rootURL, includeIgnored: true)
        if !gitFiles.isEmpty {
            let bounded = gitFiles.count > maxFiles ? Array(gitFiles.prefix(maxFiles)) : gitFiles
            return bounded.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }

        // Non-git fallback (or brand-new empty git index before initial commit with no tracked files yet).
        let ignoredDirs: Set<String> = [".git", ".hg", ".svn", "node_modules", ".build", "DerivedData", "Pods", ".next", "dist"]
        let standardizedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = standardizedRoot.path.hasSuffix("/") ? standardizedRoot.path : standardizedRoot.path + "/"
        var fallback: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: standardizedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            if ignoredDirs.contains(name) {
                enumerator.skipDescendants()
                continue
            }
            if name == ".DS_Store" { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true {
                if vals?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            if vals?.isDirectory == true { continue }
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(rootPrefix) else { continue }
            let relative = String(path.dropFirst(rootPrefix.count))
            if !relative.isEmpty {
                fallback.append(relative)
                if fallback.count >= maxFiles { break }
            }
        }
        return fallback.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func presentAgentAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            var added: [ChatAttachment] = []
            for url in panel.urls {
                if AgentAttachmentImageStore.isImageAttachmentURL(url),
                   let persisted = AgentAttachmentImageStore.persistExistingImageFile(at: url) {
                    self.agentWorkspace.pendingAttachments.append(persisted)
                    added.append(persisted)
                } else {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let byteSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                    let attachment = ChatAttachment(
                        kind: AgentAttachmentImageStore.isImageAttachmentURL(url) ? .image : .file,
                        name: url.lastPathComponent,
                        path: url.path,
                        mimeType: AgentAttachmentImageStore.isImageAttachmentURL(url)
                            ? AgentAttachmentImageStore.mimeType(forExtension: url.pathExtension)
                            : nil,
                        byteSize: byteSize
                    )
                    self.agentWorkspace.pendingAttachments.append(attachment)
                    added.append(attachment)
                }
            }
            self.agentWorkspace.warnIfCodexSteeringWithImages(added)
        }
    }

    private func configureScheduler(coordinator: AgentServicesCoordinator) async {
        await SchedulerService.shared.setExecutionHandler { [weak self, weak coordinator] task in
            guard !AppEnvironment.isAppStore else {
                return ScheduledTaskRunOutcome(succeeded: false, statusLabel: "disabled-appstore", errorMessage: "Disabled in App Store")
            }
            guard let self, let coordinator else {
                return ScheduledTaskRunOutcome(succeeded: false, statusLabel: "deallocated", errorMessage: "AppStore unavailable")
            }
            return await self.executeScheduledTask(task, coordinator: coordinator)
        }
        await SchedulerService.shared.setCancellationHandler { [weak coordinator] task in
            guard let coordinator else { return }
            let activeThreadID = await MainActor.run {
                coordinator.activeScheduledTaskThreadIDs[task.id] ?? task.targetThreadID
            }
            if let threadID = activeThreadID {
                _ = try? await coordinator.orchestration.execute(.interruptRun(threadID: threadID, clearQueue: false))
            }
        }
        await SchedulerService.shared.start()
    }

    /// Collects root thread IDs together with cascading descendant threads for settle or delete guards.
    static func collectCascadingThreadIDs(
        from rootIDs: [UUID],
        in threads: [AgentThreadRecord],
        includeSideChat: Bool,
        includeReviewChildren: Bool,
        includeArchived: Bool
    ) -> [UUID] {
        var visited = Set<UUID>()
        var ordered: [UUID] = []
        for id in rootIDs where visited.insert(id).inserted {
            ordered.append(id)
        }
        var byID: [UUID: AgentThreadRecord] = [:]
        byID.reserveCapacity(threads.count)
        for thread in threads {
            byID[thread.id] = thread
        }

        var cursor = 0
        while cursor < ordered.count {
            let currentParentID = ordered[cursor]
            cursor += 1
            if let parentRecord = byID[currentParentID] {
                for entry in parentRecord.subagentEntries {
                    if let childID = entry.childThreadID,
                       let child = byID[childID],
                       (includeArchived || !child.isArchived),
                       visited.insert(childID).inserted {
                        ordered.append(childID)
                    }
                }
            }
            for candidate in threads where includeArchived || !candidate.isArchived {
                let isSubagentChild = candidate.origin == .subagent && candidate.parentThreadID == currentParentID
                let isSideChatChild = includeSideChat && candidate.origin == .sideChat && candidate.parentThreadID == currentParentID
                let isReviewChild = includeReviewChildren && candidate.reviewSourceThreadID == currentParentID
                if (isSubagentChild || isSideChatChild || isReviewChild) && visited.insert(candidate.id).inserted {
                    ordered.append(candidate.id)
                }
            }
        }
        return ordered
    }

    private func collectCascadingThreadIDs(
        from rootIDs: [UUID],
        includeSideChat: Bool,
        includeReviewChildren: Bool,
        includeArchived: Bool
    ) -> [UUID] {
        Self.collectCascadingThreadIDs(
            from: rootIDs,
            in: agentWorkspace.threads,
            includeSideChat: includeSideChat,
            includeReviewChildren: includeReviewChildren,
            includeArchived: includeArchived
        )
    }

    private func performSetThreadSettled(
        threadID: UUID,
        coordinator: AgentServicesCoordinator?
    ) {
        let settleTargetIDs = collectCascadingThreadIDs(
            from: [threadID],
            includeSideChat: false,
            includeReviewChildren: true,
            includeArchived: false
        )
        let now = Date()
        let targetSet = Set(settleTargetIDs)
        // Optimistically mark the target thread and its descendant subagent/session-review children
        // as settled in memory so session-scoped reviews never briefly flash into the top-level active list.
        for id in settleTargetIDs {
            agentWorkspace.clearTimelineScrollMemory(for: id)
            agentWorkspace.timelineVisibleWindowByThreadID.removeValue(forKey: id)
            removeAgentSessionFromNavigationHistory(threadID: id)
        }
        for idx in agentWorkspace.threads.indices where targetSet.contains(agentWorkspace.threads[idx].id) {
            agentWorkspace.threads[idx].settledOverride = .settled
            agentWorkspace.threads[idx].settledAt = now
            agentWorkspace.threads[idx].hasUnread = false
            agentWorkspace.threads[idx].isRunning = false
            agentWorkspace.threads[idx].queuedMessages.removeAll()
        }
        guard let coordinator else { return }
        Task {
            _ = try? await coordinator.orchestration.execute(.setThreadSettled(threadID: threadID, settled: true))
        }
    }

    private func activeDetachedConfirmationWindow(
        coordinator: AgentServicesCoordinator?
    ) -> NSWindow? {
        guard agentWorkspace.layoutMode == .detachedWindow,
              let detachedWindow = coordinator?.detachedWindowController?.window,
              detachedWindow.isVisible,
              !detachedWindow.isMiniaturized,
              NSApp.keyWindow === detachedWindow else {
            return nil
        }
        return detachedWindow
    }

    /// Presents a confirmation dialog in the detached Agent window (when it is the active visible key window,
    /// or when continuing a chained confirmation sheet on the same visible window) or falls back to `self.ask`.
    private func presentConfirmation(
        _ request: DialogRequest,
        coordinator: AgentServicesCoordinator?,
        alertStyle: NSAlert.Style = .warning,
        preferredDetachedWindow: NSWindow? = nil
    ) {
        let targetDetachedWindow: NSWindow?
        if let preferredDetachedWindow {
            targetDetachedWindow = (preferredDetachedWindow.isVisible && !preferredDetachedWindow.isMiniaturized)
                ? preferredDetachedWindow
                : nil
        } else {
            targetDetachedWindow = activeDetachedConfirmationWindow(coordinator: coordinator)
        }
        if let detachedWindow = targetDetachedWindow {
            var detailParts: [String] = []
            if !request.message.isEmpty {
                detailParts.append(request.message)
            }
            if !request.warnings.isEmpty {
                detailParts.append(request.warnings.joined(separator: "\n"))
            }
            if !request.items.isEmpty {
                var list = request.items.prefix(5).map { item in
                    item.detail.isEmpty ? "• \(item.title)" : "• \(item.title) (\(item.detail))"
                }.joined(separator: "\n")
                let remaining = request.hiddenCount + max(0, request.items.count - 5)
                if remaining > 0 {
                    list += "\n" + L("…and \(remaining) more", "……以及其余 \(remaining) 个会话")
                }
                detailParts.append(list)
            }

            let alert = NSAlert()
            alert.alertStyle = alertStyle
            alert.messageText = request.title
            alert.informativeText = detailParts.joined(separator: "\n\n")
            alert.addButton(withTitle: request.confirmTitle)
            if let cancelTitle = request.cancelTitle {
                alert.addButton(withTitle: cancelTitle)
            }
            if request.style == .destructive {
                alert.buttons.first?.hasDestructiveAction = true
            }
            let onConfirm = request.onConfirm
            let onCancel = request.onCancel
            alert.beginSheetModal(for: detachedWindow) { [weak detachedWindow] response in
                Task { @MainActor in
                    guard detachedWindow?.isVisible == true else { return }
                    if response == .alertFirstButtonReturn {
                        onConfirm()
                    } else {
                        onCancel()
                    }
                }
            }
            return
        }
        self.ask(request)
    }

    private func requestConfirmedSettleSharedThread(
        threadID: UUID,
        shareSummary: SessionShareLifecycleGuard.SharedThreadsSummary,
        coordinator: AgentServicesCoordinator?
    ) {
        let primaryTitle = agentWorkspace.thread(forID: threadID)?.title
            ?? L("Untitled Thread", "未命名会话")
        let copy = SessionShareLifecycleGuard.settleConfirmationCopy(
            threadTitle: primaryTitle,
            primaryThreadID: threadID,
            summary: shareSummary
        )
        let sharedTargets: [AgentThreadRecord] = shareSummary.sharedThreadIDs.compactMap { id in
            agentWorkspace.thread(forID: id)
        }
        let dialogItems: [DialogRequest.Item] = sharedTargets.prefix(6).map { record in
            let visitors = shareSummary.visitorCount(for: record.id)
            return DialogRequest.Item(
                title: record.title,
                detail: L("Shared · \(visitors) participant(s)", "共享中 · \(visitors) 人"),
                symbol: "person.2.wave.2.fill"
            )
        }
        let hiddenCount = max(0, shareSummary.sharedThreadCount - dialogItems.count)

        var request = DialogRequest(
            style: .caution,
            symbol: "person.2.wave.2.fill",
            title: copy.title,
            message: copy.message,
            warnings: [copy.warning],
            items: dialogItems,
            hiddenCount: hiddenCount,
            confirmTitle: copy.confirmTitle
        )
        request.onConfirm = { [weak self, weak coordinator] in
            self?.performSetThreadSettled(threadID: threadID, coordinator: coordinator)
        }
        presentConfirmation(request, coordinator: coordinator, alertStyle: .warning)
    }

    private func requestConfirmedDeleteThreads(_ rawThreadIDs: [UUID], coordinator: AgentServicesCoordinator?) {
        var seen = Set<UUID>()
        let threadIDs = rawThreadIDs.filter { seen.insert($0).inserted }
        guard !threadIDs.isEmpty else { return }

        let targets: [AgentThreadRecord] = threadIDs.compactMap { id in
            agentWorkspace.thread(forID: id)
        }
        let count = threadIDs.count
        let cascadingDeleteIDs = collectCascadingThreadIDs(
            from: threadIDs,
            includeSideChat: true,
            includeReviewChildren: false,
            includeArchived: true
        )
        let hasRunning = targets.contains(where: \.isRunning)
        let shareSummary = SessionShareLifecycleGuard.summarizeSharedThreads(
            threadIDs: cascadingDeleteIDs,
            sharesByThreadID: agentWorkspace.sessionSharesByThreadID
        )
        let isPrimaryShared = count == 1 && shareSummary.visitorCountByThreadID[threadIDs[0]] != nil
        let shareWarning = SessionShareLifecycleGuard.deleteWarningText(
            for: shareSummary,
            isSinglePrimaryTarget: count == 1,
            isPrimaryShared: isPrimaryShared
        )
        let providerNames: [String] = {
            var unique: [String] = []
            for t in targets {
                let name = t.modelSelection.provider.displayName
                if !unique.contains(name) {
                    unique.append(name)
                }
            }
            return unique
        }()
        let providerSummary = providerNames.isEmpty
            ? L("Antigravity / Codex / Claude", "Antigravity / Codex / Claude")
            : providerNames.joined(separator: " / ")

        let firstTitle: String
        if shareSummary.hasSharedThreads {
            firstTitle = count == 1
                ? (isPrimaryShared
                    ? L("Delete Shared Thread?", "删除共享中的会话？")
                    : L("Delete Thread (Includes Shared Child)?", "删除此会话（含共享中的子会话）？"))
                : L("Delete \(count) Threads (Includes Shared)?", "删除选中的 \(count) 个会话（含共享中）？")
        } else {
            firstTitle = count == 1
                ? L("Delete Thread?", "删除此会话？")
                : L("Delete \(count) Threads?", "删除选中的 \(count) 个会话？")
        }
        let firstMessage = count == 1
            ? L(
                "This will permanently delete this conversation, its temporary files, and the underlying \(providerSummary) session.",
                "将永久删除此会话的对话记录、中间临时文件，以及底层 \(providerSummary) 工具端会话。"
            )
            : L(
                "This will permanently delete \(count) conversations, their temporary files, and the underlying \(providerSummary) sessions.",
                "将永久删除这 \(count) 个会话的对话记录、中间临时文件，以及底层 \(providerSummary) 工具端会话。"
            )

        let secondTitle = count == 1
            ? L("Confirm Permanent Deletion", "二次确认：彻底删除此会话？")
            : L("Confirm Permanent Deletion (\(count) Threads)", "二次确认：彻底删除这 \(count) 个会话？")
        let secondMessage = L(
            "This action cannot be undone. Local chat history and agent-side sessions (\(providerSummary)) will be erased immediately.",
            "此操作不可恢复，本地对话记录及底层工具端会话（\(providerSummary)）将立即彻底清除，确认继续吗？"
        )

        let baseWarnings = shareWarning.map { [$0] } ?? []
        let warnings = baseWarnings + (hasRunning ? [
            L("Includes active running session(s). They will be stopped immediately.", "包含正在运行中的会话，删除时将立即中止执行。"),
        ] : [])
        let secondWarnings = baseWarnings + [
            L("Deletes both DiffCode records and agent-side sessions (\(providerSummary)).", "将同时删除 DiffCode 记录及工具端（\(providerSummary)）原生会话。"),
        ]

        // Include any shared cascading child threads not already in top-level targets so the user sees what is shared.
        let topTargetIDs = Set(targets.map(\.id))
        let extraSharedChildren: [AgentThreadRecord] = shareSummary.sharedThreadIDs
            .filter { !topTargetIDs.contains($0) }
            .compactMap { agentWorkspace.thread(forID: $0) }
        let displayTargets = targets + extraSharedChildren
        let dialogItems: [DialogRequest.Item] = displayTargets.prefix(6).map { record in
            if let visitors = shareSummary.visitorCountByThreadID[record.id] {
                return DialogRequest.Item(
                    title: record.title,
                    detail: "\(record.modelSelection.provider.displayName) · "
                        + L("Shared (\(visitors))", "共享中（\(visitors)人）"),
                    symbol: "person.2.wave.2.fill"
                )
            }
            return DialogRequest.Item(
                title: record.title,
                detail: record.modelSelection.provider.displayName,
                symbol: record.isSettled ? "checkmark.circle" : "bubble.left.and.text.bubble.right"
            )
        }
        let hiddenCount = max(0, max(count, displayTargets.count) - dialogItems.count)

        let initialDetachedWindow = activeDetachedConfirmationWindow(coordinator: coordinator)
        var firstRequest = DialogRequest(
            style: .destructive,
            symbol: shareSummary.hasSharedThreads ? "person.2.wave.2.fill" : "trash",
            title: firstTitle,
            message: firstMessage,
            warnings: warnings,
            items: dialogItems,
            hiddenCount: hiddenCount,
            confirmTitle: L("Continue", "继续删除")
        )
        firstRequest.onConfirm = { [weak self, weak coordinator, weak initialDetachedWindow] in
            Task { @MainActor [weak self, weak coordinator, weak initialDetachedWindow] in
                guard let self else { return }
                var secondRequest = DialogRequest(
                    style: .destructive,
                    symbol: "exclamationmark.triangle.fill",
                    title: secondTitle,
                    message: secondMessage,
                    warnings: secondWarnings,
                    items: dialogItems,
                    hiddenCount: hiddenCount,
                    confirmTitle: L("Delete Permanently", "彻底删除")
                )
                secondRequest.onConfirm = { [weak self, weak coordinator] in
                    self?.performConfirmedDeleteThreads(threadIDs, coordinator: coordinator)
                }
                self.presentConfirmation(
                    secondRequest,
                    coordinator: coordinator,
                    alertStyle: .critical,
                    preferredDetachedWindow: initialDetachedWindow
                )
            }
        }
        presentConfirmation(
            firstRequest,
            coordinator: coordinator,
            alertStyle: .warning,
            preferredDetachedWindow: initialDetachedWindow
        )
    }

    private func performConfirmedDeleteThreads(_ threadIDs: [UUID], coordinator: AgentServicesCoordinator?) {
        guard let coordinator else { return }
        for threadID in threadIDs {
            agentWorkspace.clearUnsentInput(for: threadID)
            agentWorkspace.clearTimelineScrollMemory(for: threadID)
            removeAgentSessionFromNavigationHistory(threadID: threadID)
        }
        Task { @MainActor [weak self, weak coordinator] in
            guard let coordinator else { return }
            var deletedCount = 0
            for threadID in threadIDs {
                do {
                    _ = try await coordinator.orchestration.execute(.deleteThread(threadID: threadID))
                    deletedCount += 1
                    self?.agentWorkspace.forgetRememberedSideChat(threadID: threadID)
                    if self?.agentWorkspace.activeSideChatThreadID == threadID
                        || self?.agentWorkspace.activeSideChatThread?.parentThreadID == threadID
                        || self?.agentWorkspace.pendingSideChatDraft?.parentThreadID == threadID {
                        self?.agentWorkspace.closeSideChat()
                    }
                } catch {
                    continue
                }
            }
            if deletedCount > 0 {
                self?.agentWorkspace.showStandaloneToast(
                    deletedCount == 1
                        ? L("Deleted thread and agent session", "已彻底删除会话及工具端会话")
                        : L("Deleted \(deletedCount) threads and agent sessions", "已彻底删除 \(deletedCount) 个会话及工具端会话"),
                    duration: 3.0
                )
            }
        }
    }

    private func collectActiveDraftScratchPaths() -> Set<String> {
        var paths = Set<String>()
        for draft in agentWorkspace.draftThreads {
            if let wt = draft.worktreePath, Self.isScratchWorkspacePath(wt) {
                paths.insert(wt)
            }
        }
        if let pending = agentWorkspace.pendingDraft,
           let wt = pending.worktreePath,
           Self.isScratchWorkspacePath(wt) {
            paths.insert(wt)
        }
        return paths
    }

    /// Runs a single safe background maintenance pass: orphan attachments (24h grace), settled-thread intermediates,
    /// expired checkpoints (>30d), unreferenced `/tmp/dif-scratch-*` dirs (>1h), and dead-PID crash temp leftovers.
    func runSafeMaintenanceCleanupPass(
        coordinator: AgentServicesCoordinator,
        attachmentGraceInterval: TimeInterval = 24 * 60 * 60,
        scratchMinAgeSeconds: TimeInterval = 3600
    ) async -> (orphanAttachments: Int, settledThreads: Int, expiredCheckpoints: Int, orphanScratchDirs: Int, orphanTempItems: Int) {
        guard !coordinator.isRunningMaintenanceCleanup else {
            return (0, 0, 0, 0, 0)
        }
        coordinator.isRunningMaintenanceCleanup = true
        defer { coordinator.isRunningMaintenanceCleanup = false }

        let inMemoryPaths = agentWorkspace.collectReferencedAttachmentPaths()
        let threadsDir = DiffCodeStoragePaths.appSupportDirectoryURL.appendingPathComponent("threads", isDirectory: true)
        let draftFile = AgentDraftStorage.defaultFileURL
        let attachmentsDir = AgentAttachmentImageStore.defaultStorageDirectory()

        var removedAttachments = 0
        let hasAttachmentCandidates = await Task.detached(priority: .utility) {
            Self.hasOrphanAttachmentCandidates(
                in: attachmentsDir,
                excluding: inMemoryPaths,
                graceInterval: attachmentGraceInterval
            )
        }.value
        if hasAttachmentCandidates,
           let diskPaths = await Self.scanPersistedAttachmentPathsOffMain(
            threadsDirectory: threadsDir,
            draftFileURL: draftFile,
            attachmentsDirectory: attachmentsDir
        ) {
            let allReferenced = inMemoryPaths.union(diskPaths)
            removedAttachments = await AgentAttachmentImageStore.cleanupOrphanedAttachments(
                in: attachmentsDir,
                referencedPaths: allReferenced,
                graceInterval: attachmentGraceInterval
            )
        }
        guard !Task.isCancelled else { return (removedAttachments, 0, 0, 0, 0) }
        let settledCount = await coordinator.orchestration.cleanupIntermediateFilesForAllSettledThreads()
        guard !Task.isCancelled else { return (removedAttachments, settledCount, 0, 0, 0) }
        let expiredCheckpoints = await coordinator.orchestration.pruneExpiredCheckpointsOnDemand()
        guard !Task.isCancelled else { return (removedAttachments, settledCount, expiredCheckpoints, 0, 0) }
        let activeDraftScratchPaths = collectActiveDraftScratchPaths()
        let orphanScratchDirs = await coordinator.orchestration.cleanupUnreferencedScratchWorkspaces(
            activeDraftPaths: activeDraftScratchPaths,
            minAgeSeconds: scratchMinAgeSeconds
        )
        guard !Task.isCancelled else { return (removedAttachments, settledCount, expiredCheckpoints, orphanScratchDirs, 0) }
        let orphanTempItems = await Task.detached(priority: .utility) {
            DiffLoader.cleanupOrphanedTempItems()
        }.value
        return (removedAttachments, settledCount, expiredCheckpoints, orphanScratchDirs, orphanTempItems)
    }

    private func scheduleIdleOrphanAttachmentCleanup(coordinator: AgentServicesCoordinator) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        coordinator.orphanAttachmentCleanupTask?.cancel()
        coordinator.orphanAttachmentCleanupTask = Task { [weak self, weak coordinator] in
            // Initial idle pass 8 seconds after launch, then repeat every 6 hours for long-running sessions.
            let initialDelayNS: UInt64 = 8_000_000_000
            let repeatIntervalNS: UInt64 = 6 * 3600 * 1_000_000_000
            var delay = initialDelayNS
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: delay)
                delay = repeatIntervalNS
                guard !Task.isCancelled, let self, let coordinator else { return }
                _ = await self.runSafeMaintenanceCleanupPass(coordinator: coordinator)
            }
        }
    }

    /// Cheap preflight check determining whether `attachmentsDirectory` contains any regular file
    /// older than `graceInterval` that is not already referenced in memory. When `false`, the full
    /// `threads/` directory scan can be skipped completely with zero thread file I/O.
    nonisolated static func hasOrphanAttachmentCandidates(
        in attachmentsDirectory: URL,
        excluding inMemoryReferencedPaths: Set<String>,
        graceInterval: TimeInterval,
        now: Date = Date()
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: attachmentsDirectory.path),
              let urls = try? fm.contentsOfDirectory(
                at: attachmentsDirectory,
                includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ),
              !urls.isEmpty else {
            return false
        }
        let normalizedInMemory = Set(
            inMemoryReferencedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        )
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]),
                  values.isRegularFile == true else {
                continue
            }
            let canonicalPath = url.standardizedFileURL.path
            if normalizedInMemory.contains(canonicalPath) {
                continue
            }
            let newestDate = max(
                values.contentModificationDate ?? .distantPast,
                values.creationDate ?? .distantPast
            )
            if graceInterval > 0, now.timeIntervalSince(newestDate) < graceInterval {
                continue
            }
            return true
        }
        return false
    }

    /// Scans raw bytes of persisted thread and draft JSON files for references under `agent-attachments/`
    /// using zero-copy `withUnsafeBytes` + `autoreleasepool` without copying files onto the Swift heap or
    /// JSON-decoding lazy-loaded history records into memory. Returns `nil` if the threads directory
    /// cannot be reliably enumerated so GC never deletes files on a transient I/O error.
    nonisolated static func scanPersistedAttachmentPathsOffMain(
        threadsDirectory: URL,
        draftFileURL: URL,
        attachmentsDirectory: URL
    ) async -> Set<String>? {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var referenced = Set<String>()
            let baseDirPath = attachmentsDirectory.standardizedFileURL.path
            let prefix = Array("agent-attachments".utf8)
            let prefixCount = prefix.count
            let prefixFirst = prefix[0]

            func scanData(_ data: Data) {
                data.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                    let count = rawBuffer.count
                    // Minimum match is "agent-attachments/" (prefixCount + 1) + 1 filename char.
                    guard count > prefixCount + 1 else { return }
                    var i = 0
                    let maxStart = count - prefixCount - 1
                    while i <= maxStart {
                        if base[i] == prefixFirst {
                            var matched = true
                            var j = 1
                            while j < prefixCount {
                                if base[i + j] != prefix[j] {
                                    matched = false
                                    break
                                }
                                j += 1
                            }
                            if matched {
                                let afterPrefix = i + prefixCount
                                let nameStart: Int?
                                if base[afterPrefix] == 0x2F { // '/'
                                    nameStart = afterPrefix + 1
                                } else if base[afterPrefix] == 0x5C, // '\\'
                                          afterPrefix + 1 < count,
                                          base[afterPrefix + 1] == 0x2F { // '/'
                                    nameStart = afterPrefix + 2
                                } else {
                                    nameStart = nil
                                }
                                if let start = nameStart, start < count {
                                    var end = start
                                    while end < count {
                                        let b = base[end]
                                        if b == 0x22 || b == 0x5C || b == 0x0A || b == 0x0D || b == 0x20 || b == 0x09 || b == 0x3C || b == 0x3E {
                                            break
                                        }
                                        end += 1
                                    }
                                    if end > start {
                                        let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: end - start)
                                        let filename = String(decoding: slice, as: UTF8.self)
                                        if !filename.isEmpty,
                                           !filename.contains(".."),
                                           !filename.contains("/") {
                                            referenced.insert(baseDirPath + "/" + filename)
                                        }
                                    }
                                    i = end
                                    continue
                                }
                            }
                        }
                        i += 1
                    }
                }
            }

            func scanFile(_ fileURL: URL) -> Bool {
                autoreleasepool {
                    guard let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) else {
                        return false
                    }
                    scanData(data)
                    return true
                }
            }

            func scanCompressedFile(_ fileURL: URL) -> Bool {
                autoreleasepool {
                    guard let compressed = try? Data(contentsOf: fileURL),
                          let raw = try? ThreadCompression.decompress(compressed) else {
                        return false
                    }
                    scanData(raw)
                    return true
                }
            }

            if fm.fileExists(atPath: threadsDirectory.path) {
                guard let urls = try? fm.contentsOfDirectory(
                    at: threadsDirectory,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    return nil
                }
                var compressedURLs: [URL] = []
                var indexURL: URL?
                for url in urls {
                    if Task.isCancelled { return nil }
                    let name = url.lastPathComponent
                    if name == "index.json" {
                        indexURL = url
                    } else if name.hasSuffix(ThreadStore.compressedThreadSuffix) {
                        compressedURLs.append(url)
                    } else if url.pathExtension == "json" {
                        guard scanFile(url) else { return nil }
                    }
                }
                var indexCoversCompressedAttachments = false
                if let indexURL {
                    guard scanFile(indexURL) else { return nil }
                    if let indexData = try? Data(contentsOf: indexURL),
                       let obj = try? JSONSerialization.jsonObject(with: indexData) as? [String: Any],
                       let version = obj["version"] as? Int,
                       version >= ThreadIndexEntry.currentSchemaVersion {
                        indexCoversCompressedAttachments = true
                    }
                }
                if !compressedURLs.isEmpty && !indexCoversCompressedAttachments {
                    for url in compressedURLs {
                        if Task.isCancelled { return nil }
                        guard scanCompressedFile(url) else { return nil }
                    }
                }
            }
            if fm.fileExists(atPath: draftFileURL.path) {
                guard scanFile(draftFileURL) else { return nil }
            }
            return referenced
        }.value
    }

    private func executeScheduledTask(
        _ task: ScheduledTaskRecord,
        coordinator: AgentServicesCoordinator
    ) async -> ScheduledTaskRunOutcome {
        let projectCandidates = projects.map { project in
            let mainRoot = project.worktreeOf.flatMap { self.project($0)?.url.path } ?? project.url.path
            return ScheduledTaskProjectCandidate(
                id: project.id,
                path: project.url.path,
                repoRootPath: mainRoot
            )
        }
        let target = ScheduledTaskExecutionResolver.resolveTarget(
            taskRepoRootPath: task.repoRootPath,
            openProjects: projectCandidates
        )
        let effectiveModelSelection = task.modelSelection ?? settings.defaultAgentModelSelection

        func createAndTagScheduledThread() async -> UUID? {
            let resolvedWorktreePath = target.worktreePath ?? Self.createScratchWorkspaceDirectory()
            guard let created = try? await coordinator.orchestration.execute(.createThread(
                id: nil,
                title: task.name,
                origin: .scheduledTask,
                projectID: target.projectID,
                repoRootPath: target.repoRootPath,
                worktreePath: resolvedWorktreePath,
                modelSelection: effectiveModelSelection,
                runtimeMode: task.runtimeMode,
                interactionMode: .default
            )) else {
                return nil
            }
            await coordinator.orchestration.setScheduledTaskID(task.id, forThreadID: created.id)
            return created.id
        }

        let targetThreadID: UUID
        switch task.threadMode {
        case .continueThread:
            if let existingID = task.targetThreadID,
               let existing = await coordinator.orchestration.thread(id: existingID),
               ScheduledTaskExecutionResolver.threadMatchesTarget(existing, target: target) {
                targetThreadID = existing.id
                if existing.scheduledTaskID != task.id {
                    await coordinator.orchestration.setScheduledTaskID(task.id, forThreadID: existing.id)
                }
                if existing.modelSelection != effectiveModelSelection {
                    _ = try? await coordinator.orchestration.execute(
                        .setModelSelection(threadID: existing.id, modelSelection: effectiveModelSelection)
                    )
                }
                if existing.runtimeMode != task.runtimeMode {
                    _ = try? await coordinator.orchestration.execute(
                        .setRuntimeMode(threadID: existing.id, runtimeMode: task.runtimeMode)
                    )
                }
            } else {
                guard let createdID = await createAndTagScheduledThread() else {
                    return ScheduledTaskRunOutcome(succeeded: false, errorMessage: "Failed to create thread")
                }
                targetThreadID = createdID
            }
        case .freshSession:
            if let existingID = task.targetThreadID {
                _ = try? await coordinator.orchestration.execute(.stopThread(threadID: existingID))
            }
            guard let createdID = await createAndTagScheduledThread() else {
                return ScheduledTaskRunOutcome(succeeded: false, errorMessage: "Failed to create fresh thread")
            }
            targetThreadID = createdID
            _ = await coordinator.orchestration.pruneScheduledTaskThreads(
                taskID: task.id,
                keepingNewest: 30,
                excludingThreadID: targetThreadID
            )
        case .newThread:
            guard let createdID = await createAndTagScheduledThread() else {
                return ScheduledTaskRunOutcome(succeeded: false, errorMessage: "Failed to create scheduled thread")
            }
            targetThreadID = createdID
            _ = await coordinator.orchestration.pruneScheduledTaskThreads(
                taskID: task.id,
                keepingNewest: 30,
                excludingThreadID: targetThreadID
            )
        }

        coordinator.activeScheduledTaskThreadIDs[task.id] = targetThreadID
        defer {
            coordinator.activeScheduledTaskThreadIDs.removeValue(forKey: task.id)
        }

        let stream = await coordinator.orchestration.eventStream(for: targetThreadID)
        do {
            _ = try await coordinator.orchestration.execute(
                .dispatchMessage(
                    threadID: targetThreadID,
                    text: task.prompt,
                    attachments: [],
                    mode: .startImmediately,
                    modelSelection: effectiveModelSelection
                )
            )
        } catch {
            return ScheduledTaskRunOutcome(succeeded: false, threadID: targetThreadID, errorMessage: error.localizedDescription)
        }

        for await event in stream {
            if case .turnFinished(_, let turn) = event {
                let output = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
                let suppressed = task.isHeartbeat && SchedulerService.isHeartbeatOK(output)
                switch turn.status {
                case .completed:
                    return ScheduledTaskRunOutcome(
                        succeeded: true,
                        statusLabel: suppressed ? "heartbeat-ok" : "completed",
                        outputText: output,
                        threadID: targetThreadID,
                        suppressedNotification: suppressed
                    )
                case .failed(let msg):
                    return ScheduledTaskRunOutcome(
                        succeeded: false,
                        statusLabel: "failed",
                        outputText: output,
                        threadID: targetThreadID,
                        errorMessage: msg
                    )
                case .cancelled:
                    return ScheduledTaskRunOutcome(
                        succeeded: false,
                        statusLabel: "cancelled",
                        outputText: output,
                        threadID: targetThreadID,
                        errorMessage: "Cancelled"
                    )
                default:
                    continue
                }
            }
        }
        if Task.isCancelled {
            _ = try? await coordinator.orchestration.execute(.interruptRun(threadID: targetThreadID, clearQueue: false))
            return ScheduledTaskRunOutcome(succeeded: false, statusLabel: "cancelled", threadID: targetThreadID, errorMessage: "Cancelled")
        }
        return ScheduledTaskRunOutcome(succeeded: false, threadID: targetThreadID, errorMessage: "Stream ended unexpectedly")
    }

    // MARK: - T3 Connect Bridge & Server

    private func notifyConnectProviderConfigChanged() {
        guard let router = agentServices?.rpcRouter else { return }
        Task {
            await router.notifyProviderConfigChanged()
        }
    }

    private func makeConnectBridge(coordinator: AgentServicesCoordinator) -> ConnectServiceBridge {
        ConnectServiceBridge(
            orchestration: coordinator.orchestration,
            relayService: coordinator.relayService,
            environmentLabel: Host.current().localizedName ?? "DiffCode Mac",
            serverVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            listProjects: { @MainActor [weak self] in
                self?.connectProjectSummaries() ?? []
            },
            projectCustomIconData: { @MainActor [weak self] workspaceRoot in
                self?.connectProjectCustomIconData(forWorkspaceRoot: workspaceRoot)
            },
            listProviders: {
                await ProviderRegistry.shared.probeAllHealth()
            },
            listProviderQuotas: { [weak self] in
                let vmQuotas = await MainActor.run { [weak self] in
                    self?.agentWorkspace.quotaByInstanceID ?? [:]
                }
                var merged = vmQuotas
                let configs = await ProviderRegistry.shared.loadConfigs()
                for cfg in configs {
                    if let cached = await ProviderQuotaService.shared.cachedSnapshot(for: cfg.id) {
                        if let existing = merged[cfg.id] {
                            if cached.fetchedAt > existing.fetchedAt {
                                merged[cfg.id] = cached
                            }
                        } else {
                            merged[cfg.id] = cached
                        }
                    }
                }
                return merged
            },
            listProviderConfigs: { [weak self] in
                let vmConfigs = await MainActor.run { [weak self] in
                    self?.agentWorkspace.providerInstances ?? []
                }
                if !vmConfigs.isEmpty {
                    return vmConfigs
                }
                return await ProviderRegistry.shared.loadConfigs()
            },
            listProviderSlashCommands: { status, cwd, forceRefresh in
                guard status.isInstalled, !AppEnvironment.isAppStore else { return [] }
                let cfg = await ProviderRegistry.shared.config(for: status.provider, instanceID: status.instanceID)
                let trimmedCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                let cwdURL = (trimmedCwd?.isEmpty == false ? trimmedCwd : nil)
                    .map { URL(fileURLWithPath: $0, isDirectory: true) }
                return await ProviderRegistry.shared.listSlashCommands(
                    for: status.provider,
                    config: cfg,
                    cwd: cwdURL,
                    forceRefresh: forceRefresh
                )
            },
            listSkills: { [weak self] cwd in
                let disabled: Set<String> = await MainActor.run { [weak self] in
                    Set(self?.settings.disabledSkillIDs ?? [])
                }
                let trimmedRepo = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                let repoPath = (trimmedRepo?.isEmpty == false) ? trimmedRepo : nil
                let all = await SkillRegistry.shared.listSkills(repoRootPath: repoPath)
                return all.map { skill in
                    var copy = skill
                    copy.isEnabled = !disabled.contains(skill.id)
                    return copy
                }
            },
            generateCommitMessage: { [weak self] cwd, diff, summary in
                let selection: ModelSelection? = await MainActor.run { [weak self] in
                    self?.settings.aiTaskModelSelection(for: .commit)
                }
                let payload = AICommitGenerator.CheckedDiffPayload(
                    summary: summary,
                    diff: String(diff.prefix(AICommitGenerator.defaultMaxTotalBytes)),
                    fileCount: max(1, summary.split(separator: "\n").count),
                    truncated: diff.utf8.count > AICommitGenerator.defaultMaxTotalBytes
                )
                return try? await AICommitGenerator.generate(
                    from: payload,
                    format: "conventional",
                    provider: selection?.provider.legacyAgentProvider ?? .agy,
                    model: selection?.modelID,
                    modelSelection: selection,
                    workingDirectory: cwd
                )
            },
            onRepoMutated: { @MainActor [weak self] cwd in
                self?.refreshProjectsMatchingWorkspacePath(cwd)
            },
            shouldAutoFetch: { @MainActor [weak self] cwd in
                self?.settings.isAutoFetchEffective(for: URL(fileURLWithPath: cwd, isDirectory: true)) ?? true
            },
            getTurnDiff: { threadID, fromTurnCount, toTurnCount in
                await Self.computeTurnDiff(
                    orchestration: coordinator.orchestration,
                    threadID: threadID,
                    fromTurnCount: fromTurnCount,
                    toTurnCount: toTurnCount
                )
            },
            getFullThreadDiff: { threadID, toTurnCount in
                await Self.computeFullThreadDiff(
                    orchestration: coordinator.orchestration,
                    threadID: threadID,
                    toTurnCount: toTurnCount
                )
            },
            forceStopThread: { threadID in
                _ = try await coordinator.orchestration.execute(.stopThread(threadID: threadID))
            },
            listScheduledTasks: {
                await SchedulerService.shared.listTasks()
            },
            upsertScheduledTask: { task in
                let saved = await SchedulerService.shared.upsert(task)
                await MainActor.run { [weak self] in
                    self?.agentWorkspace.scheduledTasks = []
                }
                let list = await SchedulerService.shared.listTasks()
                await MainActor.run { [weak self] in
                    self?.agentWorkspace.scheduledTasks = list
                }
                return saved
            },
            deleteScheduledTask: { id in
                let deleted = await SchedulerService.shared.delete(id: id)
                let list = await SchedulerService.shared.listTasks()
                await MainActor.run { [weak self] in
                    self?.agentWorkspace.scheduledTasks = list
                }
                return deleted
            },
            runScheduledTaskNow: { id in
                let outcome = await SchedulerService.shared.runNow(id: id)
                let list = await SchedulerService.shared.listTasks()
                await MainActor.run { [weak self] in
                    self?.agentWorkspace.scheduledTasks = list
                }
                return outcome != nil
            },
            getServerConfig: { @MainActor [weak self] in
                self?.connectServerConfigJSON() ?? .object([:])
            },
            terminalManager: coordinator.terminalManager
        )
    }

    enum TurnDiffSpec: Equatable, Sendable {
        case empty
        case range(fromOID: String, toOID: String)
        case workingTree(fromOID: String)
        case headFallback
    }

    nonisolated static func selectTurnDiffSpec(
        turns: [AgentTurnRecord],
        snapshotsByTurnID: [UUID: String],
        fromTurnCount: Int,
        toTurnCount: Int
    ) -> TurnDiffSpec {
        let turnCount = turns.count
        guard turnCount > 0 else {
            return (fromTurnCount <= 0 && toTurnCount > 0) ? .headFallback : .empty
        }
        let clampedFrom = max(0, fromTurnCount)
        guard clampedFrom < turnCount, toTurnCount > clampedFrom else {
            return .empty
        }
        guard let fromOID = snapshotsByTurnID[turns[clampedFrom].id], !fromOID.isEmpty else {
            return .headFallback
        }
        if toTurnCount < turnCount,
           let toOID = snapshotsByTurnID[turns[toTurnCount].id],
           !toOID.isEmpty {
            return .range(fromOID: fromOID, toOID: toOID)
        }
        return .workingTree(fromOID: fromOID)
    }

    private nonisolated static func computeTurnDiff(
        orchestration: OrchestrationEngine,
        threadID: UUID,
        fromTurnCount: Int,
        toTurnCount: Int
    ) async -> ConnectTurnDiffResult {
        guard let thread = await orchestration.thread(id: threadID),
              let path = thread.worktreePath ?? thread.repoRootPath else {
            return ConnectTurnDiffResult(threadId: threadID.uuidString.lowercased(), fromTurnCount: fromTurnCount, toTurnCount: toTurnCount, diff: "")
        }
        let repoURL = URL(fileURLWithPath: path, isDirectory: true)
        var snapshotsByTurnID: [UUID: String] = [:]
        for turn in thread.turns {
            if let snap = await CheckpointService.shared.snapshot(threadID: threadID, turnID: turn.id),
               let treeOID = snap.treeOID, !treeOID.isEmpty {
                snapshotsByTurnID[turn.id] = treeOID
            }
        }

        let spec = selectTurnDiffSpec(
            turns: thread.turns,
            snapshotsByTurnID: snapshotsByTurnID,
            fromTurnCount: fromTurnCount,
            toTurnCount: toTurnCount
        )
        let diffText: String
        switch spec {
        case .empty:
            diffText = ""
        case .range(let fromOID, let toOID):
            diffText = (try? await Git.runString(["diff", fromOID, toOID], in: repoURL)) ?? ""
        case .workingTree(let fromOID):
            diffText = (try? await Git.runString(["diff", fromOID], in: repoURL)) ?? ""
        case .headFallback:
            diffText = (try? await Git.runString(["diff", "HEAD"], in: repoURL)) ?? ""
        }
        return ConnectTurnDiffResult(threadId: threadID.uuidString.lowercased(), fromTurnCount: fromTurnCount, toTurnCount: toTurnCount, diff: diffText)
    }

    private nonisolated static func computeFullThreadDiff(
        orchestration: OrchestrationEngine,
        threadID: UUID,
        toTurnCount: Int
    ) async -> ConnectTurnDiffResult {
        await computeTurnDiff(orchestration: orchestration, threadID: threadID, fromTurnCount: 0, toTurnCount: toTurnCount)
    }

    private func startLocalCLIControlServer(coordinator: AgentServicesCoordinator) async {
        guard !AppEnvironment.isAppStore else { return }
        if coordinator.cliControlServer == nil {
            let vcsService = ConnectVCSService()
            let syncScheduledTasks: @Sendable () async -> Void = { [weak self] in
                let list = await SchedulerService.shared.listTasks()
                await MainActor.run { [weak self] in
                    self?.agentWorkspace.scheduledTasks = list
                }
            }
            let bridge = LocalCLIControlBridge(
                orchestration: coordinator.orchestration,
                serverVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                listProjects: { @MainActor [weak self] in
                    self?.connectProjectSummaries() ?? []
                },
                listProviders: {
                    await ProviderRegistry.shared.probeAllHealth()
                },
                listProviderConfigs: { [weak self] in
                    let vmConfigs = await MainActor.run { [weak self] in
                        self?.agentWorkspace.providerInstances ?? []
                    }
                    if !vmConfigs.isEmpty {
                        return vmConfigs
                    }
                    return await ProviderRegistry.shared.loadConfigs()
                },
                listModels: { provider, instanceID in
                    let configs = await ProviderRegistry.shared.loadConfigs()
                    let targetConfigs = configs.filter { cfg in
                        guard cfg.isEnabled else { return false }
                        if let provider, cfg.kind != provider { return false }
                        if let instanceID, !instanceID.isEmpty, cfg.id != instanceID { return false }
                        return true
                    }
                    var combined: [ProviderModelDescriptor] = []
                    var missingConfigs: [ProviderInstanceConfig] = []
                    for cfg in targetConfigs {
                        // Check real discovered cache (excluding `customModelIDs`) so custom IDs alone don't skip cold fetch.
                        let discovered = await ProviderRegistry.shared.discoveredCachedModels(for: cfg)
                        if !discovered.isEmpty {
                            let cachedWithCustom = await ProviderRegistry.shared.cachedModels(for: [cfg])
                            combined.append(contentsOf: cachedWithCustom)
                        } else {
                            missingConfigs.append(cfg)
                        }
                    }
                    if !missingConfigs.isEmpty {
                        let fetchedLists: [[ProviderModelDescriptor]] = await withTaskGroup(of: [ProviderModelDescriptor].self) { group in
                            for cfg in missingConfigs {
                                group.addTask {
                                    let fetched = await Self.fetchProviderModelsWithTimeout(cfg: cfg, timeoutSeconds: 8)
                                    if !fetched.isEmpty {
                                        return fetched
                                    }
                                    // Preserve any user-configured customModelIDs if cold probe returned empty or timed out.
                                    return await ProviderRegistry.shared.cachedModels(for: [cfg])
                                }
                            }
                            var results: [[ProviderModelDescriptor]] = []
                            for await list in group {
                                results.append(list)
                            }
                            return results
                        }
                        for list in fetchedLists {
                            combined.append(contentsOf: list)
                        }
                    }
                    // Deduplicate across multiple enabled instances of the same provider by (provider, modelID).
                    var deduplicated: [ProviderModelDescriptor] = []
                    var seenByProvider: [T3ProviderKind: Set<String>] = [:]
                    for model in combined {
                        var seen = seenByProvider[model.provider] ?? []
                        if seen.insert(model.id).inserted {
                            deduplicated.append(model)
                            seenByProvider[model.provider] = seen
                        }
                    }
                    return deduplicated
                },
                getTurnDiff: { threadID, fromTurnCount, toTurnCount in
                    await Self.computeTurnDiff(
                        orchestration: coordinator.orchestration,
                        threadID: threadID,
                        fromTurnCount: fromTurnCount,
                        toTurnCount: toTurnCount
                    )
                },
                getFullThreadDiff: { threadID, toTurnCount in
                    await Self.computeFullThreadDiff(
                        orchestration: coordinator.orchestration,
                        threadID: threadID,
                        toTurnCount: toTurnCount
                    )
                },
                focusThread: { @MainActor [weak self] threadID in
                    guard let self else { return false }
                    self.openAgentThreadInPanel(threadID, recordJumpOrigin: false)
                    return true
                },
                vcsStatus: { cwd in
                    try await vcsService.refreshStatus(payload: .object(["cwd": .string(cwd)]))
                },
                vcsRefs: { cwd in
                    try await vcsService.listRefs(payload: .object(["cwd": .string(cwd)]))
                },
                defaultModelSelection: { @MainActor [weak self] in
                    self?.settings.defaultAgentModelSelection ?? ModelSelection()
                },
                defaultRuntimeMode: { @MainActor [weak self] provider in
                    self?.settings.runtimeMode(for: provider) ?? .approvalRequired
                },
                isCLISkillDisabled: { @MainActor [weak self] in
                    let key = "\(SkillSourceKind.builtIn.rawValue):diffcode-cli"
                    return self?.settings.disabledSkillIDs.contains(key) ?? false
                },
                listScheduledTasks: {
                    await SchedulerService.shared.listTasks()
                },
                upsertScheduledTask: { task in
                    let saved = await SchedulerService.shared.upsert(task)
                    await syncScheduledTasks()
                    return saved
                },
                toggleScheduledTask: { id, isEnabled in
                    guard let updated = await SchedulerService.shared.toggle(id: id, isEnabled: isEnabled) else {
                        return nil
                    }
                    await syncScheduledTasks()
                    return updated
                },
                deleteScheduledTask: { id in
                    let deleted = await SchedulerService.shared.delete(id: id)
                    if deleted {
                        await syncScheduledTasks()
                    }
                    return deleted
                },
                runScheduledTaskNow: { id in
                    guard let outcome = await SchedulerService.shared.runNow(id: id) else {
                        return nil
                    }
                    await syncScheduledTasks()
                    return outcome
                }
            )
            coordinator.cliControlServer = LocalCLIControlServer(bridge: bridge)
        }
        guard let cliServer = coordinator.cliControlServer else { return }
        do {
            _ = try await cliServer.start(port: 0)
            await coordinator.orchestration.setCLIControlEnvironmentProvider { threadID, projectID in
                await cliServer.environmentForThread(threadID: threadID, projectID: projectID)
            }
        } catch {
            ConnectDiagLog.error("LocalCLIControlServer failed to start: \(error.localizedDescription)")
        }
    }

    private nonisolated static func fetchProviderModelsWithTimeout(
        cfg: ProviderInstanceConfig,
        timeoutSeconds: Double
    ) async -> [ProviderModelDescriptor] {
        await withTaskGroup(of: [ProviderModelDescriptor]?.self) { group in
            group.addTask {
                (try? await ProviderRegistry.shared.listModels(for: cfg.kind, config: cfg, cwd: nil, forceRefresh: false)) ?? []
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
    }

    private func startConnectServer(port: UInt16, coordinator: AgentServicesCoordinator) async {
        guard !AppEnvironment.isAppStore else { return }
        do {
            if coordinator.httpServer == nil {
                let bridge = makeConnectBridge(coordinator: coordinator)
                let router = EffectRPCRouter(authService: coordinator.authService, bridge: bridge)
                coordinator.rpcRouter = router
                coordinator.httpServer = ConnectHTTPServer(
                    authService: coordinator.authService,
                    rpcRouter: router,
                    sessionShareService: coordinator.sessionShareService
                )
            }
            guard let server = coordinator.httpServer else { return }
            let boundPort = try await server.start(port: port)
            coordinator.activeConnectPort = boundPort
            agentWorkspace.connectServerPort = boundPort
            agentWorkspace.isConnectRunning = true
            let relay = settings.relayConfiguration
            if relay.isEnabled && relay.useCloudflared {
                _ = try? await coordinator.relayService.startCloudflaredTunnel(localPort: boundPort)
            }
            refreshConnectState()
        } catch {
            agentWorkspace.isConnectRunning = false
            showToast(L("Connect server failed: \(error.localizedDescription)", "Connect 服务启动失败：\(error.localizedDescription)"))
        }
    }

    private func stopConnectServer(coordinator: AgentServicesCoordinator) async {
        await coordinator.rpcRouter?.shutdownTerminals()
        await coordinator.httpServer?.stop()
        await coordinator.relayService.stopCloudflaredTunnel()
        coordinator.activeConnectPort = 0
        agentWorkspace.connectServerPort = 0
        agentWorkspace.isConnectRunning = false
        agentWorkspace.connectQRInfo = nil
        agentWorkspace.connectEndpoints = []
    }

    private func refreshConnectState() {
        guard let coordinator = agentServices else { return }
        let port = coordinator.activeConnectPort
        guard port > 0 else {
            Task { [weak self] in
                self?.agentWorkspace.pairedDevices = await coordinator.authService.listConnectedDevices()
            }
            return
        }
        Task { [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            var endpoints = await DirectEndpointDiscovery.discoverEndpoints(
                environmentID: coordinator.authService.environmentID,
                port: port
            )
            if let tunnelHost = await coordinator.relayService.tunnelHostname,
               !tunnelHost.isEmpty,
               let tunnelURL = URL(string: "https://\(tunnelHost)") {
                let relayEndpoint = ConnectEndpointInfo(
                    id: "relay-\(tunnelHost)",
                    environmentID: coordinator.authService.environmentID,
                    label: "Cloudflare Tunnel (\(tunnelHost))",
                    kind: "relay",
                    baseURL: tunnelURL,
                    wsURL: URL(string: "wss://\(tunnelHost)/ws") ?? tunnelURL,
                    isReachable: true
                )
                endpoints.append(relayEndpoint)
            }
            self.agentWorkspace.connectEndpoints = endpoints
            let baseURL = endpoints.first?.baseURL ?? URL(string: "http://127.0.0.1:\(port)")!
            let qr = await coordinator.authService.createPairingQRInfo(
                baseURL: baseURL,
                endpoints: endpoints,
                label: Host.current().localizedName
            )
            self.agentWorkspace.connectQRInfo = qr
            self.agentWorkspace.pairedDevices = await coordinator.authService.listConnectedDevices()
        }
    }

    private func refreshConnectPairingQR() {
        refreshConnectState()
    }

    func iconOwnerPath(for project: Project) -> String {
        var cursor = project
        var steps = 0
        while let pid = cursor.worktreeOf,
              let parent = projects.first(where: { $0.id == pid }),
              steps < 8 {
            cursor = parent
            steps += 1
        }
        return cursor.url.path
    }

    private func connectProjectCustomIconData(forWorkspaceRoot workspaceRoot: String) -> Data? {
        let canonical = ConnectProjectFaviconResolver.canonicalPath(workspaceRoot)
        if let project = matchingOpenProject(forPath: canonical) {
            return settings.projectCustomIconData(forRepoPath: iconOwnerPath(for: project))
        }
        return settings.projectCustomIconData(forRepoPath: canonical)
    }

    private func connectProjectSummaries() -> [ConnectProjectSummary] {
        projects.compactMap { project in
            if OrchestrationEngine.managedScratchWorkspaceURL(for: project.url.path) != nil {
                return nil
            }
            let customIcon = settings.projectCustomIconData(forRepoPath: iconOwnerPath(for: project))
            let resolvedFavicon = ConnectProjectFaviconResolver.resolve(
                workspaceRoot: project.url.path,
                customIconData: customIcon,
                preferredFaviconPath: nil
            )
            return ConnectProjectSummary(
                id: project.id.uuidString.lowercased(),
                title: project.name,
                workspaceRoot: project.url.path,
                defaultModelSelection: nil,
                faviconPath: resolvedFavicon?.sourcePath,
                projectIcon: nil,
                scripts: [],
                customIconData: customIcon
            )
        }
    }

    private func connectServerConfigJSON() -> JSONValue {
        let nonScratchPath: (String?) -> String? = { raw in
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  OrchestrationEngine.managedScratchWorkspaceURL(for: trimmed) == nil else {
                return nil
            }
            return trimmed
        }
        let resolvedCwd = nonScratchPath(currentProject?.url.path)
            ?? nonScratchPath(agentWorkspace.activeRepoOrWorktreeRoot)
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let directEndpointObjs: [JSONValue] = agentWorkspace.connectEndpoints.map { endpoint in
            .object([
                "kind": .string(endpoint.kind == "tailscale" ? "tailnet" : "lan"),
                "httpBaseUrl": .string(endpoint.baseURL.absoluteString),
            ])
        }
        return .object([
            "connectRunning": .bool(agentWorkspace.isConnectRunning),
            "defaultProvider": .string(settings.defaultAgentProviderRaw),
            "relayEnabled": .bool(settings.relayConfiguration.isEnabled),
            "cwd": .string(resolvedCwd),
            "hostname": .string(ProcessInfo.processInfo.hostName),
            "directEndpoints": .array(directEndpointObjs),
            "autoGenerateThreadTitles": .bool(settings.autoGenerateThreadTitles),
        ])
    }

    // MARK: - Link & Layout Helpers

    private func parseAgentChatURL(_ url: URL) -> [ExternalOpenTarget]? {
        let rootURL = agentWorkspace.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        return ExternalOpenParser.parseChatLink(url, rootURL: rootURL).map { [$0] }
    }

    private func shouldAutoCollapseListForAgentPane() -> Bool {
        let width = window?.contentView?.bounds.width ?? window?.frame.width ?? 1360
        return width < 1040 && listVisible
    }

    private func projectTitle(forThreadID threadID: UUID) -> String {
        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        return projectTitle(forThread: thread)
    }

    private func projectTitle(forThread thread: AgentThreadRecord?) -> String {
        if let pid = thread?.projectID,
           let proj = projects.first(where: { $0.id == pid }),
           OrchestrationEngine.managedScratchWorkspaceURL(for: proj.url.path) == nil {
            return proj.name
        }
        let trimmedPath: (String?) -> String? = { raw in
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                return nil
            }
            return s
        }
        let trimmedWT = trimmedPath(thread?.worktreePath)
        let trimmedRepo = trimmedPath(thread?.repoRootPath)
        let nonScratchWT = trimmedWT.flatMap { OrchestrationEngine.managedScratchWorkspaceURL(for: $0) == nil ? $0 : nil }
        let nonScratchRepo = trimmedRepo.flatMap { OrchestrationEngine.managedScratchWorkspaceURL(for: $0) == nil ? $0 : nil }

        if let path = nonScratchWT ?? nonScratchRepo {
            if let matched = matchingOpenProject(forPath: path),
               OrchestrationEngine.managedScratchWorkspaceURL(for: matched.url.path) == nil {
                return matched.name
            }
            let folderName = URL(fileURLWithPath: path).lastPathComponent
            if !folderName.isEmpty {
                return folderName
            }
        } else if trimmedWT != nil || trimmedRepo != nil {
            return "DiffCode"
        }
        if let current = currentProject,
           OrchestrationEngine.managedScratchWorkspaceURL(for: current.url.path) == nil {
            return current.name
        }
        return "DiffCode"
    }

    func matchingOpenProject(forPath path: String) -> Project? {
        let canonical = Self.canonicalWorktreeKey(for: path)
        return projects.first { Self.canonicalWorktreeKey(for: $0.url.path) == canonical }
    }

    private func performCheckpointRollback(
        threadID: UUID,
        turnID: UUID,
        filesOnly: Bool,
        coordinator: AgentServicesCoordinator,
        successToast: String
    ) {
        let capturedDraft = filesOnly ? nil : capturedTurnComposerDraft(threadID: threadID, turnID: turnID)
        Task { [weak self] in
            do {
                _ = try await coordinator.orchestration.execute(
                    .rollbackCheckpoint(threadID: threadID, turnID: turnID, filesOnly: filesOnly)
                )
                guard let self else { return }
                await self.refreshProjectAfterCheckpointRestore(threadID: threadID, coordinator: coordinator)
                if !filesOnly {
                    self.restoreComposerDraftAfterRollback(capturedDraft, threadID: threadID)
                }
                self.showToast(successToast)
            } catch let error as OrchestrationError {
                switch error {
                case .checkpointNotFound:
                    self?.showToast(L(
                        "Checkpoint is no longer available for this turn.",
                        "该轮次的检查点已过期或不可用，无法回滚文件。"
                    ))
                case .threadBusy:
                    self?.showToast(L(
                        "Cannot roll back while a turn is running.",
                        "当前对话仍在运行，暂无法执行回滚。"
                    ))
                default:
                    self?.showToast(error.localizedDescription)
                }
            } catch {
                self?.showToast(error.localizedDescription)
            }
        }
    }

    private func forkAgentThread(
        sourceThreadID: UUID,
        upToTurnID: UUID?,
        coordinator: AgentServicesCoordinator?
    ) {
        guard let coordinator else {
            agentWorkspace.showStandaloneToast(
                L("Agent services are not ready yet.", "Agent 服务尚未就绪，请稍后再试。")
            )
            return
        }
        if let existing = agentWorkspace.thread(forID: sourceThreadID),
           !AgentWorkspaceViewModel.supportsForking(origin: existing.origin) {
            agentWorkspace.showStandaloneToast(
                L("Subagent and side-chat threads cannot be forked.", "子代理与旁聊会话不支持分叉。")
            )
            return
        }
        guard coordinator.inflightForkSourceThreadIDs.insert(sourceThreadID).inserted else {
            return
        }
        Task { @MainActor [weak self, weak coordinator] in
            defer {
                coordinator?.inflightForkSourceThreadIDs.remove(sourceThreadID)
            }
            guard let self, let coordinator else { return }
            do {
                guard let created = try await coordinator.orchestration.execute(
                    .forkThread(sourceThreadID: sourceThreadID, upToTurnID: upToTurnID, newWorktreePath: nil)
                ) else {
                    self.agentWorkspace.showStandaloneToast(
                        L("Failed to create forked thread.", "分叉会话未能创建。")
                    )
                    return
                }
                self.upsertThreadInViewModel(created)
                self.selectAgentThreadFromUI(created.id, coordinator: coordinator)
                self.agentWorkspace.showStandaloneToast(
                    upToTurnID == nil
                        ? L("Forked thread: \(created.title)", "已分叉会话：\(created.title)")
                        : L("Forked from response: \(created.title)", "已从该回复分叉：\(created.title)")
                )
            } catch let error as OrchestrationError {
                switch error {
                case .threadNotFound:
                    self.agentWorkspace.showStandaloneToast(
                        L("Source thread no longer exists.", "原会话已不存在，无法分叉。")
                    )
                case .turnNotFound:
                    self.agentWorkspace.showStandaloneToast(
                        L("Selected response is no longer available to fork.", "该轮次回复已不存在，无法从此处分叉。")
                    )
                default:
                    self.agentWorkspace.showStandaloneToast(
                        L("Failed to fork thread: \(error.localizedDescription)", "分叉会话失败：\(error.localizedDescription)")
                    )
                }
            } catch {
                self.agentWorkspace.showStandaloneToast(
                    L("Failed to fork thread: \(error.localizedDescription)", "分叉会话失败：\(error.localizedDescription)")
                )
            }
        }
    }

    private func capturedTurnComposerDraft(
        threadID: UUID,
        turnID: UUID
    ) -> (text: String, attachments: [ChatAttachment])? {
        guard let thread = agentWorkspace.threads.first(where: { $0.id == threadID }),
              let turn = thread.turns.first(where: { $0.id == turnID }) else {
            return nil
        }
        return (turn.userMessage, turn.attachments)
    }

    func restoreComposerDraftAfterRollback(
        _ captured: (text: String, attachments: [ChatAttachment])?,
        threadID: UUID
    ) {
        guard let captured else { return }
        let cleanText = captured.text
        guard !cleanText.isEmpty || !captured.attachments.isEmpty else { return }
        if agentWorkspace.activeDraftID == nil && agentWorkspace.selectedThreadID == threadID {
            agentWorkspace.draftText = cleanText
            agentWorkspace.pendingAttachments = captured.attachments
            agentWorkspace.syncActiveRealThreadUnsentState(for: threadID)
            agentWorkspace.composerFocusToken += 1
        } else {
            // User switched away while rollback ran: preserve the restored text on the rolled-back thread
            // without overwriting the active composer of another thread or draft.
            agentWorkspace.unsentComposerByThreadID[threadID] = (cleanText, captured.attachments)
            agentWorkspace.threadIDsWithUnsentInput.insert(threadID)
            agentWorkspace.flushDraftPersistence()
        }
    }

    private func refreshProjectAfterCheckpointRestore(threadID: UUID, coordinator: AgentServicesCoordinator) async {
        let thread = await coordinator.orchestration.thread(id: threadID)
        let targetPath = thread?.worktreePath ?? thread?.repoRootPath
        if let targetPath,
           let project = matchingOpenProject(forPath: targetPath) {
            await project.refreshAndWait()
            if project.turnChanges != nil {
                endTurnChanges(in: project, sync: project.id == selectedProjectID)
            }
            viewer.reloadIfStale(base: project.status.headOID)
        } else if let current = currentProject {
            await current.refreshAndWait()
            if current.turnChanges != nil {
                endTurnChanges(in: current, sync: true)
            }
            viewer.reloadIfStale(base: current.status.headOID)
        }
    }

    nonisolated static func turnChangedFileBaseStamp(for file: TurnChangedFile, headOID: String?) -> String? {
        if let toOID = file.toTreeOID, !toOID.isEmpty {
            return nil
        }
        if let fromOID = file.fromTreeOID, !fromOID.isEmpty {
            return fromOID
        }
        return headOID
    }

    /// Builds a scoped `DiffRequest` for a turn or session `TurnChangedFile` (`fromTreeOID` -> `toTreeOID` or live working tree).
    nonisolated static func turnChangedFileDiffRequest(
        for file: TurnChangedFile,
        repoRoot: URL,
        ignoreWhitespace: Bool = false
    ) -> DiffRequest {
        let kind = file.fileChangeKind
        let source: DiffRequest.Source = {
            if let toOID = file.toTreeOID, !toOID.isEmpty {
                return .commit(hash: toOID, parent: file.fromTreeOID)
            }
            let base = (file.fromTreeOID?.isEmpty == false) ? file.fromTreeOID! : "HEAD"
            return .worktree(base: base)
        }()
        return DiffRequest(
            root: repoRoot,
            path: file.path,
            oldPath: file.oldPath,
            kind: kind,
            source: source,
            ignoreWhitespace: ignoreWhitespace
        )
    }

    /// Opens a turn or session changed file's scoped diff inside DiffCode's main `ViewerPanel`,
    /// and temporarily displays that turn/session's changed files in the middle Changes list so the user
    /// can step through them directly.
    func openTurnChangedFileDiff(_ file: TurnChangedFile, scope: TurnChangesScope? = nil) {
        let explicitRoot = scope?.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rootPath = (explicitRoot?.isEmpty == false ? explicitRoot : nil)
            ?? agentWorkspace.activeRepoOrWorktreeRoot
            ?? currentProject?.url.path,
              !rootPath.isEmpty else {
            return
        }
        let repoURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        if let matched = matchingOpenProject(forPath: rootPath) {
            if settings.agentLayoutMode == .replaceViewer {
                switchSelectedProjectForNavigation(to: matched, showViewer: true)
            } else if selectedProjectID != matched.id {
                select(matched, reconcileAgentPane: false, syncViewerImmediately: false)
            }

            let effectiveScope: TurnChangesScope = {
                if let scope {
                    if scope.turnFile(forPath: file.path) != nil {
                        return scope
                    }
                    return TurnChangesScope(
                        title: scope.title,
                        files: scope.files + [file],
                        repoRootPath: scope.repoRootPath ?? rootPath
                    )
                }
                return TurnChangesScope(
                    title: L("Turn Changes", "本轮变更"),
                    files: [file],
                    repoRootPath: rootPath
                )
            }()
            let resolvedFile = effectiveScope.turnFile(forPath: file.path) ?? file

            suppressPassiveViewerSync = false
            matched.suppressPassiveLogViewerSync = false
            lastFocusedContentSurface = .viewer
            exitExternalFileMode()
            pendingGroupHunkFocus = nil
            matched.browsedPath = nil
            matched.hasUserChosenTab = true

            let isSameScope = matched.turnChanges == effectiveScope
            matched.turnChanges = effectiveScope
            if !isSameScope {
                matched.turnChangesCollapsed = []
                matched.turnChangesFilter = ""
            } else {
                let needle = matched.turnChangesFilter.trimmingCharacters(in: .whitespaces).lowercased()
                if !needle.isEmpty, !resolvedFile.path.lowercased().contains(needle) {
                    matched.turnChangesFilter = ""
                }
            }
            for id in ChangeTree.ancestors(of: resolvedFile.path, in: matched.turnChangesCollapsed) {
                matched.turnChangesCollapsed.remove(id)
            }
            matched.turnChangesSelectedID = ChangeRow.fileID(resolvedFile.path)
            if matched.tab != .changes {
                matched.tab = .changes
            }
            if !listVisible {
                applyLeftColumnsChange(list: true)
            }
            showTurnChangedFile(resolvedFile, in: matched)
            noteRecent(matched, resolvedFile.path)
        } else {
            lastFocusedContentSurface = .viewer
            if settings.agentLayoutMode == .replaceViewer {
                showViewerFromReplaceAgentIfNeeded()
            }
            let raw = Self.turnChangedFileDiffRequest(
                for: file,
                repoRoot: repoURL,
                ignoreWhitespace: settings.ignoreWhitespace
            )
            externalRequest = resolvedRequest(raw)
            syncViewer()
        }

        if settings.agentLayoutMode == .detachedWindow {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        viewer.focusCanvas()
    }

    func showTurnChangedFile(
        _ file: TurnChangedFile,
        in project: Project,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil
    ) {
        let raw = Self.turnChangedFileDiffRequest(
            for: file,
            repoRoot: project.url,
            ignoreWhitespace: settings.ignoreWhitespace
        )
        let request = resolvedRequest(raw)
        let baseStamp = Self.turnChangedFileBaseStamp(for: file, headOID: project.status.headOID)
        viewer.setBaseStamp(baseStamp)
        syncGroupHunkFilter(nil, for: request)
        if let line {
            viewer.open(request, line: line, endLine: endLine, column: column, preserveScroll: false)
        } else if request == viewer.request {
            viewer.reloadIfStale(base: baseStamp)
        } else {
            viewer.open(request)
        }
        updateCommitTicks()
    }

    func syncTurnChanges(_ project: Project, _ turnChanges: TurnChangesScope) {
        if let id = project.turnChangesSelectedID {
            if !id.hasPrefix("f:") { return }
            let path = String(id.dropFirst(2))
            if let file = turnChanges.turnFile(forPath: path) {
                showTurnChangedFile(file, in: project)
                return
            }
        }
        project.turnChangesSelectedID = nil
        if viewer.request?.root != project.url {
            viewer.clear()
        }
    }

    func turnChangesSelectionChanged(_ project: Project) {
        guard project.id == selectedProjectID,
              project.tab == .changes,
              let scope = project.turnChanges,
              let id = project.turnChangesSelectedID,
              id.hasPrefix("f:"),
              let file = scope.turnFile(forPath: String(id.dropFirst(2))) else { return }
        suppressPassiveViewerSync = false
        project.suppressPassiveLogViewerSync = false
        lastFocusedContentSurface = .viewer
        showViewerFromReplaceAgentIfNeeded()
        exitExternalFileMode()
        project.browsedPath = nil
        showTurnChangedFile(file, in: project)
        noteRecent(project, file.path)
    }

    /// Exits the temporary turn/session changes preview and returns to local changes (or any active comparison).
    func endTurnChanges(in project: Project? = nil, sync: Bool = true) {
        guard let project = project ?? currentProject, let previousScope = project.turnChanges else { return }
        let wasShowingClosedTurnDiff: Bool = {
            guard project.id == selectedProjectID,
                  let req = viewer.request,
                  req.root == project.url,
                  let file = previousScope.turnFile(forPath: req.path) else { return false }
            let expected = resolvedRequest(
                Self.turnChangedFileDiffRequest(
                    for: file,
                    repoRoot: project.url,
                    ignoreWhitespace: settings.ignoreWhitespace
                )
            )
            return req == expected
        }()
        project.turnChanges = nil
        project.turnChangesSelectedID = nil
        project.turnChangesCollapsed = []
        project.turnChangesFilter = ""
        guard sync, project.id == selectedProjectID else { return }
        exitExternalFileMode()
        if project.tab == .changes, project.comparison == nil, project.selectedChangeID == nil, wasShowingClosedTurnDiff {
            viewer.highlightedGroupHunks = nil
            viewer.clear()
        }
        syncViewer()
        updateCommitTicks()
    }

    func openQuotedCodeLocation(_ block: AlmaUserQuotedCodeBlock) {
        guard let rawPath = block.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              rawPath != "selection" else {
            return
        }
        let rootPath = agentWorkspace.activeRepoOrWorktreeRoot ?? currentProject?.url.path
        let fileURL: URL? = if rawPath.hasPrefix("/") {
            URL(fileURLWithPath: rawPath)
        } else if let rootPath, !rootPath.isEmpty {
            URL(fileURLWithPath: rootPath, isDirectory: true).appendingPathComponent(rawPath)
        } else {
            nil
        }
        guard let fileURL else {
            showToast(L("Path not found: \(rawPath)", "路径不存在：\(rawPath)"))
            return
        }
        let bounds = block.lineRangeBounds
        let rootURL = rootPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let target = ExternalOpenTarget(
            fileURL: fileURL,
            line: bounds?.start,
            endLine: bounds?.end,
            column: nil,
            rootURL: rootURL,
            mode: block.sideLabel != nil ? .diff : .auto
        )
        openTargetsFromAgentChat([target], repoRootHint: rootPath)
        if settings.agentLayoutMode == .detachedWindow {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: - Session Changed Files AI Workflows (AI Commit / Commit Msg / AI Review)

    private func showChangedFilesAIFeedback(_ message: String) {
        showToast(message)
        agentWorkspace.showStandaloneToast(message)
    }

    private func resolveRepoRootForThread(_ threadID: UUID) -> URL? {
        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        let path = thread?.worktreePath
            ?? thread?.repoRootPath
            ?? agentWorkspace.activeRepoOrWorktreeRoot
            ?? currentProject?.url.path
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func resolveScopedWorkingTreeChanges(
        for threadID: UUID,
        files: [TurnChangedFile]
    ) async throws -> (repoURL: URL, changes: [FileChange], isInitial: Bool) {
        guard let repoURL = resolveRepoRootForThread(threadID) else {
            throw WorkingTree.Failure(message: L("Cannot locate repository for this thread.", "无法定位当前会话对应的代码仓库。"))
        }
        let status = try await Git.status(in: repoURL)
        let matched = SessionHunkCommitPlanner.filterWorkingTreeChanges(status.changes, matching: files)
        guard !matched.isEmpty else {
            throw WorkingTree.Failure(message: L("No uncommitted working-tree changes remain for this session's files.", "本会话修改的文件暂无未提交变更。"))
        }
        return (repoURL, matched, status.isInitial)
    }

    private func refreshOpenProjectAfterScopedCommit(
        repoURL: URL,
        committedPaths: Set<String>,
        partialPaths: Set<String> = [],
        newHeadOID: String
    ) {
        if let matchedProject = matchingOpenProject(forPath: repoURL.path) {
            if !committedPaths.isEmpty {
                cleanupWorkingTreeReviewThreads(
                    in: matchedProject,
                    committedPaths: committedPaths,
                    partialPaths: partialPaths
                )
                // Keep partially committed files in AI groups because their remaining uncommitted hunks stay in the working tree.
                let fullyCommittedPaths = committedPaths.subtracting(partialPaths)
                if !fullyCommittedPaths.isEmpty {
                    updateAIGroupsAfterExternalCommit(
                        committedPaths: fullyCommittedPaths,
                        in: matchedProject,
                        newHeadOID: newHeadOID
                    )
                }
            }
            afterHistoryChanged(matchedProject)
        }
    }

    /// Loads the target thread, all transitive subagent child threads, recent peer threads sharing the same
    /// repo/worktree, and each peer thread's own subagent child threads for accurate hunk attribution.
    private func loadHunkCommitPlanningContext(
        threadID: UUID,
        repoURL: URL
    ) async -> OrchestrationEngine.HunkCommitPlanningContext {
        let canonicalRepoRoot = CanonicalPathCache.resolve(repoURL.path)
        let inMemoryThread = agentWorkspace.threads.first(where: { $0.id == threadID })

        guard let coordinator = agentServices else {
            var directChildrenByParent: [UUID: [AgentThreadRecord]] = [:]
            for t in agentWorkspace.threads {
                if let parentID = t.parentThreadID {
                    directChildrenByParent[parentID, default: []].append(t)
                }
                if let spawnedByID = t.spawnedByThreadID, spawnedByID != t.parentThreadID {
                    directChildrenByParent[spawnedByID, default: []].append(t)
                }
            }

            func isSameRepo(_ candidate: AgentThreadRecord) -> Bool {
                SessionFileAttribution.belongsToCanonicalRepoRoot(
                    worktreePath: candidate.worktreePath,
                    repoRootPath: candidate.repoRootPath,
                    canonicalRepoRoot: canonicalRepoRoot
                )
            }

            func collectDescendants(rootID: UUID, requireSameRepoForSpawned: Bool) -> [AgentThreadRecord] {
                var visited: Set<UUID> = [rootID]
                var queue: [UUID] = [rootID]
                var result: [AgentThreadRecord] = []
                var idx = 0
                while idx < queue.count {
                    let parentID = queue[idx]
                    idx += 1
                    for child in directChildrenByParent[parentID] ?? [] {
                        if requireSameRepoForSpawned && child.origin != .subagent && child.spawnedByThreadID != nil && !isSameRepo(child) {
                            continue
                        }
                        if visited.insert(child.id).inserted {
                            result.append(child)
                            queue.append(child.id)
                        }
                    }
                }
                return result
            }

            let children = collectDescendants(rootID: threadID, requireSameRepoForSpawned: true)
            let descendantIDs = Set(children.map(\.id))

            let eligibleCandidates = agentWorkspace.threads.filter { candidate in
                candidate.id != threadID
                    && !descendantIDs.contains(candidate.id)
                    && !(candidate.origin == .subagent && candidate.parentThreadID != nil)
                    && isSameRepo(candidate)
            }
            let eligibleIDs = Set(eligibleCandidates.map(\.id))

            func hasEligibleParent(_ candidate: AgentThreadRecord) -> Bool {
                if let pid = candidate.parentThreadID, pid != threadID, eligibleIDs.contains(pid) {
                    return true
                }
                if let sid = candidate.spawnedByThreadID, sid != threadID, eligibleIDs.contains(sid) {
                    return true
                }
                return false
            }

            let primaryPeers = eligibleCandidates.filter { !hasEligibleParent($0) }
            let secondaryPeers = eligibleCandidates.filter { hasEligibleParent($0) }
            var peerThreads: [AgentThreadRecord] = []
            var peerChildrenByPeerID: [UUID: [AgentThreadRecord]] = [:]
            var coveredOrSelectedIDs: Set<UUID> = []

            func appendPeerIfEligible(_ candidate: AgentThreadRecord) {
                guard !coveredOrSelectedIDs.contains(candidate.id) else { return }
                let loadedChildren = collectDescendants(rootID: candidate.id, requireSameRepoForSpawned: true)
                    .filter { $0.id != threadID && !descendantIDs.contains($0.id) }
                if candidate.origin.isContextArtifactOrigin,
                   (!SessionFileAttribution.threadHasPotentialEdits(candidate, childThreads: loadedChildren, repoRoot: repoURL)
                    || SessionFileAttribution.isSourceLinkedReadOnlyReview(
                        candidate,
                        childThreads: loadedChildren,
                        forSourceThreadID: threadID,
                        repoRoot: repoURL
                    )) {
                    coveredOrSelectedIDs.insert(candidate.id)
                    for child in loadedChildren {
                        coveredOrSelectedIDs.insert(child.id)
                    }
                    return
                }
                peerThreads.append(candidate)
                coveredOrSelectedIDs.insert(candidate.id)
                if !loadedChildren.isEmpty {
                    peerChildrenByPeerID[candidate.id] = loadedChildren
                    for child in loadedChildren {
                        coveredOrSelectedIDs.insert(child.id)
                    }
                }
            }

            for candidate in primaryPeers {
                appendPeerIfEligible(candidate)
            }
            for candidate in secondaryPeers {
                appendPeerIfEligible(candidate)
            }

            return OrchestrationEngine.HunkCommitPlanningContext(
                thread: inMemoryThread,
                childThreads: children,
                peerThreads: peerThreads,
                peerChildThreadsByPeerID: peerChildrenByPeerID
            )
        }

        var storedContext = await coordinator.orchestration.hunkCommitPlanningContext(
            threadID: threadID,
            repoURL: repoURL
        )
        if storedContext.thread == nil {
            storedContext.thread = inMemoryThread
        }
        return storedContext
    }

    private func resolveScopedHunkCommitPlan(
        for threadID: UUID,
        files: [TurnChangedFile],
        scoped: (repoURL: URL, changes: [FileChange], isInitial: Bool)
    ) async throws -> SessionHunkCommitPlanner.Plan {
        let context = await loadHunkCommitPlanningContext(threadID: threadID, repoURL: scoped.repoURL)
        guard let targetThread = context.thread else {
            return SessionHunkCommitPlanner.Plan(
                repoURL: scoped.repoURL,
                isInitial: scoped.isInitial,
                whole: scoped.changes,
                partial: [],
                skippedPaths: [],
                conflicts: [],
                filePlans: scoped.changes.map {
                    SessionHunkCommitPlanner.FilePlan(path: $0.path, mode: .whole, excludedLineCount: 0)
                }
            )
        }
        return try await SessionHunkCommitPlanner.plan(
            thread: targetThread,
            childThreads: context.childThreads,
            peerThreads: context.peerThreads,
            peerChildThreadsByPeerID: context.peerChildThreadsByPeerID,
            files: files,
            workingTreeChanges: scoped.changes,
            isInitial: scoped.isInitial,
            in: scoped.repoURL
        )
    }

    /// Lightweight background probe triggered when the "Changed Files" popover or inspector opens so shared files
    /// show hunk-scoped / overlap / no-changes badges immediately without slowing down UI presentation.
    func refreshThreadChangedFilesHunkPreview(threadID: UUID, files: [TurnChangedFile]) {
        guard let coordinator = agentServices else { return }
        coordinator.changedFilesHunkPreviewTasks[threadID]?.task.cancel()
        guard !files.isEmpty else {
            coordinator.changedFilesHunkPreviewTasks.removeValue(forKey: threadID)
            agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                state.hunkPreviewByPath = [:]
            }
            return
        }

        coordinator.nextChangedFilesHunkPreviewToken &+= 1
        let previewToken = coordinator.nextChangedFilesHunkPreviewToken

        let task = Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            defer {
                if coordinator.changedFilesHunkPreviewTasks[threadID]?.token == previewToken {
                    coordinator.changedFilesHunkPreviewTasks.removeValue(forKey: threadID)
                }
            }
            do {
                guard let repoURL = self.resolveRepoRootForThread(threadID) else { return }
                let status = try await Git.status(in: repoURL)
                try Task.checkCancellation()
                guard coordinator.changedFilesHunkPreviewTasks[threadID]?.token == previewToken else { return }

                let matched = SessionHunkCommitPlanner.filterWorkingTreeChanges(status.changes, matching: files)
                var matchedPaths: Set<String> = []
                for change in matched {
                    matchedPaths.insert(change.path)
                    if let oldPath = change.oldPath, !oldPath.isEmpty {
                        matchedPaths.insert(oldPath)
                    }
                }
                var preview: [String: SessionHunkCommitPlanner.FilePreviewStatus] = [:]

                if !matched.isEmpty {
                    let plan = try await self.resolveScopedHunkCommitPlan(
                        for: threadID,
                        files: files,
                        scoped: (repoURL, matched, status.isInitial)
                    )
                    try Task.checkCancellation()
                    guard coordinator.changedFilesHunkPreviewTasks[threadID]?.token == previewToken else { return }
                    preview = plan.previewStatusByPath
                    // Propagate renamed files' status (e.g. `.conflict(.overlappingEdit)`) back to `oldPath`
                    // so the popover/inspector row keyed by the original session path displays the true status
                    // instead of falling through to `.skipped` ("No changes").
                    for change in matched {
                        if let oldPath = change.oldPath, !oldPath.isEmpty,
                           let statusForNewPath = preview[change.path],
                           preview[oldPath] == nil {
                            preview[oldPath] = statusForNewPath
                        }
                    }
                }

                // Mark session files that are no longer present in uncommitted working-tree changes as `.skipped` ("No changes").
                for file in files where !matchedPaths.contains(file.path) && preview[file.path] == nil {
                    preview[file.path] = .skipped
                }

                self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                    if state.hunkPreviewByPath != preview {
                        state.hunkPreviewByPath = preview
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      coordinator.changedFilesHunkPreviewTasks[threadID]?.token == previewToken else {
                    return
                }
                self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                    if !state.hunkPreviewByPath.isEmpty {
                        state.hunkPreviewByPath = [:]
                    }
                }
            }
        }
        coordinator.changedFilesHunkPreviewTasks[threadID] = (token: previewToken, task: task)
    }

    private enum HunkConflictUserResolution {
        case proceed(SessionHunkCommitPlanner.Plan, policy: AgentChangedFilesAITaskState.CommitMessageConflictPolicy)
        case cancel
    }

    private func buildWholeFallbackPlan(
        from plan: SessionHunkCommitPlanner.Plan,
        allMatchedChanges: [FileChange]
    ) -> SessionHunkCommitPlanner.Plan {
        let conflictPathSet = Set(plan.conflicts.map(\.path))
        let conflictChanges = allMatchedChanges.filter { conflictPathSet.contains($0.path) }
        var mergedWhole = plan.whole
        var mergedPlans = plan.filePlans
        for ch in conflictChanges {
            if !mergedWhole.contains(where: { $0.path == ch.path }) {
                mergedWhole.append(ch)
            }
            if !mergedPlans.contains(where: { $0.path == ch.path }) {
                mergedPlans.append(SessionHunkCommitPlanner.FilePlan(path: ch.path, mode: .whole, excludedLineCount: 0))
            }
        }
        return SessionHunkCommitPlanner.Plan(
            repoURL: plan.repoURL,
            isInitial: plan.isInitial,
            whole: mergedWhole,
            partial: plan.partial,
            skippedPaths: plan.skippedPaths,
            conflicts: [],
            filePlans: mergedPlans
        )
    }

    private func applyConflictPolicy(
        _ policy: AgentChangedFilesAITaskState.CommitMessageConflictPolicy,
        to plan: SessionHunkCommitPlanner.Plan,
        allMatchedChanges: [FileChange]
    ) -> SessionHunkCommitPlanner.Plan? {
        guard !plan.conflicts.isEmpty else { return plan }
        switch policy {
        case .none:
            return nil
        case .safeOnly:
            guard !plan.commitChanges.isEmpty else { return nil }
            var safe = plan
            safe.conflicts = []
            return safe
        case .includeWhole:
            return buildWholeFallbackPlan(from: plan, allMatchedChanges: allMatchedChanges)
        }
    }

    private func resolveHunkConflictsWithUser(
        plan: SessionHunkCommitPlanner.Plan,
        allMatchedChanges: [FileChange],
        sourceFiles: [TurnChangedFile],
        isCommitAction: Bool
    ) throws -> HunkConflictUserResolution {
        if plan.conflicts.isEmpty {
            if plan.commitChanges.isEmpty {
                throw WorkingTree.Failure(message: L(
                    "None of this session's hunks remain uncommitted in the working tree (remaining edits belong to another session or local work).",
                    "本会话修改的变更块已不在当前工作区未提交变更中（同文件中的其余修改属于其他会话或本地改动）。"
                ))
            }
            return .proceed(plan, policy: .none)
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L(
            "Overlapping changes detected in \(plan.conflicts.count) file(s)",
            "检测到 \(plan.conflicts.count) 个文件存在重叠修改"
        )

        let previewLines = plan.conflicts.prefix(8).map { conflict in
            "• \((conflict.path as NSString).lastPathComponent) — \(conflict.reason.localizedDescription)"
        }
        let extra = plan.conflicts.count > 8
            ? "\n" + L("… and \(plan.conflicts.count - 8) more file(s)", "… 以及另外 \(plan.conflicts.count - 8) 个文件")
            : ""
        alert.informativeText = L(
            "Another session or local edit touched the same region as this session, so these file(s) cannot be split automatically by hunk:\n\n\(previewLines.joined(separator: "\n"))\(extra)",
            "其他会话或本地编辑触碰了与本会话重叠的区域，以下文件无法自动按变更块干净分离：\n\n\(previewLines.joined(separator: "\n"))\(extra)"
        )

        let hasCleanFiles = !plan.commitChanges.isEmpty
        if hasCleanFiles {
            alert.addButton(withTitle: isCommitAction
                ? L("Commit \(plan.commitChanges.count) Safe File(s) Only", "仅提交其余 \(plan.commitChanges.count) 个无冲突文件")
                : L("Use \(plan.commitChanges.count) Safe File(s) Only", "仅基于其余 \(plan.commitChanges.count) 个无冲突文件生成"))
            alert.addButton(withTitle: L("Inspect Conflict in Diff", "打开冲突文件检查"))
            alert.addButton(withTitle: L("Include Whole File(s) Anyway", "仍按整文件一并包含"))
            alert.addButton(withTitle: L("Cancel", "取消"))
        } else {
            alert.addButton(withTitle: L("Inspect Conflict in Diff", "打开冲突文件检查"))
            alert.addButton(withTitle: isCommitAction
                ? L("Commit Whole File(s) Anyway", "仍按整文件提交")
                : L("Generate for Whole File(s)", "仍按整文件生成"))
            alert.addButton(withTitle: L("Cancel", "取消"))
        }

        let response = alert.runModal()
        try Task.checkCancellation()

        func openFirstConflictInDiff() {
            if let firstPath = plan.conflicts.first?.path {
                let scope = sourceFiles.isEmpty ? nil : TurnChangesScope(
                    title: L("Session Changes", "会话变更"),
                    files: sourceFiles,
                    repoRootPath: plan.repoURL.path
                )
                if let matchedTurnFile = sourceFiles.first(where: { $0.path == firstPath }) {
                    openTurnChangedFileDiff(matchedTurnFile, scope: scope)
                } else {
                    openTurnChangedFileDiff(TurnChangedFile(path: firstPath, statusCode: "M"), scope: scope)
                }
            }
        }

        if hasCleanFiles {
            switch response {
            case .alertFirstButtonReturn:
                var safePlan = plan
                safePlan.conflicts = []
                return .proceed(safePlan, policy: .safeOnly)
            case .alertSecondButtonReturn:
                openFirstConflictInDiff()
                return .cancel
            case .alertThirdButtonReturn:
                return .proceed(buildWholeFallbackPlan(from: plan, allMatchedChanges: allMatchedChanges), policy: .includeWhole)
            default:
                return .cancel
            }
        } else {
            switch response {
            case .alertFirstButtonReturn:
                openFirstConflictInDiff()
                return .cancel
            case .alertSecondButtonReturn:
                return .proceed(buildWholeFallbackPlan(from: plan, allMatchedChanges: allMatchedChanges), policy: .includeWhole)
            default:
                return .cancel
            }
        }
    }

    private func buildPartialMetadata(
        for plan: SessionHunkCommitPlanner.Plan
    ) -> (badges: [String: String], help: [String: String]) {
        var partialBadges: [String: String] = [:]
        var partialHelp: [String: String] = [:]
        for fp in plan.filePlans where fp.isPartial {
            if let badge = fp.shortBadgeText {
                partialBadges[fp.path] = badge
            }
            partialHelp[fp.path] = fp.detailedHelpText
        }
        return (partialBadges, partialHelp)
    }

    private func executeScopedHunkCommit(
        message: String,
        plan: SessionHunkCommitPlanner.Plan
    ) async throws -> WorkingTree.CommitResult {
        if plan.partial.isEmpty {
            return try await WorkingTree.commit(
                message: message,
                changes: plan.whole,
                amend: false,
                in: plan.repoURL
            )
        }
        return try await WorkingTree.commit(
            message: message,
            whole: plan.whole,
            partial: plan.partial,
            amend: false,
            in: plan.repoURL
        )
    }

    @discardableResult
    private func runChangedFilesAITask(
        threadID: UUID,
        kind: AgentServicesCoordinator.ChangedFilesAITaskKind,
        files: [TurnChangedFile],
        appStoreErrorDescription: String,
        coordinatorOverride: AgentServicesCoordinator? = nil,
        setRunning: @escaping @MainActor (inout AgentChangedFilesAITaskState, Date) -> Void,
        clearRunningIfNeeded: @escaping @MainActor (inout AgentChangedFilesAITaskState) -> Void,
        setFailed: @escaping @MainActor (inout AgentChangedFilesAITaskState, String) -> Void,
        onTaskCreated: (@MainActor (UInt64) -> Void)? = nil,
        onCancelled: (@MainActor (UInt64) async -> Void)? = nil,
        onFailed: (@MainActor (UInt64, Error) async -> Void)? = nil,
        work: @escaping @MainActor ((repoURL: URL, changes: [FileChange], isInitial: Bool)) async throws -> Void
    ) -> UInt64? {
        guard !AppEnvironment.isAppStore else {
            showChangedFilesAIFeedback(appStoreErrorDescription)
            return nil
        }
        guard let coordinator = coordinatorOverride ?? agentServices else { return nil }
        guard viewer.saveEdits() else { return nil }

        let key = AgentServicesCoordinator.ChangedFilesAITaskKey(threadID: threadID, kind: kind)
        coordinator.changedFilesAITasks[key]?.task.cancel()
        coordinator.nextChangedFilesAITaskToken &+= 1
        let taskToken = coordinator.nextChangedFilesAITaskToken
        onTaskCreated?(taskToken)
        let startedAt = Date()
        agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
            setRunning(&state, startedAt)
        }

        let task = Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            defer {
                if coordinator.changedFilesAITasks[key]?.token == taskToken {
                    coordinator.changedFilesAITasks.removeValue(forKey: key)
                }
            }
            do {
                let scoped = try await self.resolveScopedWorkingTreeChanges(for: threadID, files: files)
                try Task.checkCancellation()
                guard coordinator.changedFilesAITasks[key]?.token == taskToken else {
                    await onCancelled?(taskToken)
                    return
                }
                try await work(scoped)
            } catch is CancellationError {
                if coordinator.changedFilesAITasks[key]?.token == taskToken {
                    self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                        clearRunningIfNeeded(&state)
                    }
                }
                await onCancelled?(taskToken)
            } catch {
                guard coordinator.changedFilesAITasks[key]?.token == taskToken else {
                    await onCancelled?(taskToken)
                    return
                }
                self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                    setFailed(&state, error.localizedDescription)
                }
                self.showChangedFilesAIFeedback(error.localizedDescription)
                await onFailed?(taskToken, error)
            }
        }
        coordinator.changedFilesAITasks[key] = (token: taskToken, task: task)
        return taskToken
    }

    private func cancelChangedFilesAITask(
        threadID: UUID,
        kind: AgentServicesCoordinator.ChangedFilesAITaskKind,
        coordinatorOverride: AgentServicesCoordinator? = nil,
        clearRunningIfNeeded: @escaping @MainActor (inout AgentChangedFilesAITaskState) -> Void
    ) {
        let key = AgentServicesCoordinator.ChangedFilesAITaskKey(threadID: threadID, kind: kind)
        (coordinatorOverride ?? agentServices)?.changedFilesAITasks.removeValue(forKey: key)?.task.cancel()
        agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
            clearRunningIfNeeded(&state)
        }
    }

    @discardableResult
    func startThreadChangedFilesReview(
        threadID: UUID,
        files: [TurnChangedFile],
        promptPreset: AIReviewPromptPreset? = nil,
        isAutoTriggered: Bool = false,
        reuseReviewThreadID: UUID? = nil,
        coordinatorOverride: AgentServicesCoordinator? = nil
    ) -> UInt64? {
        @MainActor
        final class ReviewTaskStateBox {
            var taskToken: UInt64 = 0
            var reviewThreadID: UUID? = nil
        }

        let selection = settings.aiTaskModelSelection(for: .review)
        let provider = selection.provider.legacyAgentProvider ?? settings.aiProvider(for: .review)
        let model = selection.modelID ?? settings.aiModel(for: provider, task: .review)
        let providerLabel = selection.provider.displayName
        let isChinese = Localization.isChinese
        let preset = promptPreset ?? settings.defaultReviewPromptPreset
        let configuredReviewRuntimeMode = settings.aiReviewRuntimeMode
        let isDifCLISkillDisabled = settings.disabledSkillIDs.contains("\(SkillSourceKind.builtIn.rawValue):diffcode-cli")
        let reviewModelHasRemoteEndpoint: Bool = {
            let instanceID = selection.instanceID
            guard let cfg = agentWorkspace.providerInstances.first(where: {
                $0.kind == selection.provider && (instanceID == nil || $0.id == instanceID)
            }),
                  let host = cfg.endpointURL?.host?.lowercased(),
                  !host.isEmpty else {
                return false
            }
            return host != "127.0.0.1" && host != "localhost" && host != "::1"
        }()
        let reviewSupportsLocalShellCLI = !AppEnvironment.isAppStore
            && selection.provider != .openAIAPI
            && selection.provider != .anthropicAPI
            && !reviewModelHasRemoteEndpoint
        let cachedSourceThread = agentWorkspace.threads.first(where: { $0.id == threadID })
        let initialTargetTurnID = cachedSourceThread?.turns.last?.id
        let activeCoordinator = coordinatorOverride ?? agentServices
        let taskBox = ReviewTaskStateBox()

        return runChangedFilesAITask(
            threadID: threadID,
            kind: .review,
            files: files,
            appStoreErrorDescription: AIReviewError.unavailableInAppStore.localizedDescription,
            coordinatorOverride: coordinatorOverride,
            setRunning: { state, startedAt in
                state.review = .running(startedAt: startedAt)
                state.reviewThreadID = nil
            },
            clearRunningIfNeeded: { state in
                if case .running = state.review { state.review = .idle }
            },
            setFailed: { state, message in
                state.review = .failed(message: message)
            },
            onTaskCreated: { [weak self, weak activeCoordinator] token in
                taskBox.taskToken = token
                guard let self, let coordinator = activeCoordinator ?? self.agentServices else { return }
                self.reconcileDeferredAutoReviewOnReviewTaskReplaced(
                    threadID: threadID,
                    newTaskToken: token,
                    isAutoTriggered: isAutoTriggered,
                    coordinator: coordinator
                )
            },
            onCancelled: { [weak self, weak activeCoordinator] token in
                guard let self, let coordinator = activeCoordinator ?? self.agentServices else { return }
                self.cancelDeferredAutoReviewCompletion(
                    threadID: threadID,
                    taskToken: token,
                    reviewThreadIDOverride: taskBox.reviewThreadID,
                    coordinator: coordinator
                )
            },
            onFailed: { [weak self, weak activeCoordinator] token, error in
                guard let self, let coordinator = activeCoordinator ?? self.agentServices else { return }
                let outcome: AutoReviewFinalNotificationOutcome
                if let reviewError = error as? AIReviewError, reviewError == .noChangesToReview {
                    outcome = .noChangesToReview
                } else {
                    outcome = .failed(
                        message: error.localizedDescription,
                        reviewThreadID: taskBox.reviewThreadID
                    )
                }
                await self.finishDeferredAutoReviewCompletion(
                    threadID: threadID,
                    taskToken: token,
                    outcome: outcome,
                    coordinator: coordinator
                )
            }
        ) { [weak self, weak activeCoordinator] scoped in
            guard let self, let coordinator = activeCoordinator ?? self.agentServices else { return }
            let liveSourceThread = await coordinator.orchestration.thread(id: threadID) ?? cachedSourceThread
            let effectiveTargetTurnID = liveSourceThread?.turns.last?.id ?? initialTargetTurnID
            let sourceReference = liveSourceThread.map { SessionReference(thread: $0) }
            let executionPlan = SessionReviewExecutionPlan.resolve(
                sourceThreadRuntimeMode: liveSourceThread?.runtimeMode,
                configuredReviewRuntimeMode: configuredReviewRuntimeMode,
                presetAutoFix: preset.autoFixInSourceSession,
                isDifCLISkillDisabled: isDifCLISkillDisabled,
                supportsLocalShellCLI: reviewSupportsLocalShellCLI
            )

            let scope = AIReviewScope.workingTree(
                files: scoped.changes,
                excludedLines: [:],
                isInitial: scoped.isInitial,
                isPartialSelection: true
            )
            let changedPaths = scoped.changes.map(\.path)
            let sourceTitle = liveSourceThread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let scopeTitle = sourceTitle.isEmpty
                ? L("Session Changes", "会话改动")
                : L("Session Changes · \(sourceTitle)", "会话改动 · \(sourceTitle)")
            let initialMeta = AgentReviewThreadMetadata(
                targetKind: Project.AIReviewTarget.workingTree.targetKind,
                sourceThreadID: threadID,
                autoFixInSourceSession: executionPlan.autoFixEnabled,
                reviewScopeTitle: scopeTitle,
                reviewPromptName: preset.displayName,
                reviewFileCount: changedPaths.count,
                reviewChangedFiles: changedPaths
            )
            let validatedReuseThreadID: UUID?
            if let reuseReviewThreadID,
               let candidate = await coordinator.orchestration.thread(id: reuseReviewThreadID),
               candidate.origin == .review,
               !candidate.isArchived,
               candidate.reviewMetadata?.sourceThreadID == threadID {
                validatedReuseThreadID = candidate.id
            } else {
                validatedReuseThreadID = nil
            }

            let baseUserMessageHeader: String = {
                if let sourceReference {
                    return "\(scopeTitle) · \(SessionReferenceCodec.encodeToken(sourceReference))"
                }
                return scopeTitle
            }()
            let changedFileSummary = changedPaths.prefix(4).joined(separator: "\n")
            let freshUserMessage = "\(baseUserMessageHeader)\n\(changedFileSummary)"
            let followUpUserMessage = "\(L("Follow-up Review · \(baseUserMessageHeader)", "继续审查 · \(baseUserMessageHeader)"))\n\(changedFileSummary)"

            // Atomically reuse the existing review thread inside `withThreadGate` if it is still idle and unarchived,
            // or seamlessly fall back to a brand-new review thread without disturbing any concurrent run.
            let managed = try await coordinator.orchestration.beginExternalManagedTurn(
                threadID: validatedReuseThreadID,
                title: L("Review: \(scopeTitle)", "审查：\(scopeTitle)"),
                preserveExistingTitle: validatedReuseThreadID != nil,
                fallbackToNewThreadIfUnavailable: validatedReuseThreadID != nil,
                origin: .review,
                projectID: liveSourceThread?.projectID,
                repoRootPath: liveSourceThread?.repoRootPath ?? scoped.repoURL.path,
                worktreePath: scoped.repoURL.path,
                branch: liveSourceThread?.branch,
                modelSelection: selection,
                runtimeMode: executionPlan.runtimeMode,
                cliControlMode: executionPlan.cliControlMode,
                userMessage: validatedReuseThreadID != nil ? followUpUserMessage : freshUserMessage,
                fallbackUserMessage: freshUserMessage,
                reviewMetadata: initialMeta,
                onCancel: { [weak self] in
                    Task { @MainActor in
                        self?.cancelThreadChangedFilesAIReview(threadID: threadID)
                    }
                }
            )
            let reviewThreadID = managed.record.id
            let turnID = managed.turnID
            taskBox.reviewThreadID = reviewThreadID
            if var deferred = coordinator.deferredAutoReviewNotificationsByThreadID[threadID],
               case .reviewRunning(let existingToken, _) = deferred.phase,
               existingToken == taskBox.taskToken {
                deferred.phase = .reviewRunning(taskToken: existingToken, reviewThreadID: reviewThreadID)
                coordinator.deferredAutoReviewNotificationsByThreadID[threadID] = deferred
                self.suppressAutoReviewBanner(forTurnID: turnID, coordinator: coordinator)
            }
            let isFollowUpReview = validatedReuseThreadID != nil
                && reviewThreadID == validatedReuseThreadID
                && managed.record.turns.count > 1
            let resumeSessionID: String?
            let portableHistoryPreamble: String?
            if isFollowUpReview {
                let currentTurn = managed.record.turns.last
                resumeSessionID = TurnHandoverInfo.normalizedNonEmpty(currentTurn?.providerSessionID)
                let priorTurns = Array(managed.record.turns.dropLast())
                let handoffReason = currentTurn?.handover?.reason ?? "session_recreated"
                let portable = PortableContextHandoff.buildPortableHistoryContext(
                    for: managed.record,
                    turns: priorTurns,
                    reason: handoffReason
                )
                portableHistoryPreamble = portable.isEmpty ? nil : portable
            } else {
                resumeSessionID = nil
                portableHistoryPreamble = nil
            }
            self.upsertThreadInViewModel(managed.record)

            let cliEnv: [String: String]
            if executionPlan.cliControlMode == .enabled {
                if coordinator.cliControlServer == nil {
                    await self.startLocalCLIControlServer(coordinator: coordinator)
                }
                cliEnv = await coordinator.cliControlServer?.environmentForThread(
                    threadID: reviewThreadID,
                    projectID: liveSourceThread?.projectID
                ) ?? [:]
            } else {
                cliEnv = [:]
            }
            let effectiveAutoFixEnabled = executionPlan.autoFixEnabled
                && executionPlan.cliControlMode == .enabled
                && !cliEnv.isEmpty
                && executionPlan.runtimeMode != .disabled
            if executionPlan.autoFixEnabled != effectiveAutoFixEnabled {
                var syncedMeta = initialMeta
                syncedMeta.autoFixInSourceSession = effectiveAutoFixEnabled
                await coordinator.orchestration.updateExternalManagedTurnContext(
                    threadID: reviewThreadID,
                    turnID: turnID,
                    reviewMetadata: syncedMeta
                )
            }
            let sourceContext = sourceReference.map {
                AIReviewSourceSessionContext(
                    reference: $0,
                    reviewThreadID: reviewThreadID,
                    autoFixInSourceSession: effectiveAutoFixEnabled,
                    canUseDifCLI: effectiveAutoFixEnabled,
                    effectiveRuntimeMode: executionPlan.runtimeMode,
                    isFollowUpReview: isFollowUpReview
                )
            }

            let result: AIReviewResult
            do {
                // A newer review may have replaced this one while the conversation was being created;
                // don't let this stale run claim the source thread's review state.
                try Task.checkCancellation()
                self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                    state.reviewThreadID = reviewThreadID
                }
                result = try await self.withOrchestrationDeltaStream(
                    coordinator: coordinator,
                    threadID: reviewThreadID,
                    turnID: turnID
                ) { onDelta, onRuntimeRequest in
                    try await AICodeReviewer.generate(
                        repoRoot: scoped.repoURL,
                        scope: scope,
                        repoContext: nil,
                        provider: provider,
                        model: model,
                        modelSelection: selection,
                        providerDisplayName: providerLabel,
                        isChinese: isChinese,
                        promptTemplate: preset.prompt,
                        promptName: preset.displayName,
                        sourceSessionContext: sourceContext,
                        resumeSessionID: resumeSessionID,
                        portableHistoryPreamble: portableHistoryPreamble,
                        environmentOverrides: cliEnv,
                        runtimeMode: executionPlan.runtimeMode,
                        persistSession: true,
                        onPromptReady: { [weak coordinator] fullPrompt in
                            Task {
                                await coordinator?.orchestration.updateExternalManagedTurnContext(
                                    threadID: reviewThreadID,
                                    turnID: turnID,
                                    fullPrompt: fullPrompt
                                )
                            }
                        },
                        onDelta: onDelta,
                        onRuntimeRequest: onRuntimeRequest
                    )
                }
                try Task.checkCancellation()
            } catch is CancellationError {
                await coordinator.orchestration.finishExternalManagedTurn(
                    threadID: reviewThreadID,
                    turnID: turnID,
                    status: .cancelled
                )
                throw CancellationError()
            } catch {
                await coordinator.orchestration.finishExternalManagedTurn(
                    threadID: reviewThreadID,
                    turnID: turnID,
                    status: .failed(error.localizedDescription)
                )
                throw error
            }

            let fileName = result.fileURL.lastPathComponent
            await coordinator.orchestration.finishExternalManagedTurn(
                threadID: reviewThreadID,
                turnID: turnID,
                status: .completed,
                finalMarkdown: result.markdown,
                sessionID: result.sessionID,
                statusNote: L("Saved review report: \(fileName)", "已保存审查报告：\(fileName)"),
                reviewMetadata: AgentReviewThreadMetadata(
                    targetKind: Project.AIReviewTarget.workingTree.targetKind,
                    sourceThreadID: threadID,
                    autoFixInSourceSession: effectiveAutoFixEnabled,
                    reportFilePath: result.fileURL.standardizedFileURL.path,
                    reviewScopeTitle: scopeTitle,
                    reviewRevisionSummary: result.revisionSummary,
                    reviewPromptName: result.promptName ?? preset.displayName,
                    reviewFileCount: result.fileCount,
                    reviewHunkCount: result.hunkCount,
                    reviewChangedFiles: result.changedFiles
                )
            )
            if let effectiveTargetTurnID {
                let effectiveWatermark = await coordinator.orchestration.advanceLastReviewedTurnID(
                    effectiveTargetTurnID,
                    forThreadID: threadID
                )
                if let effectiveWatermark {
                    coordinator.lastReviewedTurnIDByThread[threadID] = effectiveWatermark
                }
            }
            let modelLabel = result.model ?? model ?? providerLabel
            self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                state.review = .completed(
                    markdown: result.markdown,
                    fileURL: result.fileURL,
                    filePaths: changedPaths,
                    modelLabel: modelLabel,
                    promptName: result.promptName ?? preset.displayName,
                    hunkCount: result.hunkCount,
                    provider: selection.provider.rawValue,
                    modelID: result.model ?? model,
                    finishedAt: result.generatedAt
                )
            }
            if isAutoTriggered {
                let isSourceMuted = self.agentWorkspace.thread(forID: threadID)?.isMuted == true
                if !isSourceMuted {
                    if isFollowUpReview {
                        self.showChangedFilesAIFeedback(L("Auto AI Code Review continued in existing review session · Click status badge to open", "自动 AI 审查已在原审查会话中继续完成，点击状态即可查看"))
                    } else {
                        self.showChangedFilesAIFeedback(L("Auto AI Code Review finished · Click status badge to open", "自动 AI 审查已完成，点击状态即可打开审查会话"))
                    }
                }
            } else {
                self.showChangedFilesAIFeedback(L("AI Code Review finished · Click status badge to open the conversation", "AI 审查已完成，点击状态即可打开审查会话"))
            }
            await self.finishDeferredAutoReviewCompletion(
                threadID: threadID,
                taskToken: taskBox.taskToken,
                outcome: .completed(reviewMarkdown: result.markdown, reviewThreadID: reviewThreadID),
                coordinator: coordinator
            )
        }
    }

    private func hasRunningReviewThread(forSourceThreadID sourceThreadID: UUID) -> Bool {
        agentWorkspace.threads.contains { candidate in
            candidate.origin == .review
                && candidate.isRunning
                && candidate.reviewMetadata?.sourceThreadID == sourceThreadID
        }
    }

    /// Evaluates whether a completed thread turn qualifies for automatic two-stage skill extraction
    /// (modeled after Alma's tool-call threshold, exponential backoff, and project-scoped persistence).
    private func scheduleSkillExtractionIfEligible(
        threadID: UUID,
        finishedTurn: AgentTurnRecord,
        coordinator: AgentServicesCoordinator
    ) {
        guard !AppEnvironment.isAppStore,
              finishedTurn.status == .completed,
              settings.skillExtractionEnabled else {
            return
        }
        guard coordinator.skillExtractionTasksByThreadID[threadID] == nil else {
            return
        }

        let config = settings.skillExtractionConfiguration
        let defaultModelSelection = settings.defaultAgentModelSelection

        let task = Task { @MainActor [weak self, weak coordinator] in
            let turnID = finishedTurn.id
            var assignedRunToken: UInt64? = nil
            defer {
                coordinator?.skillExtractionTasksByThreadID.removeValue(forKey: threadID)
                if let token = assignedRunToken,
                   coordinator?.activeSkillExtractionProgressByTurnID[turnID]?.runToken == token {
                    coordinator?.activeSkillExtractionProgressByTurnID.removeValue(forKey: turnID)
                }
                self?.clearSkillExtractionProgress(threadID: threadID, turnID: turnID)
            }
            guard let self, let coordinator else { return }
            guard let liveThread = await coordinator.orchestration.thread(id: threadID),
                  !Task.isCancelled,
                  let hydratedTurn = liveThread.turns.first(where: { $0.id == turnID }) else {
                return
            }

            let projectRootPath = liveThread.worktreePath
                ?? liveThread.repoRootPath
                ?? self.resolveRepoRootForThread(threadID)?.path

            let eligibility = SkillExtractionService.evaluateEligibility(
                thread: liveThread,
                targetTurn: hydratedTurn,
                config: config,
                projectRootPath: projectRootPath
            )
            guard case .eligible = eligibility else {
                let threadSnapshot = liveThread
                Task.detached(priority: .utility) {
                    SkillExtractionService.logEligibilitySkip(
                        eligibility,
                        thread: threadSnapshot,
                        turnID: turnID
                    )
                }
                return
            }

            let threadModelSelection = liveThread.modelSelection
            coordinator.nextSkillExtractionRunToken &+= 1
            let runToken = coordinator.nextSkillExtractionRunToken
            assignedRunToken = runToken
            coordinator.activeSkillExtractionProgressByTurnID[turnID] = (runToken: runToken, lastSequence: 0)
            let sequencer = SkillExtractionProgressSequencer()

            let result = await SkillExtractionService.runExtraction(
                thread: liveThread,
                targetTurn: hydratedTurn,
                config: config,
                projectRootPath: projectRootPath,
                threadModelSelection: threadModelSelection,
                defaultModelSelection: defaultModelSelection,
                onProgress: { [weak self, weak coordinator] progress in
                    let seq = sequencer.next()
                    Task { @MainActor [weak self, weak coordinator] in
                        guard let self, let coordinator else { return }
                        guard let active = coordinator.activeSkillExtractionProgressByTurnID[turnID],
                              active.runToken == runToken,
                              seq > active.lastSequence else {
                            return
                        }
                        coordinator.activeSkillExtractionProgressByTurnID[turnID] = (runToken: runToken, lastSequence: seq)
                        switch progress.stage {
                        case .analyzing, .extracting, .saving:
                            var map = self.agentWorkspace.skillExtractionProgressByThreadID[threadID] ?? [:]
                            map[turnID] = progress
                            self.agentWorkspace.skillExtractionProgressByThreadID[threadID] = map
                        case .suggested, .done, .skipped, .noModel, .failed:
                            self.clearSkillExtractionProgress(threadID: threadID, turnID: turnID)
                        }
                    }
                }
            )

            // Invalidate active run token immediately before clearing progress so any queued onProgress Task is ignored.
            if coordinator.activeSkillExtractionProgressByTurnID[turnID]?.runToken == runToken {
                coordinator.activeSkillExtractionProgressByTurnID.removeValue(forKey: turnID)
            }
            self.clearSkillExtractionProgress(threadID: threadID, turnID: turnID)

            guard !Task.isCancelled, let result else { return }
            _ = await coordinator.orchestration.updateTurnSkillExtraction(
                result.turnState,
                threadID: threadID,
                turnID: turnID
            )

            if result.didWriteToDisk {
                await self.reloadSkillsIntoViewModel()
                self.syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: true)
            }

            if result.stage == .failed, let errorDetail = result.errorDetail {
                let toastText = L(
                    "Automatic skill extraction failed: \(errorDetail.failedPhase)",
                    "自动技能提取失败：\(errorDetail.failedPhase)"
                )
                let showInDetachedWindow = self.agentWorkspace.layoutMode == .detachedWindow
                    && self.agentPaneVisible
                    && (coordinator.detachedWindowController?.window?.isVisible == true)
                let action = ToastAction(title: L("View Details", "查看详情")) { [weak self] in
                    self?.agentWorkspace.activeSkillExtractionErrorPresentation = SkillExtractionErrorSheetPresentation(
                        detail: errorDetail,
                        presentInDetachedWindow: showInDetachedWindow
                    )
                }
                if showInDetachedWindow {
                    self.agentWorkspace.showStandaloneToast(toastText, action: action)
                } else {
                    self.showToast(toastText, action: action)
                }
            }
        }

        coordinator.skillExtractionTasksByThreadID[threadID] = task
    }

    private func clearSkillExtractionProgress(threadID: UUID, turnID: UUID) {
        agentWorkspace.skillExtractionProgressByThreadID[threadID]?.removeValue(forKey: turnID)
        if agentWorkspace.skillExtractionProgressByThreadID[threadID]?.isEmpty == true {
            agentWorkspace.skillExtractionProgressByThreadID.removeValue(forKey: threadID)
        }
    }

    private static func extractedSkillTurnKey(threadID: UUID, turnID: UUID) -> String {
        "\(threadID.uuidString):\(turnID.uuidString)"
    }

    private func saveSuggestedExtractedSkill(
        threadID: UUID,
        turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        let key = Self.extractedSkillTurnKey(threadID: threadID, turnID: turnID)
        guard !coordinator.savingExtractedSkillTurnKeys.contains(key) else { return }
        coordinator.savingExtractedSkillTurnKeys.insert(key)

        let storageTarget = settings.skillExtractionStorageTarget
        Task { @MainActor [weak self, weak coordinator] in
            defer {
                coordinator?.savingExtractedSkillTurnKeys.remove(key)
                self?.clearSkillExtractionProgress(threadID: threadID, turnID: turnID)
            }
            guard let self, let coordinator else { return }
            guard let liveThread = await coordinator.orchestration.thread(id: threadID),
                  let turn = liveThread.turns.first(where: { $0.id == turnID }),
                  let record = turn.skillExtraction?.extractedSkill,
                  record.status == .suggested else {
                return
            }

            let projectRootPath = record.projectRootPath
                ?? liveThread.worktreePath
                ?? liveThread.repoRootPath
                ?? self.resolveRepoRootForThread(threadID)?.path

            var progressMap = self.agentWorkspace.skillExtractionProgressByThreadID[threadID] ?? [:]
            progressMap[turnID] = SkillExtractionProgress(
                threadID: threadID,
                turnID: turnID,
                stage: .saving,
                message: L("Saving skill: \(record.name)…", "正在保存技能：\(record.name)…"),
                extractedSkill: record
            )
            self.agentWorkspace.skillExtractionProgressByThreadID[threadID] = progressMap

            let saved = await SkillExtractionService.saveSkillWithValidation(
                skillName: record.name,
                content: record.content,
                storageTarget: storageTarget,
                projectRootPath: projectRootPath,
                existingDirectoryPath: record.existingPath
            )

            self.clearSkillExtractionProgress(threadID: threadID, turnID: turnID)

            guard let saved else {
                self.agentWorkspace.onShowWorkspaceToast?(L(
                    "Failed to save skill \"\(record.name)\": validation did not pass and changes were rolled back.",
                    "保存技能「\(record.name)」失败：格式校验未通过，已自动回滚。"
                ))
                return
            }

            _ = await coordinator.orchestration.updateExtractedSkillRecord(
                threadID: threadID,
                turnID: turnID
            ) { skill in
                guard skill.status == .suggested else { return false }
                skill.name = saved.name
                skill.description = saved.description
                skill.targetDirectoryPath = saved.directoryPath
                skill.skillFilePath = saved.skillFilePath
                skill.action = saved.action
                skill.status = .saved
                skill.savedAt = Date()
                return true
            }

            await self.reloadSkillsIntoViewModel()
            self.syncSlashCommandsAndSkillsForCurrentWorkspace(forceRefreshProviders: true)

            let displayPath = SkillExtractionService.displayPath(for: saved.skillFilePath, projectRootPath: projectRootPath)
            self.agentWorkspace.onShowWorkspaceToast?(
                saved.action == .created
                    ? L("Saved skill \"\(saved.name)\" to \(displayPath)", "已保存技能「\(saved.name)」到 \(displayPath)")
                    : L("Updated skill \"\(saved.name)\" at \(displayPath)", "已更新技能「\(saved.name)」到 \(displayPath)")
            )
        }
    }

    private func dismissSuggestedExtractedSkill(
        threadID: UUID,
        turnID: UUID,
        coordinator: AgentServicesCoordinator
    ) {
        let key = Self.extractedSkillTurnKey(threadID: threadID, turnID: turnID)
        guard !coordinator.savingExtractedSkillTurnKeys.contains(key) else { return }

        Task { @MainActor [weak coordinator] in
            guard let coordinator else { return }
            guard !coordinator.savingExtractedSkillTurnKeys.contains(key) else { return }
            _ = await coordinator.orchestration.updateExtractedSkillRecord(
                threadID: threadID,
                turnID: turnID
            ) { skill in
                guard skill.status == .suggested else { return false }
                skill.status = .dismissed
                return true
            }
        }
    }

    /// Evaluates whether a completed thread turn qualifies for auto-review on finish and triggers it cleanly
    /// (silently skipping if no uncommitted working-tree changes remain or a review loop would occur).
    func scheduleAutoReviewIfEligible(
        threadID: UUID,
        finishedTurn: AgentTurnRecord,
        coordinator: AgentServicesCoordinator
    ) {
        guard !AppEnvironment.isAppStore, finishedTurn.status == .completed else { return }
        Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator else { return }

            enum EvaluationDecision {
                case skipped
                case superseded
                case absorbedByActiveReview
                case startReview(
                    files: [TurnChangedFile],
                    preset: AIReviewPromptPreset,
                    reuseReviewThreadID: UUID?,
                    latestThread: AgentThreadRecord
                )
            }

            @MainActor
            func evaluate() async -> EvaluationDecision {
                guard let liveThread = await coordinator.orchestration.thread(id: threadID),
                      !liveThread.isArchived,
                      !liveThread.isSettled else {
                    return .superseded
                }
                let hasRunningAutoReviewDeferred: Bool = {
                    if case .reviewRunning = coordinator.deferredAutoReviewNotificationsByThreadID[threadID]?.phase {
                        return true
                    }
                    return false
                }()
                guard liveThread.autoReviewOnFinish,
                      liveThread.supportsAutoReviewOnFinish else {
                    return hasRunningAutoReviewDeferred ? .absorbedByActiveReview : .skipped
                }
                let senderID = AutoReviewTriggerPolicy.extractCrossSessionSenderID(from: finishedTurn.fullPrompt)
                    ?? AutoReviewTriggerPolicy.extractCrossSessionSenderID(from: finishedTurn.userMessage)
                let senderOrigin: AgentThreadOrigin?
                if let senderID {
                    if let inMemory = self.agentWorkspace.threads.first(where: { $0.id == senderID }) {
                        senderOrigin = inMemory.origin
                    } else {
                        senderOrigin = await coordinator.orchestration.thread(id: senderID)?.origin
                    }
                } else {
                    senderOrigin = nil
                }
                if AutoReviewTriggerPolicy.isDispatchedByReviewSession(turn: finishedTurn, senderThreadOrigin: senderOrigin) {
                    // Advance and persist the reviewed watermark past review-dispatched fix turns so a subsequent
                    // read-only user question never falsely re-triggers auto-review (even across app restarts).
                    let persisted = await coordinator.orchestration.advanceLastReviewedTurnID(finishedTurn.id, forThreadID: threadID)
                    coordinator.lastReviewedTurnIDByThread[threadID] = persisted ?? finishedTurn.id
                    if hasRunningAutoReviewDeferred {
                        return .absorbedByActiveReview
                    }
                    if self.agentWorkspace.changedFilesAIState(for: threadID).review.isRunning {
                        // A manual review is actively running and dispatched this fix turn; suppress noisy
                        // source-turn completion without synthesizing a fake auto-review deferral.
                        return .superseded
                    }
                    return .skipped
                }

                // Reconcile any dangling in-memory watermark left over after rollback/rewind.
                if let cachedWatermark = coordinator.lastReviewedTurnIDByThread[threadID],
                   !liveThread.turns.contains(where: { $0.id == cachedWatermark }) {
                    coordinator.lastReviewedTurnIDByThread[threadID] = liveThread.lastReviewedTurnID
                }

                let hasActiveTaskReview = self.agentWorkspace.changedFilesAIState(for: threadID).review.isRunning
                let hasInMemoryRunningReview = self.hasRunningReviewThread(forSourceThreadID: threadID)
                let hasOrchestratedRunningReview = hasInMemoryRunningReview
                    ? true
                    : await coordinator.orchestration.hasRunningReviewThread(forSourceThreadID: threadID)
                let hasActiveReviewThread = hasInMemoryRunningReview || hasOrchestratedRunningReview
                let inMemoryWatermark = coordinator.lastReviewedTurnIDByThread[threadID]
                let resolvedWatermarkIndex = AutoReviewTriggerPolicy.resolvedLastReviewedTurnIndex(
                    in: liveThread.turns,
                    inMemoryLastReviewedTurnID: inMemoryWatermark,
                    persistedLastReviewedTurnID: liveThread.lastReviewedTurnID
                )
                // Only query the legacy review-timestamp fallback when no valid watermark exists in `liveThread.turns`
                // and the thread actually has candidate non-review file edits.
                let lastCompletedReviewStartedAt: Date?
                if resolvedWatermarkIndex == nil,
                   !(hasActiveTaskReview || hasActiveReviewThread),
                   liveThread.turns.contains(where: { !$0.changedFiles.isEmpty && !AutoReviewTriggerPolicy.isDispatchedByReviewSession(turn: $0) }) {
                    lastCompletedReviewStartedAt = await coordinator.orchestration.latestCompletedReviewStartedAt(
                        forSourceThreadID: threadID,
                        sourceProjectID: liveThread.projectID,
                        sourceRepoRootPath: liveThread.repoRootPath,
                        sourceWorktreePath: liveThread.worktreePath
                    )
                } else {
                    lastCompletedReviewStartedAt = nil
                }
                guard let eligibleFiles = AutoReviewTriggerPolicy.eligibleChangedFiles(
                    for: liveThread,
                    finishedTurn: finishedTurn,
                    lastReviewedTurnID: inMemoryWatermark,
                    lastCompletedReviewStartedAt: lastCompletedReviewStartedAt,
                    hasActiveReviewForThread: hasActiveTaskReview || hasActiveReviewThread,
                    senderThreadOrigin: senderOrigin
                ) else {
                    if liveThread.isRunning || !liveThread.queuedMessages.isEmpty {
                        return .superseded
                    }
                    if hasRunningAutoReviewDeferred {
                        return .absorbedByActiveReview
                    }
                    return .skipped
                }
                // Pre-check whether uncommitted changes still exist so auto-review stays silent if the agent already committed.
                // Distinguish transient git status errors (do not advance watermark) from truly empty uncommitted diffs.
                guard let repoURL = self.resolveRepoRootForThread(threadID) else { return .skipped }
                let remainingChanges: [FileChange]
                do {
                    let status = try await Git.status(in: repoURL)
                    remainingChanges = SessionHunkCommitPlanner.filterWorkingTreeChanges(status.changes, matching: eligibleFiles)
                } catch {
                    return .skipped
                }
                guard !remainingChanges.isEmpty else {
                    let persisted = await coordinator.orchestration.advanceLastReviewedTurnID(finishedTurn.id, forThreadID: threadID)
                    coordinator.lastReviewedTurnIDByThread[threadID] = persisted ?? finishedTurn.id
                    return .skipped
                }
                // Resolve any reusable review thread BEFORE the final re-entrancy guard so there is zero `await`
                // suspension between the final guard and `startThreadChangedFilesReview`.
                let preferredReviewThreadID = self.agentWorkspace.changedFilesAIState(for: threadID).reviewThreadID
                let reusableReviewThread = await coordinator.orchestration.latestReusableReviewThread(
                    forSourceThreadID: threadID,
                    preferredReviewThreadID: preferredReviewThreadID
                )
                let hasLatestInMemoryRunningReview = self.hasRunningReviewThread(forSourceThreadID: threadID)
                let hasLatestRunningReview = hasLatestInMemoryRunningReview
                    ? true
                    : await coordinator.orchestration.hasRunningReviewThread(forSourceThreadID: threadID)
                guard let latestThread = await coordinator.orchestration.thread(id: threadID),
                      !latestThread.isArchived,
                      !latestThread.isSettled else {
                    return .superseded
                }
                // Re-verify synchronously (no `await` below this point) that the thread has not resumed running,
                // advanced turns, updated its watermark, or started another review while async checks ran.
                let latestWatermarkIndex = AutoReviewTriggerPolicy.resolvedLastReviewedTurnIndex(
                    in: latestThread.turns,
                    inMemoryLastReviewedTurnID: coordinator.lastReviewedTurnIDByThread[threadID],
                    persistedLastReviewedTurnID: latestThread.lastReviewedTurnID
                )
                let finishedTurnIndex = latestThread.turns.lastIndex(where: { $0.id == finishedTurn.id })
                let alreadyReviewedFinishedTurn = latestWatermarkIndex != nil
                    && finishedTurnIndex != nil
                    && latestWatermarkIndex! >= finishedTurnIndex!
                let latestHasActiveTaskReview = self.agentWorkspace.changedFilesAIState(for: threadID).review.isRunning
                guard latestThread.autoReviewOnFinish,
                      latestThread.supportsAutoReviewOnFinish,
                      !latestThread.isArchived,
                      !latestThread.isSettled,
                      !latestThread.isRunning,
                      latestThread.queuedMessages.isEmpty,
                      latestThread.turns.last?.id == finishedTurn.id,
                      !alreadyReviewedFinishedTurn,
                      !latestHasActiveTaskReview,
                      !self.hasRunningReviewThread(forSourceThreadID: threadID),
                      !hasLatestRunningReview else {
                    if latestThread.isArchived
                        || latestThread.isSettled
                        || latestThread.isRunning
                        || !latestThread.queuedMessages.isEmpty
                        || latestThread.turns.last?.id != finishedTurn.id {
                        return .superseded
                    }
                    if case .reviewRunning = coordinator.deferredAutoReviewNotificationsByThreadID[threadID]?.phase {
                        return .absorbedByActiveReview
                    }
                    return .skipped
                }
                let preset = self.settings.reviewPromptPreset(id: latestThread.autoReviewPromptPresetID)
                return .startReview(
                    files: eligibleFiles,
                    preset: preset,
                    reuseReviewThreadID: reusableReviewThread?.id,
                    latestThread: latestThread
                )
            }

            switch await evaluate() {
            case .skipped:
                self.resolveAutoReviewEvaluationSkipped(
                    threadID: threadID,
                    turnID: finishedTurn.id,
                    coordinator: coordinator
                )
            case .superseded:
                self.resolveAutoReviewEvaluationSuperseded(
                    threadID: threadID,
                    turnID: finishedTurn.id,
                    coordinator: coordinator
                )
            case .absorbedByActiveReview:
                if case .reviewRunning = coordinator.deferredAutoReviewNotificationsByThreadID[threadID]?.phase {
                    self.recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: finishedTurn.id, coordinator: coordinator)
                } else {
                    self.resolveAutoReviewEvaluationSkipped(
                        threadID: threadID,
                        turnID: finishedTurn.id,
                        coordinator: coordinator
                    )
                }
            case .startReview(let files, let preset, let reuseReviewThreadID, let latestThread):
                if let taskToken = self.startThreadChangedFilesReview(
                    threadID: threadID,
                    files: files,
                    promptPreset: preset,
                    isAutoTriggered: true,
                    reuseReviewThreadID: reuseReviewThreadID,
                    coordinatorOverride: coordinator
                ) {
                    self.attachDeferredCompletionToAutoReview(
                        threadID: threadID,
                        turnID: finishedTurn.id,
                        taskToken: taskToken,
                        fallbackTurn: finishedTurn,
                        fallbackThread: latestThread,
                        coordinator: coordinator
                    )
                } else {
                    self.resolveAutoReviewEvaluationSkipped(
                        threadID: threadID,
                        turnID: finishedTurn.id,
                        coordinator: coordinator
                    )
                }
            }
        }
    }

    /// Jumps to the review conversation spawned from `threadID`'s changed files
    /// (falls back to the legacy result overlay for reviews that predate review conversations).
    func openThreadChangedFilesReview(threadID: UUID) {
        let state = agentWorkspace.changedFilesAIState(for: threadID)
        if let reviewThreadID = state.reviewThreadID {
            openAgentThreadInPanel(reviewThreadID)
            return
        }
        switch state.review {
        case .running:
            showChangedFilesAIFeedback(L("Review conversation is being prepared…", "审查会话正在创建，请稍候…"))
        case .completed:
            agentWorkspace.activeChangedFilesAIOverlay = .review(threadID: threadID)
        case .idle, .failed:
            break
        }
    }

    /// Once a changed-files review conversation is deleted (e.g. cleaned up together with its report after a commit,
    /// or removed from the sidebar), its source thread stops offering "View Review".
    private func clearChangedFilesReviewState(forDeletedReviewThread reviewThreadID: UUID) {
        let sourceIDs = agentWorkspace.changedFilesAIStateByThreadID
            .filter { $0.value.reviewThreadID == reviewThreadID }
            .map(\.key)
        for sourceID in sourceIDs {
            cancelThreadChangedFilesAIReview(threadID: sourceID)
            agentWorkspace.updateChangedFilesAIState(for: sourceID) { state in
                state.review = .idle
                state.reviewThreadID = nil
            }
            if agentWorkspace.activeChangedFilesAIOverlay == .review(threadID: sourceID) {
                agentWorkspace.activeChangedFilesAIOverlay = nil
            }
        }
    }

    func startThreadChangedFilesCommitMessage(threadID: UUID, files: [TurnChangedFile]) {
        let format = settings.effectiveCommitMessageFormat
        let selection = settings.aiTaskModelSelection(for: .commit)
        let provider = selection.provider.legacyAgentProvider ?? settings.aiProvider(for: .commit)
        let model = selection.modelID ?? settings.aiModel(for: provider, task: .commit)

        runChangedFilesAITask(
            threadID: threadID,
            kind: .commitMessage,
            files: files,
            appStoreErrorDescription: AICommitError.unavailableInAppStore.localizedDescription,
            setRunning: { state, startedAt in state.commitMessage = .running(startedAt: startedAt) },
            clearRunningIfNeeded: { state in
                if case .running = state.commitMessage { state.commitMessage = .idle }
            },
            setFailed: { state, message in state.commitMessage = .failed(message: message) }
        ) { [weak self] scoped in
            guard let self else { return }
            let rawPlan = try await self.resolveScopedHunkCommitPlan(for: threadID, files: files, scoped: scoped)
            try Task.checkCancellation()
            let resolution = try self.resolveHunkConflictsWithUser(
                plan: rawPlan,
                allMatchedChanges: scoped.changes,
                sourceFiles: files,
                isCommitAction: false
            )
            guard case .proceed(let plan, let conflictPolicy) = resolution else {
                throw CancellationError()
            }

            let plannedFingerprint = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(
                for: scoped.changes.map(\.path),
                in: plan.repoURL
            )

            let message = try await AICommitGenerator.generate(
                repoRoot: plan.repoURL,
                files: plan.commitChanges,
                excludedLines: plan.excludedLinesByPath,
                isInitial: plan.isInitial,
                format: format,
                provider: provider,
                model: model,
                modelSelection: selection
            )
            try Task.checkCancellation()

            let meta = self.buildPartialMetadata(for: plan)

            self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                state.commitMessage = .completed(
                    message: message,
                    filePaths: plan.commitChanges.map(\.path),
                    partialBadgesByPath: meta.badges,
                    partialHelpByPath: meta.help,
                    conflictPolicy: conflictPolicy,
                    plannedFingerprint: plannedFingerprint,
                    finishedAt: Date()
                )
                state.hunkPreviewByPath = rawPlan.previewStatusByPath
            }
            self.showChangedFilesAIFeedback(L("Commit message ready · Click badge to edit & commit", "提交信息已生成，点击状态即可查看编辑并提交"))
        }
    }

    func startThreadChangedFilesAICommit(threadID: UUID, files: [TurnChangedFile]) {
        let format = settings.effectiveCommitMessageFormat
        let selection = settings.aiTaskModelSelection(for: .commit)
        let provider = selection.provider.legacyAgentProvider ?? settings.aiProvider(for: .commit)
        let model = selection.modelID ?? settings.aiModel(for: provider, task: .commit)

        runChangedFilesAITask(
            threadID: threadID,
            kind: .aiCommit,
            files: files,
            appStoreErrorDescription: AICommitError.unavailableInAppStore.localizedDescription,
            setRunning: { state, startedAt in state.aiCommit = .running(startedAt: startedAt) },
            clearRunningIfNeeded: { state in
                if case .running = state.aiCommit { state.aiCommit = .idle }
            },
            setFailed: { state, message in state.aiCommit = .failed(message: message) }
        ) { [weak self] scoped in
            guard let self else { return }
            let rawPlan = try await self.resolveScopedHunkCommitPlan(for: threadID, files: files, scoped: scoped)
            try Task.checkCancellation()
            let resolution = try self.resolveHunkConflictsWithUser(
                plan: rawPlan,
                allMatchedChanges: scoped.changes,
                sourceFiles: files,
                isCommitAction: true
            )
            guard case .proceed(let initialPlan, let conflictPolicy) = resolution else {
                throw CancellationError()
            }

            // Capture on-disk fingerprint & exact staged payload digests BEFORE awaiting remote AI generation
            // to guard against concurrent session edits arriving while the model is running (TOCTOU protection).
            let watchedPaths = initialPlan.commitChanges.map(\.path)
            let beforeFingerprint = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(
                for: watchedPaths,
                in: initialPlan.repoURL
            )
            let beforeStagedDigests = await SessionHunkCommitPlanner.computeStagedPayloadDigests(for: initialPlan)

            let generated = try await AICommitGenerator.generate(
                repoRoot: initialPlan.repoURL,
                files: initialPlan.commitChanges,
                excludedLines: initialPlan.excludedLinesByPath,
                isInitial: initialPlan.isInitial,
                format: format,
                provider: provider,
                model: model,
                modelSelection: selection
            )
            try Task.checkCancellation()

            // Re-verify working tree before executing commit.
            var planToCommit = initialPlan
            let afterFingerprint = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(
                for: watchedPaths,
                in: initialPlan.repoURL
            )
            if afterFingerprint != beforeFingerprint {
                // Re-plan cleanly against the latest working tree. If another session merely added a disjoint hunk
                // while this session's exact staged bytes stayed identical, auto-adopt the refreshed partial plan;
                // otherwise abort auto-commit and preserve the generated message as a draft for user review.
                let refreshedScoped = try? await self.resolveScopedWorkingTreeChanges(for: threadID, files: files)
                let refreshedRawPlan: SessionHunkCommitPlanner.Plan? = if let refreshedScoped {
                    try? await self.resolveScopedHunkCommitPlan(for: threadID, files: files, scoped: refreshedScoped)
                } else {
                    nil
                }
                let refreshedResolvedPlan: SessionHunkCommitPlanner.Plan? = if let refreshedRawPlan, let refreshedScoped {
                    self.applyConflictPolicy(conflictPolicy, to: refreshedRawPlan, allMatchedChanges: refreshedScoped.changes)
                } else {
                    nil
                }
                let afterStagedDigests: [String: SessionHunkCommitPlanner.StagedPayloadDigest]? = if let refreshedResolvedPlan {
                    await SessionHunkCommitPlanner.computeStagedPayloadDigests(for: refreshedResolvedPlan)
                } else {
                    nil
                }

                if let refreshedResolvedPlan,
                   let beforeStagedDigests,
                   let afterStagedDigests,
                   beforeStagedDigests == afterStagedDigests,
                   refreshedResolvedPlan.conflicts.isEmpty {
                    planToCommit = refreshedResolvedPlan
                } else {
                    let meta = self.buildPartialMetadata(for: initialPlan)
                    self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                        state.aiCommit = .idle
                        state.commitMessage = .completed(
                            message: generated,
                            filePaths: initialPlan.commitChanges.map(\.path),
                            partialBadgesByPath: meta.badges,
                            partialHelpByPath: meta.help,
                            conflictPolicy: .none,
                            plannedFingerprint: nil,
                            finishedAt: Date()
                        )
                        if let refreshedRawPlan {
                            state.hunkPreviewByPath = refreshedRawPlan.previewStatusByPath
                        }
                    }
                    self.showChangedFilesAIFeedback(L(
                        "Files changed while generating the commit message. Auto-commit paused — review the saved draft before committing.",
                        "生成提交信息期间文件发生变动，已暂停自动提交并保留草稿，请核对后再提交。"
                    ))
                    return
                }
            }

            let commitResult = try await self.executeScopedHunkCommit(message: generated, plan: planToCommit)
            self.refreshOpenProjectAfterScopedCommit(
                repoURL: planToCommit.repoURL,
                committedPaths: Set(planToCommit.commitChanges.map(\.path)),
                partialPaths: planToCommit.partialPaths,
                newHeadOID: commitResult.hash
            )
            self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                state.aiCommit = .idle
                state.hunkPreviewByPath = [:]
                if case .completed = state.commitMessage {
                    state.commitMessage = .idle
                }
            }
            let firstLine = generated.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? generated
            let partialSuffix = planToCommit.partial.isEmpty
                ? ""
                : L(", \(planToCommit.partial.count) hunk-scoped", "，含 \(planToCommit.partial.count) 个按块部分提交")
            self.showChangedFilesAIFeedback(
                L("AI committed \(commitResult.fileCount) file(s)\(partialSuffix) · \(commitResult.shortHash): \(firstLine)",
                  "AI 提交完成（\(commitResult.fileCount) 个文件\(partialSuffix) · \(commitResult.shortHash)）：\(firstLine)")
            )
        }
    }

    func commitThreadChangedFilesDraft(threadID: UUID, files: [TurnChangedFile], message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showChangedFilesAIFeedback(L("Write a commit message first.", "先写提交说明。"))
            return
        }
        guard !agentWorkspace.changedFilesAIState(for: threadID).isCommittingDraft else { return }
        guard let coordinator = agentServices else { return }
        guard viewer.saveEdits() else { return }

        // Read saved conflict policy & fingerprint from the generated draft so we don't prompt twice when nothing changed.
        var savedPolicy: AgentChangedFilesAITaskState.CommitMessageConflictPolicy = .none
        var savedFingerprint: SessionHunkCommitPlanner.WorkingTreeFingerprint? = nil
        if case let .completed(_, _, _, _, policy, fingerprint, _) = agentWorkspace.changedFilesAIState(for: threadID).commitMessage {
            savedPolicy = policy
            savedFingerprint = fingerprint
        }

        let key = AgentServicesCoordinator.ChangedFilesAITaskKey(threadID: threadID, kind: .commitDraft)
        coordinator.changedFilesAITasks[key]?.task.cancel()
        coordinator.nextChangedFilesAITaskToken &+= 1
        let taskToken = coordinator.nextChangedFilesAITaskToken

        agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
            state.isCommittingDraft = true
        }

        let task = Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            defer {
                if coordinator.changedFilesAITasks[key]?.token == taskToken {
                    coordinator.changedFilesAITasks.removeValue(forKey: key)
                    self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                        state.isCommittingDraft = false
                    }
                }
            }
            do {
                let scoped = try await self.resolveScopedWorkingTreeChanges(for: threadID, files: files)
                try Task.checkCancellation()
                let rawPlan = try await self.resolveScopedHunkCommitPlan(for: threadID, files: files, scoped: scoped)
                try Task.checkCancellation()

                let plan: SessionHunkCommitPlanner.Plan
                if !rawPlan.conflicts.isEmpty,
                   savedPolicy != .none,
                   let savedFingerprint {
                    let currentFingerprint = await SessionHunkCommitPlanner.captureWorkingTreeFingerprint(
                        for: scoped.changes.map(\.path),
                        in: rawPlan.repoURL
                    )
                    if currentFingerprint == savedFingerprint,
                       let reused = self.applyConflictPolicy(savedPolicy, to: rawPlan, allMatchedChanges: scoped.changes) {
                        plan = reused
                    } else {
                        let resolution = try self.resolveHunkConflictsWithUser(
                            plan: rawPlan,
                            allMatchedChanges: scoped.changes,
                            sourceFiles: files,
                            isCommitAction: true
                        )
                        guard case .proceed(let resolved, _) = resolution else { return }
                        plan = resolved
                    }
                } else {
                    let resolution = try self.resolveHunkConflictsWithUser(
                        plan: rawPlan,
                        allMatchedChanges: scoped.changes,
                        sourceFiles: files,
                        isCommitAction: true
                    )
                    guard case .proceed(let resolved, _) = resolution else { return }
                    plan = resolved
                }

                try Task.checkCancellation()
                let commitResult = try await self.executeScopedHunkCommit(message: trimmed, plan: plan)
                self.refreshOpenProjectAfterScopedCommit(
                    repoURL: plan.repoURL,
                    committedPaths: Set(plan.commitChanges.map(\.path)),
                    partialPaths: plan.partialPaths,
                    newHeadOID: commitResult.hash
                )
                if self.agentWorkspace.activeChangedFilesAIOverlay == .commitMessage(threadID: threadID) {
                    self.agentWorkspace.activeChangedFilesAIOverlay = nil
                }
                self.agentWorkspace.updateChangedFilesAIState(for: threadID) { state in
                    state.commitMessage = .idle
                    state.hunkPreviewByPath = [:]
                }
                let firstLine = trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? trimmed
                let partialSuffix = plan.partial.isEmpty
                    ? ""
                    : L(", \(plan.partial.count) hunk-scoped", "，含 \(plan.partial.count) 个按块部分提交")
                self.showChangedFilesAIFeedback(
                    L("Committed \(commitResult.fileCount) file(s)\(partialSuffix) · \(commitResult.shortHash): \(firstLine)",
                      "提交完成（\(commitResult.fileCount) 个文件\(partialSuffix) · \(commitResult.shortHash)）：\(firstLine)")
                )
            } catch is CancellationError {
                return
            } catch {
                self.showChangedFilesAIFeedback(error.localizedDescription)
            }
        }
        coordinator.changedFilesAITasks[key] = (token: taskToken, task: task)
    }

    func cancelThreadChangedFilesAIReview(
        threadID: UUID,
        coordinatorOverride: AgentServicesCoordinator? = nil
    ) {
        if let coordinator = coordinatorOverride ?? agentServices {
            let activeToken = activeReviewTaskToken(forThreadID: threadID, coordinator: coordinator)
            let activeReviewThreadID = agentWorkspace.changedFilesAIState(for: threadID).reviewThreadID
            cancelDeferredAutoReviewCompletion(
                threadID: threadID,
                taskToken: activeToken,
                reviewThreadIDOverride: activeReviewThreadID,
                coordinator: coordinator
            )
        }
        cancelChangedFilesAITask(threadID: threadID, kind: .review, coordinatorOverride: coordinatorOverride) { state in
            if case .running = state.review { state.review = .idle }
        }
    }

    func cancelThreadChangedFilesCommitMessage(threadID: UUID) {
        cancelChangedFilesAITask(threadID: threadID, kind: .commitMessage) { state in
            if case .running = state.commitMessage { state.commitMessage = .idle }
        }
    }

    func cancelThreadChangedFilesAICommit(threadID: UUID) {
        cancelChangedFilesAITask(threadID: threadID, kind: .aiCommit) { state in
            if case .running = state.aiCommit { state.aiCommit = .idle }
        }
    }
}

/// Hosts `AgentStandaloneWindowView` in a dedicated Liquid Glass desktop window when `agentLayoutMode == .detachedWindow`.
@MainActor
final class AgentDetachedWindowController: NSWindowController, NSWindowDelegate {
    private weak var store: AppStore?
    private weak var effectView: NSVisualEffectView?
    private weak var hostingView: NSHostingView<AnyView>?
    private var lastAppliedGlassAppearance: (panelLiquidGlass: Bool, keepActive: Bool)?
    private var isProgrammaticClose = false

    init(store: AppStore) {
        self.store = store
        let useGlass = store.settings.panelLiquidGlass
        let keepActive = useGlass && store.settings.keepGlassWhenInactive
        let window = TitlebarWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("Agent Workspace", "Agent 工作台")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = !useGlass
        window.backgroundColor = useGlass ? .clear : Palette.islandFrame
        window.tabbingMode = .disallowed
        window.keepActiveGlassAppearance = keepActive
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 520)
        window.setFrameAutosaveName("DifAgentWorkspaceWindow")
        window.center()

        let toolbar = NSToolbar(identifier: "agentStandalone")
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact

        let contentSize = window.contentRect(forFrameRect: window.frame).size
        let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        container.autoresizingMask = [.width, .height]

        let effect = NSVisualEffectView(frame: container.bounds)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = useGlass ? (keepActive ? .active : .followsWindowActiveState) : .inactive
        effect.isHidden = !useGlass
        effect.autoresizingMask = [.width, .height]
        container.addSubview(effect)

        let rootView = Self.makeRootView(store: store, panelLiquidGlass: useGlass, keepActive: keepActive)
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)

        window.contentView = container
        self.effectView = effect
        self.hostingView = hosting
        self.lastAppliedGlassAppearance = (useGlass, keepActive)

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeRootView(store: AppStore, panelLiquidGlass: Bool, keepActive: Bool) -> AnyView {
        AnyView(
            AgentStandaloneWindowView(viewModel: store.agentWorkspace)
                .environment(\.panelLiquidGlassEnabled, panelLiquidGlass)
                .environment(\.almaLiquidGlassEnabled, store.settings.agentContentLiquidGlass)
                .environment(\.keepGlassWhenInactive, keepActive)
        )
    }

    func applyGlassAppearance(panelLiquidGlass: Bool? = nil, keepActive: Bool) {
        let useGlass = panelLiquidGlass ?? store?.settings.panelLiquidGlass ?? true
        let effectiveKeepActive = useGlass && keepActive
        window?.isOpaque = !useGlass
        window?.backgroundColor = useGlass ? .clear : Palette.islandFrame
        if let titlebarWindow = window as? TitlebarWindow {
            titlebarWindow.keepActiveGlassAppearance = effectiveKeepActive
        }
        effectView?.isHidden = !useGlass
        effectView?.state = useGlass ? (effectiveKeepActive ? .active : .followsWindowActiveState) : .inactive
        let needsRootUpdate = lastAppliedGlassAppearance?.panelLiquidGlass != useGlass
            || lastAppliedGlassAppearance?.keepActive != effectiveKeepActive
        if needsRootUpdate, let store {
            hostingView?.rootView = Self.makeRootView(
                store: store,
                panelLiquidGlass: useGlass,
                keepActive: effectiveKeepActive
            )
            lastAppliedGlassAppearance = (useGlass, effectiveKeepActive)
        }
        window?.viewsNeedDisplay = true
        window?.contentView?.needsDisplay = true
    }

    func showAndFocus() {
        applyGlassAppearance(
            panelLiquidGlass: store?.settings.panelLiquidGlass ?? true,
            keepActive: store?.settings.keepGlassWhenInactive ?? false
        )
        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        store?.isDetachedAgentWindowVisible = true
        store?.isDetachedAgentWindowOccluded = false
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        store?.isDetachedAgentWindowOccluded = !(window?.occlusionState.contains(.visible) ?? false)
        store?.visibilityChanged()
        store?.clearDeliveredNotificationsForActiveAgentThreadIfVisible()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if store?.isDetachedAgentWindowVisible == true {
            store?.isDetachedAgentWindowVisible = false
        }
        store?.visibilityChanged()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if store?.isDetachedAgentWindowVisible != true {
            store?.isDetachedAgentWindowVisible = true
        }
        store?.isDetachedAgentWindowOccluded = false
        store?.visibilityChanged()
        store?.clearDeliveredNotificationsForActiveAgentThreadIfVisible()
    }

    func closeProgrammatically() {
        guard let window, window.isVisible || window.isMiniaturized else {
            if store?.isDetachedAgentWindowVisible == true {
                store?.isDetachedAgentWindowVisible = false
            }
            store?.isDetachedAgentWindowOccluded = false
            return
        }
        isProgrammaticClose = true
        window.close()
        isProgrammaticClose = false
        if store?.isDetachedAgentWindowVisible == true {
            store?.isDetachedAgentWindowVisible = false
        }
        store?.isDetachedAgentWindowOccluded = false
    }

    func windowWillClose(_ notification: Notification) {
        if store?.isDetachedAgentWindowVisible == true {
            store?.isDetachedAgentWindowVisible = false
        }
        store?.isDetachedAgentWindowOccluded = false
        guard !isProgrammaticClose else { return }
        store?.handleDetachedAgentWindowClosedByUser()
    }
}
