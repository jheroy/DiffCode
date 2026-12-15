import AppKit
import Foundation

/// Actions bridging AI Code Review & AI Grouping tasks to `OrchestrationEngine` threads,
/// opening them in the main Agent workspace panel, and cleaning them up (locally and provider-side)
/// when changes are committed or groups are deleted.
extension AppStore {
    /// Streams `AgentStreamEvent`s strictly FIFO into `OrchestrationEngine` for an externally driven
    /// `.review` or `.grouping` thread turn, draining all buffered events before returning or rethrowing.
    func withOrchestrationStream<T: Sendable>(
        coordinator: AgentServicesCoordinator,
        threadID: UUID,
        turnID: UUID,
        operation: (_ onEvent: @escaping AgentStreamHandler) async throws -> T
    ) async throws -> T {
        let (stream, continuation) = AsyncStream.makeStream(of: AgentStreamEvent.self)
        let consumer = Task {
            for await event in stream {
                await coordinator.orchestration.applyExternalStreamEvent(event, threadID: threadID, turnID: turnID)
            }
        }
        do {
            let value = try await operation { event in
                continuation.yield(event)
            }
            continuation.finish()
            await consumer.value
            return value
        } catch {
            continuation.finish()
            await consumer.value
            throw error
        }
    }

    /// Streams full `ProviderStreamDelta`s strictly FIFO into `OrchestrationEngine` for an externally driven
    /// `.review` turn (preserving subagent, swarm board, usage, and approval deltas), and bridges interactive
    /// runtime approval/user-input requests back to the live `T3ProviderSession`.
    func withOrchestrationDeltaStream<T: Sendable>(
        coordinator: AgentServicesCoordinator,
        threadID: UUID,
        turnID: UUID,
        operation: (
            _ onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void,
            _ onRuntimeRequest: @escaping @Sendable (_ delta: ProviderStreamDelta, _ session: any T3ProviderSession) async -> Void
        ) async throws -> T
    ) async throws -> T {
        let (stream, continuation) = AsyncStream.makeStream(of: ProviderStreamDelta.self)
        let consumer = Task {
            for await delta in stream {
                await coordinator.orchestration.applyExternalStreamDelta(delta, threadID: threadID, turnID: turnID)
            }
        }
        let runtimeRequestHandler: @Sendable (ProviderStreamDelta, any T3ProviderSession) async -> Void = { [weak coordinator] delta, session in
            guard let coordinator else { return }
            switch delta {
            case .permissionRequested(let requestID, _, _, _, _, _):
                let resolution = await coordinator.orchestration.awaitRuntimeRequestResolution(
                    threadID: threadID,
                    requestID: requestID
                )
                try? await session.respondToPermission(requestID: requestID, decision: resolution.decision)
            case .userInputRequested(let requestID, _, _):
                let resolution = await coordinator.orchestration.awaitRuntimeRequestResolution(
                    threadID: threadID,
                    requestID: requestID
                )
                try? await session.respondToUserInput(requestID: requestID, answers: resolution.answers)
            default:
                break
            }
        }
        do {
            let value = try await operation(
                { delta in continuation.yield(delta) },
                runtimeRequestHandler
            )
            continuation.finish()
            await consumer.value
            return value
        } catch {
            continuation.finish()
            await consumer.value
            throw error
        }
    }

    /// Returns `true` when `record` belongs to `project` (comparing canonical worktree path first so
    /// parent repositories and derived worktrees stay strictly isolated).
    nonisolated static func readOnlyThread(
        _ record: AgentThreadRecord,
        belongsToProjectID projectID: UUID,
        projectPath: String
    ) -> Bool {
        if let rawWorktree = record.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawWorktree.isEmpty {
            return CanonicalPathCache.resolve(rawWorktree) == CanonicalPathCache.resolve(projectPath)
        }
        if record.projectID == projectID {
            return true
        }
        if let rawRepo = record.repoRootPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRepo.isEmpty {
            return CanonicalPathCache.resolve(rawRepo) == CanonicalPathCache.resolve(projectPath)
        }
        return false
    }

