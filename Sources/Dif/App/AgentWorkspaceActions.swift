import AppKit
import Foundation
import SwiftUI

/// Coordinates Direct-edition agent orchestration, Connect server/relay, scheduler, skills, and device hooks.
@MainActor
final class AgentServicesCoordinator {
    let authService = ConnectAuthService()
    let relayService: CloudRelayAndNotifyService
    let orchestration: OrchestrationEngine
    var httpServer: ConnectHTTPServer?
    var eventStreamTask: Task<Void, Never>?
    var keepAwakeToken: UUID?
    var wasAnyTurnActive = false
    var activeConnectPort: UInt16 = 0
    var hasStarted = false
    var callbacksWired = false

    init(settings: Settings) {
        let relayConfig = settings.relayConfiguration
        let relay = CloudRelayAndNotifyService(
            authService: authService,
            relayConfig: relayConfig,
            environmentCredential: relayConfig.environmentCredential
        )
        self.relayService = relay
        self.orchestration = OrchestrationEngine(
            driverLookup: { kind in
                await ProviderRegistry.shared.driver(for: kind)
            },
            configLookup: { kind, instanceID in
                await ProviderRegistry.shared.config(for: kind, instanceID: instanceID)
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
            wireAgentWorkspaceCallbacks(coordinator: coordinator)
            coordinator.callbacksWired = true
        }

        guard !coordinator.hasStarted else { return }
        coordinator.hasStarted = true

        agentWorkspace.relayConfig = settings.relayConfiguration
        agentWorkspace.directNotifyConfigs = settings.directNotifyConfigs
        agentWorkspace.selectedModelSelection = settings.defaultAgentModelSelection

        Task { [weak self, weak coordinator] in
            guard let self, let coordinator else { return }
            await coordinator.relayService.updateRelayConfiguration(self.settings.relayConfiguration)
            await coordinator.relayService.updateDirectNotifyConfigs(self.settings.directNotifyConfigs)

            await coordinator.orchestration.setDirectNotifyHook { [weak self, weak coordinator] payload in
                guard let self, let coordinator else { return }
                await self.handleDirectNotifyHook(payload, coordinator: coordinator)
            }

            await self.startOrchestrationEventSubscription(coordinator: coordinator)
            await self.configureScheduler(coordinator: coordinator)
            await self.reloadAgentBootstrapState(coordinator: coordinator)

            if self.settings.connectAutoStart {
                await self.startConnectServer(port: UInt16(self.settings.connectPort), coordinator: coordinator)
            }
        }
    }

    /// Gracefully stops background agent subscriptions, HTTP/WebSocket server, scheduler, tunnels, and keep-awake assertions.
    func shutdownAgentServices() {
        guard !AppEnvironment.isAppStore, let coordinator = agentServices else { return }
        coordinator.eventStreamTask?.cancel()
        coordinator.eventStreamTask = nil
        if let token = coordinator.keepAwakeToken {
            MacDeviceService.shared.endKeepAwake(token: token)
            coordinator.keepAwakeToken = nil
        }
        MacDeviceService.shared.endAllKeepAwake()
        MacDeviceService.shared.setDockBadge(nil)

        let server = coordinator.httpServer
        coordinator.httpServer = nil
        coordinator.activeConnectPort = 0
        let relay = coordinator.relayService
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await SchedulerService.shared.stop()
            await server?.stop()
            await relay.stopCloudflaredTunnel()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.5)
        coordinator.hasStarted = false
    }

    /// Active running agent threads shown if the user tries to quit mid-turn.
    var activeAgentThreadsForTermination: [AgentThreadRecord] {
        guard !AppEnvironment.isAppStore else { return [] }
        return agentWorkspace.threads.filter(\.isRunning)
    }

    // MARK: - Pane & Command Helpers

