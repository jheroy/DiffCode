import Foundation

/// Risk summary inspected before removing a linked Git work tree (and optionally its local branch).
struct WorktreeRemovalInspection: Equatable, Sendable {
    /// Staged, unstaged, and untracked entries inside the work tree directory.
    var uncommittedChangeCount: Int
    /// Local branch currently checked out in the work tree, or `nil` when detached HEAD.
    var branchName: String?
    /// Commits reachable from `branchName` that are not contained in any other local branch,
    /// its configured upstream, or the main repository's HEAD.
    var unmergedCommitCount: Int

    var hasUncommittedChanges: Bool { uncommittedChangeCount > 0 }
    var hasUnmergedCommits: Bool { unmergedCommitCount > 0 }

    /// Whether proceeding with removal requires a destructive second confirmation.
    func requiresForceConfirmation(deleteBranch: Bool) -> Bool {
        hasUncommittedChanges || (deleteBranch && hasUnmergedCommits)
    }
}

/// How a work tree's target base ("original") branch was determined.
enum WorktreeBaseBranchSource: Equatable, Sendable {
    /// Recorded in Git's local branch config when the work tree was created.
    case recorded
    /// Inferred from Git commit history topology when no recorded base branch is present.
    case inferredFromHistory
    /// Inferred from the branch currently checked out in the main repository.
    case mainWorktree
    /// Inferred from the repository's default branch (`origin/HEAD`, `main`, or `master`).
    case defaultBranch
    /// Fallback to the most recently updated other local branch.
    case fallback
}

/// Summary inspected before merging a linked work tree's committed branch history back into its original branch.
struct WorktreeMergeInspection: Equatable, Sendable {
    /// Local branch currently checked out in the work tree, or `nil` when detached HEAD.
    var sourceBranch: String?
    /// Resolved target ("original") local branch to merge into, or `nil` when unavailable.
    var targetBranch: String?
    /// How `targetBranch` was resolved.
    var targetSource: WorktreeBaseBranchSource?
    /// Working tree directory where `targetBranch` is currently checked out (main repo or another work tree),
    /// or `nil` when `targetBranch` is not checked out anywhere.
    var targetWorktreeURL: URL?
    /// Number of commits reachable from `sourceBranch` that are not yet in `targetBranch`.
    var commitsToMerge: Int
    /// Preview of commits to be merged (`targetBranch..sourceBranch`, newest first).
    var commits: [Commit]
    /// Staged, unstaged, and untracked entries inside the source work tree directory.
    var uncommittedChangeCount: Int
    /// Ongoing Git operation in the source work tree, if any.
    var sourceOperation: RepoOperation?
    /// Ongoing Git operation in `targetWorktreeURL`, if any.
    var targetOperation: RepoOperation?
    /// Other local branches available as merge targets in the repository.
    var availableTargetBranches: [String] = []

    var hasUncommittedChanges: Bool { uncommittedChangeCount > 0 }
}

/// Result of merging a linked work tree's branch back into its original branch.
struct WorktreeMergeResult: Equatable, Sendable {
    var sourceBranch: String
    var targetBranch: String
    var outcome: Git.MergeOutcome
    /// Working tree where `git merge` ran when `targetBranch` was checked out; `nil` for worktree-less ref updates.
    var targetWorktreeURL: URL?
    /// Head movement for Undo support when `git merge` ran in a checked-out work tree.
    var headMove: HeadMove?
    /// Uncommitted entries left in the source work tree immediately after the merge completed,
    /// or `nil` if the post-merge status check could not be completed.
    var remainingUncommittedChanges: Int?

    /// True only when the post-merge status check succeeded and found zero uncommitted changes.
    var isWorktreeClean: Bool { remainingUncommittedChanges == 0 }
}

/// High-level work tree removal, merge inspection, and execution helpers built on `Git.run`.
enum Worktree {
    /// Result of applying moved uncommitted changes into a newly created linked work tree.
    enum MoveChangesOutcome: Sendable {
        /// All changes were applied cleanly into the new work tree and the temporary stash was dropped.
        case moved(preservedIndex: Bool)
        /// The new work tree was created, but applying the changes produced merge conflicts;
        /// the stash is kept in the stash list so no changes are lost.
        case movedWithConflicts(stash: StashEntry, conflictedPaths: [String])
        /// The new work tree was created and left clean, but applying the stash failed;
        /// the stash is kept in the stash list so the user can apply it manually.
        case createdButApplyFailed(stash: StashEntry, errorMessage: String)
    }

    /// Structured errors for creating a new work tree while moving uncommitted changes into it.
    enum MoveChangesError: Error, LocalizedError, Sendable {
        case invalidBranchName
        case destinationAlreadyExists(URL)
        case operationInProgress(RepoOperation)
        case initialUnbornHead
        case unresolvedConflicts
        case noUncommittedChanges
        case stashNotCreated
        case worktreeCreationFailed(underlying: Error, restoredSource: Bool, stash: StashEntry?)

        var errorDescription: String? {
            switch self {
            case .invalidBranchName:
                return L("Enter a valid branch name before creating a work tree.",
                         "请先输入有效的分支名后再创建工作树。")
            case .destinationAlreadyExists(let url):
                return L("A file or folder already exists at “\(url.path)”.",
                         "目标路径「\(url.path)」已存在文件或文件夹。")
            case .operationInProgress(let operation):
                return L("Finish or abort the \(operation.command) before moving uncommitted changes.",
                         "移动未提交改动前，请先完成或中止当前正在进行的 \(operation.command)。")
            case .initialUnbornHead:
                return L("This repository has no commits yet. Make an initial commit before creating a work tree.",
                         "该仓库还没有任何提交，请先完成首次提交后再创建工作树。")
            case .unresolvedConflicts:
                return L("Resolve the merge conflicts in this work tree before moving uncommitted changes.",
                         "移动未提交改动前，请先解决当前工作树中的冲突。")
            case .noUncommittedChanges:
                return L("There are no uncommitted changes to move.",
                         "当前工作树没有可移动的未提交改动。")
            case .stashNotCreated:
                return L("Git could not package the local changes into a stash (for example, only dirty submodules changed).",
                         "Git 无法将当前改动打包暂存（例如仅有子模块内部改动）。")
            case .worktreeCreationFailed(let underlying, let restoredSource, let stash):
                let detail = underlying.localizedDescription
                if restoredSource {
                    return detail
                }
                if let stash {
                    return L("\(detail)\nYour changes could not be restored automatically, but they are safely saved in stash \(stash.name) (“\(stash.title)”).",
                             "\(detail)\n未能自动恢复原工作树的改动，但改动已安全保存在 Stash 列表 \(stash.name)（「\(stash.title)」）中。")
                }
                return detail
            }
        }
    }
    /// Structured error distinguishing work tree removal failure from post-removal branch deletion failure.
    struct RemovalError: Error, LocalizedError, Sendable {
        enum Stage: Equatable, Sendable {
            case worktree
            case branch(String)
        }

