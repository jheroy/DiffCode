import AppKit
import Foundation

/// AI Code Review actions for Working Tree changes, Branch/Commit/Stash comparisons, History commits, AI Groups, and Grouping Sessions.
extension AppStore {
    /// Human-readable description of the agent & model currently configured for `.review`.
    func aiReviewAgentDescription() -> String {
        aiTaskAgentDescription(for: .review)
    }

    /// Opens Settings directly on the AI tab so the user can edit or add code review prompts.
    func openReviewPromptSettings() {
        UserDefaults.standard.set(SettingsTab.ai.rawValue, forKey: "settings.selectedTab")
        present(.settings)
    }

    /// Reviews whatever context the user is currently looking at (selected AI group when in Groups,
    /// selected commits when in History, else active Changes / Comparison).
    func reviewActiveContext(in project: Project? = nil, promptPreset: AIReviewPromptPreset? = nil) {
        guard let project = project ?? currentProject else { return }
        if project.tab == .groups,
           let session = project.activeAIGroupSession,
           let group = session.activeGroup {
            reviewGroup(group, in: session, project: project, promptPreset: promptPreset)
        } else if project.tab == .log, !project.selectedCommits.isEmpty {
            reviewCommits(project.selectedCommits, in: project, promptPreset: promptPreset)
        } else {
            reviewChanges(in: project, promptPreset: promptPreset)
        }
    }

    /// Reviews the active Changes view: comparison/stash if open, otherwise working-tree changes.
    /// Calling again while a Changes review is in progress opens its review conversation.
    func reviewChanges(in project: Project? = nil, promptPreset: AIReviewPromptPreset? = nil) {
        guard let project = project ?? currentProject else { return }
        if project.isReviewingChanges {
            openActiveAIReviewThread(in: project)
            return
        }
        if let comparison = project.comparison {
            reviewComparisonChanges(in: project, comparison: comparison, promptPreset: promptPreset)
        } else {
            reviewWorkingTreeChanges(in: project, promptPreset: promptPreset)
        }
    }

    /// Reviews the working-tree changes in `project` (prioritizing ticked files/lines; falls back to all changes if none are ticked).
    func reviewWorkingTreeChanges(in project: Project, promptPreset: AIReviewPromptPreset? = nil) {
        if project.activeReviewTarget == .workingTree {
            openActiveAIReviewThread(in: project)
            return
        }
        guard !AppEnvironment.isAppStore else {
            showToast(AIReviewError.unavailableInAppStore.localizedDescription)
            return
        }
        guard !project.changes.isEmpty else {
            showToast(AIReviewError.noChangesToReview.localizedDescription)
            return
        }
        guard viewer.saveEdits() else { return }

        let included = project.includedChanges
        let filesToReview = included.isEmpty ? project.changes : included
        let excludedToReview = included.isEmpty ? [:] : project.excludedLines
        let isPartial = !included.isEmpty && (included.count < project.changes.count || !project.excludedLines.isEmpty)

        runAIReview(
            in: project,
            target: .workingTree,
            scope: .workingTree(
                files: filesToReview,
                excludedLines: excludedToReview,
                isInitial: project.status.isInitial,
                isPartialSelection: isPartial
            ),
            promptPreset: promptPreset
        )
    }

    /// Reviews the active branch, commit, or stash comparison in `project`.
    func reviewComparisonChanges(
        in project: Project,
        comparison: Comparison? = nil,
        promptPreset: AIReviewPromptPreset? = nil
    ) {
        if project.activeReviewTarget == .comparison {
            openActiveAIReviewThread(in: project)
            return
        }
        guard !AppEnvironment.isAppStore else {
            showToast(AIReviewError.unavailableInAppStore.localizedDescription)
            return
        }
        guard let activeComparison = comparison ?? project.comparison,
              !project.isLoadingCompare,
              !project.compareChanges.isEmpty else {
            showToast(AIReviewError.noChangesToReview.localizedDescription)
            return
        }
        if activeComparison.head == nil {
            guard viewer.saveEdits() else { return }
        }
        guard case .comparison(let compSource) = AIHunkGroupingSource.from(comparison: activeComparison) else {
            return
        }
        runAIReview(
            in: project,
            target: .comparison,
            scope: .comparison(compSource, files: project.compareChanges),
            promptPreset: promptPreset
        )
    }

