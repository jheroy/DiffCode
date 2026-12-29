import AppKit
import Foundation

@MainActor
private enum WorktreeMergeInspectionGate {
    static var activeProjectIDs: Set<UUID> = []
    static var targetSwitchGeneration: UInt64 = 0
}

private struct WorktreeMergeContext {
    let project: Project
    let parentURL: URL
    let parentProject: Project?
    let sourceBranch: String
    let targetBranch: String
}

/// Creating and removing linked Git work trees from the sidebar.
extension AppStore {
    /// Opens the New Worktree dialog targeting `project`'s main repository.
    /// When `moveUncommittedChanges` is true, moves all uncommitted changes (staged, unstaged, and untracked)
    /// from `project` into the newly created work tree.
    func presentNewWorktree(for project: Project, moveUncommittedChanges: Bool = false) {
        guard !project.needsAccess, !gitMissing else { return }
        if moveUncommittedChanges {
            if let running = project.activity {
                showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                return
            }
            guard viewer.saveEdits() else { return }
        }
        let ownerProject = project.worktreeOf.flatMap { self.project($0) } ?? (project.worktreeOf == nil ? project : nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let mainURL: URL
            if let ownerProject {
                mainURL = ownerProject.url
            } else {
                mainURL = (await Git.mainWorktreeRoot(for: project.url)) ?? project.url
            }
            let mainProject = ownerProject ?? self.projects.first {
                Self.canonicalPath($0.url) == Self.canonicalPath(mainURL)
            }

            var changesToMove: [FileChange] = []
            if moveUncommittedChanges {
                if let mainProject, mainProject.id != project.id, let running = mainProject.activity {
                    self.showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                    return
                }
                do {
                    changesToMove = try await Worktree.validateSourceForMovingChanges(in: project.url)
                } catch let moveError as Worktree.MoveChangesError {
                    self.showToast(moveError.localizedDescription)
                    return
                } catch {
                    self.showFailure(L("Could not inspect local changes", "无法检查本地改动"), error)
                    return
                }
            }

            async let refsTask = (try? await Git.refs(in: mainURL)) ?? []
            async let worktreesTask = Git.worktrees(in: mainURL)
            let isLinkedWorktree = project.worktreeOf != nil || Self.canonicalPath(mainURL) != Self.canonicalPath(project.url)
            async let sourceBranchTask: String? = isLinkedWorktree
                ? await Worktree.currentBranch(in: project.url)
                : nil
            let refs = await refsTask
            let worktrees = await worktreesTask
            let sourceWorktreeBranch = (await sourceBranchTask) ?? (isLinkedWorktree ? project.status.branch : nil)

            let localRefs = refs.filter { $0.kind == .local }
            let remoteRefs = refs.filter { $0.kind == .remote }
            let localNames = Set(localRefs.map(\.shortName))
            let currentBranch = localRefs.first(where: \.isHead)?.shortName ?? mainProject?.status.branch

            let checkedOut: Set<String> = Set(worktrees.compactMap { entry in
                guard !entry.isPrunable, let branch = entry.branch, branch.hasPrefix("refs/heads/") else { return nil }
                return String(branch.dropFirst("refs/heads/".count))
            })

            let baseRefChoices = localRefs.map(\.shortName) + remoteRefs.map(\.shortName)
            let initialBaseRef = Self.resolvedNewWorktreeInitialBaseRef(
                sourceWorktreeBranch: sourceWorktreeBranch,
                mainHeadBranch: currentBranch,
                baseRefChoices: baseRefChoices,
                isLinkedWorktree: isLinkedWorktree
            )
            var existingChoices: [WorktreeDialogForm.ExistingBranchOption] = localRefs
                .filter { !checkedOut.contains($0.shortName) }
                .map { .init(refName: $0.shortName, localName: $0.shortName, isRemote: false) }

            var seenRemoteLocals = Set<String>()
            for ref in remoteRefs {
                let local = Git.localBranchName(forRemote: ref.shortName)
                guard !localNames.contains(local), seenRemoteLocals.insert(local).inserted else { continue }
                existingChoices.append(.init(refName: ref.shortName, localName: local, isRemote: true))
            }

            let form = WorktreeDialogForm(
                repoURL: mainURL,
                currentBranch: currentBranch,
                baseRefChoices: baseRefChoices,
                existingLocalNames: localNames,
                existingBranchChoices: existingChoices,
                initialBaseRef: initialBaseRef
            )

            var request: DialogRequest
            if moveUncommittedChanges {
                let changeCount = changesToMove.count
                let countPhraseEn = changeCount == 1 ? "1 uncommitted change" : "\(changeCount) uncommitted changes"
                request = DialogRequest(
                    style: .info,
                    symbol: "rectangle.portrait.and.arrow.right",
                    title: L("New Worktree & Move Changes", "新建工作树并移动未提交改动"),
                    message: L(
                        "Create a linked work tree for \(form.repoName) and move \(countPhraseEn) (including untracked files) from “\(project.name)” into it.",
                        "为 \(form.repoName) 创建新的工作树，并将「\(project.name)」中的 \(changeCount) 处未提交改动（含未跟踪文件）移动过去。"
                    ),
                    confirmTitle: L("Create & Move", "创建并移动")
                )
                (request.items, request.hiddenCount) = DialogRequest.files(changesToMove, limit: 5)
            } else {
                request = DialogRequest(
                    style: .info,
                    symbol: "square.on.square",
                    title: L("New Worktree", "新建工作树"),
                    message: L("Create a linked work tree for \(form.repoName).", "为 \(form.repoName) 创建一个新的工作树。"),
                    confirmTitle: L("Create", "创建")
                )
            }
            request.worktreeForm = form
            request.onConfirm = { [weak self] in
                self?.createWorktree(
                    from: form,
                    sourceProject: project,
                    mainProject: mainProject,
                    moveUncommittedChanges: moveUncommittedChanges
                )
            }
            self.ask(request)
        }
    }

    /// Pre-selects the clicked linked work tree's branch as `baseRef` when creating a new work tree from it,
    /// falling back to `""` (`HEAD`) for the main repository or when the branch matches the main repo's HEAD.
    static func resolvedNewWorktreeInitialBaseRef(
        sourceWorktreeBranch: String?,
        mainHeadBranch: String?,
        baseRefChoices: [String],
        isLinkedWorktree: Bool
    ) -> String {
        guard isLinkedWorktree,
              let trimmed = sourceWorktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != mainHeadBranch,
              baseRefChoices.contains(trimmed) else {
            return ""
        }
        return trimmed
    }