        let stage: Stage
        let underlying: Error

        var worktreeRemoved: Bool {
            if case .branch = stage { return true }
            return false
        }

        var errorDescription: String? { underlying.localizedDescription }
    }

    /// Structured errors for merging a work tree branch back into its original branch.
    enum MergeError: Error, LocalizedError, Sendable {
        case detachedHead
        case noTargetBranch
        case sameBranch(String)
        case sourceOperationInProgress(RepoOperation)
        case targetOperationInProgress(targetBranch: String, operation: RepoOperation)
        case targetBranchChanged(expected: String, actual: String?)
        case targetNotCheckedOutWithConflicts(targetBranch: String, conflictedPaths: [String])
        case mergeTreeUnsupported(targetBranch: String)
        case checkedOutMergeFailed(targetWorktreeURL: URL, underlying: Error)

        var errorDescription: String? {
            switch self {
            case .detachedHead:
                return L("No branch is checked out in this work tree (detached HEAD).",
                         "当前工作树不在任何分支上（游离 HEAD）。")
            case .noTargetBranch:
                return L("Could not find an original branch to merge into.",
                         "找不到可合并的目标原分支。")
            case .sameBranch(let branch):
                return L("Cannot merge branch \"\(branch)\" into itself.",
                         "无法将分支「\(branch)」合并到自身。")
            case .sourceOperationInProgress(let operation):
                return L("Finish or abort the \(operation.command) in this work tree first.",
                         "请先完成或中止当前工作树中正在进行的 \(operation.command)。")
            case .targetOperationInProgress(let targetBranch, let operation):
                return L("Finish or abort the \(operation.command) in “\(targetBranch)” first.",
                         "请先完成或中止「\(targetBranch)」中正在进行的 \(operation.command)。")
            case .targetBranchChanged(let expected, let actual):
                if let actual {
                    return L(
                        "The target work tree switched from \"\(expected)\" to \"\(actual)\" before the merge started. Please try again.",
                        "合并开始前，目标工作区已从「\(expected)」切换到了「\(actual)」。请重新操作。"
                    )
                }
                return L(
                    "The target work tree is no longer on \"\(expected)\". Please try again.",
                    "合并开始前，目标工作区已不再位于分支「\(expected)」。请重新操作。"
                )
            case .targetNotCheckedOutWithConflicts(let targetBranch, let conflictedPaths):
                let base = L(
                    "Branch \"\(targetBranch)\" is not checked out and the merge has conflicts. Switch to \"\(targetBranch)\" first, then merge to resolve conflicts.",
                    "原分支「\(targetBranch)」当前未检出，且合并存在冲突。请先切换到「\(targetBranch)」后再合并以解决冲突。"
                )
                guard !conflictedPaths.isEmpty else { return base }
                let preview = conflictedPaths.prefix(8).joined(separator: "\n")
                let more = conflictedPaths.count > 8
                    ? "\n" + L("…and \(conflictedPaths.count - 8) more", "…以及另外 \(conflictedPaths.count - 8) 个")
                    : ""
                return "\(base)\n\n\(preview)\(more)"
            case .mergeTreeUnsupported(let targetBranch):
                return L(
                    "This version of Git cannot merge into an unchecked-out branch without switching to it. Switch to \"\(targetBranch)\" first, then merge again.",
                    "当前 Git 版本不支持在不检出分支的情况下直接合并。请先切换到「\(targetBranch)」后再合并。"
                )
            case .checkedOutMergeFailed(_, let underlying):
                return underlying.localizedDescription
            }
        }
    }

    /// Local Git config key under `branch.<name>` that records which branch a work tree branched off from.
    /// Living under `branch.<name>.*` means Git automatically migrates it on `git branch -m` and cleans it on `git branch -d`.
    static func baseBranchConfigKey(for branch: String) -> String {
        "branch.\(branch).difBaseBranch"
    }

    /// Reads the original base branch recorded for `branch` in local Git config, if present and valid.
    static func recordedBaseBranch(for branch: String, in repoRoot: URL) async -> String? {
        guard let normalizedBranch = normalizedBranchName(branch),
              let out = try? await Git.runString(["config", "--local", "--get", baseBranchConfigKey(for: normalizedBranch)], in: repoRoot),
              let base = normalizedBranchName(out),
              base != normalizedBranch else {
            return nil
        }
        return base
    }

    /// Persists `baseBranch` as the original branch of `branch` in local Git config.
    /// Silently ignores invalid inputs or config errors so work tree creation is never disrupted.
    static func recordBaseBranch(_ baseBranch: String, for branch: String, in repoRoot: URL) async {
        guard let normalizedBranch = normalizedBranchName(branch),
              let normalizedBase = normalizedBranchName(baseBranch),
              normalizedBase != normalizedBranch else {
            return
        }
        _ = try? await Git.run(["config", "--local", baseBranchConfigKey(for: normalizedBranch), normalizedBase], in: repoRoot)
    }