    /// Reviews one or more selected history commits (`commits` ordered newest first) in `project`.
    func reviewCommits(
        _ commits: [Commit],
        in project: Project,
        promptPreset: AIReviewPromptPreset? = nil,
        service: LocalAgentService = .shared
    ) {
        if project.activeReviewTarget == .commits {
            openActiveAIReviewThread(in: project)
            return
        }
        guard !AppEnvironment.isAppStore else {
            showToast(AIReviewError.unavailableInAppStore.localizedDescription)
            return
        }
        guard !commits.isEmpty else {
            showToast(AIReviewError.noChangesToReview.localizedDescription)
            return
        }

        let orderedCommits = commits
        let hashes = orderedCommits.map(\.hash)
        let newest = orderedCommits[0]
        let oldest = orderedCommits[orderedCommits.count - 1]
        let placeholderSource = AIHunkGroupingSource.CommitsSource(
            commitHashes: hashes,
            oldestParentHash: orderedCommits.count == 1 ? newest.parents.first : oldest.parents.first,
            isNonContiguous: false,
            primarySubject: orderedCommits.count == 1 ? newest.subject : nil,
            skippedMergeCount: 0,
            fileSteps: [:]
        )
        let placeholderScope = AIReviewScope.commits(placeholderSource, files: project.commitFiles)
        let repoRoot = project.url

        launchAIReviewTask(
            in: project,
            target: .commits,
            initialScope: placeholderScope,
            owningSessionID: nil,
            promptPreset: promptPreset,
            service: service
        ) {
            let summary = try await Git.commitSelectionSummary(orderedCommits, in: repoRoot)
            try Task.checkCancellation()
            guard !summary.files.isEmpty else {
                throw AIReviewError.noChangesToReview
            }
            let commitsSource = AIHunkGroupingSource.CommitsSource(
                commitHashes: hashes,
                oldestParentHash: summary.isNonContiguous ? nil : oldest.parents.first,
                isNonContiguous: summary.isNonContiguous,
                primarySubject: orderedCommits.count == 1 ? newest.subject : nil,
                skippedMergeCount: summary.skippedMergeCount,
                fileSteps: summary.fileSteps
            )
            return .commits(commitsSource, files: summary.files)
        }
    }

    /// Reviews a single AI logical `group` inside `session` of `project`.
    func reviewGroup(
        _ group: AIHunkGroup,
        in session: AIGroupSession,
        project: Project,
        promptPreset: AIReviewPromptPreset? = nil
    ) {
        if project.isReviewing(groupID: group.id) {
            openActiveAIReviewThread(in: project)
            return
        }
        guard !AppEnvironment.isAppStore else {
            showToast(AIReviewError.unavailableInAppStore.localizedDescription)
            return
        }
        guard !group.files.isEmpty else {
            showToast(AIReviewError.noChangesToReview.localizedDescription)
            return
        }
        if session.isCommittable {
            guard viewer.saveEdits() else { return }
        }
        let files = session.isCommittable ? project.changes : session.files
        runAIReview(
            in: project,
            target: .group(group.id),
            scope: .group(
                group: group,
                allGroups: session.result.groups,
                source: session.source,
                files: files,
                isInitial: project.status.isInitial
            ),
            owningSessionID: session.id,
            promptPreset: promptPreset
        )
    }