    /// Lets the user pick a parent folder for a new work tree inside the New Worktree dialog.
    func chooseWorktreeParentFolder(for form: WorktreeDialogForm) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = form.baseDirectory
        panel.prompt = L("Choose", "选择")
        panel.message = L("Choose the folder where the new work tree will be created.", "选择用于存放新工作树的父目录。")
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let url = panel.url {
                form.chooseParentFolder(url)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func createWorktree(
        from form: WorktreeDialogForm,
        sourceProject: Project,
        mainProject: Project?,
        moveUncommittedChanges: Bool
    ) {
        if moveUncommittedChanges {
            guard viewer.saveEdits() else { return }
        }
        let repoURL = form.repoURL
        let destination = form.resolvedURL
        let branch: String
        let createBranch: Bool
        let baseRef: String?

        switch form.mode {
        case .newBranch:
            branch = form.newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
            createBranch = true
            baseRef = form.baseRef.isEmpty ? nil : form.baseRef
        case .existingBranch:
            guard let option = form.selectedExistingOption else { return }
            if option.isRemote {
                branch = option.localName
                createBranch = true
                baseRef = option.refName
            } else {
                branch = option.refName
                createBranch = false
                baseRef = nil
            }
        }

        let companionMain = (moveUncommittedChanges && mainProject?.id != sourceProject.id) ? mainProject : nil
        if moveUncommittedChanges {
            if let running = sourceProject.activity {
                showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                return
            }
            if let running = companionMain?.activity {
                showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                return
            }
        }

        let perform: @MainActor () async -> Void = { [weak self, weak companionMain] in
            defer {
                if let companionMain {
                    companionMain.activity = nil
                }
            }
            guard let self else { return }
            let parentDir = destination.deletingLastPathComponent()
            if FolderAccess.shared.isNeeded, !FolderAccess.shared.covers(parentDir.path) {
                let granted = await self.requestWorktreeFolderAccess(parentDir)
                guard granted else {
                    self.showToast(L("Folder access is needed to create the work tree there",
                                     "需要授权访问该文件夹才能在那里创建工作树"))
                    return
                }
            }

            if !moveUncommittedChanges {
                do {
                    try await Git.addWorktree(
                        in: repoURL,
                        at: destination,
                        branch: branch,
                        createBranch: createBranch,
                        baseRef: baseRef
                    )
                    await self.registerCreatedWorktree(at: destination, under: mainProject)
                    self.showToast(L("Created work tree \(destination.lastPathComponent)",
                                     "已创建工作树 \(destination.lastPathComponent)"))
                } catch {
                    self.showFailure(L("Could not create work tree", "无法创建工作树"), error)
                }
                return
            }

            do {
                let outcome = try await Worktree.createMovingUncommittedChanges(
                    from: sourceProject.url,
                    in: repoURL,
                    at: destination,
                    branch: branch,
                    createBranch: createBranch,
                    baseRef: baseRef
                )
                sourceProject.invalidateFiles()
                sourceProject.refresh()
                let created = await self.registerCreatedWorktree(at: destination, under: mainProject)
                if let created {
                    created.invalidateFiles()
                    created.refresh()
                }
                let folderName = destination.lastPathComponent
                switch outcome {
                case .moved(let preservedIndex):
                    if preservedIndex {
                        self.showToast(L("Created work tree \(folderName) and moved uncommitted changes",
                                         "已创建工作树 \(folderName) 并移动所有未提交改动"))
                    } else {
                        self.showToast(L("Created work tree \(folderName) and moved changes (staging state not preserved)",
                                         "已创建工作树 \(folderName) 并移动未提交改动（暂存区状态未保留）"))
                    }
                case .movedWithConflicts(let stash, _):
                    let note = L("The temporary stash \(stash.name) (“\(stash.title)”) was kept in the stash list until you drop it.",
                                 "临时 Stash \(stash.name)（「\(stash.title)」）已保留在 Stash 列表中，不会丢失。")
                    if let created {
                        self.handleConflictsDetected(
                            in: created,
                            title: L("Moved changes clashed with the new work tree", "移动改动到新工作树时出现冲突"),
                            note: note
                        )
                    } else {
                        self.showToast(L("Created work tree \(folderName) with conflicts · stash \(stash.name) kept",
                                         "已创建工作树 \(folderName)，但应用改动时有冲突 · Stash \(stash.name) 已保留"))
                    }
                case .createdButApplyFailed(let stash, let errorMessage):
                    self.showFailure(
                        L("Work tree created, but changes could not be applied",
                          "已创建工作树，但无法自动应用未提交改动"),
                        WorkingTree.Failure(message: errorMessage),
                        note: L("Your changes are safely kept in stash \(stash.name) (“\(stash.title)”).",
                                "你的改动已安全保留在 Stash 列表 \(stash.name)（「\(stash.title)」）中，可手动应用。")
                    )
                }
            } catch {
                sourceProject.invalidateFiles()
                sourceProject.refresh()
                self.showFailure(L("Could not create work tree and move changes", "无法创建工作树并移动未提交改动"), error)
            }
        }

        let activityTitle = moveUncommittedChanges
            ? L("Creating work tree and moving changes…", "正在创建工作树并移动未提交改动…")
            : L("Creating work tree…", "正在创建工作树…")
        let activityTarget = moveUncommittedChanges ? sourceProject : mainProject
        if let activityTarget {
            if let companionMain {
                companionMain.activity = activityTitle
                companionMain.activityCancellable = false
            }
            runActivity(activityTitle, in: activityTarget, perform)
        } else {
            Task { @MainActor in await perform() }
        }
    }

    /// Expands the parent repository, refreshes its work tree list, and optionally selects the newly created work tree.
    @discardableResult
    func registerCreatedWorktree(
        at destination: URL,
        under mainProject: Project?,
        selectInMainWindow: Bool = true,
        reconcileAgentPane: Bool = true
    ) async -> Project? {
        let targetKey = Self.canonicalPath(destination)
        if let mainProject, projects.contains(where: { $0.id == mainProject.id }) {
            collapsedProjects.remove(mainProject.url.path)
            syncWorktrees(of: mainProject, force: true)
            afterBranchesChanged(mainProject)

            // Wait briefly for `syncWorktrees`'s async task to install the derived work tree entry.
            for _ in 0..<50 {
                if let created = projects.first(where: { Self.canonicalPath($0.url) == targetKey }) {
                    if selectInMainWindow {
                        select(created, reconcileAgentPane: reconcileAgentPane)
                    }
                    return created
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        // Fallback when the main repository isn't listed (e.g. a standalone linked work tree) or hasn't loaded yet.
        if let existing = projects.first(where: { Self.canonicalPath($0.url) == targetKey }) {
            if selectInMainWindow {
                select(existing, reconcileAgentPane: reconcileAgentPane)
            }
            return existing
        }
        if FileManager.default.fileExists(atPath: destination.path),
           (!FolderAccess.shared.isNeeded || FolderAccess.shared.covers(destination.path)) {
            let resolvedMain: Project? = await {
                if let mainProject, projects.contains(where: { $0.id == mainProject.id }) {
                    return mainProject
                }
                guard let mainRoot = await Git.mainWorktreeRoot(for: destination) else { return nil }
                let mainKey = Self.canonicalPath(mainRoot)
                return projects.first { Self.canonicalPath($0.url) == mainKey }
            }()
            let created = Project(url: destination)
            if let resolvedMain, resolvedMain.id != created.id {
                created.worktreeOf = resolvedMain.id
                created.isDerived = true
                collapsedProjects.remove(resolvedMain.url.path)
            }
            install(created)
            created.refresh()
            updateDormancy()
            persistProjects()
            syncAgentWorkspaceContext()
            if selectInMainWindow {
                select(created, reconcileAgentPane: reconcileAgentPane)
            }
            return created
        }
        addProjects([destination])
        return projects.first(where: { Self.canonicalPath($0.url) == targetKey })
    }

    /// Inspects a linked work tree and guides the user through merging its committed history back into
    /// its original (base) branch, showing the target branch and the commits to be merged.
    /// If the work tree has no remaining uncommitted changes after the merge, prompts to delete the work tree and branch.
    func mergeWorktreeIntoBaseBranch(_ project: Project) {
        guard project.worktreeOf != nil, !project.needsAccess, !gitMissing else { return }
        if let operation = project.status.operation {
            showToast(L("Finish or abort the \(operation.command) in this work tree first",
                        "请先完成或中止当前工作树中正在进行的 \(operation.command)"))
            return
        }
        if let running = project.activity {
            showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
            return
        }
        let parentProject = project.worktreeOf.flatMap { self.project($0) }
        if let parentProject {
            if parentProject.needsAccess {
                showToast(L("Grant folder access to “\(parentProject.name)” first",
                            "请先为「\(parentProject.name)」授权文件夹访问权限"))
                return
            }
            if let running = parentProject.activity {
                showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                return
            }
        }
        guard viewer.saveEdits() else { return }
        guard WorktreeMergeInspectionGate.activeProjectIDs.insert(project.id).inserted else { return }

        Task { @MainActor [weak self] in
            defer { WorktreeMergeInspectionGate.activeProjectIDs.remove(project.id) }
            guard let self else { return }
            guard let parentURL = await self.resolveParentWorktreeURL(for: project, parentProject: parentProject) else {
                self.showToast(L("Could not locate the main repository for this work tree",
                                 "无法找到该工作树对应的主仓库"))
                return
            }

            let inspection: WorktreeMergeInspection
            do {
                inspection = try await Worktree.inspectMerge(worktreeURL: project.url, repoRoot: parentURL)
            } catch {
                self.showFailure(
                    L("Could not inspect work tree “\(project.name)” before merging",
                      "合并前无法检查工作树“\(project.name)”的状态"),
                    error
                )
                return
            }

            if let sourceOp = inspection.sourceOperation {
                self.showToast(L("Finish or abort the \(sourceOp.command) in this work tree first",
                                 "请先完成或中止当前工作树中正在进行的 \(sourceOp.command)"))
                return
            }
            guard let sourceBranch = inspection.sourceBranch else {
                self.showToast(L("No branch is checked out in this work tree (detached HEAD)",
                                 "当前工作树不在任何分支上（游离 HEAD），无法合并"))
                return
            }
            guard let targetBranch = inspection.targetBranch else {
                self.showToast(L("Could not find an original branch to merge into",
                                 "找不到可合并的目标原分支"))
                return
            }
            if let operation = inspection.targetOperation {
                self.showToast(L("Finish or abort the \(operation.command) in “\(targetBranch)” first",
                                 "请先完成或中止「\(targetBranch)」中正在进行的 \(operation.command)"))
                return
            }

            let targetProject = self.projectForWorktreeURL(inspection.targetWorktreeURL)
            if let targetProject {
                if targetProject.needsAccess {
                    self.showToast(L("Grant folder access to “\(targetProject.name)” first",
                                     "请先为「\(targetProject.name)」授权文件夹访问权限"))
                    return
                }
                if let running = targetProject.activity {
                    self.showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                    return
                }
            }

            let context = WorktreeMergeContext(
                project: project,
                parentURL: parentURL,
                parentProject: parentProject,
                sourceBranch: sourceBranch,
                targetBranch: targetBranch
            )

            // Nothing new to merge: if the work tree is completely clean, offer to clean up right away.
            if inspection.commitsToMerge == 0 {
                if !inspection.hasUncommittedChanges {
                    self.promptDeleteWorktreeAfterMerge(
                        context,
                        outcome: .upToDate,
                        headMove: nil,
                        targetProject: targetProject
                    )
                } else {
                    self.showToast(self.upToDateDirtyToastMessage(
                        sourceBranch: sourceBranch,
                        targetBranch: targetBranch,
                        remainingChanges: inspection.uncommittedChangeCount
                    ))
                }
                return
            }

            self.presentMergeWorktreeConfirmation(context, inspection: inspection)
        }
    }

    private func presentMergeWorktreeConfirmation(
        _ context: WorktreeMergeContext,
        inspection: WorktreeMergeInspection,
        isUserSelectedTarget: Bool = false,
        replacingExistingDialog: Bool = false
    ) {
        let count = inspection.commitsToMerge
        let commitPhraseEn = count == 1 ? "1 commit" : "\(count) commits"
        let hasCommitPreview = !inspection.commits.isEmpty
        let listSuffixEn = hasCommitPreview ? " The following commits will be merged:" : ""
        let listSuffixZh = hasCommitPreview ? "以下提交将被合并：" : ""

        let message: String
        if count == 0 {
            message = L(
                "\"\(context.targetBranch)\" already includes all commits from \"\(context.sourceBranch)\".",
                "分支「\(context.targetBranch)」已包含「\(context.sourceBranch)」的全部提交。"
            )
        } else if isUserSelectedTarget {
            message = L(
                "Merge \(commitPhraseEn) from \"\(context.sourceBranch)\" into selected branch \"\(context.targetBranch)\".\(listSuffixEn)",
                "将分支「\(context.sourceBranch)」上的 \(count) 个提交合并到所选目标分支「\(context.targetBranch)」。\(listSuffixZh)"
            )
        } else {
            switch inspection.targetSource {
            case .recorded:
                message = L(
                    "Merge \(commitPhraseEn) from \"\(context.sourceBranch)\" into original branch \"\(context.targetBranch)\".\(listSuffixEn)",
                    "将分支「\(context.sourceBranch)」上的 \(count) 个提交合并到原分支「\(context.targetBranch)」。\(listSuffixZh)"
                )
            case .inferredFromHistory:
                message = L(
                    "Merge \(commitPhraseEn) from \"\(context.sourceBranch)\" into closest branch \"\(context.targetBranch)\" (inferred from commit history).\(listSuffixEn)",
                    "将分支「\(context.sourceBranch)」上的 \(count) 个提交合并到由提交历史推测的最近分支「\(context.targetBranch)」。\(listSuffixZh)"
                )
            case .mainWorktree:
                message = L(
                    "Merge \(commitPhraseEn) from \"\(context.sourceBranch)\" into branch \"\(context.targetBranch)\" (currently checked out in the main repository).\(listSuffixEn)",
                    "将分支「\(context.sourceBranch)」上的 \(count) 个提交合并到主仓库当前分支「\(context.targetBranch)」。\(listSuffixZh)"
                )
            case .defaultBranch:
                message = L(
                    "Merge \(commitPhraseEn) from \"\(context.sourceBranch)\" into default branch \"\(context.targetBranch)\".\(listSuffixEn)",
                    "将分支「\(context.sourceBranch)」上的 \(count) 个提交合并到默认分支「\(context.targetBranch)」。\(listSuffixZh)"
                )
            case .fallback, .none:
                message = L(
                    "Merge \(commitPhraseEn) from \"\(context.sourceBranch)\" into branch \"\(context.targetBranch)\".\(listSuffixEn)",
                    "将分支「\(context.sourceBranch)」上的 \(count) 个提交合并到分支「\(context.targetBranch)」。\(listSuffixZh)"
                )
            }
        }

        var request = DialogRequest(
            style: .info,
            symbol: "arrow.triangle.merge",
            title: L("Merge “\(context.sourceBranch)” into “\(context.targetBranch)”?",
                     "将「\(context.sourceBranch)」合并到「\(context.targetBranch)」？"),
            message: message,
            confirmTitle: count == 0 ? L("Continue", "继续") : L("Merge", "合并")
        )

        var warnings: [String] = []
        if !isUserSelectedTarget, inspection.targetSource != .recorded {
            let canPickOther = inspection.availableTargetBranches.count > 1
            warnings.append(L(
                canPickOther
                    ? "No original branch was recorded for this work tree. DiffCode selected \"\(context.targetBranch)\" — please verify or change the target branch below before merging."
                    : "No original branch was recorded for this work tree. DiffCode selected \"\(context.targetBranch)\" — please double-check the merge target.",
                canPickOther
                    ? "该工作树未记录原分支，当前自动选择了「\(context.targetBranch)」。合并前请在下方核对或切换目标分支。"
                    : "该工作树未记录原分支，当前自动选择了「\(context.targetBranch)」，请确认合并目标无误。"
            ))
        }
        if inspection.hasUncommittedChanges {
            let dirtyCount = inspection.uncommittedChangeCount
            warnings.append(L(
                dirtyCount == 1
                    ? "This work tree still has 1 uncommitted change. Only committed changes listed below will be merged; the uncommitted change will remain in this work tree."
                    : "This work tree still has \(dirtyCount) uncommitted changes. Only committed changes listed below will be merged; uncommitted changes will remain in this work tree.",
                "当前工作树仍有 \(dirtyCount) 项未提交改动。本次只会合并下方列出的已提交内容，未提交改动会保留在当前工作树中。"
            ))
        }
        request.warnings = warnings

        if inspection.availableTargetBranches.count > 1 {
            request.branchSelector = DialogRequest.BranchSelector(
                label: L("Target branch", "目标分支"),
                selected: context.targetBranch,
                choices: inspection.availableTargetBranches
            ) { [weak self] newTarget in
                self?.switchMergeWorktreeTargetBranch(context, to: newTarget)
            }
        }

        let previewLimit = 6
        if !inspection.commits.isEmpty {
            request.items = inspection.commits.prefix(previewLimit).map { commit in
                DialogRequest.Item(
                    title: commit.subject,
                    detail: commit.shortHash,
                    symbol: "smallcircle.filled.circle"
                )
            }
            request.hiddenCount = max(0, count - request.items.count)
        }

        request.onConfirm = { [weak self] in
            self?.performMergeWorktreeIntoBaseBranch(
                context,
                preferredActivityTargetURL: inspection.targetWorktreeURL,
                autostash: false
            )
        }
        ask(request, replacingCurrent: replacingExistingDialog)
    }

    private func switchMergeWorktreeTargetBranch(_ context: WorktreeMergeContext, to newTarget: String) {
        guard newTarget != context.targetBranch else { return }
        WorktreeMergeInspectionGate.targetSwitchGeneration &+= 1
        let generation = WorktreeMergeInspectionGate.targetSwitchGeneration

        Task { @MainActor [weak self] in
            guard let self else { return }
            let inspection: WorktreeMergeInspection
            do {
                inspection = try await Worktree.inspectMerge(
                    worktreeURL: context.project.url,
                    repoRoot: context.parentURL,
                    explicitTargetBranch: newTarget
                )
            } catch {
                guard WorktreeMergeInspectionGate.targetSwitchGeneration == generation else { return }
                self.showFailure(
                    L("Could not inspect merge target “\(newTarget)”",
                      "无法检查目标分支「\(newTarget)」的合并状态"),
                    error
                )
                return
            }
            guard WorktreeMergeInspectionGate.targetSwitchGeneration == generation,
                  self.popup == .dialog else { return }

            if let operation = inspection.targetOperation {
                self.showToast(L("Finish or abort the \(operation.command) in “\(newTarget)” first",
                                 "请先完成或中止「\(newTarget)」中正在进行的 \(operation.command)"))
                return
            }

            let targetProject = self.projectForWorktreeURL(inspection.targetWorktreeURL)
            if let targetProject {
                if targetProject.needsAccess {
                    self.showToast(L("Grant folder access to “\(targetProject.name)” first",
                                     "请先为「\(targetProject.name)」授权文件夹访问权限"))
                    return
                }
                if let running = targetProject.activity {
                    self.showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
                    return
                }
            }

            let updatedContext = WorktreeMergeContext(
                project: context.project,
                parentURL: context.parentURL,
                parentProject: context.parentProject,
                sourceBranch: inspection.sourceBranch ?? context.sourceBranch,
                targetBranch: inspection.targetBranch ?? newTarget
            )
            self.presentMergeWorktreeConfirmation(
                updatedContext,
                inspection: inspection,
                isUserSelectedTarget: true,
                replacingExistingDialog: true
            )
        }
    }

    private func performMergeWorktreeIntoBaseBranch(
        _ context: WorktreeMergeContext,
        preferredActivityTargetURL: URL? = nil,
        autostash: Bool
    ) {
        // Prefer the observed target work tree (e.g. a sibling work tree) for spinner/activity locking;
        // the underlying merge still re-resolves the live target work tree right before running Git.
        let activityOwner = projectForWorktreeURL(preferredActivityTargetURL) ?? context.parentProject ?? context.project
        runActivity(
            L("Merging \(context.sourceBranch) into \(context.targetBranch)…",
              "正在将「\(context.sourceBranch)」合并到「\(context.targetBranch)」…"),
            in: activityOwner
        ) { [weak self] in
            do {
                let result = try await Worktree.mergeIntoBaseBranch(
                    worktreeURL: context.project.url,
                    repoRoot: context.parentURL,
                    sourceBranch: context.sourceBranch,
                    targetBranch: context.targetBranch,
                    autostash: autostash
                )
                guard let self else { return }
                let liveTargetProject = self.projectForWorktreeURL(result.targetWorktreeURL)
                self.refreshProjectsAfterWorktreeMerge(
                    worktreeProject: context.project,
                    targetProject: liveTargetProject,
                    parentProject: context.parentProject
                )

                if result.isWorktreeClean {
                    self.promptDeleteWorktreeAfterMerge(
                        context,
                        outcome: result.outcome,
                        headMove: result.headMove,
                        targetProject: liveTargetProject
                    )
                } else {
                    self.announceWorktreeMergeWithRemainingChanges(
                        result,
                        targetProject: liveTargetProject
                    )
                }
            } catch {
                guard let self else { return }
                let failedTargetURL: URL?
                if case Worktree.MergeError.checkedOutMergeFailed(let targetDir, _) = error {
                    failedTargetURL = targetDir
                } else {
                    failedTargetURL = nil
                }
                let liveTargetProject = self.projectForWorktreeURL(failedTargetURL)
                self.refreshProjectsAfterWorktreeMerge(
                    worktreeProject: context.project,
                    targetProject: liveTargetProject,
                    parentProject: context.parentProject
                )
                await self.reportWorktreeMergeFailure(
                    error,
                    context: context,
                    autostash: autostash
                )
            }
        }
    }

    private func refreshProjectsAfterWorktreeMerge(
        worktreeProject: Project,
        targetProject: Project?,
        parentProject: Project?
    ) {
        var refreshed = Set<UUID>()
        for candidate in [targetProject, parentProject, worktreeProject] {
            guard let candidate,
                  refreshed.insert(candidate.id).inserted,
                  projects.contains(where: { $0.id == candidate.id }) else { continue }
            afterBranchesChanged(candidate)
        }
    }

    private func upToDateDirtyToastMessage(
        sourceBranch: String,
        targetBranch: String,
        remainingChanges: Int
    ) -> String {
        L(
            remainingChanges == 1
                ? "“\(targetBranch)” already has all commits from “\(sourceBranch)” (1 uncommitted change remains in work tree)"
                : "“\(targetBranch)” already has all commits from “\(sourceBranch)” (\(remainingChanges) uncommitted changes remain in work tree)",
            "「\(targetBranch)」已包含「\(sourceBranch)」的全部提交（工作树仍有 \(remainingChanges) 项未提交改动，已保留）"
        )
    }

    private func announceWorktreeMergeWithRemainingChanges(
        _ result: WorktreeMergeResult,
        targetProject: Project?
    ) {
        let summary: String
        if let count = result.remainingUncommittedChanges {
            switch result.outcome {
            case .upToDate:
                summary = upToDateDirtyToastMessage(
                    sourceBranch: result.sourceBranch,
                    targetBranch: result.targetBranch,
                    remainingChanges: count
                )
            case .fastForward:
                summary = L(
                    count == 1
                        ? "Merged “\(result.sourceBranch)” into “\(result.targetBranch)” · fast-forward (1 uncommitted change remains)"
                        : "Merged “\(result.sourceBranch)” into “\(result.targetBranch)” · fast-forward (\(count) uncommitted changes remain)",
                    "已将「\(result.sourceBranch)」合并到「\(result.targetBranch)」· 快进（工作树仍有 \(count) 项未提交改动，已保留）"
                )
            case .merged:
                summary = L(
                    count == 1
                        ? "Merged “\(result.sourceBranch)” into “\(result.targetBranch)” (1 uncommitted change remains)"
                        : "Merged “\(result.sourceBranch)” into “\(result.targetBranch)” (\(count) uncommitted changes remain)",
                    "已将「\(result.sourceBranch)」合并到「\(result.targetBranch)」（工作树仍有 \(count) 项未提交改动，已保留）"
                )
            }
        } else {
            // Post-merge status check could not be completed: report merge success without prompting deletion.
            switch result.outcome {
            case .upToDate:
                summary = L(
                    "“\(result.targetBranch)” already has all commits from “\(result.sourceBranch)”",
                    "「\(result.targetBranch)」已包含「\(result.sourceBranch)」的全部提交"
                )
            case .fastForward:
                summary = L(
                    "Merged “\(result.sourceBranch)” into “\(result.targetBranch)” · fast-forward",
                    "已将「\(result.sourceBranch)」合并到「\(result.targetBranch)」· 快进"
                )
            case .merged:
                summary = L(
                    "Merged “\(result.sourceBranch)” into “\(result.targetBranch)”",
                    "已将「\(result.sourceBranch)」合并到「\(result.targetBranch)」"
                )
            }
        }
        if let move = result.headMove, move.before != move.after, let targetProject {
            showToast(summary, action: ToastAction(title: L("Undo", "撤销")) { [weak self] in
                self?.undo(move, in: targetProject)
            })
        } else {
            showToast(summary)
        }
    }

    private func promptDeleteWorktreeAfterMerge(
        _ context: WorktreeMergeContext,
        outcome: Git.MergeOutcome,
        headMove: HeadMove?,
        targetProject: Project?
    ) {
        let title: String
        let message: String
        switch outcome {
        case .upToDate:
            title = L("Already merged into “\(context.targetBranch)”", "已全部合并到「\(context.targetBranch)」")
            message = L(
                "\"\(context.targetBranch)\" already includes all commits from \"\(context.sourceBranch)\", and this work tree has no remaining changes. Delete the work tree and branch now?\n\n\(context.project.url.path)",
                "「\(context.targetBranch)」已包含分支「\(context.sourceBranch)」的全部提交，且当前工作区内没有任何改动。是否现在删除该工作树和分支？\n\n\(context.project.url.path)"
            )
        case .fastForward:
            title = L("Merged into “\(context.targetBranch)”", "已合并到「\(context.targetBranch)」")
            message = L(
                "Committed changes from \"\(context.sourceBranch)\" were fast-forward merged into \"\(context.targetBranch)\", and this work tree has no remaining changes. Delete the work tree and branch now?\n\n\(context.project.url.path)",
                "分支「\(context.sourceBranch)」的提交已快进合并到「\(context.targetBranch)」，且当前工作区内没有任何改动。是否现在删除该工作树和分支？\n\n\(context.project.url.path)"
            )
        case .merged:
            title = L("Merged into “\(context.targetBranch)”", "已合并到「\(context.targetBranch)」")
            message = L(
                "Committed changes from \"\(context.sourceBranch)\" have been merged into \"\(context.targetBranch)\", and this work tree has no remaining changes. Delete the work tree and branch now?\n\n\(context.project.url.path)",
                "分支「\(context.sourceBranch)」的提交已合并到「\(context.targetBranch)」，且当前工作区内没有任何改动。是否现在删除该工作树和分支？\n\n\(context.project.url.path)"
            )
        }

        var request = DialogRequest(
            style: .info,
            symbol: "checkmark.circle",
            title: title,
            message: message,
            confirmTitle: L("Delete", "删除"),
            cancelTitle: L("Keep", "保留")
        )
        request.option = .init(
            title: L("Also delete branch \"\(context.sourceBranch)\"", "同时删除分支「\(context.sourceBranch)」"),
            isOn: true,
            required: false
        )
        request.onAnswer = { [weak self] answer in
            let branchToDelete = answer.option ? context.sourceBranch : nil
            self?.handlePostMergeDeleteWorktree(context, deleteBranch: branchToDelete)
        }
        request.onCancel = { [weak self] in
            guard let self, outcome != .upToDate else { return }
            let toastText = outcome == .fastForward
                ? L("Merged “\(context.sourceBranch)” into “\(context.targetBranch)” · fast-forward",
                    "已将「\(context.sourceBranch)」合并到「\(context.targetBranch)」· 快进")
                : L("Merged “\(context.sourceBranch)” into “\(context.targetBranch)”",
                    "已将「\(context.sourceBranch)」合并到「\(context.targetBranch)」")
            if let move = headMove, move.before != move.after, let targetProject {
                self.showToast(toastText, action: ToastAction(title: L("Undo", "撤销")) { [weak self] in
                    self?.undo(move, in: targetProject)
                })
            } else {
                self.showToast(toastText)
            }
        }
        ask(request)
    }

    private func handlePostMergeDeleteWorktree(
        _ context: WorktreeMergeContext,
        deleteBranch: String?
    ) {
        guard context.project.worktreeOf != nil,
              Self.canonicalPath(context.parentURL) != Self.canonicalPath(context.project.url) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let inspection = await Worktree.inspectRemoval(
                worktreeURL: context.project.url,
                repoRoot: context.parentURL,
                branchName: deleteBranch ?? context.sourceBranch
            )

            let mergedIntoTarget: Bool
            if let branch = deleteBranch {
                mergedIntoTarget = await Worktree.isBranchMerged(branch, into: context.targetBranch, in: context.parentURL)
            } else {
                mergedIntoTarget = false
            }

            // `git branch -d` checks reachability from the main repo's HEAD. When we merged into a base branch
            // that is not currently checked out in the main repo, `mergedIntoTarget` already proves safety.
            let mainBranch = await Worktree.currentBranch(in: context.parentURL)
            let forceBranchForMergedTarget = (deleteBranch != nil && mergedIntoTarget && context.targetBranch != mainBranch)

            // Guard against new uncommitted changes appearing while the prompt was on screen.
            if inspection.hasUncommittedChanges {
                let changes = (try? await Git.status(in: context.project.url, gitDirectory: context.project.gitDirectory))?.changes
                    ?? context.project.changes
                self.presentForceDeleteWorktreeConfirmation(
                    context.project,
                    parentURL: context.parentURL,
                    parentProject: context.parentProject,
                    inspection: inspection,
                    deleteBranch: deleteBranch,
                    changes: changes,
                    forceBranchOverride: forceBranchForMergedTarget
                )
                return
            }

            if deleteBranch != nil, inspection.hasUnmergedCommits, !mergedIntoTarget {
                self.presentForceDeleteWorktreeConfirmation(
                    context.project,
                    parentURL: context.parentURL,
                    parentProject: context.parentProject,
                    inspection: inspection,
                    deleteBranch: deleteBranch,
                    changes: []
                )
                return
            }

            self.performDeleteWorktree(
                context.project,
                parentURL: context.parentURL,
                parentProject: context.parentProject,
                forceWorktree: false,
                deleteBranch: deleteBranch,
                forceBranch: forceBranchForMergedTarget
            )
        }
    }

    private func reportWorktreeMergeFailure(
        _ error: Error,
        context: WorktreeMergeContext,
        autostash: Bool
    ) async {
        // Handle structured pre-merge / worktree-less errors first so an unrelated in-progress operation
        // in the target directory is never mistaken for a conflict caused by this merge.
        if let mergeError = error as? Worktree.MergeError {
            switch mergeError {
            case .targetNotCheckedOutWithConflicts(let targetBranch, _):
                showFailure(
                    L("Merge into “\(targetBranch)” stopped at conflicts", "合并到「\(targetBranch)」时遇到冲突"),
                    mergeError
                )
                return
            case .targetOperationInProgress(let targetBranch, _):
                showFailure(
                    L("“\(targetBranch)” has an operation in progress", "「\(targetBranch)」有正在进行的操作"),
                    mergeError
                )
                return
            case .sourceOperationInProgress, .detachedHead, .noTargetBranch, .sameBranch,
                 .targetBranchChanged, .mergeTreeUnsupported:
                showFailure(
                    L("Could not merge “\(context.sourceBranch)” into “\(context.targetBranch)”",
                      "无法将「\(context.sourceBranch)」合并到「\(context.targetBranch)」"),
                    mergeError
                )
                return
            case .checkedOutMergeFailed(let targetDir, let underlying):
                await reportCheckedOutWorktreeMergeFailure(
                    underlying,
                    targetDir: targetDir,
                    context: context,
                    autostash: autostash
                )
                return
            }
        }

        showFailure(
            L("Could not merge “\(context.sourceBranch)” into “\(context.targetBranch)”",
              "无法将「\(context.sourceBranch)」合并到「\(context.targetBranch)」"),
            error
        )
    }

    private func reportCheckedOutWorktreeMergeFailure(
        _ error: Error,
        targetDir: URL,
        context: WorktreeMergeContext,
        autostash: Bool
    ) async {
        let message = (error as? Git.Failure)?.message ?? ""
        let targetProject = projectForWorktreeURL(targetDir)
        let ongoingOperation = Git.resolveLocalGitDirectories(in: targetDir).flatMap { Git.operation(in: $0.gitDir) }
        let clashes = (try? await Git.runString(["diff", "--name-only", "--diff-filter=U"], in: targetDir))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if ongoingOperation != nil, !clashes.isEmpty {
            let title = L("The merge into “\(context.targetBranch)” stopped at conflicts",
                          "合并到「\(context.targetBranch)」在冲突处停下了")
            let note = L("Then commit to finish the merge, or Abort above the list to go back.",
                         "然后提交即可完成合并；或点列表上方的“中止”回到开始之前。")
            if let targetProject {
                select(targetProject)
                handleConflictsDetected(in: targetProject, title: title, note: note)
            } else {
                showFailure(title, error, note: note)
            }
            return
        }

        // `git merge --autostash` can finish the merge cleanly (clearing MERGE_HEAD) and then hit conflicts
        // while re-applying the stashed local changes.
        if autostash, ongoingOperation == nil, !clashes.isEmpty {
            let title = L(
                "Merged into “\(context.targetBranch)”, but restoring stashed changes hit conflicts",
                "已合并到「\(context.targetBranch)」，但恢复暂存的本地改动时出现冲突"
            )
            let note = L(
                "The merge commit succeeded. Resolve the conflicts in your local changes in “\(context.targetBranch)”.",
                "合并本身已完成，请在「\(context.targetBranch)」中解决恢复本地改动时产生的冲突。"
            )
            if let targetProject {
                select(targetProject)
                handleConflictsDetected(in: targetProject, title: title, note: note)
            } else {
                showFailure(title, error, note: note)
            }
            return
        }

        if !autostash, Git.refusedForLocalChanges(message) {
            var request = DialogRequest(
                style: .caution,
                symbol: "tray.and.arrow.down",
                title: L("Local changes in “\(context.targetBranch)” are in the way",
                         "「\(context.targetBranch)」中的本地改动挡住了合并"),
                message: L(
                    "Put them aside, merge \"\(context.sourceBranch)\" into \"\(context.targetBranch)\", then put them back? Where they clash, the files show up as conflicts to resolve.",
                    "先把「\(context.targetBranch)」中的本地改动暂存起来，执行合并后再恢复？有冲突的文件会显示为冲突，待你解决。"
                ),
                confirmTitle: L("Stash and Go On", "暂存后继续")
            )
            request.output = message
            request.onConfirm = { [weak self] in
                self?.performMergeWorktreeIntoBaseBranch(
                    context,
                    preferredActivityTargetURL: targetDir,
                    autostash: true
                )
            }
            ask(request)
            return
        }

        if Git.refusedForLocalChanges(message) {
            showFailure(
                L("Local changes in “\(context.targetBranch)” are in the way",
                  "「\(context.targetBranch)」中的本地改动挡住了合并"),
                error,
                note: L("Commit them, or put them aside with Git ▸ Stash Changes…, then try again.",
                        "请先提交它们，或用 Git ▸ Stash 改动… 暂存起来，再重试。")
            )
            return
        }

        showFailure(
            L("Could not merge “\(context.sourceBranch)” into “\(context.targetBranch)”",
              "无法将「\(context.sourceBranch)」合并到「\(context.targetBranch)」"),
            error
        )
    }

    private func resolveParentWorktreeURL(for project: Project, parentProject: Project?) async -> URL? {
        let resolved: URL?
        if let parentURL = parentProject?.url {
            resolved = parentURL
        } else {
            resolved = await Git.mainWorktreeRoot(for: project.url)
        }
        guard let parentURL = resolved, Self.canonicalPath(parentURL) != Self.canonicalPath(project.url) else {
            return nil
        }
        return parentURL
    }

    private func projectForWorktreeURL(_ url: URL?) -> Project? {
        guard let url else { return nil }
        let key = Self.canonicalPath(url)
        return projects.first { Self.canonicalPath($0.url) == key }
    }

    /// Asks for confirmation before removing a linked work tree from Git and deleting its folder from disk.
    /// Offers an optional checkbox to also delete its local branch, and shows a second destructive confirmation
    /// whenever uncommitted changes or unmerged commits on the branch to be deleted are detected.
    func confirmDeleteWorktree(_ project: Project) {
        // Never allow deleting a main repository via Delete Worktree.
        guard project.worktreeOf != nil, !project.needsAccess, !gitMissing else { return }
        let parentProject = project.worktreeOf.flatMap { self.project($0) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let parentURL = await self.resolveParentWorktreeURL(for: project, parentProject: parentProject) else {
                self.showToast(L("Cannot delete the main repository as a work tree", "不能将主仓库作为工作树删除"))
                return
            }

            let worktreeExists = FileManager.default.fileExists(atPath: project.url.path)
            async let worktreeBranchTask = Worktree.currentBranch(in: project.url)
            async let mainBranchTask = Worktree.currentBranch(in: parentURL)
            let liveWorktreeBranch = await worktreeBranchTask
            let worktreeBranch = worktreeExists ? liveWorktreeBranch : project.status.branch
            let mainBranch = await mainBranchTask

            // Only offer branch deletion for a local branch checked out in this work tree
            // that is not currently checked out in the main repository.
            let deletableBranch: String? = {
                guard let branch = worktreeBranch, !branch.isEmpty, branch != mainBranch else { return nil }
                return branch
            }()

            let message: String
            if deletableBranch != nil {
                message = L(
                    "This removes the work tree and deletes its folder from disk. You can also choose to delete its local branch below.\n\n\(project.url.path)",
                    "这将移除该工作树并从磁盘删除其目录。你也可以在下方选择是否同时删除对应本地分支。\n\n\(project.url.path)"
                )
            } else {
                message = L(
                    "This removes the work tree and deletes its folder from disk.\n\n\(project.url.path)",
                    "这将移除该工作树并从磁盘删除其目录。\n\n\(project.url.path)"
                )
            }

            var request = DialogRequest(
                style: .destructive,
                symbol: "trash",
                title: L("Delete work tree “\(project.name)”?", "删除工作树“\(project.name)”？"),
                message: message,
                confirmTitle: L("Delete Worktree", "删除工作树")
            )
            if let deletableBranch {
                request.option = .init(
                    title: L("Also delete branch \"\(deletableBranch)\"", "同时删除分支「\(deletableBranch)」"),
                    isOn: false,
                    required: false
                )
            }
            request.onAnswer = { [weak self] answer in
                let branchToDelete = answer.option ? deletableBranch : nil
                self?.handleDeleteWorktreeConfirmation(
                    project,
                    parentURL: parentURL,
                    parentProject: parentProject,
                    worktreeBranch: worktreeBranch,
                    deleteBranch: branchToDelete
                )
            }
            self.ask(request)
        }
    }

    /// Inspects the live work tree and branch state after the first confirmation and either removes immediately
    /// (when safe) or presents a second destructive confirmation detailing every detected risk.
    private func handleDeleteWorktreeConfirmation(
        _ project: Project,
        parentURL: URL,
        parentProject: Project?,
        worktreeBranch: String?,
        deleteBranch: String?
    ) {
        guard project.worktreeOf != nil, Self.canonicalPath(parentURL) != Self.canonicalPath(project.url) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let inspection = await Worktree.inspectRemoval(
                worktreeURL: project.url,
                repoRoot: parentURL,
                branchName: deleteBranch ?? worktreeBranch
            )
            if inspection.requiresForceConfirmation(deleteBranch: deleteBranch != nil) {
                let changes: [FileChange]
                if inspection.hasUncommittedChanges {
                    changes = (try? await Git.status(in: project.url, gitDirectory: project.gitDirectory))?.changes
                        ?? project.changes
                } else {
                    changes = []
                }
                self.presentForceDeleteWorktreeConfirmation(
                    project,
                    parentURL: parentURL,
                    parentProject: parentProject,
                    inspection: inspection,
                    deleteBranch: deleteBranch,
                    changes: changes
                )
            } else {
                self.performDeleteWorktree(
                    project,
                    parentURL: parentURL,
                    parentProject: parentProject,
                    forceWorktree: false,
                    deleteBranch: deleteBranch,
                    forceBranch: false
                )
            }
        }
    }

    private func presentForceDeleteWorktreeConfirmation(
        _ project: Project,
        parentURL: URL,
        parentProject: Project?,
        inspection: WorktreeRemovalInspection,
        deleteBranch: String?,
        changes: [FileChange],
        forceBranchOverride: Bool = false
    ) {
        let hasDirty = inspection.hasUncommittedChanges
        let hasUnmerged = deleteBranch != nil && inspection.hasUnmergedCommits

        var warnings: [String] = []
        if hasDirty {
            let count = inspection.uncommittedChangeCount
            warnings.append(L(
                count == 1
                    ? "This work tree still has 1 uncommitted change, which will be permanently lost after force deletion."
                    : "This work tree still has \(count) uncommitted changes, which will be permanently lost after force deletion.",
                "该 Worktree 仍有 \(count) 项未提交变更，强制删除后将永久丢失。"
            ))
        }
        if hasUnmerged, let branch = deleteBranch {
            let count = inspection.unmergedCommitCount
            warnings.append(L(
                count == 1
                    ? "Branch \"\(branch)\" contains 1 unmerged commit, which may be unrecoverable after force deletion."
                    : "Branch \"\(branch)\" contains \(count) unmerged commits, which may be unrecoverable after force deletion.",
                "分支「\(branch)」包含 \(count) 个未合并提交，强制删除后这些提交可能无法找回。"
            ))
        }

        let title: String
        if hasDirty && hasUnmerged {
            title = L("Confirm force deletion of “\(project.name)”?", "确认强制删除“\(project.name)”？")
        } else if hasDirty {
            title = L("“\(project.name)” has uncommitted changes", "“\(project.name)”包含未提交变更")
        } else if let branch = deleteBranch {
            title = L("Branch “\(branch)” has unmerged commits", "分支「\(branch)」包含未合并提交")
        } else {
            title = L("Confirm force deletion of “\(project.name)”?", "确认强制删除“\(project.name)”？")
        }

        let message: String
        if let branch = deleteBranch {
            message = L(
                "Force deleting work tree “\(project.name)” and branch \"\(branch)\" cannot be undone.\n\n\(project.url.path)",
                "强制删除工作树“\(project.name)”及分支「\(branch)」后无法撤销，请再次确认。\n\n\(project.url.path)"
            )
        } else {
            message = L(
                "Force deleting work tree “\(project.name)” will permanently discard local changes and remove its folder from disk.\n\n\(project.url.path)",
                "强制删除工作树“\(project.name)”将永久丢弃本地变更并从磁盘移除该目录，请再次确认。\n\n\(project.url.path)"
            )
        }

        var request = DialogRequest(
            style: .destructive,
            symbol: "exclamationmark.triangle",
            title: title,
            message: message,
            confirmTitle: L("Force Delete", "强制删除")
        )
        request.warnings = warnings
        if hasDirty && !changes.isEmpty {
            (request.items, request.hiddenCount) = DialogRequest.files(changes, limit: 5)
        }
        request.onConfirm = { [weak self] in
            self?.performDeleteWorktree(
                project,
                parentURL: parentURL,
                parentProject: parentProject,
                forceWorktree: hasDirty,
                deleteBranch: deleteBranch,
                forceBranch: hasUnmerged || forceBranchOverride
            )
        }
        ask(request)
    }

    private func performDeleteWorktree(
        _ project: Project,
        parentURL: URL,
        parentProject: Project?,
        forceWorktree: Bool,
        deleteBranch: String?,
        forceBranch: Bool
    ) {
        guard project.worktreeOf != nil, Self.canonicalPath(parentURL) != Self.canonicalPath(project.url) else { return }
        // Release the file watcher and capture canonical/raw paths BEFORE git removes the directory
        // so symlinked worktrees still match active threads, drafts, and persisted storage keys.
        let preResolvedWorktreeURL = project.url.standardizedFileURL.resolvingSymlinksInPath()
        let rawStandardizedPath = project.url.standardizedFileURL.path
        var matchKeys = Self.worktreeMatchKeys(for: project.url, preResolvedURL: preResolvedWorktreeURL)
        matchKeys.insert(rawStandardizedPath)
        project.stopWatching()

        let owner = parentProject ?? project
        runActivity(L("Deleting work tree…", "正在删除工作树…"), in: owner) { [weak self] in
            guard let self else { return }
            // Stop any running agent turns targeting this worktree BEFORE removing its directory from disk.
            await self.stopRunningAgentThreadsForWorktree(matchKeys: matchKeys)
            do {
                try await Worktree.remove(
                    worktreeURL: project.url,
                    repoRoot: parentURL,
                    forceWorktree: forceWorktree,
                    deleteBranch: deleteBranch,
                    forceBranch: forceBranch
                )
                let name = project.name
                self.finishRemovedWorktree(
                    project,
                    preResolvedURL: preResolvedWorktreeURL,
                    matchKeys: matchKeys,
                    parentProject: parentProject
                )
                if let branch = deleteBranch {
                    self.showToast(L("Deleted work tree \(name) and branch \(branch)",
                                     "已删除工作树 \(name) 及分支「\(branch)」"))
                } else {
                    self.showToast(L("Deleted work tree \(name)", "已删除工作树 \(name)"))
                }
            } catch let removalError as Worktree.RemovalError {
                switch removalError.stage {
                case .worktree:
                    project.startWatching()
                    project.refresh()
                    if !forceWorktree, let failure = removalError.underlying as? Git.Failure,
                       Git.worktreeRemoveNeedsForce(failure.message) {
                        self.offerForceDeleteWorktree(
                            project,
                            parentURL: parentURL,
                            parentProject: parentProject,
                            deleteBranch: deleteBranch,
                            forceBranch: forceBranch,
                            error: failure
                        )
                    } else {
                        self.showFailure(
                            L("Could not delete work tree “\(project.name)”", "无法删除工作树“\(project.name)”"),
                            removalError.underlying
                        )
                    }
                case .branch(let branch):
                    // The work tree itself was already removed; still remove it from the sidebar and refresh.
                    let name = project.name
                    self.finishRemovedWorktree(
                        project,
                        preResolvedURL: preResolvedWorktreeURL,
                        matchKeys: matchKeys,
                        parentProject: parentProject
                    )
                    if !forceBranch, let failure = removalError.underlying as? Git.Failure,
                       Git.isNotFullyMerged(failure.message) {
                        self.offerForceDeleteBranchAfterWorktreeRemoval(
                            worktreeName: name,
                            branch: branch,
                            parentURL: parentURL,
                            parentProject: parentProject,
                            error: failure
                        )
                    } else {
                        self.showFailure(
                            L("Deleted work tree “\(name)”, but could not delete branch \"\(branch)\"",
                              "已删除工作树“\(name)”，但无法删除分支「\(branch)」"),
                            removalError.underlying
                        )
                    }
                }
            } catch {
                project.startWatching()
                project.refresh()
                self.showFailure(L("Could not delete work tree “\(project.name)”", "无法删除工作树“\(project.name)”"), error)
            }
        }
    }

    private func finishRemovedWorktree(
        _ project: Project,
        preResolvedURL: URL,
        matchKeys: Set<String>,
        parentProject: Project?
    ) {
        cleanupAgentStateForDeletedWorktree(
            matchKeys: matchKeys,
            stopRunningThreads: true,
            reportURLs: [project.url, preResolvedURL]
        )
        remove(project, preResolvedPaths: [project.id: preResolvedURL])
        if let parentProject, projects.contains(where: { $0.id == parentProject.id }) {
            syncWorktrees(of: parentProject, force: true)
            afterBranchesChanged(parentProject)
        }
    }

    private func offerForceDeleteWorktree(
        _ project: Project,
        parentURL: URL,
        parentProject: Project?,
        deleteBranch: String?,
        forceBranch: Bool,
        error: Git.Failure
    ) {
        var request = DialogRequest(
            style: .destructive,
            symbol: "exclamationmark.triangle",
            title: L("“\(project.name)” has uncommitted changes", "“\(project.name)”包含未提交的改动"),
            message: L("Git refused to remove this work tree cleanly. Force delete to discard local changes and remove its folder from disk?\n\n\(project.url.path)",
                       "Git 拒绝直接移除此工作树。要强制删除以丢弃本地改动并移除磁盘目录吗？\n\n\(project.url.path)"),
            confirmTitle: L("Force Delete", "强制删除")
        )
        request.output = error.message
        request.onConfirm = { [weak self] in
            self?.performDeleteWorktree(
                project,
                parentURL: parentURL,
                parentProject: parentProject,
                forceWorktree: true,
                deleteBranch: deleteBranch,
                forceBranch: forceBranch
            )
        }
        ask(request)
    }

    private func offerForceDeleteBranchAfterWorktreeRemoval(
        worktreeName: String,
        branch: String,
        parentURL: URL,
        parentProject: Project?,
        error: Git.Failure
    ) {
        var request = DialogRequest(
            style: .destructive,
            symbol: "exclamationmark.triangle",
            title: L("Branch “\(branch)” is not fully merged", "分支「\(branch)」尚未完全合并"),
            message: L("Work tree “\(worktreeName)” was deleted, but Git refused to delete branch \"\(branch)\" because it is not fully merged. Force delete this branch anyway?",
                       "工作树“\(worktreeName)”已删除，但 Git 拒绝安全删除分支「\(branch)」，因为它尚未完全合并。要强制删除该分支吗？"),
            confirmTitle: L("Force Delete", "强制删除")
        )
        request.output = error.message
        request.onConfirm = { [weak self] in
            self?.forceDeleteBranchAfterWorktreeRemoval(branch, parentURL: parentURL, parentProject: parentProject)
        }
        ask(request)
    }

    private func forceDeleteBranchAfterWorktreeRemoval(
        _ branch: String,
        parentURL: URL,
        parentProject: Project?
    ) {
        let perform: @MainActor () async -> Void = { [weak self] in
            do {
                try await Git.deleteBranch(branch, force: true, in: parentURL)
                guard let self else { return }
                if let parentProject, self.projects.contains(where: { $0.id == parentProject.id }) {
                    self.afterBranchesChanged(parentProject)
                }
                self.showToast(L("Deleted branch \(branch)", "已删除分支「\(branch)」"))
            } catch {
                guard let self else { return }
                if let parentProject, self.projects.contains(where: { $0.id == parentProject.id }) {
                    self.afterBranchesChanged(parentProject)
                }
                self.showFailure(L("Could not delete branch \"\(branch)\"", "无法删除分支「\(branch)」"), error)
            }
        }
        if let parentProject, projects.contains(where: { $0.id == parentProject.id }) {
            runActivity(L("Deleting branch \(branch)…", "正在删除分支「\(branch)」…"), in: parentProject, perform)
        } else {
            Task { @MainActor in await perform() }
        }
    }

    func requestWorktreeFolderAccess(_ folder: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            FolderAccess.shared.requestAccess(
                to: folder,
                message: L("\(appName) needs access to “\(folder.lastPathComponent)” to create a work tree there.",
                           "\(appName) 需要访问「\(folder.lastPathComponent)」才能在其中创建工作树。"),
                window: window
            ) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