    /// Resolves which local branch a work tree branch should merge back into.
    /// Order: recorded base branch -> closest branch in Git commit history -> main work tree's current branch -> repository default branch -> first other local branch.
    static func resolveBaseBranch(
        for branch: String,
        in repoRoot: URL
    ) async -> (branch: String, source: WorktreeBaseBranchSource)? {
        guard let normalizedBranch = normalizedBranchName(branch) else { return nil }
        // Only enumerate local branches (`refs/heads`) to avoid dereferencing tags or scanning thousands of remotes.
        let localBranches = await localBranchNames(in: repoRoot)
        let candidates = Set(localBranches.filter { $0 != normalizedBranch })
        guard !candidates.isEmpty else { return nil }

        if let recorded = await recordedBaseBranch(for: normalizedBranch, in: repoRoot),
           candidates.contains(recorded) {
            return (recorded, .recorded)
        }

        let rawMainBranch = await currentBranch(in: repoRoot)
        let mainBranch = rawMainBranch.flatMap { candidates.contains($0) ? $0 : nil }
        let defaultBranch = await resolveDefaultLocalBranch(candidates: candidates, in: repoRoot)

        if let inferred = await inferBaseBranchFromHistory(
            for: normalizedBranch,
            localBranches: localBranches,
            mainBranch: mainBranch,
            defaultBranch: defaultBranch,
            in: repoRoot
        ) {
            let source: WorktreeBaseBranchSource = (inferred == mainBranch) ? .mainWorktree : .inferredFromHistory
            return (inferred, source)
        }

        if let mainBranch {
            return (mainBranch, .mainWorktree)
        }

        if let defaultBranch {
            return (defaultBranch, .defaultBranch)
        }

        if let firstOther = localBranches.first(where: { $0 != normalizedBranch }) {
            return (firstOther, .fallback)
        }
        return nil
    }

