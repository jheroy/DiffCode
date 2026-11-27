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
    var detachedWindowController: AgentDetachedWindowController?
    var eventStreamTask: Task<Void, Never>?
    var keepAwakeToken: UUID?
    var wasAnyTurnActive = false
    var activeConnectPort: UInt16 = 0
    var hasStarted = false
    var callbacksWired = false
    var titleGenerationEpochByThread: [UUID: Int] = [:]
    var titleGenerationTaskByThread: [UUID: Task<Void, Never>] = [:]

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
        agentWorkspace.layoutMode = settings.agentLayoutMode
        agentWorkspace.selectedPersonaID = settings.defaultAgentPersonaID ?? "soul-engineer"

        if agentPaneVisible && settings.agentLayoutMode == .detachedWindow {
            openDetachedAgentWindow(coordinator: coordinator)
        }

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

        coordinator.detachedWindowController?.closeProgrammatically()
        coordinator.detachedWindowController = nil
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

    // MARK: - Pane, Layout & Command Helpers

    func toggleAgentPane(autoCollapseListIfNeeded: Bool = true) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        withAnimation(.snappy(duration: 0.2)) {
            agentPaneVisible.toggle()
            if agentPaneVisible,
               settings.agentLayoutMode == .rightPane,
               autoCollapseListIfNeeded,
               shouldAutoCollapseListForAgentPane() {
                listVisible = false
            }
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
            syncAgentWorkspaceContext()
            refreshAgentWorkspaceFiles()
            markSelectedAgentThreadRead()
        }
    }

    /// Shows the Agent Workspace using the currently configured layout mode (opening the detached window when needed).
    func openAgentWorkspace(autoCollapseListIfNeeded: Bool = false) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if !agentPaneVisible {
            withAnimation(.snappy(duration: 0.2)) {
                agentPaneVisible = true
                if settings.agentLayoutMode == .rightPane,
                   autoCollapseListIfNeeded,
                   shouldAutoCollapseListForAgentPane() {
                    listVisible = false
                }
            }
            settings.agentPaneVisible = true
            settings.save()
        }
        if settings.agentLayoutMode == .detachedWindow {
            openDetachedAgentWindow()
        }
        syncAgentWorkspaceContext()
        refreshAgentWorkspaceFiles()
        markSelectedAgentThreadRead()
    }

    /// Persists `mode` and transitions between `.rightPane`, `.replaceViewer`, and `.detachedWindow`.
    func setAgentLayoutMode(_ mode: AgentWorkspaceLayoutMode) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        settings.agentLayoutMode = mode
        agentWorkspace.layoutMode = mode
        if !agentPaneVisible {
            agentPaneVisible = true
            settings.agentPaneVisible = true
        }
        settings.save()
        if mode == .detachedWindow {
            openDetachedAgentWindow()
        } else {
            closeDetachedAgentWindow()
            window?.makeKeyAndOrderFront(nil)
        }
        syncAgentWorkspaceContext()
        refreshAgentWorkspaceFiles()
        markSelectedAgentThreadRead()
    }

    func openDetachedAgentWindow(coordinator existingCoordinator: AgentServicesCoordinator? = nil) {
        guard !AppEnvironment.isAppStore,
              let coordinator = existingCoordinator ?? agentServices else { return }
        if coordinator.detachedWindowController == nil {
            coordinator.detachedWindowController = AgentDetachedWindowController(store: self)
        }
        coordinator.detachedWindowController?.showAndFocus()
    }

    func closeDetachedAgentWindow() {
        agentServices?.detachedWindowController?.closeProgrammatically()
    }

    func handleDetachedAgentWindowClosedByUser() {
        settings.agentLayoutMode = .rightPane
        agentWorkspace.layoutMode = .rightPane
        agentPaneVisible = false
        settings.agentPaneVisible = false
        settings.save()
    }

    func createAgentThreadAndOpenPane(origin: AgentThreadOrigin = .chat) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        openAgentWorkspace(autoCollapseListIfNeeded: true)
        Task { [weak self] in
            await self?.createAgentThread(origin: origin)
        }
    }

    /// Creates a new Agent thread bound to `project`, optionally provisioning a fresh sibling Git worktree first.
    func createAgentThread(
        in project: Project,
        createNewWorktree: Bool,
        selectProjectInMainWindow: Bool = true
    ) {
        guard !AppEnvironment.isAppStore else { return }
        startAgentServicesIfNeeded()
        if !createNewWorktree {
            if selectProjectInMainWindow {
                if selectedProjectID != project.id {
                    select(project)
                }
                openAgentWorkspace(autoCollapseListIfNeeded: true)
            }
            Task { [weak self] in
                await self?.createAgentThread(origin: .chat, project: project)
                self?.agentWorkspace.composerFocusToken += 1
            }
            return
        }

        guard !project.needsAccess, !gitMissing else { return }
        let ownerProject = project.worktreeOf.flatMap { self.project($0) } ?? (project.worktreeOf == nil ? project : nil)

        let perform: @MainActor () async -> Void = { [weak self] in
            guard let self else { return }
            let mainURL: URL
            if let ownerProject {
                mainURL = ownerProject.url
            } else {
                mainURL = (await Git.mainWorktreeRoot(for: project.url)) ?? project.url
            }
            let mainProject = ownerProject ?? self.projects.first {
                LSPURI.canonicalFileURL($0.url).path == LSPURI.canonicalFileURL(mainURL).path
            }

            let rawSlug = Git.worktreeSlug(for: mainURL.lastPathComponent).lowercased()
            let slug = rawSlug.isEmpty ? "repo" : String(rawSlug.prefix(24))
            let stamp = Self.worktreeTimestampString()
            var branchName = "agent-\(slug)-\(stamp)"
            var destination = Git.defaultWorktreeURL(for: mainURL, branch: branchName)
            var suffix = 1
            while FileManager.default.fileExists(atPath: destination.path) {
                suffix += 1
                branchName = "agent-\(slug)-\(stamp)-\(suffix)"
                destination = Git.defaultWorktreeURL(for: mainURL, branch: branchName)
            }

            let parentDir = destination.deletingLastPathComponent()
            if FolderAccess.shared.isNeeded, !FolderAccess.shared.covers(parentDir.path) {
                let granted = await self.requestWorktreeFolderAccess(parentDir)
                guard granted else {
                    self.showToast(L(
                        "Folder access is needed to create the work tree there",
                        "需要授权访问该文件夹才能在那里创建工作树"
                    ))
                    return
                }
            }

            do {
                try await Git.addWorktree(
                    in: mainURL,
                    at: destination,
                    branch: branchName,
                    createBranch: true,
                    baseRef: nil
                )
                let createdProject = await self.registerCreatedWorktree(
                    at: destination,
                    under: mainProject,
                    selectInMainWindow: selectProjectInMainWindow
                )
                if selectProjectInMainWindow {
                    self.openAgentWorkspace(autoCollapseListIfNeeded: true)
                }
                _ = await self.createAgentThread(
                    origin: .chat,
                    project: createdProject,
                    repoRootPathOverride: mainURL.path,
                    worktreePathOverride: destination.path
                )
                self.agentWorkspace.composerFocusToken += 1
                self.showToast(L(
                    "Created worktree & thread (\(destination.lastPathComponent))",
                    "已创建 Worktree 与会话（\(destination.lastPathComponent)）"
                ))
            } catch {
                self.showFailure(L("Could not create worktree thread", "无法创建 Worktree 会话"), error)
            }
        }

        if let activityTarget = ownerProject ?? (projects.contains(where: { $0.id == project.id }) ? project : nil) {
            runActivity(L("Creating worktree thread…", "正在创建 Worktree 会话…"), in: activityTarget, perform)
        } else {
            Task { @MainActor in await perform() }
        }
    }

    private static func worktreeTimestampString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMdd-HHmmss"
        return formatter.string(from: Date())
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
        agentWorkspace.projectsSnapshot = projects.map { proj in
            WorkspaceProjectItem(
                id: proj.id,
                name: proj.name,
                branch: proj.branchLabel,
                path: proj.url.path,
                isWorktree: proj.worktreeOf != nil,
                parentID: proj.worktreeOf,
                changesCount: proj.changes.count
            )
        }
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
            if case .threadCreated = event, record.origin != .sideChat {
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
            if settings.autoGenerateThreadTitles,
               let thread = agentWorkspace.threads.first(where: { $0.id == threadID }),
               !thread.hasCustomTitle,
               (thread.titleNeedsRefinement || AgentThreadRecord.isPlaceholderTitle(thread.title)) {
                scheduleThreadTitleGeneration(
                    threadID: threadID,
                    userMessage: thread.turns.first?.userMessage ?? turn.userMessage,
                    assistantPreview: turn.assistantMarkdown,
                    previousTitle: thread.title,
                    attachmentNames: thread.turns.first?.attachments.map(\.name) ?? turn.attachments.map(\.name),
                    forceEvenIfCustom: false,
                    coordinator: coordinator
                )
            }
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
        Self.applyDelta(delta, to: &agentWorkspace.threads[idx].turns[tIdx])
    }

    nonisolated static func applyDelta(_ delta: ProviderStreamDelta, to turn: inout AgentTurnRecord) {
        switch delta {
        case .thinkingDelta(let chunk):
            var trace = turn.trace ?? MessageTraceUsage()
            if trace.firstTokenLatencyMs == nil {
                trace.firstTokenLatencyMs = max(0, Int(Date().timeIntervalSince(turn.startedAt) * 1000))
                turn.trace = trace
            }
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
            var trace = turn.trace ?? MessageTraceUsage()
            if trace.firstTokenLatencyMs == nil {
                trace.firstTokenLatencyMs = max(0, Int(Date().timeIntervalSince(turn.startedAt) * 1000))
                turn.trace = trace
            }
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
            let toolCallsCount = turn.items.reduce(0) { count, item in
                if case .toolCall = item.kind { return count + 1 }
                return count
            }
            turn.trace = (turn.trace ?? MessageTraceUsage()).merging(
                usage,
                fallbackToolCallsCount: toolCallsCount
            )
        case .statusNote(let note):
            if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                turn.items.append(AgentTurnItem(kind: .statusNote(text: note, isError: false)))
            }
        case .turnFailed(let msg):
            turn.items.append(AgentTurnItem(kind: .error(msg)))
        default:
            break
        }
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

        agentWorkspace.onChangeLayoutMode = { [weak self] mode in
            self?.setAgentLayoutMode(mode)
        }

        agentWorkspace.onSelectProject = { [weak self] projectID in
            guard let self, let project = self.project(projectID) else { return }
            self.select(project)
        }

        agentWorkspace.onCreateWorktreeAndThread = { [weak self] projectID in
            guard let self else { return }
            let target = projectID.flatMap { self.project($0) } ?? self.currentProject
            guard let target else {
                self.showToast(L("Select a repository first", "请先选择一个仓库"))
                return
            }
            self.createAgentThread(
                in: target,
                createNewWorktree: true,
                selectProjectInMainWindow: self.settings.agentLayoutMode != .detachedWindow
            )
        }

        agentWorkspace.onCreateThreadInProject = { [weak self] projectID, createNewWorktree in
            guard let self, let target = self.project(projectID) else { return }
            self.createAgentThread(
                in: target,
                createNewWorktree: createNewWorktree,
                selectProjectInMainWindow: self.settings.agentLayoutMode != .detachedWindow
            )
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
                    self?.showToast(L("Saved provider \(config.label)", "已保存 Provider \(config.label)"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onRemoveProviderInstance = { [weak self] instanceID in
            guard let self else { return }
            Task { [weak self] in
                do {
                    try await ProviderRegistry.shared.removeConfig(id: instanceID)
                    await ProviderRegistry.shared.clearModelCache(for: instanceID)
                    await self?.refreshProvidersAndModels()
                    self?.showToast(L("Removed provider instance", "已移除 Provider 实例"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onProbeProviderHealth = { [weak self] config in
            guard let self else { return }
            Task { [weak self] in
                let probed = await ProviderRegistry.shared.probeAllHealth(configs: [config])
                guard let self else { return }
                if let status = probed.first {
                    if let idx = self.agentWorkspace.availableProviders.firstIndex(where: { $0.instanceID == status.instanceID }) {
                        self.agentWorkspace.availableProviders[idx] = status
                    } else {
                        self.agentWorkspace.availableProviders.append(status)
                    }
                }
                if let models = try? await ProviderRegistry.shared.listModels(for: config.kind, config: config, forceRefresh: true),
                   !models.isEmpty {
                    let others = self.agentWorkspace.availableModels.filter { $0.provider != config.kind }
                    self.agentWorkspace.availableModels = others + models
                }
            }
        }

        agentWorkspace.onSelectThread = { [weak self] threadID in
            guard let self else { return }
            self.agentWorkspace.selectedThreadID = threadID
            if let side = self.agentWorkspace.activeSideChatThread,
               side.parentThreadID != threadID {
                self.agentWorkspace.activeSideChatThreadID = nil
            }
            self.markAgentThreadRead(threadID)
            self.refreshAgentWorkspaceFiles()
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

        agentWorkspace.onDeleteThread = { [weak self, weak coordinator] threadID in
            Task { [weak self, weak coordinator] in
                _ = try? await coordinator?.orchestration.execute(.deleteThread(threadID: threadID))
                if self?.agentWorkspace.activeSideChatThreadID == threadID {
                    self?.agentWorkspace.activeSideChatThreadID = nil
                }
            }
        }

        agentWorkspace.onSetThreadSettled = { [weak coordinator] threadID, settled in
            guard let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setThreadSettled(threadID: threadID, settled: settled))
            }
        }

        agentWorkspace.onSetThreadPersona = { [weak self, weak coordinator] threadID, personaID in
            guard let self else { return }
            let trimmed = personaID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (trimmed?.isEmpty == false) ? trimmed : nil
            self.settings.defaultAgentPersonaID = resolved
            self.settings.save()
            self.agentWorkspace.selectedPersonaID = resolved
                ?? self.agentWorkspace.availablePersonas.first(where: \.isDefault)?.id
                ?? "soul-engineer"
            guard let threadID, let coordinator else { return }
            Task {
                _ = try? await coordinator.orchestration.execute(.setThreadPersona(threadID: threadID, personaID: resolved))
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
                    await self.refreshProjectAfterCheckpointRestore(threadID: threadID, coordinator: coordinator)
                    self.showToast(L("Checkpoint restored", "已回滚检查点"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onRewindThread = { [weak self, weak coordinator] threadID, turnID in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    _ = try await coordinator.orchestration.execute(
                        .rewindThread(threadID: threadID, upToTurnID: turnID)
                    )
                    self?.showToast(L("Conversation rewound", "已回滚对话（文件未改动）"))
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onRollbackTurnFiles = { [weak self, weak coordinator] threadID, turnID, filesOnly in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    _ = try await coordinator.orchestration.execute(
                        .rollbackCheckpoint(threadID: threadID, turnID: turnID, filesOnly: filesOnly)
                    )
                    guard let self else { return }
                    await self.refreshProjectAfterCheckpointRestore(threadID: threadID, coordinator: coordinator)
                    self.showToast(
                        filesOnly
                            ? L("Restored files to pre-turn checkpoint", "已恢复文件到此轮开始前状态")
                            : L("Restored files and rewound conversation", "已恢复文件并回滚对话")
                    )
                } catch {
                    self?.showToast(error.localizedDescription)
                }
            }
        }

        agentWorkspace.onOpenTurnChangedFileDiff = { [weak self] file in
            self?.openTurnChangedFileDiff(file)
        }

        agentWorkspace.onOpenSideChat = { [weak self, weak coordinator] parentThreadID, quote in
            guard let self, let coordinator else { return }
            Task { [weak self] in
                do {
                    let persona = self?.agentWorkspace.selectedPersonaID ?? self?.settings.defaultAgentPersonaID
                    let sideThread = try await coordinator.orchestration.createSideChatThread(
                        parentThreadID: parentThreadID,
                        quote: quote,
                        personaID: persona
                    )
                    guard let self else { return }
                    self.upsertThreadInViewModel(sideThread)
                    self.agentWorkspace.activeSideChatThreadID = sideThread.id
                } catch {
                    self?.showToast(error.localizedDescription)
                }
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

    @discardableResult
    private func createAgentThread(
        origin: AgentThreadOrigin,
        id: UUID? = nil,
        title: String? = nil,
        project: Project? = nil,
        repoRootPathOverride: String? = nil,
        worktreePathOverride: String? = nil
    ) async -> AgentThreadRecord? {
        guard let coordinator = agentServices else { return nil }
        syncAgentWorkspaceContext()
        let boundProject = project ?? currentProject
        let resolvedWorktree = worktreePathOverride ?? boundProject?.url.path ?? agentWorkspace.activeWorktreePath
        let resolvedRepoRoot = repoRootPathOverride ?? {
            if let boundProject {
                if let parentID = boundProject.worktreeOf,
                   let mainProject = projects.first(where: { $0.id == parentID }) {
                    return mainProject.url.path
                }
                return boundProject.url.path
            }
            return agentWorkspace.activeRepoRootPath
        }()
        let selection = agentWorkspace.selectedModelSelection
        guard var record = try? await coordinator.orchestration.execute(.createThread(
            id: id,
            title: title,
            origin: origin,
            projectID: boundProject?.id,
            repoRootPath: resolvedRepoRoot,
            worktreePath: resolvedWorktree,
            modelSelection: selection,
            runtimeMode: agentWorkspace.selectedRuntimeMode,
            interactionMode: agentWorkspace.selectedInteractionMode
        )) else {
            return nil
        }
        let defaultPersona = agentWorkspace.selectedPersonaID ?? settings.defaultAgentPersonaID
        if let defaultPersona, !defaultPersona.isEmpty, record.personaID != defaultPersona {
            if let updated = try? await coordinator.orchestration.execute(
                .setThreadPersona(threadID: record.id, personaID: defaultPersona)
            ) {
                record = updated
            }
        }
        upsertThreadInViewModel(record)
        if record.origin != .sideChat {
            agentWorkspace.selectedThreadID = record.id
        }
        refreshAgentWorkspaceFiles()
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
            let fallbackTitle = ThreadTitleService.heuristicFallbackTitle(
                from: trimmed,
                projectTitle: currentProject?.name
            ) ?? (trimmed.isEmpty ? "New Thread" : String(trimmed.prefix(48)))
            thread = await createAgentThread(origin: .chat, id: threadID, title: fallbackTitle)
        }
        guard let activeThread = thread else { return }

        let shouldAutoTitle = settings.autoGenerateThreadTitles
            && !activeThread.hasCustomTitle
            && (activeThread.turns.isEmpty || AgentThreadRecord.isPlaceholderTitle(activeThread.title))

        let enrichedPrompt = await injectSkillContextIfNeeded(
            prompt: text,
            thread: activeThread,
            coordinator: coordinator
        )

        do {
            _ = try await coordinator.orchestration.execute(
                .dispatchMessage(threadID: activeThread.id, text: enrichedPrompt, attachments: attachments, mode: mode)
            )
            if shouldAutoTitle {
                let attachmentNames = attachments.map(\.name)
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

    private func generateAndApplyThreadTitle(
        threadID: UUID,
        userMessage: String,
        assistantPreview: String?,
        previousTitle: String?,
        attachmentNames: [String] = [],
        forceEvenIfCustom: Bool,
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
        if !forceEvenIfCustom && snapshot.hasCustomTitle {
            return
        }

        let projTitle = projectTitle(forThreadID: threadID)
        let forkTitle = snapshot.parentThreadID.flatMap { parentID in
            agentWorkspace.threads.first(where: { $0.id == parentID })?.title
        }
        let customInstructions = settings.threadTitleInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let workingDir = (snapshot.worktreePath ?? snapshot.repoRootPath).map { URL(fileURLWithPath: $0, isDirectory: true) }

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
            installedProviders: agentWorkspace.availableProviders.isEmpty ? nil : agentWorkspace.availableProviders,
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
                  let heuristic = ThreadTitleService.heuristicFallbackTitle(from: userMessage, projectTitle: projTitle) {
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

    private func injectSkillContextIfNeeded(
        prompt: String,
        thread: AgentThreadRecord,
        coordinator: AgentServicesCoordinator
    ) async -> String {
        let provider = thread.modelSelection.provider
        let repoRootPath = thread.worktreePath ?? thread.repoRootPath
        let isFirstTurn = thread.turns.isEmpty

        let disabled = Set(settings.disabledSkillIDs)
        let allSkills = await SkillRegistry.shared.listSkills(repoRootPath: repoRootPath)
        let enabledSkills = allSkills.filter { !disabled.contains($0.id) }

        let slashTokens: [String] = prompt
            .split(whereSeparator: \.isWhitespace)
            .compactMap { token -> String? in
                guard token.hasPrefix("/"), token.count > 1 else { return nil }
                return String(token.dropFirst()).lowercased()
            }

        var selectedNames: [String] = []
        if thread.interactionMode == .plan,
           enabledSkills.contains(where: { $0.name.caseInsensitiveCompare("plan-mode") == .orderedSame }) {
            selectedNames.append("plan-mode")
        }
        for skill in enabledSkills where slashTokens.contains(skill.name.lowercased()) {
            if !selectedNames.contains(skill.name) {
                selectedNames.append(skill.name)
            }
        }

        var contextSections: [String] = []
        let personaID = thread.personaID ?? agentWorkspace.selectedPersonaID ?? settings.defaultAgentPersonaID ?? "soul-engineer"

        if isFirstTurn {
            let personaPreamble = await SkillRegistry.shared.buildPersonaPromptPreamble(
                personaID: personaID,
                repoRootPath: repoRootPath
            )
            if !personaPreamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                contextSections.append(personaPreamble)
            }

            if thread.origin == .sideChat {
                let sideContext = await buildSideChatParentContext(for: thread, coordinator: coordinator)
                if !sideContext.isEmpty {
                    contextSections.append(sideContext)
                }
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

        guard !contextSections.isEmpty else { return prompt }
        let combinedContext = contextSections.joined(separator: "\n\n---\n\n")
        return AgentPromptContextEnvelope.wrap(context: combinedContext, userMessage: prompt)
    }

    private func buildSideChatParentContext(
        for sideThread: AgentThreadRecord,
        coordinator: AgentServicesCoordinator
    ) async -> String {
        var lines: [String] = ["# Side Chat Context"]
        if let quote = sideThread.sideChatSourceQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
           !quote.isEmpty {
            lines.append("Focused excerpt from parent thread:")
            lines.append("```")
            lines.append(String(quote.prefix(1200)))
            lines.append("```")
        }
        if let parentID = sideThread.parentThreadID,
           let parent = await coordinator.orchestration.thread(id: parentID) {
            let recentTurns = parent.turns.suffix(3)
            if !recentTurns.isEmpty {
                lines.append("Recent parent conversation summary (\(parent.title)):")
                for turn in recentTurns {
                    let q = String(turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
                    let a = String(turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
                    if !q.isEmpty { lines.append("- User: \(q)") }
                    if !a.isEmpty { lines.append("  Assistant: \(a)") }
                }
            }
        }
        return lines.count > 1 ? lines.joined(separator: "\n") : ""
    }

    private func bringBackSideChat(_ sideThreadID: UUID) {
        guard let sideThread = agentWorkspace.threads.first(where: { $0.id == sideThreadID }) else { return }
        let excerptSource = (sideThread.sideChatSourceQuote ?? sideThread.title)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let shortExcerpt = excerptSource.count > 72 ? String(excerptSource.prefix(72)) + "…" : excerptSource

        var blockLines: [String] = []
        if !shortExcerpt.isEmpty {
            blockLines.append("> **Side Chat** (*\(shortExcerpt)*):")
        } else {
            blockLines.append("> **Side Chat Summary**:")
        }
        for turn in sideThread.turns {
            let q = turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let singleQ = q.replacingOccurrences(of: "\n", with: " ")
                blockLines.append("> **Q:** \(singleQ)")
            }
            let a = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if !a.isEmpty {
                let quotedA = a
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> \($0)" }
                blockLines.append("> **A:**")
                blockLines.append(contentsOf: quotedA)
            }
        }
        let summary = blockLines.joined(separator: "\n") + "\n\n"
        if agentWorkspace.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            agentWorkspace.draftText = summary
        } else {
            agentWorkspace.draftText += "\n\n" + summary
        }
        agentWorkspace.activeSideChatThreadID = nil
        if let parentID = sideThread.parentThreadID {
            agentWorkspace.selectedThreadID = parentID
        }
        agentWorkspace.composerFocusToken += 1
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
        let selectedProvider = agentWorkspace.selectedModelSelection.provider
        let defaultProvider = T3ProviderKind(rawValue: settings.defaultAgentProviderRaw) ?? .agy
        await refreshModels(for: selectedProvider)
        if defaultProvider != selectedProvider {
            await refreshModels(for: defaultProvider)
        }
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

        let personas = await SkillRegistry.shared.listPersonas(repoRootPath: repo)
        agentWorkspace.availablePersonas = personas
        if let saved = settings.defaultAgentPersonaID,
           personas.contains(where: { $0.id == saved }) {
            agentWorkspace.selectedPersonaID = saved
        } else {
            agentWorkspace.selectedPersonaID = personas.first(where: \.isDefault)?.id ?? "soul-engineer"
        }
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
                if AgentAttachmentImageStore.isImageAttachmentURL(url),
                   let persisted = AgentAttachmentImageStore.persistExistingImageFile(at: url) {
                    self.agentWorkspace.pendingAttachments.append(persisted)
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
                }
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
        let resolvedCwd = currentProject?.url.path
            ?? agentWorkspace.activeRepoOrWorktreeRoot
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

    private func refreshProjectAfterCheckpointRestore(threadID: UUID, coordinator: AgentServicesCoordinator) async {
        let thread = await coordinator.orchestration.thread(id: threadID)
        let targetPath = thread?.worktreePath ?? thread?.repoRootPath
        if let targetPath,
           let project = matchingOpenProject(forPath: targetPath) {
            await project.refreshAndWait()
            viewer.reloadIfStale(base: project.status.headOID)
        } else if let current = currentProject {
            await current.refreshAndWait()
            viewer.reloadIfStale(base: current.status.headOID)
        }
    }

    /// Builds a scoped `DiffRequest` for a turn or session `TurnChangedFile` (`fromTreeOID` -> `toTreeOID` or live working tree).
    nonisolated static func turnChangedFileDiffRequest(
        for file: TurnChangedFile,
        repoRoot: URL,
        ignoreWhitespace: Bool = false
    ) -> DiffRequest {
        let kind: FileChange.Kind = {
            if file.isUntracked && file.statusCode.uppercased() == "A" { return .untracked }
            switch file.statusCode.uppercased() {
            case "A": return .added
            case "D": return .deleted
            case "R": return .renamed
            default: return .modified
            }
        }()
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

    /// Opens a turn or session changed file's scoped diff inside DiffCode's main `ViewerPanel`.
    func openTurnChangedFileDiff(_ file: TurnChangedFile) {
        guard let rootPath = agentWorkspace.activeRepoOrWorktreeRoot ?? currentProject?.url.path,
              !rootPath.isEmpty else {
            return
        }
        let repoURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        if let matched = matchingOpenProject(forPath: rootPath), selectedProjectID != matched.id {
            select(matched)
        }
        let raw = Self.turnChangedFileDiffRequest(
            for: file,
            repoRoot: repoURL,
            ignoreWhitespace: settings.ignoreWhitespace
        )
        externalRequest = resolvedRequest(raw)
        syncViewer()

        if settings.agentLayoutMode == .replaceViewer {
            setAgentLayoutMode(.rightPane)
        } else if settings.agentLayoutMode == .detachedWindow {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        viewer.focusCanvas()
    }
}

/// Hosts `AgentStandaloneWindowView` in a dedicated Liquid Glass desktop window when `agentLayoutMode == .detachedWindow`.
@MainActor
final class AgentDetachedWindowController: NSWindowController, NSWindowDelegate {
    private weak var store: AppStore?
    private weak var effectView: NSVisualEffectView?
    private weak var hostingView: NSHostingView<AnyView>?
    private var isProgrammaticClose = false

    init(store: AppStore) {
        self.store = store
        let keepActive = store.settings.keepGlassWhenInactive
        let window = TitlebarWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("Agent Workspace", "Agent 工作台")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.tabbingMode = .disallowed
        window.keepActiveGlassAppearance = keepActive
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 920, height: 620)
        window.setFrameAutosaveName("DifAgentWorkspaceWindow")
        window.center()

        let toolbar = NSToolbar(identifier: "agentStandalone")
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 1180, height: 760))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = keepActive ? .active : .followsWindowActiveState
        effect.autoresizingMask = [.width, .height]

        let rootView = Self.makeRootView(store: store, keepActive: keepActive)
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.frame = effect.bounds
        hosting.autoresizingMask = [.width, .height]
        effect.addSubview(hosting)

        window.contentView = effect
        self.effectView = effect
        self.hostingView = hosting

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeRootView(store: AppStore, keepActive: Bool) -> AnyView {
        AnyView(
            AgentStandaloneWindowView(viewModel: store.agentWorkspace)
                .environment(\.keepGlassWhenInactive, keepActive)
        )
    }

    func applyGlassAppearance(keepActive: Bool) {
        if let titlebarWindow = window as? TitlebarWindow {
            titlebarWindow.keepActiveGlassAppearance = keepActive
        }
        effectView?.state = keepActive ? .active : .followsWindowActiveState
        if let store {
            hostingView?.rootView = Self.makeRootView(store: store, keepActive: keepActive)
        }
        window?.viewsNeedDisplay = true
    }

    func showAndFocus() {
        applyGlassAppearance(keepActive: store?.settings.keepGlassWhenInactive ?? false)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeProgrammatically() {
        guard let window, window.isVisible else { return }
        isProgrammaticClose = true
        window.close()
        isProgrammaticClose = false
    }

    func windowWillClose(_ notification: Notification) {
        guard !isProgrammaticClose else { return }
        store?.handleDetachedAgentWindowClosedByUser()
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