    /// Canonical repo root path for a `Project` (parent repo URL path when `project` is a derived worktree).
    func canonicalRepoRootPath(for project: Project) -> String {
        if let parentID = project.worktreeOf,
           let mainProject = projects.first(where: { $0.id == parentID }) {
            return mainProject.url.path
        }
        return project.url.path
    }

    /// Most recent `.grouping` thread matching `sessionID` (or active grouping session) inside `project`.
    func groupingThread(for sessionID: UUID? = nil, in project: Project) -> AgentThreadRecord? {
        let projectPath = project.url.path
        let projectID = project.id
        let targetSessionID = sessionID ?? project.activeGroupSessionID
        if let targetSessionID {
            var exact: AgentThreadRecord?
            for thread in agentWorkspace.threads where thread.origin == .grouping {
                guard Self.readOnlyThread(thread, belongsToProjectID: projectID, projectPath: projectPath),
                      thread.groupingMetadata?.sessionID == targetSessionID else {
                    continue
                }
                if exact == nil || thread.updatedAt > exact!.updatedAt {
                    exact = thread
                }
            }
            if let exact { return exact }
        }
        if let activeID = project.activeGroupingThreadID,
           let matched = agentWorkspace.threads.first(where: { $0.id == activeID }) {
            return matched
        }
        var latest: AgentThreadRecord?
        for thread in agentWorkspace.threads where thread.origin == .grouping {
            guard Self.readOnlyThread(thread, belongsToProjectID: projectID, projectPath: projectPath) else {
                continue
            }
            if latest == nil || thread.updatedAt > latest!.updatedAt {
                latest = thread
            }
        }
        return latest
    }