    private static func resolveDefaultLocalBranch(
        candidates: Set<String>,
        in repoRoot: URL
    ) async -> String? {
        if let originHead = try? await Git.runString(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           originHead.hasPrefix("refs/remotes/origin/") {
            let localDefault = String(originHead.dropFirst("refs/remotes/origin/".count))
            if candidates.contains(localDefault) {
                return localDefault
            }
        }
        for commonDefault in ["main", "master"] where candidates.contains(commonDefault) {
            return commonDefault
        }
        return nil
    }

    /// Reads all `branch.<child>.difBaseBranch` mappings in a single Git config invocation so history inference
    /// can skip branches that are known children of `sourceBranch`.
    private static func recordedBaseBranchOwners(in repoRoot: URL) async -> [String: String] {
        guard let output = try? await Git.runString(
            ["config", "--local", "--get-regexp", #"^branch\..*\.difbasebranch$"#],
            in: repoRoot
        ) else {
            return [:]
        }
        let prefix = "branch."
        let suffix = ".difbasebranch"
        var map: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let lowerKey = key.lowercased()
            guard lowerKey.hasPrefix(prefix), lowerKey.hasSuffix(suffix) else { continue }
            let branchStart = key.index(key.startIndex, offsetBy: prefix.count)
            let branchEnd = key.index(key.endIndex, offsetBy: -suffix.count)
            guard branchStart < branchEnd else { continue }
            let childBranch = String(key[branchStart..<branchEnd])
            if let baseBranch = normalizedBranchName(String(parts[1])) {
                map[childBranch] = baseBranch
            }
        }
        return map
    }

    private static func inferBaseBranchFromHistory(
        for sourceBranch: String,
        localBranches: [String],
        mainBranch: String?,
        defaultBranch: String?,
        in repoRoot: URL
    ) async -> String? {
        let recordedParents = await recordedBaseBranchOwners(in: repoRoot)
        var prioritized: [String] = []
        var seen = Set<String>()
        func appendCandidate(_ name: String?) {
            guard let name,
                  name != sourceBranch,
                  recordedParents[name] != sourceBranch,
                  seen.insert(name).inserted else {
                return
            }
            prioritized.append(name)
        }
        appendCandidate(mainBranch)
        appendCandidate(defaultBranch)
        for name in localBranches where prioritized.count < 18 {
            appendCandidate(name)
        }
        guard !prioritized.isEmpty else { return nil }

        let fullSourceRef = "refs/heads/\(sourceBranch)"
        struct CandidateScore {
            let branch: String
            let recencyRank: Int
            let tier: Int // 0 = exact tip match, 1 = unmerged commits on source, 2 = source already ancestor of candidate
            let sourceAhead: Int
            let candAhead: Int
            let isMainOrDefaultPriority: Int // 0 = mainBranch, 1 = defaultBranch, 2 = other
        }

        var scores: [CandidateScore] = []
        scores.reserveCapacity(prioritized.count)

        for (index, cand) in prioritized.enumerated() {
            let fullCandRef = "refs/heads/\(cand)"
            guard let mergeBase = try? await Git.runString(["merge-base", fullCandRef, fullSourceRef], in: repoRoot)
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !mergeBase.isEmpty else {
                continue
            }
            guard let countsRaw = try? await Git.runString(
                ["rev-list", "--count", "--left-right", "\(fullCandRef)...\(fullSourceRef)"],
                in: repoRoot
            ).trimmingCharacters(in: .whitespacesAndNewlines) else {
                continue
            }
            let parts = countsRaw.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2,
                  let candAhead = Int(parts[0]),
                  let sourceAhead = Int(parts[1]) else {
                continue
            }

            let tier: Int
            if sourceAhead == 0 && candAhead == 0 {
                tier = 0
            } else if sourceAhead > 0 {
                tier = 1
            } else {
                tier = 2
            }
            let priority: Int
            if cand == mainBranch {
                priority = 0
            } else if cand == defaultBranch {
                priority = 1
            } else {
                priority = 2
            }
            scores.append(CandidateScore(
                branch: cand,
                recencyRank: index,
                tier: tier,
                sourceAhead: sourceAhead,
                candAhead: candAhead,
                isMainOrDefaultPriority: priority
            ))
        }

        let best = scores.min { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.sourceAhead != rhs.sourceAhead { return lhs.sourceAhead < rhs.sourceAhead }
            if lhs.candAhead != rhs.candAhead { return lhs.candAhead < rhs.candAhead }
            if lhs.isMainOrDefaultPriority != rhs.isMainOrDefaultPriority {
                return lhs.isMainOrDefaultPriority < rhs.isMainOrDefaultPriority
            }
            return lhs.recencyRank < rhs.recencyRank
        }
        return best?.branch
    }

    /// Checks whether every commit on `branch` is already reachable from `targetBranch`.
    static func isBranchMerged(_ branch: String, into targetBranch: String, in repoRoot: URL) async -> Bool {
        guard let source = normalizedBranchName(branch),
              let target = normalizedBranchName(targetBranch) else {
            return false
        }
        return await Git.isAncestor("refs/heads/\(source)", of: "refs/heads/\(target)", in: repoRoot)
    }

    /// Inspects a linked work tree before merging its committed branch history into its original branch.
    /// Throws if Git cannot reliably read uncommitted status or commit count so callers never mistake an I/O failure for a clean/up-to-date state.
    static func inspectMerge(
        worktreeURL: URL,
        repoRoot: URL,
        explicitTargetBranch: String? = nil,
        commitPreviewLimit: Int = 10
    ) async throws -> WorktreeMergeInspection {
        let sourceOperation: RepoOperation?
        if let dirs = Git.resolveLocalGitDirectories(in: worktreeURL) {
            sourceOperation = Git.operation(in: dirs.gitDir)
        } else {
            sourceOperation = nil
        }

        async let sourceBranchTask = currentBranch(in: worktreeURL)
        async let uncommittedTask = strictCountUncommittedChanges(in: worktreeURL)
        let sourceBranch = await sourceBranchTask
        let uncommittedCount = try await uncommittedTask

        guard let sourceBranch else {
            return WorktreeMergeInspection(
                sourceBranch: nil,
                targetBranch: nil,
                targetSource: nil,
                targetWorktreeURL: nil,
                commitsToMerge: 0,
                commits: [],
                uncommittedChangeCount: uncommittedCount,
                sourceOperation: sourceOperation,
                targetOperation: nil
            )
        }

        let resolvedTarget: (branch: String, source: WorktreeBaseBranchSource)?
        if let explicit = normalizedBranchName(explicitTargetBranch),
           explicit != sourceBranch,
           await localBranchExists(explicit, in: repoRoot) {
            resolvedTarget = (explicit, .recorded)
        } else if explicitTargetBranch != nil {
            resolvedTarget = nil
        } else {
            resolvedTarget = await resolveBaseBranch(for: sourceBranch, in: repoRoot)
        }

        guard let target = resolvedTarget else {
            return WorktreeMergeInspection(
                sourceBranch: sourceBranch,
                targetBranch: nil,
                targetSource: nil,
                targetWorktreeURL: nil,
                commitsToMerge: 0,
                commits: [],
                uncommittedChangeCount: uncommittedCount,
                sourceOperation: sourceOperation,
                targetOperation: nil
            )
        }

        let fullSourceRef = "refs/heads/\(sourceBranch)"
        let fullTargetRef = "refs/heads/\(target.branch)"
        let range = "\(fullTargetRef)..\(fullSourceRef)"

        async let worktreesTask = Git.worktrees(in: repoRoot)
        async let countTask = strictCommitCount(range: range, in: repoRoot)
        async let commitsTask = Git.commits(range, in: repoRoot, limit: commitPreviewLimit)
        async let localBranchesTask = localBranchNames(in: repoRoot)
        let worktrees = await worktreesTask
        let commitsToMerge = try await countTask
        let commits = await commitsTask
        let availableTargets = (await localBranchesTask).filter { $0 != sourceBranch }

        let targetWorktreeURL = worktrees.first(where: { !$0.isPrunable && $0.branch == fullTargetRef })
            .map { URL(fileURLWithPath: $0.path, isDirectory: true).standardizedFileURL }

        let targetOperation: RepoOperation?
        if let targetWorktreeURL,
           let dirs = Git.resolveLocalGitDirectories(in: targetWorktreeURL) {
            targetOperation = Git.operation(in: dirs.gitDir)
        } else {
            targetOperation = nil
        }

        return WorktreeMergeInspection(
            sourceBranch: sourceBranch,
            targetBranch: target.branch,
            targetSource: target.source,
            targetWorktreeURL: targetWorktreeURL,
            commitsToMerge: commitsToMerge,
            commits: commits,
            uncommittedChangeCount: uncommittedCount,
            sourceOperation: sourceOperation,
            targetOperation: targetOperation,
            availableTargetBranches: availableTargets.contains(target.branch)
                ? availableTargets
                : [target.branch] + availableTargets
        )
    }

    /// Merges committed history from `sourceBranch` into `targetBranch`.
    /// Always re-resolves where `targetBranch` is currently checked out right before merging so a branch switch
    /// in another window or terminal can never merge into the wrong branch.
    /// - When `targetBranch` is checked out in the main repo or another work tree, verifies its live HEAD branch
    ///   and runs `Git.merge` directly there so conflicts and autostash work natively in that working tree.
    /// - When `targetBranch` is not checked out anywhere, fast-forwards via `update-ref` or creates a clean merge commit
    ///   via `git merge-tree --write-tree` + `commit-tree` without touching any working tree's checked-out branch.
    static func mergeIntoBaseBranch(
        worktreeURL: URL,
        repoRoot: URL,
        sourceBranch: String,
        targetBranch: String,
        autostash: Bool = false
    ) async throws -> WorktreeMergeResult {
        guard let source = normalizedBranchName(sourceBranch) else { throw MergeError.detachedHead }
        guard let target = normalizedBranchName(targetBranch) else { throw MergeError.noTargetBranch }
        guard source != target else { throw MergeError.sameBranch(source) }

        if let sourceDirs = Git.resolveLocalGitDirectories(in: worktreeURL),
           let ongoing = Git.operation(in: sourceDirs.gitDir) {
            throw MergeError.sourceOperationInProgress(ongoing)
        }

        let fullSourceRef = "refs/heads/\(source)"
        let fullTargetRef = "refs/heads/\(target)"

        // Always re-query live work trees strictly right before merging so neither a stale snapshot
        // nor a transient `worktree list` error can ever misclassify a checked-out branch as unchecked-out.
        let rawWorktrees = try await Git.runString(["worktree", "list", "--porcelain"], in: repoRoot)
        let worktrees = Git.parseWorktrees(rawWorktrees)
        guard !worktrees.isEmpty else {
            throw Git.Failure(
                status: 1,
                message: L("Could not read Git work tree list before merging.", "合并前无法读取 Git 工作树列表。")
            )
        }
        let liveTargetWorktree = worktrees.first(where: { !$0.isPrunable && $0.branch == fullTargetRef })
            .map { URL(fileURLWithPath: $0.path, isDirectory: true).standardizedFileURL }

        if let targetDir = liveTargetWorktree {
            // Double-check the target working tree is still on `target` immediately before running `git merge`.
            let liveBranch = await currentBranch(in: targetDir)
            guard liveBranch == target else {
                throw MergeError.targetBranchChanged(expected: target, actual: liveBranch)
            }
            if let dirs = Git.resolveLocalGitDirectories(in: targetDir),
               let ongoing = Git.operation(in: dirs.gitDir) {
                throw MergeError.targetOperationInProgress(targetBranch: target, operation: ongoing)
            }
            let outcome: Git.MergeOutcome
            let move: HeadMove
            do {
                (outcome, move) = try await Git.merge(fullSourceRef, autostash: autostash, in: targetDir)
            } catch {
                throw MergeError.checkedOutMergeFailed(targetWorktreeURL: targetDir, underlying: error)
            }
            let remaining = try? await strictCountUncommittedChanges(in: worktreeURL)
            return WorktreeMergeResult(
                sourceBranch: source,
                targetBranch: target,
                outcome: outcome,
                targetWorktreeURL: targetDir,
                headMove: move,
                remainingUncommittedChanges: remaining
            )
        }

        // Target branch is not checked out in any work tree: merge purely at the ref/object layer.
        let targetOID = try await Git.runString(["rev-parse", "--verify", fullTargetRef], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceOID = try await Git.runString(["rev-parse", "--verify", fullSourceRef], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let outcome: Git.MergeOutcome
        if await Git.isAncestor(sourceOID, of: targetOID, in: repoRoot) {
            outcome = .upToDate
        } else if await Git.isAncestor(targetOID, of: sourceOID, in: repoRoot) {
            _ = try await Git.run(
                ["update-ref", "-m", "merge \(source): Fast-forward", fullTargetRef, sourceOID, targetOID],
                in: repoRoot
            )
            outcome = .fastForward
        } else {
            let mergeTreeOutput: String
            do {
                // Keep informational CONFLICT messages (omit `--no-messages`) so `Git.run` always preserves
                // stdout even when stderr emits warnings (such as rename detection notices).
                mergeTreeOutput = try await Git.runString(
                    ["merge-tree", "--write-tree", "--name-only", fullTargetRef, fullSourceRef],
                    in: repoRoot
                )
            } catch let failure as Git.Failure {
                // `git merge-tree --write-tree` exits with status 1 specifically for merge conflicts;
                // other non-zero statuses (128/129) indicate command errors such as unsupported flags or unrelated histories.
                if failure.status == 1 {
                    let paths = parseMergeTreeConflictPaths(failure.message)
                    throw MergeError.targetNotCheckedOutWithConflicts(targetBranch: target, conflictedPaths: paths)
                }
                let lower = failure.message.lowercased()
                if lower.contains("write-tree") && (lower.contains("unknown option") || lower.contains("usage:")) {
                    throw MergeError.mergeTreeUnsupported(targetBranch: target)
                }
                throw failure
            }
            let treeOID = mergeTreeOutput
                .split(whereSeparator: \.isNewline)
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !treeOID.isEmpty else {
                throw Git.Failure(status: 1, message: L("git merge-tree did not return a tree object.", "git merge-tree 未返回有效的树对象。"))
            }
            let commitMessage = "Merge branch '\(source)' into \(target)"
            var commitTreeArgs = ["commit-tree", treeOID, "-p", targetOID, "-p", sourceOID]
            if await shouldSignCommits(in: repoRoot) {
                commitTreeArgs.append("-S")
            }
            commitTreeArgs += ["-m", commitMessage]
            let newCommitOID = try await Git.runString(commitTreeArgs, in: repoRoot)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await Git.run(
                ["update-ref", "-m", "merge \(source): Merge made by the 'ort' strategy.", fullTargetRef, newCommitOID, targetOID],
                in: repoRoot
            )
            outcome = .merged
        }

        let remaining = try? await strictCountUncommittedChanges(in: worktreeURL)
        return WorktreeMergeResult(
            sourceBranch: source,
            targetBranch: target,
            outcome: outcome,
            targetWorktreeURL: nil,
            headMove: nil,
            remainingUncommittedChanges: remaining
        )
    }

    /// Parses conflict file paths from `git merge-tree --write-tree --name-only` stdout (exit status 1),
    /// stripping the leading 40/64-character hex tree OID on line 1 and stopping before the blank-line-separated
    /// informational `Auto-merging` / `CONFLICT` section or trailing stderr warnings.
    static func parseMergeTreeConflictPaths(_ output: String) -> [String] {
        let rawLines = output.components(separatedBy: .newlines)
        var paths: [String] = []
        var sawHeader = false

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sawHeader {
                if trimmed.isEmpty { continue }
                sawHeader = true
                if isHexObjectID(trimmed) { continue }
            }
            // Empty line separates the conflicted file list from the informational messages section.
            if trimmed.isEmpty { break }
            if trimmed.hasPrefix("Auto-merging ")
                || trimmed.hasPrefix("CONFLICT ")
                || trimmed.hasPrefix("CONFLICT(")
                || trimmed.hasPrefix("warning:")
                || trimmed.hasPrefix("hint:") {
                break
            }
            paths.append(trimmed)
        }
        return paths
    }

    /// Resolves a local branch name from an optional `baseRef` passed to `Git.addWorktree`,
    /// used to remember which original branch a newly created work tree branched off from.
    static func resolveLocalBaseBranchForRecording(baseRef: String?, in repoDir: URL) async -> String? {
        let trimmed = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed == "HEAD" {
            return await currentBranch(in: repoDir)
        }
        if let normalized = normalizedBranchName(trimmed),
           await localBranchExists(normalized, in: repoDir) {
            return normalized
        }

        // Only treat `baseRef` as a remote-tracking branch if `refs/remotes/<remoteShort>` actually exists,
        // avoiding false positives on slash-containing tags such as `releases/main`.
        let remoteShort: String
        if trimmed.hasPrefix("refs/remotes/") {
            remoteShort = String(trimmed.dropFirst("refs/remotes/".count))
        } else {
            remoteShort = trimmed
        }
        guard !remoteShort.isEmpty,
              !remoteShort.hasPrefix("-"),
              await refExists("refs/remotes/\(remoteShort)", in: repoDir) else {
            return nil
        }

        let remotes = ((try? await Git.runString(["remote"], in: repoDir)) ?? "")
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let candidateLocal: String
        if let split = Git.splitRemoteBranch(remoteShort, remotes: remotes) {
            candidateLocal = split.branch
        } else {
            candidateLocal = Git.localBranchName(forRemote: remoteShort)
        }

        if candidateLocal != remoteShort,
           let normalized = normalizedBranchName(candidateLocal),
           await localBranchExists(normalized, in: repoDir) {
            return normalized
        }
        return nil
    }

    /// Inspects a linked work tree for uncommitted changes and unmerged commits on its local branch.
    static func inspectRemoval(
        worktreeURL: URL,
        repoRoot: URL,
        branchName: String? = nil
    ) async -> WorktreeRemovalInspection {
        async let uncommittedTask = countUncommittedChanges(in: worktreeURL)
        async let branchTask = resolveWorktreeBranch(explicit: branchName, worktreeURL: worktreeURL)
        let resolvedBranch = await branchTask
        let unmergedCount: Int
        if let resolvedBranch {
            unmergedCount = await countUnmergedCommits(branch: resolvedBranch, in: repoRoot)
        } else {
            unmergedCount = 0
        }
        return WorktreeRemovalInspection(
            uncommittedChangeCount: await uncommittedTask,
            branchName: resolvedBranch,
            unmergedCommitCount: unmergedCount
        )
    }

    /// Removes a linked work tree and, when requested, deletes its local branch afterwards.
    ///
    /// Git refuses to delete a branch that is still checked out in a work tree, so the work tree is always
    /// removed first. If removing the work tree succeeds but deleting the branch fails, throws
    /// `RemovalError(stage: .branch(branch), underlying:)`.
    static func remove(
        worktreeURL: URL,
        repoRoot: URL,
        forceWorktree: Bool = false,
        deleteBranch branchName: String? = nil,
        forceBranch: Bool = false
    ) async throws {
        do {
            try await Git.removeWorktree(in: repoRoot, at: worktreeURL, force: forceWorktree)
        } catch {
            throw RemovalError(stage: .worktree, underlying: error)
        }
        if let branch = normalizedBranchName(branchName) {
            do {
                try await Git.deleteBranch(branch, force: forceBranch, in: repoRoot)
            } catch {
                throw RemovalError(stage: .branch(branch), underlying: error)
            }
        }
    }

    /// Local branch currently checked out in `dir`, or `nil` when detached HEAD or unavailable.
    static func currentBranch(in dir: URL) async -> String? {
        guard FileManager.default.fileExists(atPath: dir.path),
              let out = try? await Git.runString(["symbolic-ref", "--quiet", "--short", "HEAD"], in: dir) else {
            return nil
        }
        return normalizedBranchName(out)
    }

    /// Parses `git status --porcelain=v1 -z` output into the number of uncommitted entries.
    static func countPorcelainV1ZChanges(_ data: Data) -> Int {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: true)
        var count = 0
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            i += 1
            // Each porcelain v1 entry begins with "XY <path>".
            guard token.count >= 3 else { continue }
            let x = token[token.startIndex]
            let y = token[token.index(after: token.startIndex)]
            if x == UInt8(ascii: "!") && y == UInt8(ascii: "!") { continue }
            count += 1
            // Renames and copies in `-z` mode emit an extra NUL-terminated source path.
            if x == UInt8(ascii: "R") || x == UInt8(ascii: "C")
                || y == UInt8(ascii: "R") || y == UInt8(ascii: "C") {
                i += 1
            }
        }
        return count
    }