    /// Reviews all changes across an entire AI grouping `session` in `project`.
    func reviewAIGroupSession(
        _ session: AIGroupSession,
        in project: Project,
        promptPreset: AIReviewPromptPreset? = nil
    ) {
        if project.isReviewing(sessionID: session.id) {
            openActiveAIReviewThread(in: project)
            return
        }
        guard !AppEnvironment.isAppStore else {
            showToast(AIReviewError.unavailableInAppStore.localizedDescription)
            return
        }
        guard !session.result.groups.isEmpty else {
            showToast(AIReviewError.noChangesToReview.localizedDescription)
            return
        }
        if session.isCommittable {
            guard viewer.saveEdits() else { return }
        }
        let files = session.isCommittable ? project.changes : session.files
        runAIReview(
            in: project,
            target: .session(session.id),
            scope: .session(
                source: session.source,
                groups: session.result.groups,
                files: files,
                isInitial: project.status.isInitial
            ),
            owningSessionID: session.id,
            promptPreset: promptPreset
        )
    }

    /// Jumps to the Agent conversation of the AI code review currently running in `project`.
    /// Review buttons call this when clicked again while showing "Reviewing…"; cancelling is done from the conversation itself.
    func openActiveAIReviewThread(in project: Project) {
        guard project.isReviewing else { return }
        if let threadID = project.activeReviewThreadID {
            openAgentThreadInPanel(threadID)
        } else {
            showToast(L("Review conversation is being prepared…", "审查会话正在创建，请稍候…"))
        }
    }

    /// Cancels any active AI code review run in `project`.
    func cancelAIReview(in project: Project) {
        guard project.isReviewing else { return }
        let threadID = project.activeReviewThreadID
        let turnID = project.activeReviewTurnID
        project.cancelAIReview()
        if let threadID, let turnID, let coordinator = agentServices {
            Task { @MainActor [weak coordinator] in
                await coordinator?.orchestration.finishExternalManagedTurn(
                    threadID: threadID,
                    turnID: turnID,
                    status: .cancelled
                )
            }
        }
        showToast(L("Code review cancelled", "已取消代码审查"))
    }

    /// Launches `AICodeReviewer.generate` asynchronously, streams live agent activity into an `AgentThreadRecord`
    /// in the Agent panel, opens the saved `.md` file with the default Markdown app, and shows actionable toast feedback.
    func runAIReview(
        in project: Project,
        target: Project.AIReviewTarget,
        scope: AIReviewScope,
        owningSessionID: UUID? = nil,
        promptPreset: AIReviewPromptPreset? = nil,
        service: LocalAgentService = .shared
    ) {
        launchAIReviewTask(
            in: project,
            target: target,
            initialScope: scope,
            owningSessionID: owningSessionID,
            promptPreset: promptPreset,
            service: service,
            resolveScope: nil
        )
    }