    /// Opens a saved Markdown review report file at `fileURL` in the default Markdown app (with Finder reveal fallback).
    func openReviewReportFile(_ fileURL: URL) {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            showToast(L("Review report file is no longer on disk.", "审查报告文件已不在磁盘上。"))
            return
        }
        if !openReviewFile(fileURL) {
            showToast(
                L("Could not open report in default Markdown app.", "无法用默认 Markdown 应用打开审查报告。"),
                action: ToastAction(title: L("Reveal in Finder", "在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
            )
        }
    }

    // MARK: - Review & Grouping Thread Cleanup (Local + Provider-Side)

    /// Deletes matching `.review` / `.grouping` threads from both `ThreadStore` and their provider-side storage.
    func cleanupReadOnlyContextThreads(
        matching predicate: @escaping @Sendable (AgentThreadRecord) -> Bool
    ) {
        guard !AppEnvironment.isAppStore else { return }
        if agentServices == nil {
            Task { @MainActor [weak self] in
                let entries = await ThreadStore.shared.indexEntries(includeArchived: true)
                guard entries.contains(where: { $0.origin.isContextArtifactOrigin }) else { return }
                guard let self else { return }
                self.startAgentServicesIfNeeded()
                guard let coordinator = self.agentServices else { return }
                _ = await coordinator.orchestration.deleteReadOnlyContextThreads(matching: predicate)
            }
            return
        }
        guard let coordinator = agentServices else { return }
        Task { @MainActor [weak coordinator] in
            guard let coordinator else { return }
            _ = await coordinator.orchestration.deleteReadOnlyContextThreads(matching: predicate)
        }
    }

    /// Deletes `.workingTree` review threads in `project` whose reviewed files have been committed.
    func cleanupWorkingTreeReviewThreads(
        in project: Project,
        committedPaths: Set<String>? = nil,
        partialPaths: Set<String> = []
    ) {
        let projectID = project.id
        let projectPath = project.url.path
        cleanupReadOnlyContextThreads { record in
            guard record.origin == .review,
                  record.reviewSourceThreadID == nil,
                  Self.readOnlyThread(record, belongsToProjectID: projectID, projectPath: projectPath),
                  let meta = record.reviewMetadata,
                  meta.targetKind == "workingTree" else {
                return false
            }
            guard let committedPaths else {
                return true
            }
            guard let reviewedFiles = meta.reviewChangedFiles, !reviewedFiles.isEmpty else {
                return false
            }
            return reviewedFiles.allSatisfy { committedPaths.contains($0) && !partialPaths.contains($0) }
        }
    }

    /// Deletes all `.workingTree` review and grouping threads (plus any committable group/session review threads) in `project`.
    func cleanupWorkingTreeScopeThreads(
        in project: Project,
        committableSessionIDs: Set<UUID> = [],
        committableGroupIDs: Set<UUID> = []
    ) {
        let projectID = project.id
        let projectPath = project.url.path
        if project.activeReviewTarget == .workingTree {
            project.activeReviewThreadID = nil
        }
        if project.activeAIGroupSession?.source.isCommittable == true
            || project.generatingGroupSource?.isCommittable == true {
            project.activeGroupingThreadID = nil
        }
        cleanupReadOnlyContextThreads { record in
            guard Self.readOnlyThread(record, belongsToProjectID: projectID, projectPath: projectPath) else {
                return false
            }
            switch record.origin {
            case .grouping:
                if record.groupingMetadata?.sourceKind == "workingTree" { return true }
                if let sid = record.groupingMetadata?.sessionID, committableSessionIDs.contains(sid) {
                    return true
                }
                return false
            case .review:
                guard record.reviewSourceThreadID == nil,
                      let meta = record.reviewMetadata else { return false }
                if meta.targetKind == "workingTree" { return true }
                if meta.targetKind == "session", let sid = meta.sessionID, committableSessionIDs.contains(sid) {
                    return true
                }
                if meta.targetKind == "group" {
                    if let gid = meta.groupID, committableGroupIDs.contains(gid) { return true }
                    if let sid = meta.sessionID, committableSessionIDs.contains(sid) { return true }
                }
                return false
            default:
                return false
            }
        }
    }

    /// Deletes the `.review` thread for a single `groupID` in `project`.
    func cleanupGroupReviewThread(groupID: UUID, in project: Project) {
        let projectID = project.id
        let projectPath = project.url.path
        cleanupReadOnlyContextThreads { record in
            guard record.origin == .review,
                  Self.readOnlyThread(record, belongsToProjectID: projectID, projectPath: projectPath),
                  let meta = record.reviewMetadata,
                  meta.targetKind == "group",
                  meta.groupID == groupID else {
                return false
            }
            return true
        }
    }

    /// Deletes `.grouping` threads and `.session`/`.group` `.review` threads associated with `sessionIDs` or `groupIDs`.
    func cleanupGroupingThreads(
        sessionIDs: Set<UUID>,
        groupIDs: Set<UUID>,
        in project: Project
    ) {
        guard !sessionIDs.isEmpty || !groupIDs.isEmpty else { return }
        let projectID = project.id
        let projectPath = project.url.path
        cleanupReadOnlyContextThreads { record in
            guard Self.readOnlyThread(record, belongsToProjectID: projectID, projectPath: projectPath) else {
                return false
            }
            switch record.origin {
            case .grouping:
                if let sid = record.groupingMetadata?.sessionID, sessionIDs.contains(sid) {
                    return true
                }
                return false
            case .review:
                guard let meta = record.reviewMetadata else { return false }
                if meta.targetKind == "session", let sid = meta.sessionID, sessionIDs.contains(sid) {
                    return true
                }
                if meta.targetKind == "group" {
                    if let gid = meta.groupID, groupIDs.contains(gid) { return true }
                    if let sid = meta.sessionID, sessionIDs.contains(sid) { return true }
                }
                return false
            default:
                return false
            }
        }
    }

    /// Deletes all `.grouping` threads and all `.group`/`.session` `.review` threads in `project`.
    func cleanupAllGroupingAndRelatedReviewThreads(in project: Project) {
        let projectID = project.id
        let projectPath = project.url.path
        project.activeGroupingThreadID = nil
        cleanupReadOnlyContextThreads { record in
            guard Self.readOnlyThread(record, belongsToProjectID: projectID, projectPath: projectPath) else {
                return false
            }
            if record.origin == .grouping {
                return true
            }
            if record.origin == .review,
               let targetKind = record.reviewMetadata?.targetKind,
               targetKind == "group" || targetKind == "session" {
                return true
            }
            return false
        }
    }
}