    private static func normalizedBranchName(_ raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("refs/heads/") {
            trimmed = String(trimmed.dropFirst("refs/heads/".count))
        }
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
        return trimmed
    }

    private static func countUncommittedChanges(in worktreeURL: URL) async -> Int {
        (try? await strictCountUncommittedChanges(in: worktreeURL)) ?? 0
    }

    private static func strictCountUncommittedChanges(in worktreeURL: URL) async throws -> Int {
        guard FileManager.default.fileExists(atPath: worktreeURL.path) else {
            throw Git.Failure(
                status: 1,
                message: L("Work tree directory does not exist: \(worktreeURL.path)",
                           "工作树目录不存在：\(worktreeURL.path)")
            )
        }
        let data = try await Git.run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: worktreeURL)
        return countPorcelainV1ZChanges(data)
    }

    private static func strictCommitCount(range: String, in repoRoot: URL) async throws -> Int {
        let out = try await Git.runString(["rev-list", "--count", range, "--"], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(out) else {
            throw Git.Failure(
                status: 1,
                message: L("Unexpected commit count output from Git: \(out)",
                           "Git 返回了无法解析的提交数量：\(out)")
            )
        }
        return count
    }

    private static func localBranchNames(in repoRoot: URL) async -> [String] {
        guard let out = try? await Git.runString(
            ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/heads"],
            in: repoRoot
        ) else {
            return []
        }
        return out
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func localBranchExists(_ branch: String, in repoRoot: URL) async -> Bool {
        await refExists("refs/heads/\(branch)", in: repoRoot)
    }

    private static func refExists(_ fullRef: String, in repoRoot: URL) async -> Bool {
        guard let resolved = try? await Git.runString(["rev-parse", "--verify", "--quiet", fullRef], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !resolved.isEmpty
    }

    private static func shouldSignCommits(in repoRoot: URL) async -> Bool {
        let value = (try? await Git.runString(["config", "--type=bool", "--get", "commit.gpgsign"], in: repoRoot))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return value == "true"
    }

    private static func isHexObjectID(_ string: String) -> Bool {
        (string.count == 40 || string.count == 64)
            && string.unicodeScalars.allSatisfy { scalar in
                (scalar >= "0" && scalar <= "9")
                    || (scalar >= "a" && scalar <= "f")
                    || (scalar >= "A" && scalar <= "F")
            }
    }

    private static func resolveWorktreeBranch(explicit: String?, worktreeURL: URL) async -> String? {
        if let normalized = normalizedBranchName(explicit) {
            return normalized
        }
        return await currentBranch(in: worktreeURL)
    }

    private static func countUnmergedCommits(branch: String, in repoRoot: URL) async -> Int {
        let fullRef = "refs/heads/\(branch)"
        guard let branchOID = try? await Git.runString(["rev-parse", "--verify", "--quiet", fullRef], in: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !branchOID.isEmpty else {
            return 0
        }

        // Exclude every commit already reachable from:
        // 1. Any other local branch (`--exclude=<branch> --branches`),
        // 2. The branch's configured upstream ref (if still present),
        // 3. The main repository's HEAD (if valid and not pointing to this branch itself).
        var args = ["rev-list", "--count", fullRef, "--not", "--exclude=\(branch)", "--branches"]

        if let upstreamOutput = try? await Git.runString(
            ["for-each-ref", "--format=%(refname)\t%(upstream)", fullRef],
            in: repoRoot
        ) {
            for line in upstreamOutput.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, String(parts[0]) == fullRef else { continue }
                let upstreamRef = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !upstreamRef.isEmpty,
                   let upstreamOID = try? await Git.runString(
                       ["rev-parse", "--verify", "--quiet", upstreamRef],
                       in: repoRoot
                   ).trimmingCharacters(in: .whitespacesAndNewlines),
                   !upstreamOID.isEmpty {
                    args.append(upstreamOID)
                }
                break
            }
        }

        let mainHeadRef = (try? await Git.runString(["symbolic-ref", "--quiet", "HEAD"], in: repoRoot))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if mainHeadRef != fullRef,
           let mainHeadOID = try? await Git.runString(["rev-parse", "--verify", "--quiet", "HEAD"], in: repoRoot)
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !mainHeadOID.isEmpty {
            args.append(mainHeadOID)
        }

        guard let out = try? await Git.runString(args, in: repoRoot) else { return 0 }
        return Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Validates that `sourceDir` is eligible to move uncommitted changes out of it and returns its live changes.
    static func validateSourceForMovingChanges(in sourceDir: URL) async throws -> [FileChange] {
        let sourceGitDir = Git.resolveLocalGitDirectories(in: sourceDir)?.gitDir
        let status = try await Git.status(in: sourceDir, gitDirectory: sourceGitDir)

        if let operation = status.operation {
            throw MoveChangesError.operationInProgress(operation)
        }
        if status.isInitial {
            throw MoveChangesError.initialUnbornHead
        }
        if status.conflictCount > 0 {
            throw MoveChangesError.unresolvedConflicts
        }
        guard !status.changes.isEmpty else {
            throw MoveChangesError.noUncommittedChanges
        }
        return status.changes
    }

    /// Creates a linked work tree and moves all uncommitted changes (staged, unstaged, and untracked files)
    /// from `sourceDir` into the newly created work tree via a shared temporary Git stash.
    ///
    /// Safety guarantees:
    /// - Validates branch name, destination path, and source work tree state before mutating anything.
    /// - If creating the work tree fails after stashing, automatically pops the stash back into `sourceDir`.
    /// - If applying the stash produces conflicts, keeps the stash in the stash list so no changes are lost.
    /// - If applying fails without conflicts after partially dirtying the newly created work tree, verifies the
    ///   stash is still intact and cleans the new work tree so a manual stash apply will not be blocked.
    static func createMovingUncommittedChanges(
        from sourceDir: URL,
        in repoDir: URL,
        at destination: URL,
        branch: String,
        createBranch: Bool,
        baseRef: String? = nil
    ) async throws -> MoveChangesOutcome {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBranch.isEmpty else {
            throw MoveChangesError.invalidBranchName
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw MoveChangesError.destinationAlreadyExists(destination)
        }
        _ = try await validateSourceForMovingChanges(in: sourceDir)

        let stashMessage = "Move uncommitted changes to worktree \(trimmedBranch)"
        guard let stash = try await Git.stashPush(message: stashMessage, includeUntracked: true, in: sourceDir) else {
            throw MoveChangesError.stashNotCreated
        }

        do {
            try await Git.addWorktree(
                in: repoDir,
                at: destination,
                branch: trimmedBranch,
                createBranch: createBranch,
                baseRef: baseRef
            )
        } catch {
            let restored = await restoreTemporaryStash(stash, in: sourceDir)
            throw MoveChangesError.worktreeCreationFailed(
                underlying: error,
                restoredSource: restored,
                stash: restored ? nil : stash
            )
        }

        return await applyTemporaryStash(stash, in: destination)
    }

    private static func applyTemporaryStash(_ stash: StashEntry, in destination: URL) async -> MoveChangesOutcome {
        var lastErrorMessage = ""
        for preserveIndex in [true, false] {
            do {
                try await Git.stashApply(stash, drop: true, preserveIndex: preserveIndex, in: destination)
                return .moved(preservedIndex: preserveIndex)
            } catch {
                lastErrorMessage = error.localizedDescription
                let conflicts = await conflictedPaths(in: destination)
                if !conflicts.isEmpty {
                    return .movedWithConflicts(stash: stash, conflictedPaths: conflicts)
                }
                let isClean = (try? await strictCountUncommittedChanges(in: destination)) == 0
                if preserveIndex && isClean {
                    // `--index` was rejected without modifying the destination working tree
                    // (e.g. "Conflicts in index. Try without --index."); retry without `--index`.
                    continue
                }
                if !isClean, (try? await Git.currentStash(stash, in: destination)) != nil {
                    _ = try? await Git.run(["reset", "--hard", "--quiet", "HEAD"], in: destination)
                    _ = try? await Git.run(["clean", "-fd", "-q"], in: destination)
                }
                return .createdButApplyFailed(stash: stash, errorMessage: lastErrorMessage)
            }
        }
        return .createdButApplyFailed(stash: stash, errorMessage: lastErrorMessage)
    }

    private static func restoreTemporaryStash(_ stash: StashEntry, in dir: URL) async -> Bool {
        if (try? await Git.stashApply(stash, drop: true, preserveIndex: true, in: dir)) != nil {
            return true
        }
        let isClean = (try? await strictCountUncommittedChanges(in: dir)) == 0
        if isClean, (try? await Git.stashApply(stash, drop: true, preserveIndex: false, in: dir)) != nil {
            return true
        }
        return false
    }

    private static func conflictedPaths(in dir: URL) async -> [String] {
        guard let data = try? await Git.run(["diff", "--name-only", "--diff-filter=U", "-z"], in: dir) else {
            return []
        }
        return data
            .split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Creating, removing and pruning Git work trees, plus naming helpers for new work tree directories.
extension Git {
    /// Adds a linked work tree at `path` for `repoDir`.
    /// - Parameters:
    ///   - repoDir: The main repository (or any existing work tree of it).
    ///   - path: Destination folder for the new work tree (must not already exist as a non-empty directory).
    ///   - branch: Branch name to create (`createBranch == true`) or existing branch/ref to check out (`createBranch == false`).
    ///   - createBranch: When true, runs `git worktree add -b <branch> <path> [baseRef]`.
    ///     When false, runs `git worktree add <path> <branch>`.
    ///   - baseRef: Optional starting commit/ref when creating a new branch; defaults to `HEAD` when nil or blank.
    static func addWorktree(
        in repoDir: URL,
        at path: URL,
        branch: String,
        createBranch: Bool,
        baseRef: String? = nil
    ) async throws {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordedBase: String?
        if createBranch {
            recordedBase = await DifKit.Worktree.resolveLocalBaseBranchForRecording(baseRef: baseRef, in: repoDir)
        } else {
            recordedBase = nil
        }

        var args = ["worktree", "add"]
        if createBranch {
            args += ["-b", trimmedBranch, path.path]
            if let base = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
                args.append(base)
            }
        } else {
            args += [path.path, trimmedBranch]
        }
        _ = try await run(args, in: repoDir)

        if let recordedBase, recordedBase != trimmedBranch {
            await DifKit.Worktree.recordBaseBranch(recordedBase, for: trimmedBranch, in: repoDir)
        }
    }

    /// Moves an existing linked work tree directory on disk and updates Git's administrative gitdir link.
    static func moveWorktree(in repoDir: URL, from sourceWorktree: URL, to destinationWorktree: URL) async throws {
        _ = try await run(["worktree", "move", sourceWorktree.path, destinationWorktree.path], in: repoDir)
    }

    /// Removes a linked work tree at `worktreeDir` from `repoDir`.
    /// Pass `force: true` to remove a work tree that has modified or untracked files.
    static func removeWorktree(in repoDir: URL, at worktreeDir: URL, force: Bool = false) async throws {
        var args = ["worktree", "remove"]
        if force { args.append("--force") }
        args.append(worktreeDir.path)
        _ = try await run(args, in: repoDir)
    }

    /// Prunes administrative files for work trees whose directories no longer exist on disk.
    static func pruneWorktrees(in repoDir: URL) async throws {
        _ = try await run(["worktree", "prune"], in: repoDir)
    }

    /// Local and remote branches in `repoDir`, ordered most-recently-committed first.
    static func branches(in repoDir: URL) async throws -> [GitRef] {
        try await refs(in: repoDir).filter { $0.kind == .local || $0.kind == .remote }
    }

    /// The main work tree's root directory for `dir` (works whether `dir` is the main repo or a linked work tree).
    static func mainWorktreeRoot(for dir: URL) async -> URL? {
        if let first = await worktrees(in: dir).first, !first.isBare {
            return URL(fileURLWithPath: first.path).standardizedFileURL
        }
        guard let out = try? await runString(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: dir) else {
            return nil
        }
        let common = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !common.isEmpty else { return nil }
        let commonURL = URL(fileURLWithPath: common).standardizedFileURL
        return commonURL.lastPathComponent == ".git" ? commonURL.deletingLastPathComponent() : nil
    }

    /// Turns a branch name such as `feature/foo-bar` into a safe directory-name suffix (`feature-foo-bar`).
    static func worktreeSlug(for branch: String) -> String {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = ""
        var previousWasDash = false
        for scalar in trimmed.unicodeScalars {
            let isSeparator = scalar == "/" || scalar == "\\" || scalar == ":" || scalar == "*"
                || scalar == "?" || scalar == "\"" || scalar == "<" || scalar == ">" || scalar == "|"
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar.value < 0x20 || scalar.value == 0x7F
            if isSeparator || scalar == "-" {
                if !result.isEmpty, !previousWasDash {
                    result.append("-")
                    previousWasDash = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                previousWasDash = false
            }
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
    }

    /// Strips the remote name from a remote-tracking branch (`origin/feature/x` -> `feature/x`).
    static func localBranchName(forRemote remoteBranch: String) -> String {
        remoteBranch.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init) ?? remoteBranch
    }

    /// Default path for a new work tree beside `repoDir`: `<parent>/<repoName>-<slug>`.
    static func defaultWorktreeURL(for repoDir: URL, branch: String, parentDir: URL? = nil) -> URL {
        let repo = repoDir.standardizedFileURL
        let parent = (parentDir ?? repo.deletingLastPathComponent()).standardizedFileURL
        let repoName = repo.lastPathComponent
        let slug = worktreeSlug(for: branch)
        let folderName = slug.isEmpty ? "\(repoName)-worktree" : "\(repoName)-\(slug)"
        return parent.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Resolves a collision-free `(branch, destination)` pair derived from `slug`,
    /// avoiding both existing local branches and existing folders on disk.
    static func uniqueWorktreeTarget(
        for repoDir: URL,
        slug: String,
        parentDir: URL? = nil,
        existingLocalBranches: Set<String> = []
    ) -> (branch: String, destination: URL) {
        let cleanedBase = worktreeSlug(for: slug)
        let base = cleanedBase.isEmpty ? "task" : cleanedBase
        var candidateBranch = base
        var candidateURL = defaultWorktreeURL(for: repoDir, branch: candidateBranch, parentDir: parentDir)
        var suffix = 1
        while existingLocalBranches.contains(candidateBranch)
            || FileManager.default.fileExists(atPath: candidateURL.path) {
            suffix += 1
            candidateBranch = "\(base)-\(suffix)"
            candidateURL = defaultWorktreeURL(for: repoDir, branch: candidateBranch, parentDir: parentDir)
        }
        return (candidateBranch, candidateURL)
    }

    /// Whether a `git worktree remove` failure indicates uncommitted/untracked changes requiring `--force`.
    static func worktreeRemoveNeedsForce(_ message: String) -> Bool {
        message.contains("--force") || message.contains("modified or untracked files")
    }
}