    func toggleAgentPane(autoCollapseListIfNeeded: Bool = true) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        withAnimation(.snappy(duration: 0.2)) {
            agentPaneVisible.toggle()
            if agentPaneVisible, autoCollapseListIfNeeded, shouldAutoCollapseListForAgentPane() {
                listVisible = false
            }
        }
        settings.agentPaneVisible = agentPaneVisible
        settings.save()
        if agentPaneVisible {
            syncAgentWorkspaceContext()
            refreshAgentWorkspaceFiles()
            markSelectedAgentThreadRead()
        }
    }

    func createAgentThreadAndOpenPane(origin: AgentThreadOrigin = .chat) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if !agentPaneVisible {
            toggleAgentPane()
        }
        Task { [weak self] in
            await self?.createAgentThread(origin: origin)
        }
    }

    func openAgentConnectSheet() {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if !agentPaneVisible {
            toggleAgentPane()
        }
        agentWorkspace.connectSheetToken += 1
        refreshConnectState()
    }

    func openAgentSchedulesSheet() {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if !agentPaneVisible {
            toggleAgentPane()
        }
        agentWorkspace.schedulesSheetToken += 1
        Task { [weak self] in
            await self?.refreshSchedulesSkillsAndTCC()
        }
    }

    /// Synchronizes active DiffCode project/worktree context onto `agentWorkspace`.
    func syncAgentWorkspaceContext() {
        guard !AppEnvironment.isAppStore else { return }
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
    }

    // MARK: - Event Stream & Bootstrap

    private func reloadAgentBootstrapState(coordinator: AgentServicesCoordinator) async {
        syncAgentWorkspaceContext()
        let threads = await coordinator.orchestration.listThreads(includeArchived: true)
        agentWorkspace.threads = threads
        if agentWorkspace.selectedThreadID == nil {
            agentWorkspace.selectedThreadID = agentWorkspace.visibleThreads.first?.id
        }
        syncActiveRunDeviceState(coordinator: coordinator)
        await refreshProvidersAndModels()
        await refreshSchedulesSkillsAndTCC()
        agentWorkspace.pairedDevices = await coordinator.authService.listConnectedDevices()
        refreshAgentWorkspaceFiles()
    }

    private func startOrchestrationEventSubscription(coordinator: AgentServicesCoordinator) async {
        coordinator.eventStreamTask?.cancel()
        let stream = await coordinator.orchestration.eventStream(for: nil)
        coordinator.eventStreamTask = Task { [weak self, weak coordinator] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard let self, let coordinator else { break }
                self.applyOrchestrationEvent(event, coordinator: coordinator)
            }
        }
    }

    private func applyOrchestrationEvent(_ event: OrchestrationEvent, coordinator: AgentServicesCoordinator) {
        switch event {
        case .threadSnapshot(let record), .threadCreated(let record), .threadUpdated(let record):
            upsertThreadInViewModel(record)
            if case .threadCreated = event {
                agentWorkspace.selectedThreadID = record.id
            }
        case .threadDeleted(let threadID):
            agentWorkspace.threads.removeAll { $0.id == threadID }
            if agentWorkspace.selectedThreadID == threadID {
                agentWorkspace.selectedThreadID = agentWorkspace.visibleThreads.first?.id
            }
        case .turnStarted(let threadID, let turn):
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
                if !agentWorkspace.threads[idx].turns.contains(where: { $0.id == turn.id }) {
                    agentWorkspace.threads[idx].turns.append(turn)
                }
                agentWorkspace.threads[idx].isRunning = true
                agentWorkspace.threads[idx].latestTurnStatus = turn.status
                agentWorkspace.threads[idx].updatedAt = Date()
            }
            Task {
                await coordinator.relayService.publishThreadActivityIfEnabled(
                    threadID: threadID,
                    projectTitle: self.projectTitle(forThreadID: threadID),
                    threadTitle: self.agentWorkspace.threads.first(where: { $0.id == threadID })?.title ?? "Thread",
                    phase: .running,
                    headline: "Running turn",
                    detail: turn.userMessage,
                    modelTitle: turn.modelSelection?.modelID ?? turn.modelSelection?.provider.displayName ?? "Agent"
                )
            }
        case .turnDelta(let threadID, let turnID, let delta):
            applyDeltaToViewModel(delta, threadID: threadID, turnID: turnID)
        case .turnFinished(let threadID, let turn):
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }),
               let tIdx = agentWorkspace.threads[idx].turns.firstIndex(where: { $0.id == turn.id }) {
                agentWorkspace.threads[idx].turns[tIdx] = turn
                agentWorkspace.threads[idx].isRunning = false
                agentWorkspace.threads[idx].latestTurnStatus = turn.status
            }
            handleTurnFinishedBanner(threadID: threadID, turn: turn)
        case .runtimeRequestOpened(let threadID, let turnID, let requestID, let title, let detail, let questions):
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }),
               let tIdx = agentWorkspace.threads[idx].turns.firstIndex(where: { $0.id == turnID }) {
                if !agentWorkspace.threads[idx].turns[tIdx].items.contains(where: {
                    if case .runtimeRequest(let id, _, _, _, _) = $0.kind { return id == requestID }
                    return false
                }) {
                    agentWorkspace.threads[idx].turns[tIdx].items.append(
                        AgentTurnItem(kind: .runtimeRequest(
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
            Task {
                let threadTitle = self.agentWorkspace.threads.first(where: { $0.id == threadID })?.title ?? "Agent"
                await MacDeviceService.shared.postLocalNotification(
                    title: L("Approval Required: \(threadTitle)", "需要审批：\(threadTitle)"),
                    body: title,
                    identifier: "req-\(requestID)"
                )
            }
        case .runtimeRequestResolved(let threadID, let requestID, let resolution):
            if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }) {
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
                        agentWorkspace.threads[idx].turns[tIdx].status = .running
                        agentWorkspace.threads[idx].latestTurnStatus = .running
                    }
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

    private func upsertThreadInViewModel(_ record: AgentThreadRecord) {
        if let idx = agentWorkspace.threads.firstIndex(where: { $0.id == record.id }) {
            agentWorkspace.threads[idx] = record
        } else {
            agentWorkspace.threads.append(record)
        }
    }

    private func applyDeltaToViewModel(_ delta: ProviderStreamDelta, threadID: UUID, turnID: UUID) {
        guard let idx = agentWorkspace.threads.firstIndex(where: { $0.id == threadID }),
              let tIdx = agentWorkspace.threads[idx].turns.firstIndex(where: { $0.id == turnID }) else {
            return
        }
        var turn = agentWorkspace.threads[idx].turns[tIdx]
        switch delta {
        case .thinkingDelta(let chunk):
            turn.thinkingText.append(chunk)
            if let last = turn.items.indices.last,
               case .thinking(let existing, true, _) = turn.items[last].kind {
                turn.items[last].kind = .thinking(text: existing + chunk, isStreaming: true, durationSeconds: nil)
            } else {
                turn.items.append(AgentTurnItem(kind: .thinking(text: chunk, isStreaming: true, durationSeconds: nil)))
            }
        case .thinkingFinished(let duration):
            for i in turn.items.indices.reversed() {
                if case .thinking(let existing, true, _) = turn.items[i].kind {
                    turn.items[i].kind = .thinking(text: existing, isStreaming: false, durationSeconds: duration)
                    break
                }
            }
        case .messageDelta(let chunk):
            turn.assistantMarkdown.append(chunk)
            if let last = turn.items.indices.last,
               case .markdown(let existing) = turn.items[last].kind {
                turn.items[last].kind = .markdown(text: existing + chunk)
            } else {
                turn.items.append(AgentTurnItem(kind: .markdown(text: chunk)))
            }
        case .toolCallStarted(let id, let title, let kind, let input, let segmentKey):
            let resolved = title.isEmpty ? (kind ?? "Tool") : title
            turn.items.append(AgentTurnItem(kind: .toolCall(
                id: id,
                title: resolved,
                kind: kind,
                input: input,
                output: nil,
                status: .inputStreaming,
                segmentKey: segmentKey,
                durationMs: nil
            )))
        case .toolCallUpdated(let id, let title, let status, let input, let output):
            if let i = turn.items.lastIndex(where: {
                if case .toolCall(let existing, _, _, _, _, _, _, _) = $0.kind { return existing == id }
                return false
            }), case .toolCall(_, let prevTitle, let prevKind, let prevInput, let prevOutput, _, let seg, let dur) = turn.items[i].kind {
                turn.items[i].kind = .toolCall(
                    id: id,
                    title: (title?.isEmpty == false) ? title! : prevTitle,
                    kind: prevKind,
                    input: input ?? prevInput,
                    output: output ?? prevOutput,
                    status: status,
                    segmentKey: seg,
                    durationMs: dur
                )
            }
        case .usageUpdated(let usage):
            turn.trace = usage
        case .statusNote(let note):
            if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                turn.items.append(AgentTurnItem(kind: .statusNote(text: note, isError: false)))
            }
        case .turnFailed(let msg):
            turn.items.append(AgentTurnItem(kind: .error(msg)))
        default:
            break
        }
        agentWorkspace.threads[idx].turns[tIdx] = turn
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

    private func handleTurnFinishedBanner(threadID: UUID, turn: AgentTurnRecord) {
        let thread = agentWorkspace.threads.first(where: { $0.id == threadID })
        let title = thread?.title ?? "Agent"
        switch turn.status {
        case .completed:
            let preview = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            Task {
                if let taskID = thread?.scheduledTaskID,
                   let task = await SchedulerService.shared.task(id: taskID),
                   task.isHeartbeat,
                   SchedulerService.isHeartbeatOK(preview) {
                    return
                }
                guard !NSApp.isActive else { return }
                await MacDeviceService.shared.postLocalNotification(
                    title: L("Completed: \(title)", "已完成：\(title)"),
                    body: preview.isEmpty ? L("Agent finished turn.", "Agent 已完成本轮响应。") : String(preview.prefix(160)),
                    identifier: "turn-\(turn.id.uuidString)"
                )
            }
        case .failed(let message):
            Task {
                await MacDeviceService.shared.postLocalNotification(
                    title: L("Failed: \(title)", "执行失败：\(title)"),
                    body: String(message.prefix(160)),
                    identifier: "turn-\(turn.id.uuidString)"
                )
            }
        default:
            break
        }
    }

    private func handleDirectNotifyHook(_ payload: DirectNotifyPayload, coordinator: AgentServicesCoordinator) async {
        let thread = await coordinator.orchestration.thread(id: payload.threadID)
        if payload.kind == .completed,
           let taskID = thread?.scheduledTaskID,
           let task = await SchedulerService.shared.task(id: taskID),
           task.isHeartbeat,
           SchedulerService.isHeartbeatOK(payload.message) {
            return
        }

        let phase: RelayAwarenessPhase = switch payload.kind {
        case .completed: .completed
        case .failed: .failed
        case .approvalRequested: .waitingForApproval
        }
        let projTitle = projectTitle(forThreadID: payload.threadID)
        let modelTitle = thread?.modelSelection.modelID ?? thread?.modelSelection.provider.displayName ?? "Agent"

        await coordinator.relayService.publishThreadActivityIfEnabled(
            threadID: payload.threadID,
            projectTitle: projTitle,
            threadTitle: payload.threadTitle,
            phase: phase,
            headline: payload.message,
            detail: payload.message,
            modelTitle: modelTitle
        )
        await coordinator.relayService.dispatchDirectNotification(DirectNotifyEvent(
            kind: payload.kind,
            title: payload.threadTitle,
            preview: payload.message,
            threadID: payload.threadID,
            deepLink: CloudRelayAndNotifyService.buildAwarenessDeepLink(
                environmentID: coordinator.authService.environmentID,
                threadID: payload.threadID.uuidString.lowercased()
            )
        ))
    }

    // MARK: - ViewModel Callbacks

    private func wireAgentWorkspaceCallbacks(coordinator: AgentServicesCoordinator) {
        agentWorkspace.onOpenLink = { [weak self] url in
            guard let self else { return .systemAction }
            guard let targets = self.parseAgentChatURL(url) else {
                return .systemAction
            }
            self.openTargetsFromAgentChat(targets, repoRootHint: self.agentWorkspace.activeRepoOrWorktreeRoot)
            return .handled
        }

        agentWorkspace.onClosePanel = { [weak self] in
            guard let self, self.agentPaneVisible else { return }
            self.toggleAgentPane(autoCollapseListIfNeeded: false)
        }

        agentWorkspace.onSelectThread = { [weak self] threadID in
            self?.agentWorkspace.selectedThreadID = threadID
            self?.markAgentThreadRead(threadID)
            self?.refreshAgentWorkspaceFiles()
        }

        agentWorkspace.onCreateThread = { [weak self] origin in
            Task { [weak self] in
                await self?.createAgentThread(origin: origin)
            }
        }

        agentWorkspace.onForkThread = { [weak self, weak coordinator] sourceID in
            Task { [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let created = try? await coordinator.orchestration.execute(
                    .forkThread(sourceThreadID: sourceID, upToTurnID: nil, newWorktreePath: nil)
                )
                if let created {
                    self.agentWorkspace.selectedThreadID = created.id
                }
            }
        }

        agentWorkspace.onPinThread = { [weak coordinator] threadID, pinned in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.pinThread(threadID: threadID, pinned: pinned))
            }
        }

        agentWorkspace.onArchiveThread = { [weak coordinator] threadID, archived in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.archiveThread(threadID: threadID, archived: archived))
            }
        }

        agentWorkspace.onDeleteThread = { [weak coordinator] threadID in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.deleteThread(threadID: threadID))
            }
        }

        agentWorkspace.onSendMessage = { [weak self] threadID, text, attachments, mode in
            Task { [weak self] in
                await self?.sendAgentMessage(threadID: threadID, text: text, attachments: attachments, mode: mode)
            }
        }

        agentWorkspace.onInterruptRun = { [weak coordinator] threadID in
            Task { [weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.interruptRun(threadID: threadID, clearQueue: false))
            }
        }

        agentWorkspace.onUpdateModelSelection = { [weak self, weak coordinator] threadID, selection in
            self?.settings.defaultAgentModelSelection = selection
            self?.settings.save()
            Task { [weak self, weak coordinator] in
                if let threadID, let coordinator {
                    _ = try? await coordinator.orchestration.execute(.setModelSelection(threadID: threadID, modelSelection: selection))
                }
                await self?.refreshModels(for: selection.provider)
            }
        }

        agentWorkspace.onUpdateRuntimeMode = { [weak coordinator] threadID, mode in
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setRuntimeMode(threadID: threadID, runtimeMode: mode))
            }
        }

        agentWorkspace.onUpdateInteractionMode = { [weak coordinator] threadID, mode in
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setInteractionMode(threadID: threadID, interactionMode: mode))
            }
        }

        agentWorkspace.onResolveRuntimeRequest = { [weak coordinator] threadID, requestID, resolution in
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .resolveRuntimeRequest(threadID: threadID, requestID: requestID, resolution: resolution)
                )
            }
        }

        agentWorkspace.onRollbackCheckpoint = { [weak self, weak coordinator] threadID, turnID, filesOnly in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    _ = try await coordinator.orchestration.execute(
                        .rollbackCheckpoint(threadID: threadID, turnID: turnID, filesOnly: filesOnly)
                    )
                    guard let self else { return }
                    let thread = await coordinator.orchestration.thread(id: threadID)
                    let targetPath = thread?.worktreePath ?? thread?.repoRootPath
                    if let targetPath,
                       let project = self.matchingOpenProject(forPath: targetPath) {
                        await project.refreshAndWait()
                        self.viewer.reloadIfStale(base: project.status.headOID)
                    } else if let current = self.currentProject {
                        await current.refreshAndWait()
                        self.viewer.reloadIfStale(base: current.status.headOID)
                    }
                    self.showToast(L("Checkpoint restored", "已回滚检查点"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onEditQueuedMessage = { [weak coordinator] threadID, messageID, text in
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(
                    .editQueuedMessage(threadID: threadID, messageID: messageID, text: text)
                )
            }
        }

        agentWorkspace.onPromoteQueuedMessageToSteer = { [weak coordinator] threadID, messageID in
            guard let coordinator else { return }
            Task {
                guard let thread = await coordinator.orchestration.thread(id: threadID),
                      let item = thread.queuedMessages.first(where: { $0.id == messageID }) else {
                    return
                }
                _ = try? await coordinator.orchestration.execute(
                    .removeQueuedMessage(threadID: threadID, messageID: messageID)
                )
                let mode: MessageDispatchMode = thread.isRunning ? .steerActive : .startImmediately
                _ = try? await coordinator.orchestration.execute(
                    .dispatchMessage(threadID: threadID, text: item.text, attachments: item.attachments, mode: mode)
                )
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
                await self?.refreshProvidersAndModels()
            }
        }

        agentWorkspace.onCaptureScreenshot = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                if let shot = await MacDeviceService.shared.captureScreenshot() {
                    self.agentWorkspace.pendingAttachments.append(shot)
                } else {
                    self.showToast(L("Screen capture failed (check Screen Recording permission)", "截图失败，请检查屏幕录制权限"))
                }
            }
        }

        agentWorkspace.onAttachFiles = { [weak self] in
            self?.presentAgentAttachmentPicker()
        }

        agentWorkspace.onRefreshWorkspaceFiles = { [weak self] in
            self?.refreshAgentWorkspaceFiles()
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
                    _ = try? await coordinator.relayService.startCloudflaredTunnel(localPort: coordinator.activeConnectPort)
                } else if !config.isEnabled || !config.useCloudflared {
                    await coordinator.relayService.stopCloudflaredTunnel()
                }
                self?.showToast(L("Relay configuration saved", "Relay 配置已保存"))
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

        agentWorkspace.onTestDirectNotify = { [weak self, weak coordinator] config in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    let req = try CloudRelayAndNotifyService.buildDirectNotifyRequest(
                        config: config,
                        event: DirectNotifyEvent(
                            kind: .completed,
                            title: "DiffCode Test Notification",
                            preview: "Test push from DiffCode Agent Workspace.",
                            threadID: self?.agentWorkspace.selectedThreadID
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
            Task { [weak self] in
                _ = await SchedulerService.shared.delete(id: id)
                self?.agentWorkspace.scheduledTasks = await SchedulerService.shared.listTasks()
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

        agentWorkspace.onRefreshTCCPermissions = { [weak self] in
            Task { [weak self] in
                self?.agentWorkspace.tccPermissions = await MacDeviceService.shared.probeTCCPermissions()
            }
        }

        agentWorkspace.onOpenTCCSettings = { id in
            let pane: MacDeviceService.PrivacyPane = switch id {
            case "screenRecording": .screenRecording
            case "accessibility": .accessibility
            case "notifications": .notifications
            case "localNetwork": .localNetwork
            default: .notifications
            }
            MacDeviceService.shared.openSystemSettings(for: pane)
        }
    }

    // MARK: - Thread & Messaging Execution

    private func createAgentThread(origin: AgentThreadOrigin, id: UUID? = nil, title: String? = nil) async -> AgentThreadRecord? {
        guard let coordinator = agentServices else { return nil }
        syncAgentWorkspaceContext()
        let selection = agentWorkspace.selectedModelSelection
        let record = try? await coordinator.orchestration.execute(.createThread(
            id: id,
            title: title,
            origin: origin,
            projectID: currentProject?.id,
            repoRootPath: agentWorkspace.activeRepoRootPath,
            worktreePath: agentWorkspace.activeWorktreePath,
            modelSelection: selection,
            runtimeMode: agentWorkspace.selectedRuntimeMode,
            interactionMode: agentWorkspace.selectedInteractionMode
        ))
        if let record {
            upsertThreadInViewModel(record)
            agentWorkspace.selectedThreadID = record.id
        }
        return record
    }

    private func sendAgentMessage(
        threadID: UUID,
        text: String,
        attachments: [ChatAttachment],
        mode: MessageDispatchMode
    ) async {
        guard let coordinator = agentServices else { return }
        var thread = await coordinator.orchestration.thread(id: threadID)
        if thread == nil {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let autoTitle = trimmed.isEmpty ? "New Thread" : String(trimmed.prefix(48))
            thread = await createAgentThread(origin: .chat, id: threadID, title: autoTitle)
        }
        guard let activeThread = thread else { return }

        let enrichedPrompt = await injectSkillContextIfNeeded(
            prompt: text,
            provider: activeThread.modelSelection.provider,
            repoRootPath: activeThread.worktreePath ?? activeThread.repoRootPath
        )

        do {
            _ = try await coordinator.orchestration.execute(
                .dispatchMessage(threadID: activeThread.id, text: enrichedPrompt, attachments: attachments, mode: mode)
            )
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func injectSkillContextIfNeeded(
        prompt: String,
        provider: T3ProviderKind,
        repoRootPath: String?
    ) async -> String {
        guard provider != .agy else { return prompt }
        let disabled = Set(settings.disabledSkillIDs)
        let allSkills = await SkillRegistry.shared.listSkills(repoRootPath: repoRootPath)
        let enabledSkills = allSkills.filter { !disabled.contains($0.id) }
        guard !enabledSkills.isEmpty else { return prompt }

        let slashTokens: [String] = prompt
            .split(whereSeparator: \.isWhitespace)
            .compactMap { token -> String? in
                guard token.hasPrefix("/"), token.count > 1 else { return nil }
                return String(token.dropFirst()).lowercased()
            }

        var selectedNames: [String] = enabledSkills
            .filter { $0.source == .builtIn }
            .map(\.name)
        for skill in enabledSkills where slashTokens.contains(skill.name.lowercased()) {
            if !selectedNames.contains(skill.name) {
                selectedNames.append(skill.name)
            }
        }
        guard !selectedNames.isEmpty else { return prompt }

        let preamble = await SkillRegistry.shared.buildContextPreamble(
            for: provider,
            activeSkillNames: selectedNames,
            repoRootPath: repoRootPath
        )
        guard !preamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return prompt }
        return "\(preamble)\n---\n\(prompt)"
    }

    private func markSelectedAgentThreadRead() {
        if let id = agentWorkspace.selectedThreadID {
            markAgentThreadRead(id)
        }
    }

    private func markAgentThreadRead(_ threadID: UUID) {
        guard let coordinator = agentServices else { return }
        Task {
            if let updated = try? await coordinator.orchestration.markThreadRead(id: threadID) {
                self.upsertThreadInViewModel(updated)
            }
        }
    }

    // MARK: - Providers, Files, Attachments, Skills & Scheduler

    func refreshProvidersAndModels() async {
        guard !AppEnvironment.isAppStore else { return }
        let configs = await ProviderRegistry.shared.loadConfigs()
        let statuses = await ProviderRegistry.shared.probeAllHealth(configs: configs)
        agentWorkspace.providerInstances = configs
        agentWorkspace.availableProviders = statuses
        await refreshModels(for: agentWorkspace.selectedModelSelection.provider)
    }

    private func refreshModels(for provider: T3ProviderKind) async {
        if let models = try? await ProviderRegistry.shared.listModels(for: provider), !models.isEmpty {
            let others = agentWorkspace.availableModels.filter { $0.provider != provider }
            agentWorkspace.availableModels = others + models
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
        var list = await SkillRegistry.shared.listSkills(repoRootPath: repo)
        for idx in list.indices {
            list[idx].isEnabled = !disabled.contains(list[idx].id)
        }
        agentWorkspace.discoveredSkills = list
    }

    private func refreshAgentWorkspaceFiles() {
        guard let rootPath = agentWorkspace.activeRepoOrWorktreeRoot else {
            agentWorkspace.workspaceFiles = []
            return
        }
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        Task.detached(priority: .utility) {
            let output = try? await Git.runString(["ls-files"], in: rootURL)
            let files = (output ?? "")
                .split(separator: "\n")
                .prefix(2000)
                .map(String.init)
            await MainActor.run { [weak self] in
                self?.agentWorkspace.workspaceFiles = files
            }
        }
    }

    private func presentAgentAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            for url in panel.urls {
                let ext = url.pathExtension.lowercased()
                let isImage = ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext)
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let byteSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                let attachment = ChatAttachment(
                    kind: isImage ? .image : .file,
                    name: url.lastPathComponent,
                    path: url.path,
                    mimeType: isImage ? "image/\(ext == "jpg" ? "jpeg" : ext)" : nil,
                    byteSize: byteSize
                )
                self.agentWorkspace.pendingAttachments.append(attachment)
            }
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
        await SchedulerService.shared.start()
    }

    private func executeScheduledTask(
        _ task: ScheduledTaskRecord,
        coordinator: AgentServicesCoordinator
    ) async -> ScheduledTaskRunOutcome {
        let fallbackRepo = agentWorkspace.activeRepoOrWorktreeRoot
        let repoPath = task.repoRootPath ?? fallbackRepo

        let targetThreadID: UUID
        switch task.threadMode {
        case .continueThread:
            if let existingID = task.targetThreadID,
               let existing = await coordinator.orchestration.thread(id: existingID) {
                targetThreadID = existing.id
            } else {
                guard let created = try? await coordinator.orchestration.execute(.createThread(
                    id: nil,
                    title: task.name,
                    origin: .scheduledTask,
                    projectID: currentProject?.id,
                    repoRootPath: repoPath,
                    worktreePath: repoPath,
                    modelSelection: task.modelSelection ?? settings.defaultAgentModelSelection,
                    runtimeMode: task.runtimeMode,
                    interactionMode: .default
                )) else {
                    return ScheduledTaskRunOutcome(succeeded: false, errorMessage: "Failed to create thread")
                }
                targetThreadID = created.id
            }
        case .freshSession:
            if let existingID = task.targetThreadID {
                _ = try? await coordinator.orchestration.execute(.stopThread(threadID: existingID))
            }
            guard let created = try? await coordinator.orchestration.execute(.createThread(
                id: nil,
                title: task.name,
                origin: .scheduledTask,
                projectID: currentProject?.id,
                repoRootPath: repoPath,
                worktreePath: repoPath,
                modelSelection: task.modelSelection ?? settings.defaultAgentModelSelection,
                runtimeMode: task.runtimeMode,
                interactionMode: .default
            )) else {
                return ScheduledTaskRunOutcome(succeeded: false, errorMessage: "Failed to create fresh thread")
            }
            targetThreadID = created.id
        case .newThread:
            guard let created = try? await coordinator.orchestration.execute(.createThread(
                id: nil,
                title: task.name,
                origin: .scheduledTask,
                projectID: currentProject?.id,
                repoRootPath: repoPath,
                worktreePath: repoPath,
                modelSelection: task.modelSelection ?? settings.defaultAgentModelSelection,
                runtimeMode: task.runtimeMode,
                interactionMode: .default
            )) else {
                return ScheduledTaskRunOutcome(succeeded: false, errorMessage: "Failed to create scheduled thread")
            }
            targetThreadID = created.id
        }

        let stream = await coordinator.orchestration.eventStream(for: targetThreadID)
        do {
            _ = try await coordinator.orchestration.execute(
                .dispatchMessage(threadID: targetThreadID, text: task.prompt, attachments: [], mode: .startImmediately)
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
        return ScheduledTaskRunOutcome(succeeded: false, threadID: targetThreadID, errorMessage: "Stream ended unexpectedly")
    }

    // MARK: - T3 Connect Bridge & Server

    private func makeConnectBridge(coordinator: AgentServicesCoordinator) -> ConnectServiceBridge {
        ConnectServiceBridge(
            orchestration: coordinator.orchestration,
            environmentLabel: Host.current().localizedName ?? "DiffCode Mac",
            serverVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            listProjects: { @MainActor [weak self] in
                self?.connectProjectSummaries() ?? []
            },
            listProviders: {
                await ProviderRegistry.shared.probeAllHealth()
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
            }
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

    private func startConnectServer(port: UInt16, coordinator: AgentServicesCoordinator) async {
        guard !AppEnvironment.isAppStore else { return }
        do {
            if coordinator.httpServer == nil {
                let bridge = makeConnectBridge(coordinator: coordinator)
                let router = EffectRPCRouter(authService: coordinator.authService, bridge: bridge)
                coordinator.httpServer = ConnectHTTPServer(authService: coordinator.authService, rpcRouter: router)
            }
            guard let server = coordinator.httpServer else { return }
            let boundPort = try await server.start(port: port)
            coordinator.activeConnectPort = boundPort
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
        await coordinator.httpServer?.stop()
        await coordinator.relayService.stopCloudflaredTunnel()
        coordinator.activeConnectPort = 0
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
            let endpoints = await DirectEndpointDiscovery.discoverEndpoints(
                environmentID: coordinator.authService.environmentID,
                port: port
            )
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

    private func connectProjectSummaries() -> [ConnectProjectSummary] {
        projects.map { project in
            ConnectProjectSummary(
                id: project.id.uuidString.lowercased(),
                title: project.name,
                workspaceRoot: project.url.path,
                defaultModelSelection: nil,
                scripts: []
            )
        }
    }

    private func connectServerConfigJSON() -> JSONValue {
        .object([
            "connectRunning": .bool(agentWorkspace.isConnectRunning),
            "defaultProvider": .string(settings.defaultAgentProviderRaw),
            "relayEnabled": .bool(settings.relayConfiguration.isEnabled),
        ])
    }

    // MARK: - Link & Layout Helpers

    private func parseAgentChatURL(_ url: URL) -> [ExternalOpenTarget]? {
        if let parsed = ExternalOpenParser.parseURL(url) {
            return [parsed]
        }
        let raw = url.absoluteString
        if url.scheme == nil, !raw.isEmpty {
            let rootURL = agentWorkspace.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let baseDir = rootURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            var target = ExternalOpenParser.parsePathAndPosition(raw, currentDirectory: baseDir, forcePositionSplit: true)
            target.rootURL = rootURL
            return [target]
        }
        return nil
    }

    private func shouldAutoCollapseListForAgentPane() -> Bool {
        let width = window?.contentView?.bounds.width ?? window?.frame.width ?? 1360
        return width < 1040 && listVisible
    }

    private func projectTitle(forThreadID threadID: UUID) -> String {
        if let thread = agentWorkspace.threads.first(where: { $0.id == threadID }),
           let pid = thread.projectID,
           let proj = projects.first(where: { $0.id == pid }) {
            return proj.name
        }
        return currentProject?.name ?? "DiffCode"
    }

    func matchingOpenProject(forPath path: String) -> Project? {
        let canonical = LSPURI.canonicalFileURL(URL(fileURLWithPath: path, isDirectory: true)).path
        return projects.first { LSPURI.canonicalFileURL($0.url).path == canonical }
    }
}

private extension CloudRelayAndNotifyService {
    func publishThreadActivityIfEnabled(
        threadID: UUID,
        projectTitle: String,
        threadTitle: String,
        phase: RelayAwarenessPhase,
        headline: String,
        detail: String?,
        modelTitle: String
    ) async {
        let config = currentRelayConfiguration()
        guard config.isEnabled else { return }
        try? await publishAgentActivity(
            threadID: threadID,
            projectTitle: projectTitle,
            threadTitle: threadTitle,
            phase: phase,
            headline: headline,
            detail: detail,
            modelTitle: modelTitle
        )
    }
}