    private func launchAIReviewTask(
        in project: Project,
        target: Project.AIReviewTarget,
        initialScope: AIReviewScope,
        owningSessionID: UUID?,
        promptPreset: AIReviewPromptPreset?,
        service: LocalAgentService,
        resolveScope: (@MainActor () async throws -> AIReviewScope)?
    ) {
        startAgentServicesIfNeeded()
        guard let coordinator = agentServices else { return }

        let selection = settings.aiTaskModelSelection(for: .review)
        let provider = selection.provider.legacyAgentProvider ?? settings.aiProvider(for: .review)
        let model = selection.modelID ?? settings.aiModel(for: provider, task: .review)
        let providerLabel = agentWorkspace.providerDisplayLabel(for: selection)
        let repoRoot = project.url
        let repoRootPath = canonicalRepoRootPath(for: project)
        let repoContext = AIReviewRepoContext(
            branch: project.status.branch,
            headOID: project.status.headOID
        )
        let isChinese = Localization.isChinese
        let preset = promptPreset ?? settings.defaultReviewPromptPreset
        let reviewRuntimeMode = settings.aiReviewRuntimeMode
        let token = project.beginAIReview(target: target)

        let summaryLines = initialScope.promptContextLines(repoContext: repoContext, isChinese: isChinese)
            .prefix(4)
            .joined(separator: "\n")
        let initialMeta = Self.makeReviewThreadMetadata(
            target: target,
            owningSessionID: owningSessionID,
            scope: initialScope,
            promptName: preset.displayName
        )

        showToast(L("Generating review report with \(aiReviewAgentDescription())…",
                    "正在使用 \(aiReviewAgentDescription()) 生成代码审查报告…"))

        project.aiReviewTask = Task { @MainActor [weak self, weak project, weak coordinator] in
            guard let self, let project, let coordinator else { return }
            defer {
                project.finishAIReview(token: token)
            }

            var createdThreadID: UUID?
            var createdTurnID: UUID?
            do {
                let managed = try await coordinator.orchestration.beginExternalManagedTurn(
                    title: L("Review: \(initialScope.displayTitle)", "审查：\(initialScope.displayTitle)"),
                    origin: .review,
                    projectID: project.id,
                    repoRootPath: repoRootPath,
                    worktreePath: repoRoot.path,
                    branch: repoContext.branch,
                    modelSelection: selection,
                    runtimeMode: reviewRuntimeMode,
                    userMessage: "\(initialScope.displayTitle)\n\(summaryLines)",
                    reviewMetadata: initialMeta,
                    onCancel: { [weak self, weak project] in
                        Task { @MainActor in
                            guard let self, let project, project.aiReviewToken == token else { return }
                            project.cancelAIReview()
                            self.showToast(L("Code review cancelled", "已取消代码审查"))
                        }
                    }
                )
                createdThreadID = managed.record.id
                createdTurnID = managed.turnID
                project.activeReviewThreadID = managed.record.id
                project.activeReviewTurnID = managed.turnID
                self.upsertThreadInViewModel(managed.record)

                try Task.checkCancellation()
                guard project.aiReviewToken == token else {
                    await coordinator.orchestration.finishExternalManagedTurn(
                        threadID: managed.record.id,
                        turnID: managed.turnID,
                        status: .cancelled
                    )
                    return
                }

                let resolvedScope: AIReviewScope
                if let resolveScope {
                    resolvedScope = try await resolveScope()
                    try Task.checkCancellation()
                    guard project.aiReviewToken == token else {
                        await coordinator.orchestration.finishExternalManagedTurn(
                            threadID: managed.record.id,
                            turnID: managed.turnID,
                            status: .cancelled
                        )
                        return
                    }
                    let updatedMeta = Self.makeReviewThreadMetadata(
                        target: target,
                        owningSessionID: owningSessionID,
                        scope: resolvedScope,
                        promptName: preset.displayName
                    )
                    await coordinator.orchestration.updateExternalManagedTurnContext(
                        threadID: managed.record.id,
                        turnID: managed.turnID,
                        title: L("Review: \(resolvedScope.displayTitle)", "审查：\(resolvedScope.displayTitle)"),
                        reviewMetadata: updatedMeta
                    )
                } else {
                    resolvedScope = initialScope
                }

                let threadID = managed.record.id
                let turnID = managed.turnID
                let result = try await self.withOrchestrationDeltaStream(
                    coordinator: coordinator,
                    threadID: threadID,
                    turnID: turnID
                ) { onDelta, onRuntimeRequest in
                    try await AICodeReviewer.generate(
                        repoRoot: repoRoot,
                        scope: resolvedScope,
                        repoContext: repoContext,
                        provider: provider,
                        model: model,
                        modelSelection: selection,
                        providerDisplayName: providerLabel,
                        isChinese: isChinese,
                        promptTemplate: preset.prompt,
                        promptName: preset.displayName,
                        runtimeMode: reviewRuntimeMode,
                        persistSession: true,
                        service: service,
                        onSummaryReady: { [weak coordinator] summaryText in
                            Task {
                                await coordinator?.orchestration.updateExternalManagedTurnContext(
                                    threadID: threadID,
                                    turnID: turnID,
                                    userMessage: summaryText
                                )
                            }
                        },
                        onPromptReady: { [weak coordinator] fullPrompt in
                            Task {
                                await coordinator?.orchestration.updateExternalManagedTurnContext(
                                    threadID: threadID,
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
                guard project.aiReviewToken == token else { return }

                await self.completeAIReview(
                    result: result,
                    target: target,
                    owningSessionID: owningSessionID,
                    coordinator: coordinator,
                    threadID: threadID,
                    turnID: turnID
                )
            } catch is CancellationError {
                guard project.aiReviewToken == token else { return }
                if let createdThreadID, let createdTurnID {
                    await coordinator.orchestration.finishExternalManagedTurn(
                        threadID: createdThreadID,
                        turnID: createdTurnID,
                        status: .cancelled
                    )
                }
            } catch {
                guard project.aiReviewToken == token else { return }
                project.aiReviewError = error.localizedDescription
                if let createdThreadID, let createdTurnID {
                    await coordinator.orchestration.finishExternalManagedTurn(
                        threadID: createdThreadID,
                        turnID: createdTurnID,
                        status: .failed(error.localizedDescription)
                    )
                    let targetThreadID = createdThreadID
                    self.showToast(
                        error.localizedDescription,
                        action: ToastAction(title: L("View Stream", "查看对话")) { [weak self] in
                            self?.openAgentThreadInPanel(targetThreadID)
                        }
                    )
                } else {
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    private func completeAIReview(
        result: AIReviewResult,
        target: Project.AIReviewTarget,
        owningSessionID: UUID?,
        coordinator: AgentServicesCoordinator,
        threadID: UUID,
        turnID: UUID
    ) async {
        let finalMeta = AgentReviewThreadMetadata(
            targetKind: target.targetKind,
            groupID: target.groupID,
            sessionID: target.sessionID ?? owningSessionID,
            reportFilePath: result.fileURL.standardizedFileURL.path,
            reviewScopeTitle: result.scopeTitle,
            reviewRevisionSummary: result.revisionSummary,
            reviewPromptName: result.promptName,
            reviewFileCount: result.fileCount,
            reviewHunkCount: result.hunkCount,
            reviewChangedFiles: result.changedFiles
        )
        let fileName = result.fileURL.lastPathComponent
        await coordinator.orchestration.finishExternalManagedTurn(
            threadID: threadID,
            turnID: turnID,
            status: .completed,
            finalMarkdown: result.markdown,
            sessionID: result.sessionID,
            statusNote: L("Saved review report: \(fileName)", "已保存审查报告：\(fileName)"),
            reviewMetadata: finalMeta
        )

        let opened = openReviewFile(result.fileURL)
        let message = opened
            ? L("Review report opened: \(fileName)", "已生成并用默认应用打开审查报告：\(fileName)")
            : L("Review report saved: \(fileName)", "审查报告已保存：\(fileName)")
        showToast(
            message,
            action: ToastAction(title: opened ? L("Reveal in Finder", "在 Finder 中显示") : L("Open Report", "打开报告")) { [weak self] in
                if opened {
                    NSWorkspace.shared.activateFileViewerSelecting([result.fileURL])
                } else {
                    self?.openReviewReportFile(result.fileURL)
                }
            }
        )
    }

    private static func makeReviewThreadMetadata(
        target: Project.AIReviewTarget,
        owningSessionID: UUID?,
        scope: AIReviewScope,
        promptName: String
    ) -> AgentReviewThreadMetadata {
        let changedPaths: [String]
        switch scope {
        case .workingTree(let files, _, _, _):
            changedPaths = files.map(\.path)
        case .comparison(_, let files):
            changedPaths = files.map(\.path)
        case .commits(_, let files):
            changedPaths = files.map(\.path)
        case .group(let group, _, _, _, _):
            changedPaths = group.files.map(\.path)
        case .session(_, _, let files, _):
            changedPaths = files.map(\.path)
        }
        return AgentReviewThreadMetadata(
            targetKind: target.targetKind,
            groupID: target.groupID,
            sessionID: target.sessionID ?? owningSessionID,
            reportFilePath: nil,
            reviewScopeTitle: scope.displayTitle,
            reviewRevisionSummary: nil,
            reviewPromptName: promptName,
            reviewFileCount: changedPaths.count,
            reviewHunkCount: nil,
            reviewChangedFiles: changedPaths
        )
    }
}
